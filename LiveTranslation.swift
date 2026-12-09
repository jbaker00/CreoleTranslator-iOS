//
//  LiveTranslation.swift
//  CreoleTranslator
//
//  Live translation (Labs): listens continuously, cuts the speech into
//  utterances at natural pauses, and translates each one onto the screen as
//  it finishes. Each utterance goes through the same proxy calls as a mic tap
//  (/v1/transcribe then /v1/translate), so the proxy's per-device daily limits
//  and spend caps apply unchanged.
//
//  Not a user feature yet: shown in Debug and TestFlight builds, or after a
//  3-second long press on the "Creole Translator" title (LiveLabs.isEnabled).
//  Paid plan, allowance and cost counter: LivePro.swift.
//

import SwiftUI
import AVFoundation
import FirebaseAnalytics

// MARK: - Gate

enum LiveLabs {
    private static let key = "liveLabsEnabled"

    static var isEnabled: Bool {
        LiveProStore.isTestBuild || UserDefaults.standard.bool(forKey: key)
    }

    /// Hidden switch for Release/TestFlight builds (long press on the title).
    static func toggle() -> Bool {
        let on = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(on, forKey: key)
        return on
    }
}

// MARK: - Quality tiers

/// Live quality tiers. The proxy reads the tier from the x-live header:
/// it picks the speech-to-text engine (x-stt-engine) and, for High, a
/// stronger translation model (gpt-5.5), and adds each call's cost to its
/// live_usage ledger.
enum LiveQuality: String, CaseIterable, Identifiable {
    case low, standard, high

    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return "Low"
        case .standard: return "Standard"
        case .high: return "High"
        }
    }

    var detail: String {
        switch self {
        case .low: return "Groq Whisper speech-to-text: cheapest, weaker on Kreyòl"
        case .standard: return "OpenAI gpt-transcribe: best Kreyòl speech recognition"
        case .high: return "gpt-transcribe + gpt-5.5 translation: most natural wording"
        }
    }

    /// Free users get Low only.
    var needsPro: Bool { self != .low }

    /// x-stt-engine header value; nil = proxy default (Groq Whisper).
    var sttEngine: String? {
        switch self {
        case .low: return nil
        case .standard, .high: return "gpt-transcribe"
        }
    }

    /// High-quality seconds count double against the Pro allowance.
    var allowanceWeight: Double { self == .high ? 2 : 1 }

    /// Estimated cost of one utterance (STT + translation), in US dollars.
    /// STT: gpt-transcribe ~$0.0017 a clip (proxy, Nov 2026); Groq
    /// whisper-large-v3 bills at least 10 s ($0.111/h) ≈ $0.00031.
    /// Translation, billed by OpenRouter (Dec 2026): gpt-5.4-mini ≈ $0.00016,
    /// gpt-5.5 (low reasoning) ≈ $0.0011; rounded up for longer sentences.
    var costPerUtterance: Double {
        switch self {
        case .low: return 0.00031 + 0.0002
        case .standard: return 0.0017 + 0.0002
        case .high: return 0.0017 + 0.0013
        }
    }
}

// MARK: - Model

struct LiveLine: Identifiable, Equatable {
    let id: Int
    var original: String = ""
    var translation: String = ""
    var source: Language? = nil
    var target: Language? = nil
    var pending = true
}

@MainActor
final class LiveTranslator: ObservableObject {
    // A session stops itself after this long, so a forgotten session can't
    // burn through the day's budget.
    static let maxSession: TimeInterval = 10 * 60

    @Published private(set) var lines: [LiveLine] = []
    @Published private(set) var isRunning = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var level: Float = -160
    @Published private(set) var utterances = 0
    @Published private(set) var sessionCost: Double = 0
    @Published private(set) var remaining: TimeInterval = 0
    @Published var message: String?
    /// Set when the free or Pro allowance runs out mid-session.
    @Published var allowanceUsedUp = false

