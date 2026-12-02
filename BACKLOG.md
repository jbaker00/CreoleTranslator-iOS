# Backlog — Creole Translator (iOS + Android)

Unscheduled bugs, ideas and improvements. The Monday marketing report links
here and lists the top items; when a release is being prepared, look here for
small `[bug]` / `[release]` items that can ride along.

This is the single backlog for both platforms (tag `[android]` / `[ios]`
when only one is affected); Android-repo `BACKLOG.md` points here. Shipped
cross-platform features are tracked in the Android repo's `FEATURE_PARITY.md`.

**Format** — one item per line under `## Open`:

    - [P1|P2|P3] [bug|feature|security|ops|ui|copy|marketing] Title — why / what "done" looks like (added YYYY-MM-DD)

Optional tags: `[due YYYY-MM-DD]`, `[release]` (small enough to ship with the
next update), `[ios]` / `[android]` / `[proxy]`, `[blocked: reason]`.
P1 = do soon, P2 = next few releases, P3 = someday. When an item ships, move
it to `## Done` with the version or commit.

## Open

- [P1] [ops] [ios] Large-banner A/B test — code on branch `large-banner` (SDK 13.13, Remote Config `ios_large_banner`, AdMob unit CreoleTranslatorBannerLarge ca-app-pub-7871017136061682/3298392698). Firebase experiment "Creole Translator iOS: large anchored banner" is a saved DRAFT (50/50, 100% of iOS users, goal Estimated ad revenue + translation_completed/retention). Steps: (1) James tests on device (`-largeBanner YES|NO` in DEBUG), merges, ships; (2) link the AdMob app to Firebase so "Estimated ad revenue" has data (AdMob → App settings → Link to Firebase); (3) publish/start the experiment once the build is live; (4) after 2–3 weeks compare AdMob CreoleTranslatorBannerAd vs CreoleTranslatorBannerLarge eCPM/earnings per user and translation_completed; check Policy Center weekly; (5) keep the winner, delete the loser code + ad unit. Why: AdMob claims +10–15% banner eCPM; at the Nov 25–Dec 1 rate (banner $70.60/wk) that's ~+$7–11/wk. Android banner earns ~$0.46/wk, so no Android port unless iOS wins big. (added 2026-12-02)
- [P1] [feature] Spanish ↔ Creole — FIRST CUT BUILT, not released (iOS branch `spanish`, api-proxy branch `spanish`; nothing deployed). Why: Haitians live and work alongside Spanish speakers in the Dominican Republic, the United States, Mexico and Chile. Works: both directions by voice and text, Spanish playback (OpenAI voice, system es-MX fallback), language menu (globe) in the header, Spanish main-screen labels on a Spanish-language phone, Español → Kreyòl as that phone's first-launch default, Spanish-vs-Creole offline detection, "That looked like Español — switch?" suggestion. Plan, store copy and review reports are kept out of the repo (`private/`, gitignored). Still to do before release, in order: (added 2026-11-10)
  - [P1] [blocked: reviewers] Quality gate — one native Latin American Spanish speaker and one native Kreyòl speaker score ~100 short Spanish↔Creole phrases (medical, everyday, family) and check every Spanish and Kreyòl UI string ("Hablas", "Escribes", "¿Te entendió bien?", "Ou pale", "Ou ekri", "Tradui an"). Do not ship or market Spanish before this.
  - [P1] [proxy] MERGE api-proxy branch `spanish` to main — it was deployed to production on 2026-11-11 (function `api`, commit daab592) straight from the branch, so a deploy from `main` today would silently remove Spanish and the wrong-direction rescue. Rollback, if ever needed: check out `main` and `firebase deploy --only functions:api`. Then bench Spanish with `scripts/translate-bench.mjs`.
  - [P1] [copy] [android] Privacy disclosure — fixed on iOS 2026-11-11 (consent version 3, everyone is asked once more): translation is "by OpenAI through OpenRouter, with Groq as a backup", and Spanish is named for Groq transcription. `Docs/privacy-policy.md` is corrected too but only goes live when this branch reaches `main`. Still to do: the same wording in Android Settings → Privacy.
  - [P2] [ios] Finish the Spanish UI — done in 3.7 (16): main screen, consent sheet, History, Phrasebook header, main Settings labels. Still English: voice-provider settings, HD-voice dialogs, error and status messages, phrasebook category names (strings live in code via `UIText`; move to a string catalog). Spanish voice / speed settings.
  - [P2] [ios] "Primeros auxilios" (first aid) phrasebook category — Spanish phrases to be drafted; the Kreyòl must come from a reviewer, not a model.
  - [P2] [marketing] App Store es-MX + es-ES name / subtitle / keywords, custom page "Salud y emergencias", "Ahora en español" In-App Event — draft text in `private/`, for James to review. Nothing submitted.
  - [P2] [android] Port after iOS ships; then the Play es-419 listing.
