import XCTest
@testable import LightNovelApp

final class PremiumLocalBudgetTests: XCTestCase {
    func testMissingLedgerShowsFullLocalBudgetWithoutCreatingIt() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let balance = await PremiumLocalBudget.read(from: root.appending(path: "authorization.json"))
        XCTAssertEqual(balance, .available(microdollars: 1_000_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testHistoricalLedgerAmountsAndRetainedFieldsAreReadWithoutChanges() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for (spent, fields) in [(0, ""), (43_200, #","excerptAttempts":["demo"]"#),
                                (1_000_000, #","credentialRevoked":false,"additional":true"#)] {
            let bytes = Data(#"{"consent":true,"retain":false,"attempts":["demo"],"spent":\#(spent)\#(fields)}"#.utf8)
            try bytes.write(to: file)
            let balance = await PremiumLocalBudget.read(from: file)
            XCTAssertEqual(balance, .available(microdollars: 1_000_000 - spent,
                                               history: .init(attempts: ["demo"], excerptAttempts: ["demo"])))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testMalformedAndOutOfRangeLedgersDoNotRestoreAnAllowance() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let fields = #""consent":true,"retain":false,"attempts":[]"#
        for raw in ["{", "{}", #"{"spent":0,"attempts":[]}"#, "{\(fields)}",
                    #"{\#(fields),"spent":-1}"#, #"{\#(fields),"spent":1000001}"#,
                    #"{\#(fields),"spent":0,"credentialRevoked":0}"#,
                    #"{\#(fields),"spent":0,"excerptAttempts":1}"#] {
            let bytes = Data(raw.utf8)
            try bytes.write(to: file)
            let balance = await PremiumLocalBudget.read(from: file)
            XCTAssertEqual(balance, .unavailable)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }
}
