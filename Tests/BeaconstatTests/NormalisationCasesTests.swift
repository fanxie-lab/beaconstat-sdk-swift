import XCTest
@testable import Beaconstat

/// Runs the shared example file (`_docs/sdk/events/normalisation-cases.json`,
/// copied byte-for-byte into `Fixtures/`) against `EventValidation`. The server
/// and every other SDK run the same file, which is what keeps the rule identical.
final class NormalisationCasesTests: XCTestCase {
    private struct NameCase: Decodable {
        let input: String
        let output: String?
        let reason: String?
    }
    private struct DroppedCase: Decodable, Equatable { let key: String; let reason: String }
    private struct RenamedCase: Decodable, Equatable { let from: String; let to: String }
    private struct MapCase: Decodable {
        let allowedReserved: [String]
        let maxKeys: Int
        let input: [String: String]
        let output: [String: String]
        let dropped: [DroppedCase]
        let renamed: [RenamedCase]
    }
    private struct Fixture: Decodable {
        let names: [NameCase]
        let maps: [MapCase]
    }

    private func loadFixture() throws -> Fixture {
        // Located from this file's compile-time path, not as a SwiftPM resource
        // (a test-target resource would shadow the library's `Bundle.module`).
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/normalisation-cases.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("fixture not reachable from \(url.path)")
        }
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testEveryNameCase() throws {
        let cases = try loadFixture().names
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let expected: NormaliseResult = c.output.map(NormaliseResult.kept)
                ?? .dropped(reason: c.reason ?? "<missing reason>")
            XCTAssertEqual(EventValidation.normalise(c.input), expected, "input: \(c.input.debugDescription)")
        }
    }

    func testEveryKeptOutputRenormalisesToItself() throws {
        for c in try loadFixture().names {
            guard let output = c.output else { continue }
            XCTAssertEqual(EventValidation.normalise(output), .kept(output), "not idempotent: \(output)")
        }
    }

    func testEveryMapCase() throws {
        let cases = try loadFixture().maps
        XCTAssertFalse(cases.isEmpty)
        for (i, c) in cases.enumerated() {
            let allowed = Set(c.allowedReserved)
            let result = EventValidation.normaliseKeyMap(
                c.input, isReservedKeyAllowed: { allowed.contains($0) }, maxKeys: c.maxKeys)
            XCTAssertEqual(result.output, c.output, "map case \(i) output")
            XCTAssertEqual(result.dropped.map { DroppedCase(key: $0.key, reason: $0.reason) },
                           c.dropped, "map case \(i) dropped")
            XCTAssertEqual(result.renamed.map { RenamedCase(from: $0.from, to: $0.to) },
                           c.renamed, "map case \(i) renamed")
        }
    }

    // MARK: - UTF-16 behaviour the fixture may not reach

    /// Lengths count UTF-16 code units: an astral character is two of them, so
    /// 513 of them is 1026 units and over the 1024 cap although `count` is 513.
    func testValueLengthCountsUTF16CodeUnits() {
        let result = EventValidation.normaliseKeyMap(
            ["a": String(repeating: "😀", count: 513), "b": String(repeating: "😀", count: 512)],
            isReservedKeyAllowed: { _ in false })
        XCTAssertEqual(result.output.keys.sorted(), ["b"])
        XCTAssertEqual(result.dropped.map(\.reason), ["value_too_long"])
    }

    /// Code-unit order puts U+FFFF-range BMP characters after surrogate pairs'
    /// lead units; Swift's `String <` would order them differently. Keys must be
    /// ASCII to survive, so check the ordering of dropped keys, which are not.
    func testDroppedKeysAreSortedByUTF16CodeUnits() {
        // U+FF5E (BMP, unit 0xFF5E) vs U+1F600 (units 0xD83D 0xDE00): by code
        // unit the emoji sorts first; by unicode scalar it would sort last.
        let result = EventValidation.normaliseKeyMap(
            ["\u{FF5E}": "x", "\u{1F600}": "y"], isReservedKeyAllowed: { _ in false })
        XCTAssertEqual(result.dropped.map(\.key), ["\u{1F600}", "\u{FF5E}"])
    }
}
