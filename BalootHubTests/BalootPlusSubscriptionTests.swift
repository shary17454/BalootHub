import XCTest
import StoreKit
import StoreKitTest
@testable import BalootHub

final class BalootPlusSubscriptionTests: XCTestCase {
    func testLiveConfigurationDeclaresMonthlyAndYearlyProductsInStableOrder() {
        let configuration = BalootPlusSubscriptionConfiguration.live

        XCTAssertEqual(configuration.subscriptionGroupReferenceName, "Baloot Plus")
        XCTAssertEqual(configuration.productIDs, [
            "app.balooThub.ios.plus.monthly",
            "app.balooThub.ios.plus.yearly"
        ])
    }

    func testRecommendedSaudiPricesAreConfiguredForAppStoreSetup() {
        XCTAssertEqual(BalootPlusProduct.monthly.recommendedSaudiPrice, "9.99 ر.س")
        XCTAssertEqual(BalootPlusProduct.yearly.recommendedSaudiPrice, "79.99 ر.س")
    }

    func testPaidFeaturesAreCosmeticTrainingOrAnalysisOnly() {
        let features = Set(BalootPlusFeature.allCases.map(\.rawValue))

        XCTAssertEqual(features, [
            "advancedTrainingAnalysis",
            "replayExpertReview",
            "sandboxScenarioLibrary",
            "expandedHandAnalyzer",
            "visualCustomizationPacks"
        ])
    }

    func testRestoreStateShowsProgressMessage() {
        XCTAssertEqual(BalootPlusPurchaseState.restoring.message, "جارِ التحميل…")
    }
}

/// SKTestSession routes every transaction to the local test store, never a real Apple account.
@MainActor
final class BalootPlusStoreKitTests: XCTestCase {
    private enum SetupError: Error {
        case staleEntitlements
    }