    var quality: LiveQuality = .standard
    var isPro = false
    var plan: LivePlan?
    var direction: TranslationDirection = .creoleToEnglish
    /// Picks the direction for a transcript (the main screen's auto-detect).
    var resolveDirection: ((String, TranslationDirection) -> TranslationDirection)?


    private let engine = AVAudioEngine()
    private var segmenter: UtteranceSegmenter?
    private var timer: Timer?
    private var startedAt: Date?
    private var nextID = 0
    private var inFlight = 0
    private var lastTick: Date?

    func refreshRemaining() {
        remaining = LiveAllowance.remaining(isPro: isPro, plan: plan)
    }

    func start() {
        guard !isRunning else { return }
        message = nil
        if !isPro && quality.needsPro { quality = .low }
        refreshRemaining()
        guard remaining > 0 else {
            allowanceUsedUp = true
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            message = "Couldn't start the microphone: \(error.localizedDescription)"
            return
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            message = "No microphone input available."
            return
        }
        let segmenter = UtteranceSegmenter(format: format) { [weak self] url, seconds in
            Task { @MainActor in self?.handle(url, seconds: seconds) }
        } onLevel: { [weak self] db in
            Task { @MainActor in self?.level = db }
        }
        self.segmenter = segmenter
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            segmenter.process(buffer)
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            message = "Couldn't start listening: \(error.localizedDescription)"
            return
        }

        isRunning = true
        startedAt = Date()
        lastTick = startedAt
        elapsed = 0
        UIApplication.shared.isIdleTimerDisabled = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Analytics.logEvent("live_started", parameters: ["quality": quality.rawValue, "pro": isPro ? 1 : 0])
    }

    func stop(reason: String = "user") {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        segmenter?.flush()
        segmenter = nil
        timer?.invalidate()
        timer = nil
        isRunning = false
        level = -160
        UIApplication.shared.isIdleTimerDisabled = false
        AVAudioSession.workQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        Analytics.logEvent("live_stopped", parameters: [
            "reason": reason,
            "quality": quality.rawValue,
            "seconds": Int(elapsed),
            "utterances": utterances,
            "pro": isPro ? 1 : 0,
            AnalyticsParameterValue: sessionCost,
            AnalyticsParameterCurrency: "USD",
        ])
    }

    func clear() {
        lines.removeAll()
        utterances = 0
        sessionCost = 0
    }

    private func tick() {
        guard let startedAt else { return }
        let now = Date()
        elapsed = now.timeIntervalSince(startedAt)
        if let lastTick {
            LiveAllowance.record(seconds: now.timeIntervalSince(lastTick), quality: quality, isPro: isPro, plan: plan)
        }
        lastTick = now
        refreshRemaining()
        if remaining <= 0 {
            stop(reason: "allowance")
            allowanceUsedUp = true
            message = isPro
                ? "You've used this period's live time. It resets with your plan."
                : "That's today's 3 free minutes. Live Pro gives you hours."
            return
        }
        if elapsed >= Self.maxSession {
            stop(reason: "session_limit")
            message = "Stopped after \(Int(Self.maxSession / 60)) minutes. Tap Start to keep going."
        }
    }

    private func handle(_ url: URL, seconds: TimeInterval) {
        let id = nextID
        nextID += 1
        lines.append(LiveLine(id: id))
        inFlight += 1
        let quality = self.quality
        let fallback = direction
        let resolve = resolveDirection

        Task {
            defer {
                inFlight -= 1
                try? FileManager.default.removeItem(at: url)
            }
            do {
                let result = try await GroqService().processAudio(
                    fileURL: url, direction: fallback,
                    transcribeAs: Language.creole.code, autoDirection: true,
                    sttEngine: quality.sttEngine,
                    liveHeaders: ["x-live": quality.rawValue,
                                  "x-audio-seconds": String(format: "%.1f", seconds)]
                ) { transcript in resolve?(transcript, fallback) ?? fallback }
                utterances += 1
                sessionCost += quality.costPerUtterance
                LiveCostLedger.add(quality.costPerUtterance)
                update(id) {
                    $0.original = result.transcription
                    $0.translation = result.translation
                    $0.source = result.direction.source
                    $0.target = result.direction.target
                    $0.pending = false
                }
            } catch GroqError.nothingHeard {
                lines.removeAll { $0.id == id }
                let stt = quality.costPerUtterance - (quality == .high ? 0.0013 : 0.0002)
                sessionCost += stt
                LiveCostLedger.add(stt)
            } catch {
                lines.removeAll { $0.id == id }
                let text = error.localizedDescription
                if text.localizedCaseInsensitiveContains("limit") {
                    stop(reason: "daily_limit")
                    message = "Today's translation limit for this device is used up."
                } else {
                    message = text
                }
            }
        }
    }

    private func update(_ id: Int, _ change: (inout LiveLine) -> Void) {
        guard let i = lines.firstIndex(where: { $0.id == id }) else { return }
        change(&lines[i])
    }
}

