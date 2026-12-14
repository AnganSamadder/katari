import Foundation
import Testing
@testable import LightNovelApp

struct AudiobookCreditsTests {
    private actor Service: AudiobookTransport {
        var submissions: [String] = []
        private var replies: [String]
        private let products: String

        init(replies: [String] = [], products: String = #"[{"productId":"small","credits":500}]"#) {
            self.replies = replies
            self.products = products
        }

        func request(_ route: String, body: Data) async throws -> Data {
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            if route == "account" {
                #expect(fields.isEmpty)
                return Data("""
                {"balance":10,"appAccountToken":"abababab-1234-8567-abcd-abababababab","products":\(products)}
                """.utf8)
            }
            #expect(route == "redeem")
            #expect(fields.count == 1)
            submissions.append(try #require(fields["signedTransaction"]))
            guard !replies.isEmpty else { throw URLError(.badServerResponse) }
            let reply = replies.removeFirst()
            if reply.isEmpty { throw URLError(.networkConnectionLost) }
            return Data(reply.utf8)
        }
    }

    @Test func unrelatedPurchasesAreNeitherSubmittedNorFinished() async throws {
        let service = Service()
        let buyer = try await AudiobookCreditAccount.load(using: service)
        #expect(buyer.balance == 10)
        #expect(buyer.products.first?.credits == 500)
        for (product, token) in [("small", UUID()), ("other", buyer.appAccountToken)] {
            let balance = try await buyer.redeem(productID: product, token: token, signedTransaction: "ignored",
                                                 using: service) { Issue.record("Finished an unrelated purchase") }
            #expect(balance == nil)
        }
        #expect(await service.submissions.isEmpty)
    }

    @Test(arguments: ["", "{}", #"{"balance":-1}"#])
    func unfinishedPurchaseRetriesWithTheSameSignature(after failure: String) async throws {
        let service = Service(replies: [failure, #"{"balance":472}"#])
        let buyer = try await AudiobookCreditAccount.load(using: service)
        var finishes = 0
        func redeem() async throws -> Int? {
            try await buyer.redeem(productID: "small", token: buyer.appAccountToken,
                                   signedTransaction: "signed.transaction.data", using: service) { finishes += 1 }
        }
        await #expect(throws: (any Error).self) { try await redeem() }
        #expect(finishes == 0)
        let balance = try await redeem()
        #expect(balance == 472)
        #expect(finishes == 1)
        #expect(await service.submissions == ["signed.transaction.data", "signed.transaction.data"])
    }

    @Test func retiredPackCanFinishAfterApprovalButCannotBeBoughtAgain() async throws {
        let service = Service(replies: [#"{"balance":510}"#],
                              products: #"[{"productId":"old","credits":500,"retired":true}]"#)
        let buyer = try await AudiobookCreditAccount.load(using: service)
        #expect(buyer.offeredPacks.isEmpty)
        let balance = try await buyer.redeem(productID: "old", token: buyer.appAccountToken,
                                              signedTransaction: "delayed", using: service) {}
        #expect(balance == 510)
        #expect(await service.submissions == ["delayed"])
    }

    @Test func pendingPurchaseSurvivesRelaunchAndOnlyMatchingDeliveryReleasesIt() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = UUID()
        let first = AudiobookPendingPurchase(token: token, defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(first.begin("small", at: start))
        let reopened = AudiobookPendingPurchase(token: token, defaults: defaults)
        #expect(reopened.product == "small")
        #expect(!reopened.begin("large"))
        reopened.resolve("large")
        AudiobookPendingPurchase(token: UUID(), defaults: defaults).resolve("small")
        #expect(reopened.product == "small")
        reopened.resolve("small", purchased: start.addingTimeInterval(-1))
        reopened.resolve("small", purchased: start.addingTimeInterval(1), revoked: true)
        #expect(first.product == "small")
        reopened.resolve("small", purchased: start.addingTimeInterval(1))
        #expect(first.product == nil)
    }

    @Test func emptyCatalogStillShowsTheBalance() async throws {
        let buyer = try await AudiobookCreditAccount.load(using: Service(products: "[]"))
        #expect(buyer.products.isEmpty)
        #expect(buyer.balance == 10)
    }

    @Test(arguments: [
        #"[{"productId":"small","credits":0}]"#,
        #"[{"productId":"","credits":10}]"#,
        #"[{"productId":"small","credits":500},{"productId":"small","credits":50}]"#,
    ])
    func invalidCatalogFailsClosed(_ products: String) async {
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await AudiobookCreditAccount.load(using: Service(products: products))
        }
    }
}
