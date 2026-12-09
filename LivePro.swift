//
//  LivePro.swift
//  CreoleTranslator
//
//  Live Pro: the paid plan for live translation.
//
//  Free:  3 minutes a day of live captions on Low quality (with ads).
//  Pro:   Standard and High quality, 300 live minutes a month
//         (120 a week on the weekly pass); High minutes count double.
//
//  Prices (App Store Connect, group "Live Pro"): weekly $3.99, monthly $7.99,
//  yearly $59.99. See private/live-pro-pricing.md for the margin math.
//
//  The allowance is kept on the device for now; the proxy's per-device daily
//  caps are the hard ceiling until the proxy verifies entitlements.
//

import SwiftUI
import StoreKit
import FirebaseAnalytics

// MARK: - Plans

enum LivePlan: String, CaseIterable, Identifiable {
    case weekly = "com.jbaker.CreoleTranslator.livepro.weekly"
    case monthly = "com.jbaker.CreoleTranslator.livepro.monthly"
    case yearly = "com.jbaker.CreoleTranslator.livepro.yearly"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .weekly: return UIText.t("Trip pass · 1 week", "Pase de viaje · 1 semana")
        case .monthly: return UIText.t("Monthly", "Mensual")
        case .yearly: return UIText.t("Yearly", "Anual")
        }
    }

    var allowanceText: String {
        switch self {
        case .weekly: return UIText.t("2 hours of live captions this week", "2 horas de subtítulos en vivo esta semana")
        case .monthly, .yearly: return UIText.t("5 hours of live captions every month", "5 horas de subtítulos en vivo al mes")
        }
    }

    /// Fallback prices shown before StoreKit answers (or if it can't).
    var fallbackPrice: String {
        switch self {
        case .weekly: return "$3.99"
        case .monthly: return "$7.99"
        case .yearly: return "$59.99"
        }
    }
}

// MARK: - Store

@MainActor
final class LiveProStore: ObservableObject {
    static let shared = LiveProStore()

    @Published private(set) var products: [String: Product] = [:]
    @Published private(set) var activePlan: LivePlan?
    @Published private(set) var purchasing = false
    @Published var error: String?
    /// Debug and TestFlight builds only: unlock Pro without buying, for testing.
    @AppStorage("liveTesterUnlock") var testerUnlock = false

    var isPro: Bool { activePlan != nil || (Self.isTestBuild && testerUnlock) }

    /// Debug builds and TestFlight installs (sandbox receipt).
    nonisolated static var isTestBuild: Bool {
#if DEBUG
        return true
#else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
#endif
    }

    private var updates: Task<Void, Never>?

