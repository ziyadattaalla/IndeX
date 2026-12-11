import AVFoundation
import Foundation
import Speech

@MainActor
final class SpeechTranscriber {
    private let state: AgentState
    private let speechRecognizer: SFSpeechRecognizer?

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var finalizationContinuation: CheckedContinuation<String, Never>?
    private var idleDebounceTask: Task<Void, Never>?
    private var maxWaitTask: Task<Void, Never>?

    init(state: AgentState) {
        self.state = state
        self.speechRecognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    @discardableResult
    func startListening() -> Bool {
        guard state.phase != .listening else { return true }

        guard state.hasMicrophone, state.hasSpeechRecognition else {
            state.phase = .error("Grant Microphone & Speech permissions in Menu Bar")
            return false
        }

        guard let speechRecognizer, speechRecognizer.isAvailable else {
            state.phase = .error("Speech recognizer unavailable")
            return false
        }

        guard speechRecognizer.supportsOnDeviceRecognition else {
            state.phase = .error("Enable Dictation in System Settings for offline speech")
            return false
        }

        cleanupAudioPipeline()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = false
        request.taskHint = .dictation
        request.contextualStrings = [
            "Arial", "Helvetica", "Times New Roman", "italic", "bold", "underline",
            "Compose", "Reply", "Send", "summarize", "translate", "paragraph",
            "page numbers", "clipboard", "Safari", "Gmail", "Word", "Notes",
            "Finder", "Wi-Fi", "Low Power Mode", "Dark Mode", "YouTube", "Google"
        ]
        self.recognitionRequest = request

        let engine = AVAudioEngine()
        self.audioEngine = engine

        let inputNode = engine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            state.phase = .error("No active microphone input detected")
            cleanupAudioPipeline()
            return false
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
        }

        state.liveTranscript = ""

        recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }

                if let result {
                    self.state.liveTranscript = result.bestTranscription.formattedString
                    if result.isFinal {
                        self.resumeFinalizationIfPending()
                    } else if self.finalizationContinuation != nil {
                        self.scheduleTrailingIdleDebounce()
                    }
                }

                if error != nil {
                    self.resumeFinalizationIfPending()
                    self.cleanupAudioPipeline()
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
            state.phase = .listening
            return true
        } catch {
            cleanupAudioPipeline()
            state.phase = .error("Audio engine failed: \(error.localizedDescription)")
            return false
        }
    }

    func stopListening() async -> String {
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        recognitionRequest?.endAudio()

        if recognitionTask != nil {
            maxWaitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(750))
                self?.resumeFinalizationIfPending()
            }
            scheduleTrailingIdleDebounce()

            let finalized: String = await withCheckedContinuation { continuation in
                self.finalizationContinuation = continuation
            }
            maxWaitTask?.cancel()
            maxWaitTask = nil
            idleDebounceTask?.cancel()
            idleDebounceTask = nil
            cleanupAudioPipeline()
            return finalized
        }

        let transcript = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanupAudioPipeline()
        return transcript
    }

    func stopListeningAsyncCleanup() -> String {
        let current = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        resumeFinalizationIfPending()
        cleanupAudioPipeline()
        return current
    }

    private func scheduleTrailingIdleDebounce() {
        idleDebounceTask?.cancel()
        idleDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            self?.resumeFinalizationIfPending()
        }
    }

    private func resumeFinalizationIfPending() {
        guard let cont = finalizationContinuation else { return }
        finalizationContinuation = nil
        maxWaitTask?.cancel()
        maxWaitTask = nil
        idleDebounceTask?.cancel()
        idleDebounceTask = nil
        let text = state.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        cont.resume(returning: text)
    }

    private func cleanupAudioPipeline() {
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil
    }
}
