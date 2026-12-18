import Combine
import StoreKit
import SwiftUI

/// An approval may arrive hours after the purchase sheet disappears.
struct AudiobookPendingPurchase {
    private let defaults: UserDefaults
    private let key: String

    init(token: UUID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "audiobook.awaitingPurchase." + token.uuidString
    }

    var product: String? { defaults.dictionary(forKey: key)?["product"] as? String }

    func begin(_ id: String, at date: Date = .now) -> Bool {
        guard product == nil else { return false }
        defaults.set(["product": id, "started": date], forKey: key)
        return true
    }

    func resolve(_ id: String, purchased: Date = .now, revoked: Bool = false) {
        guard product == id, !revoked, let started = defaults.dictionary(forKey: key)?["started"] as? Date,
              purchased >= started else { return }
        defaults.removeObject(forKey: key)
    }
}

struct AudiobookCreditAccount: Decodable {
    struct Pack: Decodable, Equatable {
        let productId: String
        let credits: Int
        let retired: Bool?
    }

    var balance: Int
    let appAccountToken: UUID
    let products: [Pack]
    var offeredPacks: [Pack] { products.filter { $0.retired != true } }

    static func load(using service: any AudiobookTransport) async throws -> Self {
        let data = try await service.request("account", body: Data("{}".utf8))
        let account = try JSONDecoder().decode(Self.self, from: data)
        guard account.balance >= 0,
              account.products.allSatisfy({ !$0.productId.isEmpty && $0.credits > 0 }),
              Set(account.products.map(\.productId)).count == account.products.count
        else { throw AudiobookServiceError.invalidResponse }
        return account
    }

    func redeem(productID: String, token: UUID, signedTransaction: String,
                using service: any AudiobookTransport, finish: () async -> Void) async throws -> Int? {
        guard token == appAccountToken, products.contains(where: { $0.productId == productID }) else { return nil }
        struct Receipt: Decodable { let balance: Int }
        let body = try JSONEncoder().encode(["signedTransaction": signedTransaction])
        let data = try await service.request("redeem", body: body)
        let receipt = try JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.balance >= 0 else { throw AudiobookServiceError.invalidResponse }
        // The server deduplicates Apple's transaction ID, including after a lost response.
        await finish()
        return receipt.balance
    }
}

@MainActor
enum AudiobookPurchases {
    fileprivate static let balances = PassthroughSubject<(token: UUID, balance: Int), Never>()

    static func observe() async {
        guard let service = AudiobookHTTP.configured else { return }
        // Listen immediately, even if an unfinished purchase needs a slow network retry.
        async let recovery = process(StoreKit.Transaction.unfinished, using: service)
        _ = await process(StoreKit.Transaction.updates, using: service)
        _ = await recovery
    }

    fileprivate static func process(_ transactions: StoreKit.Transaction.Transactions,
                                    using service: any AudiobookTransport,
                                    account: AudiobookCreditAccount? = nil) async -> Bool {
        var succeeded = true
        for await result in transactions {
            guard !Task.isCancelled else { return false }
            do { _ = try await deliver(result, using: service, account: account) }
            catch { succeeded = false }
        }
        return succeeded
    }

    fileprivate static func deliver(_ result: VerificationResult<StoreKit.Transaction>,
                                    using service: any AudiobookTransport,
                                    account: AudiobookCreditAccount?, expectedID: String? = nil) async throws -> Bool {
        guard case let .verified(transaction) = result,
              transaction.productType == .consumable, transaction.ownershipType == .purchased,
              transaction.purchasedQuantity == 1, let token = transaction.appAccountToken,
              expectedID == nil || expectedID == transaction.productID else { return false }
        let buyer: AudiobookCreditAccount
        if let account { buyer = account }
        else { buyer = try await AudiobookCreditAccount.load(using: service) }
        guard let balance = try await buyer.redeem(
            productID: transaction.productID, token: token, signedTransaction: result.jwsRepresentation,
            using: service, finish: {
                // A refund or delayed duplicate for the same pack cannot clear a newer approval.
                AudiobookPendingPurchase(token: token).resolve(transaction.productID, purchased: transaction.purchaseDate,
                                                               revoked: transaction.revocationDate != nil)
                await transaction.finish()
            }
        ) else { return false }
        balances.send((token, balance))
        return true
    }
}

struct AudiobookCreditSheet: View {
    let service: any AudiobookTransport
    let onBalance: (Int) -> Void