    private func currentEntitlementIDs() async -> Set<String> {
        var productIDs: Set<String> = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result {
                productIDs.insert(transaction.productID)
            }
        }
        return productIDs
    }

    private func session() async throws -> SKTestSession {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/BalootPlus.storekit")
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
        for _ in 0..<200 {
            if await currentEntitlementIDs().isEmpty {
                return session
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("StoreKit still reports an entitlement after clearing the shared test session")
        throw SetupError.staleEntitlements
    }

    func testPurchaseRestoreAndExpirationUseCurrentEntitlements() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        let store = SubscriptionStore()
        await store.configure()
        XCTAssertEqual(store.products.count, 2)
        let product = try XCTUnwrap(store.product(for: .monthly))
        await store.purchase(product)
        XCTAssertEqual(store.purchaseState, .purchased)
        XCTAssertTrue(store.purchasedProductIDs.contains(product.id))

        let restored = SubscriptionStore()
        await restored.restorePurchases()
        XCTAssertEqual(restored.purchaseState, .purchased)
        XCTAssertEqual(restored.purchasedProductIDs, store.purchasedProductIDs)

        let entitlement = await Transaction.currentEntitlement(for: product.id)
        let verifiedPurchase = try XCTUnwrap(entitlement, "The test purchase must appear in StoreKit before expiration")
        let transaction = try verifiedPurchase.payloadValue
        try session.disableAutoRenewForTransaction(identifier: UInt(transaction.id))
        try session.expireSubscription(productIdentifier: product.id)

        // Distinguish failure to expire the test transaction from a stale app listener.
        var expirationReachedStoreKit = false
        for _ in 0..<150 {
            expirationReachedStoreKit = await Transaction.currentEntitlement(for: product.id) == nil
            if expirationReachedStoreKit && !store.purchasedProductIDs.contains(product.id) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(expirationReachedStoreKit, "StoreKit continued to report the expired product")
        XCTAssertFalse(store.purchasedProductIDs.contains(product.id), "The open store retained the expired product")
    }

    func testRefundRemovesEntitlement() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        let transaction = try await session.buyProduct(identifier: BalootPlusProduct.yearly.rawValue)
        let testTransaction = try XCTUnwrap(session.allTransactions().first {
            $0.identifier == Int(transaction.id)
        })
        try session.disableAutoRenewForTransaction(identifier: testTransaction.identifier)
        var currentProductIDs: Set<String> = []
        for _ in 0..<300 {
            currentProductIDs = await currentEntitlementIDs()
            if currentProductIDs.contains(transaction.productID) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard currentProductIDs.contains(transaction.productID) else {
            return XCTFail("StoreKit did not expose the external purchase before the refund test")
        }
        let store = SubscriptionStore()
        await store.configure()
        XCTAssertTrue(store.purchasedProductIDs.contains(transaction.productID))
        try session.refundTransaction(identifier: testTransaction.identifier)
        // Refund delivery through StoreKit is asynchronous. Require the live listener
        // to remove access, with a bounded wait rather than assuming synchronous delivery.
        for _ in 0..<300 where !store.purchasedProductIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        let storeKitEntitlements = await currentEntitlementIDs()
        XCTAssertTrue(
            store.purchasedProductIDs.isEmpty,
            "StoreKit current entitlements after refund: \(storeKitEntitlements.sorted())"
        )
    }

    func testBillingGracePeriodKeepsEntitlement() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        session.timeRate = .monthlyRenewalEveryThirtySeconds
        session.shouldEnterBillingRetryOnRenewal = true
        session.billingGracePeriodIsEnabled = true

        let store = SubscriptionStore()
        await store.configure()
        let product = try XCTUnwrap(store.product(for: .monthly))
        let subscription = try XCTUnwrap(product.subscription)
        await store.purchase(product)
        XCTAssertEqual(store.purchaseState, .purchased)
        XCTAssertTrue(store.purchasedProductIDs.contains(product.id))

        // Exercise the scheduled renewal. Forcing renewal before StoreKit reports
        // the original purchase can leave the test store without subscription status.
        var sawGracePeriod = false
        var observedStates: Set<String> = []
        for _ in 0..<120 {
            let statuses = try await subscription.status
            observedStates.formUnion(statuses.map { String(describing: $0.state) })
            sawGracePeriod = statuses.contains { $0.state == .inGracePeriod }
            if sawGracePeriod { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertTrue(sawGracePeriod, "Observed subscription states: \(observedStates.sorted())")
        await store.refreshEntitlements()
        XCTAssertTrue(store.purchasedProductIDs.contains(product.id))
    }

    func testPendingApprovalDoesNotUnlockSubscription() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        session.askToBuyEnabled = true
        let store = SubscriptionStore()
        await store.loadProducts()
        let product = try XCTUnwrap(store.product(for: .monthly))
        await store.purchase(product) { product in
            print("StoreKit Test: requesting Ask to Buy purchase")
            let result = try await product.purchase()
            print("StoreKit Test: Ask to Buy purchase returned")
            return result
        }
        XCTAssertEqual(store.purchaseState, .pending)
        XCTAssertTrue(store.purchasedProductIDs.isEmpty)
        XCTAssertFalse(store.isBusy)
    }

    func testProductLoadingCanRetryAfterNetworkFailure() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        try await session.setSimulatedError(.generic(.networkError(URLError(.notConnectedToInternet))), forAPI: .loadProducts)
        let store = SubscriptionStore()
        await store.loadProducts()
        guard case .failed = store.purchaseState else { return XCTFail("Expected loading failure") }
        XCTAssertFalse(store.isBusy)
        try await session.setSimulatedError(nil, forAPI: .loadProducts)
        await store.loadProducts()
        XCTAssertEqual(store.products.count, 2)
        XCTAssertEqual(store.purchaseState, .idle)
    }

    func testPurchaseAndRestoreCannotOverlapAndCancellationReleasesLock() async throws {
        let session = try await session()
        defer { session.clearTransactions() }
        let store = SubscriptionStore()
        await store.loadProducts()
        let product = try XCTUnwrap(store.product(for: .monthly))
        let started = expectation(description: "Purchase entered")
        var completion: CheckedContinuation<Product.PurchaseResult, Never>?
        let first = Task {
            await store.purchase(product) { _ in
                await withCheckedContinuation { continuation in
                    completion = continuation
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(store.isPurchasing)
        XCTAssertTrue(store.isBusy)
        var duplicateCalled = false
        await store.purchase(product) { _ in duplicateCalled = true; return .userCancelled }
        await store.restorePurchases()
        XCTAssertFalse(duplicateCalled)
        XCTAssertFalse(store.isRestoringPurchases)
        completion?.resume(returning: .userCancelled)
        await first.value
        XCTAssertEqual(store.purchaseState, .cancelled)
        XCTAssertFalse(store.isBusy)
    }
}