// MARK: - Utterance segmenter (runs on the audio thread)

/// Energy-based voice activity detection. An utterance starts when the level
/// rises above `startDB`, and ends after `endSilence` seconds below `stopDB`
/// or at `maxLength` (long speech is cut so captions keep flowing). A short
/// pre-roll keeps the first syllable. Each utterance is written to an AAC file
/// and handed to `onUtterance`.
final class UtteranceSegmenter {
    private let startDB: Float = -42
    private let stopDB: Float = -48
    private let endSilence: TimeInterval = 0.7
    private let maxLength: TimeInterval = 10
    private let minSpeech: TimeInterval = 0.5
    private let preRoll: TimeInterval = 0.3

    private let format: AVAudioFormat
    private let onUtterance: (URL, TimeInterval) -> Void
    private let onLevel: (Float) -> Void

    private var file: AVAudioFile?
    private var url: URL?
    private var length: TimeInterval = 0
    private var speech: TimeInterval = 0
    private var silence: TimeInterval = 0
    private var preBuffers: [AVAudioPCMBuffer] = []
    private var lastLevelReport = Date.distantPast

    init(format: AVAudioFormat, onUtterance: @escaping (URL, TimeInterval) -> Void, onLevel: @escaping (Float) -> Void) {
        self.format = format
        self.onUtterance = onUtterance
        self.onLevel = onLevel
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let db = Self.level(of: buffer)
        let seconds = Double(buffer.frameLength) / format.sampleRate
        if Date().timeIntervalSince(lastLevelReport) > 0.1 {
            lastLevelReport = Date()
            onLevel(db)
        }

        if file == nil {
            keepPreRoll(buffer, seconds: seconds)
            guard db > startDB else { return }
            begin()
            for b in preBuffers { write(b) }
            preBuffers.removeAll()
            speech = seconds
            return
        }

        write(buffer)
        length += seconds
        if db > stopDB {
            speech += seconds
            silence = 0
        } else {
            silence += seconds
        }
        if silence >= endSilence || length >= maxLength {
            finish()
        }
    }

    /// Ends the current utterance, if any (called on stop).
    func flush() {
        if file != nil { finish() }
    }

    private func keepPreRoll(_ buffer: AVAudioPCMBuffer, seconds: Double) {
        guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
        preBuffers.append(copy)
        let perBuffer = max(seconds, 0.01)
        let keep = Int((preRoll / perBuffer).rounded(.up))
        if preBuffers.count > keep { preBuffers.removeFirst(preBuffers.count - keep) }
    }

    private func begin() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        file = try? AVAudioFile(forWriting: url, settings: settings,
                                commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        self.url = url
        length = 0
        silence = 0
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        try? file?.write(from: buffer)
    }