    private struct Offer: Identifiable {
        let pack: AudiobookCreditAccount.Pack
        let product: Product
        var id: String { product.id }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase
    @State private var account: AudiobookCreditAccount?
    @State private var offers: [Offer] = []
    @State private var loading = true
    @State private var buying = false
    @State private var pending = false
    @State private var clearingPending = false
    @State private var message: LocalizedStringKey?
    @State private var revision = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let account {
                        LabeledContent("Available credits", value: account.balance.formatted())
                            .accessibilityIdentifier("audiobook.creditBalance")
                    }
                    if loading { ProgressView("Checking balance and purchases") }
                    if buying { ProgressView("Completing purchase") }
                    if pending, let account {
                        Text("A purchase is awaiting confirmation. Check your balance before buying again.")
                        Button("I confirmed the purchase was declined") { clearingPending = true }
                            .disabled(buying || loading)
                            .alert("Allow another purchase?", isPresented: $clearingPending) {
                                Button("Keep waiting", role: .cancel) {}
                                Button("Clear notice", role: .destructive) {
                                    let awaiting = AudiobookPendingPurchase(token: account.appAccountToken)
                                    if let id = awaiting.product { awaiting.resolve(id) }
                                    pending = false
                                }
                            } message: {
                                Text("This does not cancel an App Store request. If it is approved later, Apple can still charge you.")
                            }
                    }
                    if let message { Text(message) }
                } footer: {
                    Text("One credit covers one new character of text. You’ll see the cost before narration starts. Replays and text already covered are free.")
                }
                if let account, !loading {
                    Section {
                        if offers.isEmpty {
                            Text("Credit packs are unavailable right now.").foregroundStyle(.secondary)
                        }
                        ForEach(offers) { offer in
                            Button {
                                Task { await buy(offer, for: account) }
                            } label: {
                                LabeledContent {
                                    Text(verbatim: offer.product.displayPrice)
                                } label: {
                                    Text("Buy ^[\(offer.pack.credits) credits](inflect: true)")
                                }
                            }
                            .disabled(buying || pending)
                        }
                    } header: {
                        Text("One-time purchases")
                    } footer: {
                        Text("Your credits are tied to the audiobook key in Keychain. Losing the key can prevent you from recovering your balance.")
                    }
                }
                Button("Check purchases and balance") { revision += 1 }
                    .disabled(loading || buying)
            }
            .navigationTitle("Audiobook credits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(buying)
                }
            }
            .interactiveDismissDisabled(buying)
            .task(id: revision) { await load() }
            .onReceive(AudiobookPurchases.balances) { update in
                guard update.token == account?.appAccountToken else { return }
                account?.balance = update.balance
                onBalance(update.balance)
                pending = AudiobookPendingPurchase(token: update.token).product != nil
                message = "Balance updated."
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        account = nil
        offers = []
        message = nil
        guard AudiobookHTTP.configured != nil else {
            message = "Audiobook purchases are unavailable in this build."
            return
        }
        do {
            let buyer = try await AudiobookCreditAccount.load(using: service)
            try Task.checkCancellation()
            account = buyer
            pending = AudiobookPendingPurchase(token: buyer.appAccountToken).product != nil
            onBalance(buyer.balance)
            guard !buyer.products.isEmpty else { return }
            guard await AudiobookPurchases.process(StoreKit.Transaction.unfinished, using: service, account: buyer) else {
                message = "A purchase still needs to be confirmed. Check purchases again before buying more."
                return
            }
            guard AppStore.canMakePayments, !buyer.offeredPacks.isEmpty else { return }
            let packs = buyer.offeredPacks.sorted { $0.credits < $1.credits }
            let available = try await Product.products(for: packs.map(\.productId))
            offers = packs.compactMap { pack in
                guard let product = available.first(where: { $0.id == pack.productId && $0.type == .consumable })
                else { return nil }
                return Offer(pack: pack, product: product)
            }
        } catch {
            message = account == nil ? "Couldn’t check your balance. Try again." : "Couldn’t reach the App Store. Try again."
        }
    }

    private func buy(_ offer: Offer, for buyer: AudiobookCreditAccount) async {
        guard !buying, !loading, !pending, AudiobookHTTP.configured != nil else { return }
        buying = true
        defer { buying = false }
        message = nil
        // A synced Keychain identity or the number of credits in a pack can change while the sheet is open.
        guard let current = try? await AudiobookCreditAccount.load(using: service),
              current.appAccountToken == buyer.appAccountToken, current.offeredPacks.contains(offer.pack) else {
            offers = []
            message = "Couldn’t confirm the account or credit pack. Check your balance and try again."
            return
        }
        let awaiting = AudiobookPendingPurchase(token: buyer.appAccountToken)
        guard awaiting.begin(offer.id) else { pending = true; return }
        defer { pending = awaiting.product != nil }
        do {
            switch try await purchase(offer.product, options: [.appAccountToken(buyer.appAccountToken)]) {
            case .success(let result):
                if try await AudiobookPurchases.deliver(result, using: service, account: buyer, expectedID: offer.id) {
                    return
                }
            case .pending: return
            case .userCancelled:
                awaiting.resolve(offer.id)
                return
            @unknown default: break
            }
        } catch {
            // Show the same recovery action if Apple or the credit service is unavailable.
        }
        offers = []
        message = "Couldn’t confirm this purchase. Check purchases again before buying more."
    }
}
