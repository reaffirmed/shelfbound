import AVFoundation
import NaturalLanguage
import SwiftUI

/// Reads the text reader's chapter aloud, block by block from the first one on screen,
/// marking the block being read and keeping it in view. Keeps going with the screen
/// locked, and into the next chapter when it ends (if the reader goes on by itself).
@MainActor
@Observable
final class ReadAloud: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var isSpeaking = false
    private(set) var isPaused = false

    /// Set by the web view: the chapter's blocks and the first one on screen.
    @ObservationIgnored var fetchBlocks: ((@escaping ([String], Int) -> Void) -> Void)?
    /// Set by the web view: mark block `i` (or none, for -1).
    @ObservationIgnored var mark: (Int) -> Void = { _ in }
    /// The chapter ended while reading: go on to the next one, which starts reading at its top.
    @ObservationIgnored var onChapterEnd: () -> Void = {}
    /// The next chapter's page has loaded and reading should carry on there.
    @ObservationIgnored var continueOnLoad = false

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var blocks: [String] = []
    @ObservationIgnored private var index = 0
    @ObservationIgnored private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    @ObservationIgnored private var voice: AVSpeechSynthesisVoice?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Starts at the first block on screen (or the top, after a chapter change).
    func start(rate: Double, voiceID: String?, fromTop: Bool = false) {
        self.rate = Float(Double(AVSpeechUtteranceMinimumSpeechRate)
            + (Double(AVSpeechUtteranceMaximumSpeechRate) - Double(AVSpeechUtteranceMinimumSpeechRate)) * min(1, max(0, rate)))
        fetchBlocks? { [weak self] list, visible in
            guard let self else { return }
            self.blocks = list
            guard !list.isEmpty else { return }
            self.voice = voiceID.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? Self.voice(for: list)
            self.index = fromTop ? 0 : min(max(0, visible), list.count - 1)
            self.activateAudio()
            self.isSpeaking = true
            self.isPaused = false
            self.synthesizer.stopSpeaking(at: .immediate)
            self.speakCurrent()
        }
    }

    func pause() {
        guard isSpeaking, !isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPaused = true
    }

    func resume() {
        guard isSpeaking, isPaused else { return }
        synthesizer.continueSpeaking()
        isPaused = false
    }

    func stop() {
        continueOnLoad = false
        guard isSpeaking else { return }
        isSpeaking = false
        isPaused = false
        synthesizer.stopSpeaking(at: .immediate)
        mark(-1)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Skips a block forward or back.
    func skip(_ delta: Int) {
        guard isSpeaking, !blocks.isEmpty else { return }
        index = min(max(0, index + delta), blocks.count - 1)
        synthesizer.stopSpeaking(at: .immediate)
        isPaused = false
        speakCurrent()
    }

    private func speakCurrent() {
        // A block with nothing to say (a picture, a divider) is passed over.
        while index < blocks.count, blocks[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { index += 1 }
        guard index < blocks.count else {
            finishChapter()
            return
        }
        let utterance = AVSpeechUtterance(string: blocks[index])
        utterance.rate = rate
        utterance.voice = voice
        utterance.postUtteranceDelay = 0.15
        mark(index)
        synthesizer.speak(utterance)
    }

    private func finishChapter() {
        mark(-1)
        continueOnLoad = true
        onChapterEnd()
    }

    private func activateAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    /// The system voice for the text's language.
    private static func voice(for blocks: [String]) -> AVSpeechSynthesisVoice? {
        let sample = blocks.prefix(8).joined(separator: " ")
        guard let language = NLLanguageRecognizer.dominantLanguage(for: sample)?.rawValue else { return nil }
        return AVSpeechSynthesisVoice(language: language)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.isSpeaking, utterance.speechString == self.blocks[safe: self.index] else { return }
            self.index += 1
            self.speakCurrent()
        }
    }

    // A phone call or another app's audio pauses speech without the buttons being
    // touched: keep them showing what's true.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.isSpeaking { self.isPaused = true } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.isSpeaking { self.isPaused = false } }
    }

    /// The voices for a language, for Settings > Reader.
    static func voices(language: String = Locale.current.language.languageCode?.identifier ?? "en") -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(language) }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
