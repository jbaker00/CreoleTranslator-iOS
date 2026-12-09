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
//  Not a user feature yet: shown only in Debug builds, or after a 3-second
//  long press on the "Creole Translator" title (LiveLabs.isEnabled).
//

import SwiftUI
import AVFoundation
import FirebaseAnalytics

// MARK: - Gate

enum LiveLabs {
    private static let key = "liveLabsEnabled"

    static var isEnabled: Bool {
#if DEBUG
        return true
#else
        return UserDefaults.standard.bool(forKey: key)
#endif
    }

    /// Hidden switch for Release/TestFlight builds (long press on the title).
    static func toggle() -> Bool {
        let on = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(on, forKey: key)
        return on
    }
}

// MARK: - Quality tiers

/// Which speech-to-text engine live mode uses. Translation is the proxy's
/// production model (gpt-5.4-mini via OpenRouter) for both tiers; a "High"
/// tier with a stronger translation model needs a proxy change first.
enum LiveQuality: String, CaseIterable, Identifiable {
    case low, standard

    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return "Low"
        case .standard: return "Standard"
        }
    }

    var detail: String {
        switch self {
        case .low: return "Groq Whisper speech-to-text: cheapest, weaker on Kreyòl"
        case .standard: return "OpenAI gpt-transcribe: best Kreyòl, about 5× the cost"
        }
    }

    /// x-stt-engine header value; nil = proxy default (Groq Whisper).
    var sttEngine: String? {
        switch self {
        case .low: return nil
        case .standard: return "gpt-transcribe"
        }
    }

    /// Estimated cost of one utterance (STT + translation), in US dollars.
    /// Standard: observed ~$0.0017 per gpt-transcribe clip (proxy, Nov 2026).
    /// Low: Groq whisper-large-v3 bills at least 10 s per request ($0.111/h).
    /// Translation: gpt-5.4-mini ≈ $0.26 per 1,000 phrases.
    var costPerUtterance: Double {
        switch self {
        case .low: return 0.00031 + 0.00026
        case .standard: return 0.0017 + 0.00026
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
    @Published var message: String?

    var quality: LiveQuality = .standard
    var direction: TranslationDirection = .creoleToEnglish
    /// Picks the direction for a transcript (the main screen's auto-detect).
    var resolveDirection: ((String, TranslationDirection) -> TranslationDirection)?

    var estimatedCost: Double { Double(utterances) * quality.costPerUtterance }

    private let engine = AVAudioEngine()
    private var segmenter: UtteranceSegmenter?
    private var timer: Timer?
    private var startedAt: Date?
    private var nextID = 0
    private var inFlight = 0

    func start() {
        guard !isRunning else { return }
        message = nil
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
        let segmenter = UtteranceSegmenter(format: format) { [weak self] url in
            Task { @MainActor in self?.handle(url) }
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
        elapsed = 0
        UIApplication.shared.isIdleTimerDisabled = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Analytics.logEvent("live_started", parameters: ["quality": quality.rawValue])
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
        ])
    }

    func clear() {
        lines.removeAll()
        utterances = 0
    }

    private func tick() {
        guard let startedAt else { return }
        elapsed = Date().timeIntervalSince(startedAt)
        if elapsed >= Self.maxSession {
            stop(reason: "session_limit")
            message = "Stopped after \(Int(Self.maxSession / 60)) minutes. Tap Start to keep going."
        }
    }

    private func handle(_ url: URL) {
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
                    sttEngine: quality.sttEngine
                ) { transcript in resolve?(transcript, fallback) ?? fallback }
                utterances += 1
                update(id) {
                    $0.original = result.transcription
                    $0.translation = result.translation
                    $0.source = result.direction.source
                    $0.target = result.direction.target
                    $0.pending = false
                }
            } catch GroqError.nothingHeard {
                lines.removeAll { $0.id == id }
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
    private let onUtterance: (URL) -> Void
    private let onLevel: (Float) -> Void

    private var file: AVAudioFile?
    private var url: URL?
    private var length: TimeInterval = 0
    private var speech: TimeInterval = 0
    private var silence: TimeInterval = 0
    private var preBuffers: [AVAudioPCMBuffer] = []
    private var lastLevelReport = Date.distantPast

    init(format: AVAudioFormat, onUtterance: @escaping (URL) -> Void, onLevel: @escaping (Float) -> Void) {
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
        file = nil // closes the file
        if let url {
            if enough { onUtterance(url) } else { try? FileManager.default.removeItem(at: url) }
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
    @Environment(\.dismiss) private var dismiss
    @AppStorage("liveQuality") private var qualityRaw = LiveQuality.standard.rawValue

    let direction: TranslationDirection
    let resolveDirection: (String, TranslationDirection) -> TranslationDirection

    private var quality: LiveQuality { LiveQuality(rawValue: qualityRaw) ?? .standard }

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
            live.quality = quality
            Analytics.logEvent(AnalyticsEventScreenView, parameters: [AnalyticsParameterScreenName: "live"])
        }
        .onDisappear { live.stop(reason: "closed") }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close live translation")
                Spacer()
                VStack(spacing: 2) {
                    Text("Live translation").font(.headline)
                    Text("\(direction.source.flag) \(direction.source.nativeName) ⇄ \(direction.target.flag) \(direction.target.nativeName)")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Button { live.clear() } label: {
                    Image(systemName: "trash").font(.system(size: 18)).frame(width: 44, height: 44)
                }
                .disabled(live.isRunning || live.lines.isEmpty)
                .accessibilityLabel("Clear captions")
            }
            Picker("Quality", selection: $qualityRaw) {
                ForEach(LiveQuality.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .disabled(live.isRunning)
            .onChangeCompat(of: qualityRaw) { _ in live.quality = quality }
            Text(quality.detail).font(.caption2).foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .foregroundColor(.white)
    }

    private var captions: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if live.lines.isEmpty {
                        Text(live.isRunning ? "Listening… speak normally and pause between sentences."
                                            : "Tap Start. Each sentence is translated when the speaker pauses.")
                            .foregroundColor(.secondary)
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
                Text("Translating…").foregroundColor(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(line.source?.flag ?? "") \(line.original)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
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
                Text(String(format: "%d sentences · ≈ $%.3f", live.utterances, live.estimatedCost))
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundColor(.secondary)

            LevelBar(db: live.level).frame(height: 6)

            Button {
                if live.isRunning { live.stop() } else { live.start() }
            } label: {
                Label(live.isRunning ? "Stop" : "Start",
                      systemImage: live.isRunning ? "stop.fill" : "waveform")
                    .font(.title3.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(live.isRunning ? Color.red : Color.blue)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
        }
        .padding(16)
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