    private func finish() {
        let enough = speech >= minSpeech
        let duration = length
        file = nil // closes the file
        if let url {
            if enough { onUtterance(url, duration) } else { try? FileManager.default.removeItem(at: url) }
        }
        url = nil
        speech = 0
        silence = 0
        length = 0
    }

    /// Peak level of the buffer in dBFS.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return -160 }
        var peak: Float = 0
        for ch in 0..<Int(buffer.format.channelCount) {
            let samples = data[ch]
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[i])) }
        }
        return peak > 0 ? 20 * log10(peak) : -160
    }
}

// MARK: - Screen

struct LiveTranslationView: View {
    @StateObject private var live = LiveTranslator()
    @ObservedObject private var store = LiveProStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("liveQuality") private var qualityRaw = LiveQuality.low.rawValue
    @State private var showPaywall = false
    @State private var showCostInfo = false
    @State private var pulse = false

    let direction: TranslationDirection
    let resolveDirection: (String, TranslationDirection) -> TranslationDirection

    private var quality: LiveQuality {
        let q = LiveQuality(rawValue: qualityRaw) ?? .low
        return q.needsPro && !store.isPro ? .low : q
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            captions
            controls
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            live.direction = direction
            live.resolveDirection = resolveDirection
            syncPlan()
#if DEBUG
            if UserDefaults.standard.string(forKey: "shotInput") == "livepaywall" { showPaywall = true }
#endif
            Analytics.logEvent(AnalyticsEventScreenView, parameters: [AnalyticsParameterScreenName: "live"])
        }
        .onChangeCompat(of: store.isPro) { _ in syncPlan() }
        .onChangeCompat(of: live.allowanceUsedUp) { used in
            if used && !store.isPro { showPaywall = true }
            live.allowanceUsedUp = false
        }
        .onDisappear { live.stop(reason: "closed") }
        .sheet(isPresented: $showPaywall, onDismiss: syncPlan) { LivePaywallView() }
    }

    private func syncPlan() {
        live.isPro = store.isPro
        live.plan = store.activePlan
        live.quality = quality
        live.refreshRemaining()
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close live translation")
                Spacer()
                VStack(spacing: 4) {
                    statusPill
                    Text("\(direction.source.flag) \(direction.source.nativeName) ⇄ \(direction.target.flag) \(direction.target.nativeName)")
                        .font(.caption).foregroundColor(Color(white: 0.68))
                }
                Spacer()
                Button { live.clear() } label: {
                    Image(systemName: "trash").font(.system(size: 18)).frame(width: 44, height: 44)
                }
                .disabled(live.isRunning || live.lines.isEmpty)
                .accessibilityLabel("Clear captions")
            }
            HStack(spacing: 6) {
                ForEach(LiveQuality.allCases) { q in qualityButton(q) }
            }
            .disabled(live.isRunning)
            Text(quality.detail).font(.caption2).foregroundColor(Color(white: 0.68))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .foregroundColor(.white)
    }

    /// "● LIVE" while listening, outlined "Paused" otherwise.
    @ViewBuilder
    private var statusPill: some View {
        if live.isRunning {
            HStack(spacing: 5) {
                Circle().fill(Color.white).frame(width: 7, height: 7)
                    .opacity(pulse ? 0.35 : 1)
                Text("LIVE").font(.caption.weight(.bold))
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(Color.recordingRed))
            .foregroundColor(.white)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Listening")
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
            }
            .onDisappear { pulse = false }
        } else {
            Text(UIText.t("Live translation", "Traducción en vivo"))
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .overlay(Capsule().stroke(Color(white: 0.68), lineWidth: 1))
                .foregroundColor(Color(white: 0.68))
        }
    }

    private func qualityButton(_ q: LiveQuality) -> some View {
        let on = quality == q
        let locked = q.needsPro && !store.isPro
        return Button {
            if locked { showPaywall = true } else { qualityRaw = q.rawValue; live.quality = q }
        } label: {
            HStack(spacing: 4) {
                Text(q.label).font(.subheadline.weight(.semibold))
                if locked {
                    Image(systemName: "crown.fill").font(.system(size: 10, weight: .bold))
                        .foregroundColor(Color(red: 1, green: 0.84, blue: 0.04))
                }
            }
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? Color.accentFill : Color.white.opacity(0.1)))
            .foregroundColor(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(q.label + (locked ? ", Live Pro" : ""))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var captions: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if live.lines.isEmpty {
                        Text(live.isRunning ? "Listening… speak normally and pause between sentences."
                                            : "Tap Start. Each sentence is translated when the speaker pauses.")
                            .foregroundColor(Color(white: 0.68))
                            .padding(.top, 40)
                            .frame(maxWidth: .infinity)
                            .multilineTextAlignment(.center)
                    }
                    ForEach(live.lines) { line in
                        lineView(line).id(line.id)
                    }
                }
                .padding(16)
            }
            .onChangeCompat(of: live.lines) { _ in
                if let last = live.lines.last {
                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private func lineView(_ line: LiveLine) -> some View {
        if line.pending {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Translating…").foregroundColor(Color(white: 0.68))
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(line.source?.flag ?? "") \(line.original)")
                    .font(.subheadline)
                    .foregroundColor(Color(white: 0.68))
                Text("\(line.target?.flag ?? "") \(line.translation)")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if let message = live.message {
                Text(message).font(.footnote).foregroundColor(.orange).multilineTextAlignment(.center)
            }
            HStack {
                Text(timeString(live.elapsed)).monospacedDigit()
                Spacer()
                Text(remainingString).monospacedDigit()
                if !store.isPro {
                    Button(UIText.t("Get more", "Más tiempo")) { showPaywall = true }
                        .font(.caption.weight(.semibold))
                }
            }
            .font(.caption)
            .foregroundColor(Color(white: 0.68))

            if LiveProStore.isTestBuild { costCounter }

            LevelBar(db: live.level).frame(height: 6)

            Button {
                if live.isRunning { live.stop() } else { live.start() }
            } label: {
                Label(live.isRunning ? "Stop" : "Start",
                      systemImage: live.isRunning ? "stop.fill" : "waveform")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(live.isRunning ? Color.recordingRed : Color.accentFill)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
        }
        .padding(16)
    }

    /// Test builds only: what live mode is costing, estimated on this phone.
    /// FirebaseViewer › Live Cost shows the billed total from the proxy.
    private var costCounter: some View {
        HStack(spacing: 6) {
            Image(systemName: "dollarsign.circle")
            Text(String(format: "This session $%.3f · Today $%.3f · All $%.2f",
                        live.sessionCost, LiveCostLedger.today, LiveCostLedger.total))
                .monospacedDigit()
            Spacer(minLength: 0)
            Text("\(live.utterances) sent").monospacedDigit()
        }
        .font(.caption2)
        .foregroundColor(Color(red: 0.55, green: 0.9, blue: 0.55))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: "Live cost: this session %.3f dollars, today %.3f, all time %.2f",
                                   live.sessionCost, LiveCostLedger.today, LiveCostLedger.total))
    }

    private var remainingString: String {
        let s = Int(live.remaining)
        let left = s >= 3600 ? String(format: "%dh %02dm", s / 3600, (s % 3600) / 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        return store.isPro ? "\(left) left" : "\(left) free today"
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d / %d:00", s / 60, s % 60, Int(LiveTranslator.maxSession / 60))
    }
}

private struct LevelBar: View {
    let db: Float

    var body: some View {
        GeometryReader { geo in
            let fraction = CGFloat(max(0, min(1, (db + 60) / 60)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15))
                Capsule().fill(Color.green).frame(width: geo.size.width * fraction)
            }
        }
        .accessibilityHidden(true)
    }
}