    private init() {
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let t) = result { await t.finish() }
                await self?.refreshEntitlements()
            }
        }
        Task { await load() }
    }

    func load() async {
        do {
            let list = try await Product.products(for: LivePlan.allCases.map(\.rawValue))
            products = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        } catch {
            self.error = error.localizedDescription
        }
        await refreshEntitlements()
    }

    func refreshEntitlements() async {
        var plan: LivePlan?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, t.revocationDate == nil,
                  let p = LivePlan(rawValue: t.productID) else { continue }
            // Prefer the longest plan if somehow more than one is active.
            if plan == nil || p == .yearly || (p == .monthly && plan == .weekly) { plan = p }
        }
        activePlan = plan
    }

    func price(_ plan: LivePlan) -> String {
        products[plan.rawValue]?.displayPrice ?? plan.fallbackPrice
    }

    func purchase(_ plan: LivePlan) async {
        guard let product = products[plan.rawValue] else {
            error = UIText.t("This plan isn't available yet. Try again later.",
                             "Este plan aún no está disponible. Inténtalo más tarde.")
            return
        }
        purchasing = true
        defer { purchasing = false }
        Analytics.logEvent("live_pro_purchase_start", parameters: ["plan": plan.rawValue])
        do {
            switch try await product.purchase() {
            case .success(let result):
                if case .verified(let t) = result {
                    await t.finish()
                    Analytics.logEvent("live_pro_purchased", parameters: [
                        "plan": plan.rawValue,
                        AnalyticsParameterValue: NSDecimalNumber(decimal: product.price).doubleValue,
                        AnalyticsParameterCurrency: product.priceFormatStyle.currencyCode,
                    ])
                }
                await refreshEntitlements()
            case .userCancelled, .pending:
                break
            @unknown default:
                break
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func restore() async {
        try? await AppStore.sync()
        await refreshEntitlements()
    }
}

// MARK: - Allowance

/// Live minutes left, counted on the device. Free: 180 s a day (Low only).
/// Pro: 300 min a calendar month (weekly pass: 120 min a week).
/// High-quality seconds count double.
enum LiveAllowance {
    static let freeDailySeconds: Double = 3 * 60
    static let proMonthlySeconds: Double = 300 * 60
    static let weeklyPassSeconds: Double = 120 * 60

    private static let defaults = UserDefaults.standard

    private static func key(for plan: LivePlan?) -> String {
        let cal = Calendar(identifier: .gregorian)
        let now = Date()
        switch plan {
        case nil:
            let d = cal.dateComponents([.year, .month, .day], from: now)
            return "liveUsed.day.\(d.year!)-\(d.month!)-\(d.day!)"
        case .weekly:
            let d = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
            return "liveUsed.week.\(d.yearForWeekOfYear!)-\(d.weekOfYear!)"
        case .monthly, .yearly:
            let d = cal.dateComponents([.year, .month], from: now)
            return "liveUsed.month.\(d.year!)-\(d.month!)"
        }
    }

    static func limit(isPro: Bool, plan: LivePlan?) -> Double {
        guard isPro else { return freeDailySeconds }
        return plan == .weekly ? weeklyPassSeconds : proMonthlySeconds
    }

    static func used(isPro: Bool, plan: LivePlan?) -> Double {
        defaults.double(forKey: key(for: isPro ? (plan ?? .monthly) : nil))
    }

    static func remaining(isPro: Bool, plan: LivePlan?) -> Double {
        max(0, limit(isPro: isPro, plan: plan) - used(isPro: isPro, plan: plan))
    }

    static func record(seconds: Double, quality: LiveQuality, isPro: Bool, plan: LivePlan?) {
        let k = key(for: isPro ? (plan ?? .monthly) : nil)
        defaults.set(defaults.double(forKey: k) + seconds * quality.allowanceWeight, forKey: k)
    }
}

// MARK: - Cost ledger (what live mode has cost, as estimated on this device)

/// The in-app cost counter. Estimates per sentence (LiveQuality.costPerUtterance);
/// the proxy's live_usage ledger (FirebaseViewer › Live Cost) has the billed figure.
enum LiveCostLedger {
    private static let defaults = UserDefaults.standard
    private static let totalKey = "liveCost.total"
    private static var todayKey: String {
        let d = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        return "liveCost.day.\(d.year!)-\(d.month!)-\(d.day!)"
    }

    static var total: Double { defaults.double(forKey: totalKey) }
    static var today: Double { defaults.double(forKey: todayKey) }

    static func add(_ usd: Double) {
        defaults.set(total + usd, forKey: totalKey)
        defaults.set(today + usd, forKey: todayKey)
    }

    static func reset() {
        defaults.removeObject(forKey: totalKey)
        defaults.removeObject(forKey: todayKey)
    }
}

// MARK: - Entry button (header chip)

/// "Live" chip for the main screen header: captions glyph with a red "live"
/// dot, and a small crown for people without Live Pro. Contrast checked
/// against controlSurface in light and dark (glyph 5.6/7.5, dot 5.4/6.0,
/// crown 5.6/12.1, border 4.5/5.1).
struct LiveEntryButton: View {
    let isPro: Bool
    let action: () -> Void
    @AppStorage("liveEntryTapped") private var tapped = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Button {
            tapped = true
            pulse = false
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "captions.bubble.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.appAccent)
                    .overlay(
                        Circle().fill(Color.errorText)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color.controlSurface, lineWidth: 1.5))
                            .scaleEffect(pulse ? 1.35 : 1)
                            .opacity(pulse ? 0.55 : 1)
                            .offset(x: 3, y: -3),
                        alignment: .topTrailing
                    )
                Text(UIText.t("Live", "En vivo"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.primary)
                    .fixedSize()
                if !isPro {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.favoriteYellow)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Capsule().fill(Color.controlSurface))
            .overlay(Capsule().stroke(Color.controlBorder, lineWidth: 1.5))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(UIText.t("Live translate", "Traducción en vivo") + ", An dirèk"
                            + (isPro ? "" : ", Pro"))
        .accessibilityHint(UIText.t("Listens continuously and shows translated captions",
                                    "Escucha y muestra subtítulos traducidos"))
        .onAppear {
            guard !tapped, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}

// MARK: - Paywall

struct LivePaywallView: View {
    @ObservedObject private var store = LiveProStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: LivePlan = .monthly

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundColor(.appAccent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Live Pro").font(.title.weight(.bold))
                            Text(UIText.t("Live captions, translated as people speak",
                                          "Subtítulos en vivo, traducidos mientras hablan"))
                                .font(.subheadline).foregroundColor(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        perk("waveform", UIText.t("Standard and High quality: the best Kreyòl speech recognition",
                                                  "Calidad Estándar y Alta: el mejor reconocimiento del criollo"))
                        perk("clock", UIText.t("Hours of live captions, not 3 minutes a day",
                                               "Horas de subtítulos en vivo, no 3 minutos al día"))
                        perk("person.2", UIText.t("For church, clinics, school meetings and family calls",
                                                  "Para la iglesia, clínicas, reuniones escolares y familia"))
                    }

                    VStack(spacing: 10) {
                        ForEach(LivePlan.allCases) { plan in planRow(plan) }
                    }

                    Button {
                        Task {
                            await store.purchase(selected)
                            if store.isPro { dismiss() }
                        }
                    } label: {
                        Group {
                            if store.purchasing { ProgressView().tint(.white) }
                            else { Text(UIText.t("Continue", "Continuar")).font(.headline) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.accentFill)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(store.purchasing)

                    if let error = store.error {
                        Text(error).font(.footnote).foregroundColor(.errorText)
                    }

                    HStack {
                        Button(UIText.t("Restore purchases", "Restaurar compras")) {
                            Task { await store.restore(); if store.isPro { dismiss() } }
                        }
                        Spacer()
                        Link(UIText.t("Terms", "Términos"),
                             destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    }
                    .font(.footnote)

                    Text(UIText.t("Renews automatically until cancelled. Cancel any time in Settings › Apple ID › Subscriptions. Unused live time doesn't roll over.",
                                  "Se renueva automáticamente hasta que lo canceles. Cancela cuando quieras en Ajustes › ID de Apple › Suscripciones. El tiempo no usado no se acumula."))
                        .font(.caption2).foregroundColor(.secondary)

                    if LiveProStore.isTestBuild {
                        Toggle("Tester: unlock Pro without buying", isOn: $store.testerUnlock)
                            .font(.footnote)
                            .padding(.top, 6)
                    }
                }
                .padding(20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(UIText.t("Not now", "Ahora no")) { dismiss() }
                }
            }
        }
        .onAppear { Analytics.logEvent("live_paywall_shown", parameters: nil) }
    }

    private func perk(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundColor(.appAccent).frame(width: 22)
            Text(text).font(.subheadline)
        }
    }

    private func planRow(_ plan: LivePlan) -> some View {
        let on = selected == plan
        return Button { selected = plan } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(plan.title).font(.headline)
                        if plan == .yearly {
                            Text(UIText.t("Best value", "Mejor precio"))
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentFill))
                                .foregroundColor(.white)
                        }
                    }
                    Text(plan.allowanceText).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Text(store.price(plan)).font(.headline).monospacedDigit()
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.controlSurface))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(on ? Color.appAccent : Color.controlBorder, lineWidth: on ? 2.5 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