- [P2] [feature] Conversation mode (one phone, two people) — split screen with a mic per language, translation spoken automatically after each turn. Reuses today's pipeline. First step toward live translation. (added 2026-11-10)
- [P3] [feature] [blocked: STT quality + cost] Live multi-phone translation (Microsoft/Google Translate style) — listeners join with a code and hear their own language. Needs a realtime room backend and streaming speech-to-text; Creole streaming STT isn't good enough yet and continuous audio costs far more than ad revenue covers. Revisit after conversation mode. (added 2026-11-10)
- [P2] [android] [feature] Port the direction fix from iOS (branch `direction-fix`) — saved direction, direction bar above the input, proxy `autoDirection`, wider LanguageDetector lists; see FEATURE_PARITY.md pending ports. (added 2026-11-10)
- [P3] [marketing] [ios] Re-shoot App Store / custom-page screenshots after the direction bar ships — the main screen layout changed (`-shotScene`). (added 2026-11-10)
- [P1] [ops] [proxy] Replace OpenAI tts-1 before its 2027-01-06 shutdown — Creole voice playback (and My Words) use tts-1 pinned in api-proxy; the named replacement isn't usable on /v1/audio/speech yet. Done = proxy on a new model and Creole sounds at least as good. Tracked in api-proxy BACKLOG.md. (added 2026-10-17)
- [P1] [security] Add Firebase App Check (App Attest on iOS, Play Integrity on Android) — lets api-proxy verify requests really come from the app instead of a script. Ship in both apps first; the proxy enforces later (api-proxy BACKLOG.md). (added 2026-10-17)
- [P2] [copy] Native Kreyòl review of the HD voice copy — "lekti HD", "Gade yon ti videyo pou 10 lòt lekti ak vwa HD", "Ou gen N lekti HD ki rete". (added 2026-10-17)
- [P3] [ui] [ios] [release] FIXED on branch `large-banner` (2026-12-02), ships with it — Keep the banner ad out of the home-indicator area — BannerAdView uses `.ignoresSafeArea(edges: .bottom)` (ContentView.swift), so the ad can sit where users swipe up to go home; a swipe starting on it can register as an accidental click (AdMob invalid-click policy). Android got the AdMob "Site Behavior: Navigation" restriction for v1.1's banner on the nav bar (Nov 2026). Done = banner sits above the bottom safe area, the strip's background still fills to the screen edge. (added 2026-11-10)
- [P3] [ui] [ios] HD chip crowds the "Creole Translation" card title on narrow iPhones (SE / mini) — check on device; shorten to "✨ 5" if it truncates. (added 2026-10-17)
- [P3] [feature] [proxy] Server-side HD play credits + AdMob server-side verification (SSV) — makes plays tamper-proof (today the count lives on the device; the proxy's TTS caps are the backstop). (added 2026-10-17)
- [P3] [feature] [blocked: STT quality] "Precision Listening" — rewarded-ad gate for gpt-transcribe voice input after N free/day, with Whisper or typing as the free path. Parked: Creole speech-to-text isn't good enough yet to market as "better" (1-star risk). Also a nightly-todo standing item. (added 2026-10-17)

## Done

- ~~[android] Port HD voice plays from iOS~~ — shipped in Android 1.11 (vc15), PR #6; also readable colors + banner separation. (done 2026-11-09)
- ~~HD voice: allow only 1 no-fill grant per day~~ — done in 3.5 (build 11), hd-voice-plays a2ec9a0; blocked attempts log `hd_grant_blocked`. (done 2026-10-19)
- 2026-10-16 OpenAI STT daily cap set to 500 (~$0.50/day) — api-proxy d749dbe
