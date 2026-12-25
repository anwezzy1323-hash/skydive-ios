import AVFoundation
import Observation
import Speech

/// The audio tap only feeds Apple's on-device recognizer. No buffers or recognition
/// objects cross the assistant adapter boundary.
@MainActor @Observable
final class AssistantVoice: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var listening = false
    private(set) var requesting = false
    private(set) var speaking = false
    private(set) var partial = ""
    private(set) var issue = ""

    private let speaker = AVSpeechSynthesizer()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var engine: AVAudioEngine?
    private var recognition: SFSpeechRecognitionTask?
    private var permission: Task<Void, Never>?
    private var silence: Task<Void, Never>?
    private var generation = UUID()
    private var utterance: AVSpeechUtterance?

    override init() {
        super.init()
        speaker.delegate = self
    }

    func listen(
        interrupt: @escaping @MainActor () -> Void,
        submit: @escaping @MainActor (String) -> Void
    ) {
        guard !listening, !requesting else { return }
        issue = ""
        requesting = true
        permission = Task {
            defer { if !Task.isCancelled { requesting = false } }
            guard let recognizer, recognizer.supportsOnDeviceRecognition else {
                issue = "On-device English speech recognition is unavailable. Type a request instead."
                return
            }
            let granted = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled else { return }
            guard granted else { issue = "Allow microphone access in Settings."; return }
            let authorized = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
            guard !Task.isCancelled else { return }
            guard authorized else { issue = "Allow speech recognition in Settings."; return }
            do {
                stopSpeaking()
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try audio.setActive(true)
                let engine = AVAudioEngine()
                self.engine = engine
                // Echo cancellation is important when listening through a spoken reply.
                try engine.inputNode.setVoiceProcessingEnabled(true)
                let format = engine.inputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    stop()
                    issue = "No microphone available. Type a request instead."
                    return
                }
                listening = true
                recognize(interrupt: interrupt, submit: submit)
                try engine.start()
            } catch {
                stop()
                issue = "Couldn’t start on-device voice input. Type a request instead."
            }
        }
    }

    private func recognize(
        interrupt: @escaping @MainActor () -> Void,
        submit: @escaping @MainActor (String) -> Void
    ) {
        guard let recognizer, let engine, listening else { return }
        let id = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tap(request))
        recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let phrase = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.generation == id else { return }
                if failed {
                    self.stop()
                    self.issue = "Listening ended. Restart the microphone or type a request."
                    return
                }
                guard !phrase.isEmpty else { return }
                if self.partial.isEmpty {
                    self.stopSpeaking()
                    interrupt()
                }
                self.partial = phrase
                self.silence?.cancel()
                self.silence = Task { @MainActor in
                    if !final {
                        do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                    }
                    guard self.generation == id else { return }
                    self.endRecognition()
                    self.recognize(interrupt: interrupt, submit: submit)
                    submit(phrase)
                }
            }
        }
    }

    nonisolated private static func tap(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        // Speech requests are configured once before installing the tap. Only
        // this serial audio callback appends to the request until tap removal.
        nonisolated(unsafe) let sink = request
        return { buffer, _ in sink.append(buffer) }
    }

    private func endRecognition() {
        generation = UUID()
        silence?.cancel()
        silence = nil
        partial = ""
        if recognition != nil { engine?.inputNode.removeTap(onBus: 0) }
        recognition?.cancel()
        recognition = nil
    }

    func stop() {
        permission?.cancel()
        permission = nil
        requesting = false
        stopSpeaking()
        endRecognition()
        engine?.stop()
        engine = nil
        listening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func speak(_ text: String) {
        guard !text.isEmpty, partial.isEmpty, !requesting else { return }
        stopSpeaking()
        if !listening {
            let audio = AVAudioSession.sharedInstance()
            do {
                try audio.setCategory(.playback, mode: .spokenAudio)
                try audio.setActive(true)
            } catch {
                issue = "Audio playback unavailable. Read the reply below."
                return
            }
        }
        let next = AVSpeechUtterance(string: text)
        next.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance = next
        speaking = true
        speaker.speak(next)
    }

    func stopSpeaking() {
        speaker.stopSpeaking(at: .immediate)
        finishSpeech()
    }

    private func finishSpeech() {
        guard speaking else { return }
        speaking = false
        utterance = nil
        if !listening {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, let current = self.utterance, ObjectIdentifier(current) == id else { return }
            self.finishSpeech()
        }
    }
}
