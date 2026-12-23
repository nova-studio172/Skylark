import AVFoundation
import Foundation
import Speech

/// Voice search / dictation for the address capsule, Safari-style:
/// tap the mic, speak, partial transcripts land in the address field,
/// and the final transcript is submitted as a search.
///
/// Uses the system speech recognizer (SFSpeechRecognizer) fed by
/// AVAudioEngine. Both speech-recognition and microphone permission
/// are requested through the native system prompts; if either is
/// denied (or recognition is unavailable for the current locale)
/// `onUnavailable` fires so the UI can fall back to focusing the
/// address field for typing.
@MainActor
final class VoiceSearch: ObservableObject {
    @Published private(set) var isListening = false

    /// Partial transcript while speaking.
    var onTranscript: ((String) -> Void)?
    /// Final transcript (silence timeout, tap-to-stop, or recognizer
    /// final result). Empty when nothing was heard.
    var onFinal: ((String) -> Void)?
    /// Permission denied / recognizer unavailable.
    var onUnavailable: (() -> Void)?

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latestTranscript = ""
    private var silenceTimer: Timer?
    /// True once a final callback has been delivered for this session,
    /// so stop/cancel paths cannot double-submit.
    private var finished = true

    func toggle() {
        if isListening {
            finish(submit: true)
        } else {
            start()
        }
    }

    func start() {
        guard !isListening else { return }
        Task { @MainActor in
            guard await requestPermissions() else {
                onUnavailable?()
                return
            }
            beginRecognition()
        }
    }

    /// Cancel without submitting (e.g. user tapped Cancel / switched tab).
    func cancel() {
        guard isListening else { return }
        finish(submit: false)
    }

    // MARK: - Permissions

    private func requestPermissions() async -> Bool {
        let speechStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else { return false }
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    // MARK: - Recognition

    private func beginRecognition() {
        // Prefer the user's current locale; fall back to the system
        // default recognizer locale when unsupported.
        let recognizer = SFSpeechRecognizer(locale: .current)
            ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            onUnavailable?()
            return
        }
        self.recognizer = recognizer

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement,
                                    options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            onUnavailable?()
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // On-device when the locale supports it (faster, private);
        // otherwise the system service is used automatically.
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.request = request
        latestTranscript = ""
        finished = false

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) {
            [weak request] buffer, _ in
            request?.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            teardown()
            onUnavailable?()
            return
        }
        isListening = true
        armSilenceTimer()

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if text != self.latestTranscript {
                        self.latestTranscript = text
                        self.onTranscript?(text)
                        self.armSilenceTimer()
                    }
                    if result.isFinal {
                        self.finish(submit: true)
                        return
                    }
                }
                if error != nil {
                    // Includes the recognizer's own end-of-speech
                    // errors: submit whatever was heard, if anything.
                    self.finish(submit: !self.latestTranscript.isEmpty)
                }
            }
        }
    }

    /// Safari ends dictation after a short pause in speech.
    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 2.0,
                                            repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening else { return }
                self.finish(submit: !self.latestTranscript.isEmpty)
            }
        }
    }

    private func finish(submit: Bool) {
        guard !finished else { return }
        finished = true
        let transcript = latestTranscript
            .trimmingCharacters(in: .whitespacesAndNewlines)
        teardown()
        if submit {
            onFinal?(transcript)
        }
    }

    private func teardown() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        recognizer = nil
        isListening = false
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }
}
