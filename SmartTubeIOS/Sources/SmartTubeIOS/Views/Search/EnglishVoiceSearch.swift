#if os(iOS)
import AVFoundation
import Speech
import Observation
import Foundation

@MainActor
@Observable
final class EnglishVoiceSearch {
    var listening = false
    var error: String?
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var sessionActive = false

    func start(onText: @escaping @MainActor (String, Bool) -> Void) {
        stop()
        let ticket = generation
        Task { @MainActor in
            let speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
            guard generation == ticket else { return }
            guard speech else { error = "Allow Speech Recognition in iPhone Settings."; return }
            let microphone = await AVAudioApplication.requestRecordPermission()
            guard generation == ticket else { return }
            guard microphone else { error = "Allow microphone access in iPhone Settings."; return }
            guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
                error = "On-device English recognition is unavailable. Try English keyboard dictation instead."
                return
            }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
                try session.setActive(true)
                sessionActive = true
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = true
                self.request = request
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    stop()
                    error = "No microphone audio available."
                    return
                }
                // The Speech framework accepts buffers on the audio thread.
                let sink = BufferSink(request)
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    sink.append(buffer)
                }
                tapInstalled = true
                recognition = recognizer.recognitionTask(with: request) { [weak self] result, failure in
                    let text = result?.bestTranscription.formattedString
                    let final = result?.isFinal ?? false
                    let message = failure?.localizedDescription
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == ticket else { return }
                        if let text { onText(text, final) }
                        if final { self.stop() }
                        else if let message { self.stop(); self.error = message }
                    }
                }
                engine.prepare()
                try engine.start()
                listening = true
            } catch {
                stop()
                self.error = error.localizedDescription
            }
        }
    }

    func stop() {
        generation = UUID()
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        request?.endAudio()
        recognition?.cancel()
        recognition = nil
        request = nil
        listening = false
        if sessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            sessionActive = false
        }
    }

    private final class BufferSink: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest
        init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
        func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
    }
}
#endif
