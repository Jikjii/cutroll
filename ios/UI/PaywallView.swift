import RevenueCat
import SwiftUI

struct PaywallView: View {
    private enum Plan: String, CaseIterable {
        case starter = "Starter"
        case pro = "Pro Unlimited"

        var monthlyPrice: String { self == .starter ? "$19.99/mo" : "$49.99/mo" }
        var identifier: String { self == .starter ? "starter" : "pro" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var annual = false
    @State private var selected: Plan = .starter
    @State private var packages: [Package] = []
    @State private var trialProducts = Set<String>()
    @State private var busy = false
    @State private var message: String?

    // RevenueCat's current offering has one monthly and annual product per tier.
    private func package(for plan: Plan) -> Package? {
        packages.first { package in
            let product = package.storeProduct
            let ids = (package.identifier + " " + product.productIdentifier).lowercased()
            guard ids.split(whereSeparator: { !$0.isLetter }).contains(Substring(plan.identifier)),
                  let period = product.subscriptionPeriod else { return false }
            return annual
                ? (period.unit == .year && period.value == 1) || (period.unit == .month && period.value == 12)
                : period.unit == .month && period.value == 1
        }
    }

    private var hasTrial: Bool {
        guard let product = package(for: selected)?.storeProduct else { return !Purchases.isConfigured }
        return trialProducts.contains(product.productIdentifier)
    }

    private func price(for plan: Plan) -> String {
        if let product = package(for: plan)?.storeProduct {
            return product.localizedPriceString + (annual ? "/yr" : "/mo")
        }
        return annual ? "Annual price unavailable" : plan.monthlyPrice
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "scissors").font(.largeTitle).foregroundStyle(.tint)
                    Text("Your own editing room").font(.largeTitle.bold())
                    Text("Compare CutRoll with a $1,500/mo video editor.")
                        .foregroundStyle(.secondary)
                    Picker("Billing period", selection: $annual) {
                        Text("Monthly").tag(false)
                        Text("Annual").tag(true)
                    }
                    .pickerStyle(.segmented)
                    ForEach(Plan.allCases, id: \.self) { plan in
                        Button {
                            selected = plan
                        } label: {
                            HStack {
                                Image(systemName: selected == plan ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(.tint)
                                Text(plan.rawValue).font(.headline)
                                Spacer()
                                Text(price(for: plan)).font(.subheadline.monospacedDigit())
                            }
                            .padding()
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16)
                                .stroke(selected == plan ? Color.accentColor : Color.clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected == plan ? .isSelected : [])
                    }
                    if let package = package(for: selected) {
                        Text(package.storeProduct.localizedDescription).font(.subheadline)
                        Text((hasTrial ? "7 days free, then " : "") + price(for: selected)
                             + ". Renews automatically unless canceled in your App Store subscriptions.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if !busy {
                        Text(Purchases.isConfigured ? "This plan is currently unavailable." :
                             "Preview pricing. Purchases aren’t configured in this build.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await purchase() }
                    } label: {
                        Text(hasTrial ? "Start 7-Day Free Trial" : "Subscribe")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).foregroundStyle(.black)
                    .disabled(package(for: selected) == nil)
                    Button("Restore Purchases") { Task { await restore() } }
                        .disabled(!Purchases.isConfigured)
                        .frame(maxWidth: .infinity)
                    if busy { ProgressView().frame(maxWidth: .infinity) }
                }
                .disabled(busy)
                .padding(24)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .task { await load() }
            .cutAlert($message)
        }
    }

    private func load() async {
        guard Purchases.isConfigured else { return }
        busy = true
        defer { busy = false }
        do {
            packages = try await Purchases.shared.offerings().current?.availablePackages ?? []
            let ids = packages.map { $0.storeProduct.productIdentifier }
            let eligibility = await Purchases.shared.checkTrialOrIntroDiscountEligibility(productIdentifiers: ids)
            for package in packages {
                let product = package.storeProduct
                guard let offer = product.introductoryDiscount, offer.paymentMode == .freeTrial,
                      eligibility[product.productIdentifier]?.status == .eligible else { continue }
                let period = offer.subscriptionPeriod
                let units = period.value * offer.numberOfPeriods
                if (period.unit == .day && units == 7) || (period.unit == .week && units == 1) {
                    trialProducts.insert(product.productIdentifier)
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func purchase() async {
        guard let package = package(for: selected) else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await Purchases.shared.purchase(package: package)
            if !result.userCancelled { dismiss() }
        } catch { message = error.localizedDescription }
    }

    private func restore() async {
        busy = true
        defer { busy = false }
        do {
            let customer = try await Purchases.shared.restorePurchases()
            if customer.activeSubscriptions.isEmpty { message = "No active subscription found." }
            else { dismiss() }
        } catch { message = error.localizedDescription }
    }
}
