//
//  BannerAdView.swift
//  CreoleTranslator
//
//  Google AdMob Banner Ad View
//

import SwiftUI
import GoogleMobileAds
import FirebaseRemoteConfig
import FirebaseAnalytics

/// Firebase A/B test: Google's large anchored adaptive banner (up to 20% of the
/// screen height, can show video) against the standard anchored adaptive banner.
///
/// Remote Config key `ios_large_banner` (Bool, default false) is set per variant by
/// the Firebase A/B experiment. The value is read once per launch from what the
/// previous launch fetched, so the banner never changes size mid-session: a new
/// user sees the standard banner for their first session, then their variant.
/// DEBUG: launch with `-largeBanner YES` (or NO) to force a variant.
enum BannerExperiment {
    static let remoteConfigKey = "ios_large_banner"
    private static let savedKey = "largeBannerVariant"

    /// Which banner this launch shows. Fixed for the whole session.
    static let usesLargeBanner: Bool = {
#if DEBUG
        // Launch arguments arrive as strings ("YES"), so test for presence, then read as Bool.
        if UserDefaults.standard.object(forKey: "largeBanner") != nil {
            return UserDefaults.standard.bool(forKey: "largeBanner")
        }
#endif
        return UserDefaults.standard.bool(forKey: savedKey)
    }()

    /// Call once at launch, after `FirebaseApp.configure()`. Tags analytics with the
    /// variant shown this session, then fetches the variant for the next launch.
    static func start() {
        Analytics.setUserProperty(usesLargeBanner ? "large" : "standard", forName: "banner_size")
        let config = RemoteConfig.remoteConfig()
        config.setDefaults([remoteConfigKey: NSNumber(value: false)])
        config.fetchAndActivate { _, _ in
            let large = config.configValue(forKey: remoteConfigKey).boolValue
            UserDefaults.standard.set(large, forKey: savedKey)
        }
    }
}

/// Real AdMob banner ad view that loads and displays ads.
/// Uses an anchored adaptive size: it fills the full width and earns more than fixed 320×50.
struct BannerAdView: UIViewRepresentable {
    let adSize: AdSize
#if DEBUG
    // Google's test unit — clicking real ads on our own devices risks AdMob invalid-traffic flags.
    let adUnitID: String = "ca-app-pub-3940256099942544/2435281174"
#else
    /// The large banner has its own ad unit so AdMob reports its eCPM, CTR and
    /// earnings separately from the standard banner.
    let adUnitID: String = BannerExperiment.usesLargeBanner
        ? "ca-app-pub-7871017136061682/3298392698" // CreoleTranslatorBannerLarge
        : "ca-app-pub-7871017136061682/3584044139"
#endif

    /// Adaptive size for the given container width. Must be called on the main thread.
    static func size(forWidth width: CGFloat) -> AdSize {
        BannerExperiment.usesLargeBanner
            ? largeAnchoredAdaptiveBanner(width: width)
            // The size the app has always used (50–90 pt). SDK 13 deprecates it in
            // favour of the large size; keep it until the A/B test has a winner.
            : currentOrientationAnchoredAdaptiveBanner(width: width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(adUnitID: adUnitID) }

    final class Coordinator: NSObject, BannerViewDelegate {
        let adUnitID: String
        init(adUnitID: String) { self.adUnitID = adUnitID }

        func bannerView(_ bannerView: BannerView, didRecordPaidEventWith value: AdValue) {
            AdRevenue.log(value, format: "banner", adUnitID: adUnitID, responseInfo: bannerView.responseInfo)
        }

        /// The size we last requested. BannerView.adSize can't be used for this: right
        /// after init it reads back 0×0 for adaptive sizes, and re-setting it then
        /// re-loads the ad at double the size (880pt wide on a 440pt screen, clipped).
        var requestedSize: CGSize = .zero
    }

    func makeUIView(context: Context) -> BannerView {
        let bannerView = BannerView(adSize: adSize)
        bannerView.adUnitID = adUnitID
        bannerView.rootViewController = UIApplication.shared.firstKeyWindowRootViewController()
        bannerView.delegate = context.coordinator
        context.coordinator.requestedSize = adSize.size
        bannerView.load(Request())
        return bannerView
    }

    func updateUIView(_ uiView: BannerView, context: Context) {
        // Width changed (rotation, iPad split view): request an ad at the new size.
        guard context.coordinator.requestedSize != adSize.size else { return }
        context.coordinator.requestedSize = adSize.size
        uiView.adSize = adSize
        uiView.load(Request())
    }
}

/// Sends each ad's earnings to Firebase Analytics as an `ad_impression` event.
///
/// Linking AdMob to Firebase is supposed to log these automatically, but on iOS
/// none arrived (GA4 had Android's ad_impression events only, Dec 2026), so the
/// A/B test's "Estimated ad revenue" goal read $0. The SDK's paid-event callback
/// reports what each impression earned; this logs it in the standard GA4 shape
/// so revenue, ARPU and A/B test revenue goals work.
/// If automatic logging ever starts on iOS, ad revenue in GA4 will double:
/// compare GA4 with AdMob and remove this if so.
enum AdRevenue {
    static func log(_ value: AdValue, format: String, adUnitID: String, responseInfo: ResponseInfo?) {
        Analytics.logEvent(AnalyticsEventAdImpression, parameters: [
            AnalyticsParameterAdPlatform: "AdMob",
            AnalyticsParameterAdSource: responseInfo?.loadedAdNetworkResponseInfo?.adSourceName ?? "AdMob",
            AnalyticsParameterAdFormat: format,
            AnalyticsParameterAdUnitName: adUnitID,
            AnalyticsParameterCurrency: value.currencyCode,
            AnalyticsParameterValue: value.value.doubleValue,
            "precision": value.precision.rawValue,
        ])
    }
}

// Helper to find a root view controller for presenting UIKit content if/when you add the real banner view
private extension UIApplication {
    func firstKeyWindowRootViewController() -> UIViewController? {
        connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?
            .rootViewController
    }
}

// Convenience to get the current key window from a scene
private extension UIWindowScene {
    var keyWindow: UIWindow? { windows.first(where: { $0.isKeyWindow }) }
}
