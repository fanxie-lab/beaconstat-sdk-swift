import XCTest
@testable import Beaconstat

final class TransportTests: XCTestCase {
    private let base = URL(string: "https://ingest.beaconstat.com")!
    private func transport() -> Transport {
        Transport(session: .mocked(), baseURL: base, logger: Logger(enabled: false, sink: { _ in }))
    }
    override func setUp() { MockURLProtocol.reset() }
    override func tearDown() { MockURLProtocol.reset() }

    func testHandshakeSuccessDecodes() {
        MockURLProtocol.handler = { _ in
            .init(statusCode: 200,
                  data: Data(#"{"siteToken":"bcs_tok_abc","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
        }
        let exp = expectation(description: "handshake")
        transport().handshake(apiKey: "bcs_pub_x", fingerprint: "fp", productVersion: "1.0.0",
                              environmentType: "production") { result in
            guard case .success(let resp) = result else { return XCTFail("expected success") }
            XCTAssertEqual(resp.siteToken, "bcs_tok_abc")
            XCTAssertEqual(resp.serverTime, "2026-04-19T10:30:00.000Z")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        let req = MockURLProtocol.capturedRequests.first!
        XCTAssertEqual(req.url?.absoluteString, "https://ingest.beaconstat.com/v1/handshake")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-api-key"), "bcs_pub_x")
    }

    func testSendBatchSendsSignedHeadersAndExactBodyToProdEndpoint() {
        MockURLProtocol.handler = { _ in .init(statusCode: 202, data: Data(#"{"success":true,"eventsQueued":1}"#.utf8)) }
        let body = Data(#"{"a":"b"}"#.utf8)
        let exp = expectation(description: "send")
        transport().sendBatch(bodyData: body, apiKey: "bcs_pub_x", siteToken: "bcs_tok_abc",
                             signature: "deadbeef", timestamp: "2026-04-19T10:30:00.000Z",
                             isTest: false, idempotencyKey: "idem-abc") { result in
            guard case .success = result else { return XCTFail("expected success") }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        let req = MockURLProtocol.capturedRequests.first!
        XCTAssertEqual(req.url?.absoluteString, "https://ingest.beaconstat.com/v1/events")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-site-token"), "bcs_tok_abc")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-signature"), "deadbeef")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-timestamp"), "2026-04-19T10:30:00.000Z")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-idempotency-key"), "idem-abc")
        XCTAssertEqual(MockURLProtocol.capturedBodies.first, body) // exact bytes preserved
    }

    func testTestModeRoutesToDebugEndpoint() {
        MockURLProtocol.handler = { _ in .init(statusCode: 202) }
        let exp = expectation(description: "send")
        transport().sendBatch(bodyData: Data("{}".utf8), apiKey: "k", siteToken: "t",
                             signature: "s", timestamp: "ts", isTest: true,
                             idempotencyKey: "k") { _ in exp.fulfill() }
        wait(for: [exp], timeout: 2)
        XCTAssertEqual(MockURLProtocol.capturedRequests.first?.url?.absoluteString,
                       "https://ingest.beaconstat.com/v1/debug/events")
    }

    func testStatusMapping() {
        for (code, expected) in [(401, TransportError.unauthorized), (400, .badRequest),
                                 (429, .rateLimited(retryAfter: nil)), (503, .server(retryAfter: nil))] {
            MockURLProtocol.reset()
            MockURLProtocol.handler = { _ in .init(statusCode: code) }
            let exp = expectation(description: "s\(code)")
            transport().sendBatch(bodyData: Data(), apiKey: "k", siteToken: "t", signature: "s",
                                 timestamp: "ts", isTest: false, idempotencyKey: "k") { result in
                guard case .failure(let e) = result else { return XCTFail("expected failure") }
                XCTAssertEqual(e, expected)
                exp.fulfill()
            }
            wait(for: [exp], timeout: 2)
        }
    }

    func testTestModeResolver() {
        // forceProduction/forceTest ignore run context.
        XCTAssertFalse(TestModeResolver.routesToTest(.forceProduction, isDebug: true, isSimulator: true, isTestFlight: true, routeTestFlightToTest: true))
        XCTAssertTrue(TestModeResolver.routesToTest(.forceTest, isDebug: false, isSimulator: false, isTestFlight: false, routeTestFlightToTest: false))
        // automatic: DEBUG or simulator route to test.
        XCTAssertTrue(TestModeResolver.routesToTest(.automatic, isDebug: true, isSimulator: false, isTestFlight: false, routeTestFlightToTest: false))
        XCTAssertFalse(TestModeResolver.routesToTest(.automatic, isDebug: false, isSimulator: false, isTestFlight: false, routeTestFlightToTest: false))
        // automatic + TestFlight: routes to test unless the developer opted out
        // (the option defaults to true since 1.2.0).
        XCTAssertFalse(TestModeResolver.routesToTest(.automatic, isDebug: false, isSimulator: false, isTestFlight: true, routeTestFlightToTest: false))
        XCTAssertTrue(TestModeResolver.routesToTest(.automatic, isDebug: false, isSimulator: false, isTestFlight: true, routeTestFlightToTest: true))
    }

    private func sendBatch(answering status: Int, body: String) -> Result<IngestReport?, TransportError> {
        MockURLProtocol.reset()
        MockURLProtocol.handler = { _ in .init(statusCode: status, data: Data(body.utf8)) }
        var captured: Result<IngestReport?, TransportError>!
        let exp = expectation(description: "send")
        transport().sendBatch(bodyData: Data("{}".utf8), apiKey: "k", siteToken: "t", signature: "s",
                              timestamp: "ts", isTest: false, idempotencyKey: "i") {
            captured = $0; exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        return captured
    }

    func testA202BodyIsDecodedIntoAnIngestReport() throws {
        let result = sendBatch(answering: 202, body: """
        {"success":true,"eventsQueued":1,"rejected":1,
         "rejections":[{"index":1,"reason":"invalid_time"}],
         "adjustments":[{"index":0,"field":"name","from":"A","to":"a","reason":"renamed"},
                        {"field":"environment","key":"k","reason":"value_too_long"}]}
        """)
        let report = try XCTUnwrap(try result.get())
        XCTAssertEqual(report.rejections, [.init(index: 1, reason: "invalid_time")])
        XCTAssertEqual(report.adjustments?.count, 2)
        XCTAssertEqual(report.adjustments?[0].from, "A")
        XCTAssertEqual(report.adjustments?[0].to, "a")
        XCTAssertNil(report.adjustments?[1].index)
        XCTAssertEqual(report.adjustments?[1].field, "environment")
    }

    func testAnOlderServersBodyHasNoReports() throws {
        let report = try XCTUnwrap(try sendBatch(answering: 202, body: #"{"success":true,"eventsQueued":1,"rejected":0}"#).get())
        XCTAssertNil(report.rejections)
        XCTAssertNil(report.adjustments)
        XCTAssertEqual(report.adjustmentsTruncated, 0)
    }

    func testAdjustmentsTruncatedIsDecodedAndAnUnreadableOneCountsAsZero() throws {
        XCTAssertEqual(try sendBatch(answering: 202, body: #"{"adjustments":[],"adjustmentsTruncated":51}"#)
                        .get()?.adjustmentsTruncated, 51)
        let odd = try XCTUnwrap(try sendBatch(answering: 202, body: #"{"adjustments":[],"adjustmentsTruncated":"x"}"#).get())
        XCTAssertEqual(odd.adjustmentsTruncated, 0)
        XCTAssertEqual(odd.skipped, 0)
        XCTAssertEqual(odd.adjustments, [])
    }

    func testAnEmptyOrNonJSON202IsStillASuccessWithNoReport() throws {
        for body in ["", "ok", "<html></html>"] {
            let outcome = try sendBatch(answering: 202, body: body).get()
            XCTAssertNil(outcome, "body \(body.debugDescription)")
        }
    }

    func testANon202SuccessCarriesNoReport() throws {
        let outcome = try sendBatch(answering: 200, body: #"{"rejections":[{"index":0,"reason":"x"}]}"#).get()
        XCTAssertNil(outcome)
    }

    func testMalformedEntriesAreSkippedAndCounted() throws {
        let report = try XCTUnwrap(try sendBatch(answering: 202, body: """
        {"rejections":[{"index":"x","reason":"a"},{"index":1,"reason":"b"}],
         "adjustments":[{"field":"name"},{"index":0,"field":"name","from":"A","to":"a","reason":"renamed"}]}
        """).get())
        XCTAssertEqual(report.rejections, [.init(index: 1, reason: "b")])
        XCTAssertEqual(report.adjustments?.count, 1)
        XCTAssertEqual(report.skipped, 2)
    }

    func testJSONThatIsNotAReportYieldsAnUnreadableMarkerButNonJSONYieldsNothing() throws {
        XCTAssertEqual(try sendBatch(answering: 202, body: "[1]").get()?.skipped, 1)
        XCTAssertEqual(try sendBatch(answering: 202, body: #"{"rejections":"nope"}"#).get()?.skipped, 1)
        XCTAssertNil(try sendBatch(answering: 202, body: "ok").get())
        XCTAssertNil(try sendBatch(answering: 202, body: "").get())
    }
}
