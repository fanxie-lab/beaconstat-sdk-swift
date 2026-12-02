import XCTest
@testable import Beaconstat

final class BeaconstatCoreFlushTests: XCTestCase {
    override func setUp() { MockURLProtocol.reset() }
    override func tearDown() { MockURLProtocol.reset() }
    private let validHmac = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    private func configuredCore(store: SecureStore = InMemorySecureStore(),
                                queueFile: URL,
                                logSink: (@Sendable (String) -> Void)? = nil) -> BeaconstatCore {
        let core = BeaconstatCore(store: store,
                                  clock: SystemClock(dateProvider: { Date(timeIntervalSince1970: 1_776_580_200) }),
                                  sessionProvider: { _ in .mocked() },
                                  bundleIdentifier: "com.example.app",
                                  queueFileURL: queueFile,
                                  logSink: logSink)
        var opts = BeaconstatOptions(); opts.flushInterval = 3600; opts.debugLogging = true // flushInterval: disable timer noise; debugLogging: so the log sink receives lines
        core.configure(publicKey: "bcs_pub_abcdef0123456789", hmacSecret: validHmac,
                       options: opts, environment: ["device.platform": "ios"])
        return core
    }

    func testInstallEventFlushesViaQueueOn202() {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: 202, data: Data(#"{"success":true,"eventsQueued":1}"#.utf8))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let core = configuredCore(queueFile: file)
        let done = expectation(description: "flow"); core.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        // 202 → queue drained → persisted queue is empty.
        XCTAssertEqual(FileEventStore(fileURL: file).load(), [])
    }

    func testEventsKeptOnServerError() {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: 503) // server error on the events send
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let core = configuredCore(queueFile: file)
        let done = expectation(description: "flow"); core.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        // 5xx → events retained for retry. As of M5, a session starts right
        // after handshake succeeds, before install_detected — both are
        // queued and neither has been acked yet.
        XCTAssertEqual(FileEventStore(fileURL: file).load().map(\.name),
                       ["_bcs.session_started", "_bcs.install_detected"])
    }

