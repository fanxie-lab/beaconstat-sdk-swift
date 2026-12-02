import XCTest
@testable import Beaconstat

final class EventValidationTests: XCTestCase {
    override func setUp() { MockURLProtocol.reset() }
    override func tearDown() { MockURLProtocol.reset() }

    // MARK: - normalise (the shared fixture covers the full table)

    func testNormalisesCommonSpellings() {
        for raw in ["checkoutStarted", "CheckoutStarted", "checkout-started", "checkout started"] {
            XCTAssertEqual(EventValidation.normalise(raw), .kept("checkout_started"), raw)
        }
        XCTAssertEqual(EventValidation.normalise("billing.upgraded"), .kept("billing.upgraded"))
    }

    func testDropsWithReasons() {
        XCTAssertEqual(EventValidation.normalise("café_open"), .dropped(reason: "invalid_characters"))
        XCTAssertEqual(EventValidation.normalise("3d_view"), .dropped(reason: "starts_with_digit"))
        XCTAssertEqual(EventValidation.normalise("  "), .dropped(reason: "empty"))
        XCTAssertEqual(EventValidation.normalise(String(repeating: "a", count: 101)),
                       .dropped(reason: "too_long"))
    }

    func testTrailingNewlineIsTrimmedNotRejected() {
        XCTAssertEqual(EventValidation.normalise("feature_used\n"), .kept("feature_used"))
    }

    // MARK: - track() log lines and drops

    private let validHmac = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    private func makeCore(log: LogCollector) -> (BeaconstatCore, URL) {
        MockURLProtocol.handler = { req in
            req.url!.path.hasSuffix("/handshake")
                ? .init(statusCode: 200, data: Data(#"{"siteToken":"bcs_tok_z","serverTime":"2026-04-19T10:30:00.000Z"}"#.utf8))
                : .init(statusCode: 202)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("q-\(UUID()).json")
        let c = BeaconstatCore(store: InMemorySecureStore(),
                               clock: SystemClock(dateProvider: { Date(timeIntervalSince1970: 1_776_594_600) }),
                               sessionProvider: { _ in .mocked() },
                               bundleIdentifier: "com.example.app",
                               queueFileURL: file, reachabilityFactory: { _ in nil },
                               logSink: log.append)
        var o = BeaconstatOptions(); o.flushInterval = 3600; o.debugLogging = true
        c.configure(publicKey: "bcs_pub_abcdef0123456789", hmacSecret: validHmac,
                    options: o, environment: ["device.platform": "ios"])
        return (c, file)
    }

    /// Runs `body` against a fresh core, drains it, and returns the log plus the
    /// (name, properties) of every event that reached the wire.
    private func run(_ body: (BeaconstatCore) -> Void) -> (log: LogCollector, events: [(String, [String: Any])]) {
        let log = LogCollector()
        let (c, file) = makeCore(log: log)
        defer { try? FileManager.default.removeItem(at: file) }
        body(c)
        c.flush()
        let done = expectation(description: "drained"); c.onQuiescent { done.fulfill() }
        wait(for: [done], timeout: 3)
        c.shutdown()
        var events: [(String, [String: Any])] = []
        for (i, req) in MockURLProtocol.capturedRequests.enumerated() where req.url!.path.hasSuffix("/events") {
            guard let json = try? JSONSerialization.jsonObject(with: MockURLProtocol.capturedBodies[i]) as? [String: Any],
                  let list = json["events"] as? [[String: Any]] else { continue }
            for e in list {
                events.append((e["name"] as? String ?? "", e["properties"] as? [String: Any] ?? [:]))
            }
        }
        return (log, events)
    }

    func testRenamedEventIsLoggedAndSentUnderTheNormalisedName() {
        let r = run { $0.track("checkoutStarted", properties: [:]) }
        XCTAssertTrue(r.log.contains(#"renamed event "checkoutStarted" → "checkout_started""#), r.log.joined)
        XCTAssertTrue(r.events.contains { $0.0 == "checkout_started" })
        XCTAssertFalse(r.events.contains { $0.0 == "checkoutStarted" })
    }

    func testDroppedEventIsLoggedAndNothingIsEnqueued() {
        let r = run { $0.track("café_open", properties: ["a": "b"]) }
        XCTAssertTrue(r.log.contains(#"dropped event "café_open": invalid_characters"#), r.log.joined)
        XCTAssertFalse(r.events.contains { $0.0.hasPrefix("caf") })
        XCTAssertFalse(r.events.contains { $0.1["a"] != nil })
    }

    func testUserReservedNameIsDroppedWithReservedName() {
        let r = run { $0.track("_bcs.custom_thing", properties: [:]) }
        XCTAssertTrue(r.log.contains(#"dropped event "_bcs.custom_thing": reserved_name"#), r.log.joined)
        XCTAssertFalse(r.events.contains { $0.0 == "_bcs.custom_thing" || $0.0 == "custom_thing" })
    }

    func testRenamedPropertyIsLoggedAndSentUnderTheNormalisedKey() {
        let r = run { $0.track("checkoutStarted", properties: ["fooBar": "1"]) }
        XCTAssertTrue(r.log.contains(#"renamed property "fooBar" → "foo_bar" on "checkout_started""#), r.log.joined)
        let props = r.events.first { $0.0 == "checkout_started" }?.1
        XCTAssertEqual(props?["foo_bar"] as? String, "1")
        XCTAssertNil(props?["fooBar"])
    }

    func testDuplicatePropertyIsDroppedAndLogged() {
        // "fooBar" sorts before "foo_bar" in code-unit order, so it wins and
        // "foo_bar" is the one dropped.
        let r = run { $0.track("checkoutStarted", properties: ["fooBar": "1", "foo_bar": "2"]) }
        XCTAssertTrue(r.log.contains(#"dropped property "foo_bar" on "checkout_started": duplicate_after_normalising"#),
                      r.log.joined)
        let props = r.events.first { $0.0 == "checkout_started" }?.1
        XCTAssertEqual(props?["foo_bar"] as? String, "1")
    }

    func testReservedPropertyKeyIsDropped() throws {
        let r = run { $0.track("feature_used", properties: ["_bcs.session.id": "spoof"]) }
        XCTAssertTrue(r.log.contains(#"dropped property "_bcs.session.id" on "feature_used": reserved_key_not_allowed"#),
                      r.log.joined)
        let props = try XCTUnwrap(r.events.first { $0.0 == "feature_used" }?.1, "feature_used never reached the wire")
        XCTAssertNotEqual(props["_bcs.session.id"] as? String, "spoof")
    }
}
