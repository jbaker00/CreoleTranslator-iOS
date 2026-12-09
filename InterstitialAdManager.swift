import FirebaseAnalytics
import GoogleMobileAds
import UIKit

// Shows an interstitial ad every interstitialInterval successful translations,
// capped per session and spaced by a minimum time gap so rapid translators
// aren't hit with back-to-back full-screen ads.
@MainActor
class InterstitialAdManager: NSObject, ObservableObject, FullScreenContentDelegate {

    static let interstitialInterval = 4
    static let maxPerSession = 6
    static let minSecondsBetweenShows: TimeInterval = 120
    // iOS keeps apps alive for days; without this, heavy users hit the
    // session cap once and never see interstitials again.
    static let sessionResetAfterBackground: TimeInterval = 30 * 60
    // A preloaded interstitial expires about an hour after it loads, and
    // AdMob counts the request but never pays for it. Reload a little
    // before that so the ad we show is always one that can still serve.
    static let maxAdAge: TimeInterval = 55 * 60

#if DEBUG
    // Google's test unit — clicking real ads on our own devices risks AdMob invalid-traffic flags.
    private let adUnitID = "ca-app-pub-3940256099942544/4411468910"
#else
    private let adUnitID = "ca-app-pub-7871017136061682/1614363987"
#endif

    private var interstitial: InterstitialAd?
    private var loadedAt: Date?
    private var isLoading = false
    private var translationCount = 0
    private var translationsSinceLastShow = 0
    private var shownThisSession = 0
    private var lastShownAt: Date?
    private var backgroundedAt: Date?

    override init() {
        super.init()
        preload()
        NotificationCenter.default.addObserver(
            self, selector: #selector(didEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(willEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    @objc private func didEnterBackground() {
        backgroundedAt = Date()
    }

    @objc private func willEnterForeground() {
        // Replace an ad that went stale while the app sat in the background,
        // so it is ready again by the next translation.
        if dropIfStale() || interstitial == nil {
            preload()
        }
        guard let bg = backgroundedAt,
              Date().timeIntervalSince(bg) >= Self.sessionResetAfterBackground else { return }
        translationCount = 0
        translationsSinceLastShow = 0
        shownThisSession = 0
        lastShownAt = nil
    }

    /// Call after each successful translation; shows an ad when due.
    /// Pass `isSpeaking` so an ad never covers a spoken translation —
    /// a skipped opportunity retries on the next translation.
    func translationCompleted(isSpeaking: Bool = false) {
        translationCount += 1
        translationsSinceLastShow += 1

        let spacedOut = lastShownAt
            .map { Date().timeIntervalSince($0) >= Self.minSecondsBetweenShows } ?? true

        // Every skip is an impression not served, so record why. Mirrors
        // Android's InterstitialAdManager, including the reason strings and the
        // order they are tested in, so the two platforms are comparable.
        if translationsSinceLastShow < Self.interstitialInterval
            || shownThisSession >= Self.maxPerSession
            || isSpeaking
            || !spacedOut {
            let reason: String
            if translationsSinceLastShow < Self.interstitialInterval {
                reason = "interval"
            } else if shownThisSession >= Self.maxPerSession {
                reason = "max_per_session"
            } else if isSpeaking {
                reason = "is_speaking"
            } else {
                reason = "min_spacing"
            }
            Analytics.logEvent("interstitial_skipped", parameters: ["reason": reason])
            return
        }

        showIfReady()
    }

    func preload() {
        // One load at a time, so a burst of calls doesn't fire extra requests.
        guard !isLoading else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                let ad = try await InterstitialAd.load(with: adUnitID, request: Request())
                ad.fullScreenContentDelegate = self
                interstitial = ad
                loadedAt = Date()
            } catch {
                // No ad available; will retry on next preload() call
            }
        }
    }

    /// Drops the preloaded ad if it is too old to serve. Returns true if it did.
    @discardableResult
    private func dropIfStale() -> Bool {
        guard interstitial != nil,
              let loadedAt,
              Date().timeIntervalSince(loadedAt) >= Self.maxAdAge else { return false }
        interstitial = nil
        self.loadedAt = nil
        return true
    }

    private func showIfReady() {
        // A stale ad would be a wasted show; reload and try again on the
        // next translation (translationsSinceLastShow stays where it is).
        if dropIfStale() {
            Analytics.logEvent("interstitial_skipped", parameters: ["reason": "expired"])
            preload()
            return
        }
        guard let ad = interstitial,
              let root = UIApplication.shared
                .connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) })
                .first?
                .rootViewController
        else {
            preload()
            return
        }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        ad.present(from: top)
    }

    // MARK: FullScreenContentDelegate

    // Count and log only when the ad actually reaches the screen, so a
    // failed presentation doesn't burn a session slot or fake an impression.
    func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        shownThisSession += 1
        translationsSinceLastShow = 0
        lastShownAt = Date()
        Analytics.logEvent("interstitial_shown", parameters: [
            "translation_count": translationCount,
            "shown_this_session": shownThisSession,
        ])
    }

    func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdRevenue.log(value, format: "interstitial", adUnitID: adUnitID,
                      responseInfo: (ad as? InterstitialAd)?.responseInfo)
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        interstitial = nil
        loadedAt = nil
        preload()
    }

    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        interstitial = nil
        loadedAt = nil
        preload()
    }
}