    func testPoisonBatchDroppedOn400() {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: 400)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let core = configuredCore(queueFile: file)
        let done = expectation(description: "flow"); core.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(FileEventStore(fileURL: file).load(), []) // dropped, not retried forever
    }

    // MARK: - Server drop reports (FX-578)

    /// Runs one flow whose first events send answers 202 with `body`, and returns
    /// the log lines plus what is left in the persisted queue.
    private func flow(answering body: String) -> (log: LogCollector, queued: [Event]) {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: 202, data: Data(body.utf8))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let log = LogCollector()
        let core = configuredCore(queueFile: file, logSink: log.append)
        let done = expectation(description: "flow"); core.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        return (log, FileEventStore(fileURL: file).load())
    }

    func testRejectionsAreLoggedByTheNameOfTheEventAtThatIndex() {
        // The first batch is [session_started, install_detected] in wire order.
        let (log, queued) = flow(answering: #"{"success":true,"eventsQueued":1,"rejected":1,"rejections":[{"index":1,"reason":"invalid_time"}]}"#)
        XCTAssertTrue(log.contains(#"server dropped event "_bcs.install_detected": invalid_time"#), "\(log.lines)")
        XCTAssertEqual(queued, [], "the batch is still acknowledged")
    }

    func testAdjustmentsAreLoggedInTheSameStyleAsTheSDKsOwn() {
        let (log, _) = flow(answering: """
        {"success":true,"eventsQueued":2,"rejected":0,"rejections":[],"adjustments":[
          {"index":0,"field":"name","from":"Old Name","to":"old_name","reason":"renamed"},
          {"index":0,"field":"properties","from":"a b","to":"a_b","reason":"renamed"},
          {"index":1,"field":"properties","key":"_bcs_x","reason":"reserved_key_not_allowed"},
          {"field":"environment","key":"k","reason":"value_too_long"},
          {"field":"environment","from":"E K","to":"e_k","reason":"renamed"}
        ]}
        """)
        XCTAssertTrue(log.contains(#"server renamed event "Old Name" → "old_name""#), "\(log.lines)")
        XCTAssertTrue(log.contains(#"server renamed property "a b" → "a_b" on "_bcs.session_started""#), "\(log.lines)")
        XCTAssertTrue(log.contains(#"server dropped property "_bcs_x" on "_bcs.install_detected": reserved_key_not_allowed"#), "\(log.lines)")
        XCTAssertTrue(log.contains(#"server dropped environment key "k": value_too_long"#), "\(log.lines)")
        XCTAssertTrue(log.contains(#"server renamed environment key "E K" → "e_k""#), "\(log.lines)")
    }

    func testATruncatedReportSaysHowManyAdjustmentsWereLeftOut() {
        let (log, queued) = flow(answering: """
        {"success":true,"eventsQueued":2,"rejected":0,"rejections":[],"adjustments":[
          {"index":1,"field":"properties","key":"late!","reason":"invalid_characters"}
        ],"adjustmentsTruncated":51}
        """)
        XCTAssertTrue(log.contains(#"server dropped property "late!" on "_bcs.install_detected": invalid_characters"#), "\(log.lines)")
        XCTAssertTrue(log.contains("ingest report truncated: 51 more adjustments not shown"), "\(log.lines)")
        XCTAssertEqual(queued, [])
    }

    func testAnUntruncatedReportSaysNothingAboutTruncation() {
        for body in [#"{"adjustments":[],"adjustmentsTruncated":0}"#, #"{"adjustments":[]}"#] {
            let (log, _) = flow(answering: body)
            XCTAssertFalse(log.contains("truncated"), "\(body): \(log.lines)")
        }
    }

    func testAnOutOfRangeIndexIsLoggedAsTheIndexAndDoesNotCrash() {
        let (log, queued) = flow(answering: #"{"rejections":[{"index":99,"reason":"invalid_time"},{"index":-1,"reason":"invalid_time"}]}"#)
        XCTAssertTrue(log.contains(##"server dropped event "#99": invalid_time"##), "\(log.lines)")
        XCTAssertTrue(log.contains(##"server dropped event "#-1": invalid_time"##), "\(log.lines)")
        XCTAssertEqual(queued, [])
    }

    func testAnUndecodableOrEmptyBodyAcknowledgesTheBatchWithoutLoggingReports() {
        for body in ["ok", "{}", ""] {
            MockURLProtocol.reset()
            let (log, queued) = flow(answering: body)
            XCTAssertEqual(queued, [], "body \(body.debugDescription) must still acknowledge")
            XCTAssertFalse(log.contains("server "), "body \(body.debugDescription): \(log.lines)")
            XCTAssertFalse(log.contains("ingest report"), "body \(body.debugDescription): \(log.lines)")
        }
    }

    /// Drives a flow whose events send answers `status`, and returns the log.
    private func logOfFlow(eventsSendStatus status: Int) -> LogCollector {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: status)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let log = LogCollector()
        let core = configuredCore(queueFile: file, logSink: log.append)
        let done = expectation(description: "flow"); core.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        return log
    }

    func testPoisonBatchDropLogsCarryTheirReasonCode() {
        XCTAssertTrue(logOfFlow(eventsSendStatus: 400).contains("(reason: batch_rejected)"))
        XCTAssertTrue(logOfFlow(eventsSendStatus: 302).contains("(reason: unexpected_status)"))
    }

    func testOneMalformedRejectionDoesNotHideTheValidOnes() {
        let (log, queued) = flow(answering: #"{"rejections":[{"index":"x","reason":"invalid_time"},{"index":1,"reason":"time_out_of_range"}]}"#)
        XCTAssertTrue(log.contains(#"server dropped event "_bcs.install_detected": time_out_of_range"#), "\(log.lines)")
        XCTAssertTrue(log.contains("could not read 1 entries of the ingest report"), "\(log.lines)")
        XCTAssertEqual(queued, [])
    }

    func testAJSONBodyThatIsNotAReportIsReportedOnceAsUnreadable() {
        for body in [#"{"rejections":"nope"}"#, "[1]"] {
            let (log, queued) = flow(answering: body)
            XCTAssertTrue(log.contains("could not read 1 entries of the ingest report"), "\(body): \(log.lines)")
            XCTAssertFalse(log.contains("server "), "\(body): \(log.lines)")
            XCTAssertEqual(queued, [])
        }
    }
}
