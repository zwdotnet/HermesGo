import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Native iOS 15+ strictly on-device speech-to-text manager powered by `SFSpeechRecognizer` + `AVAudioEngine`.
/// Enforces `requiresOnDeviceRecognition = true` and refuses to activate the microphone if offline speech
/// models are unavailable, honoring the app's on-device privacy commitment.
@MainActor
public final class SpeechInputManager: ObservableObject {
    @Published public private(set) var isRecording: Bool = false
    @Published public private(set) var isOnDevice: Bool = false
    @Published public private(set) var audioLevel: CGFloat = 0
    @Published public private(set) var liveTranscript: String = ""
    @Published public var errorMessage: String? = nil

    /// Validates recognizer capability before touching `AVAudioSession` or `AVAudioEngine`.
    /// Returns a localized user-facing error if on-device recognition cannot be guaranteed, or `nil` when ready.
    public static func validateOnDeviceCapability(isAvailable: Bool, supportsOnDeviceRecognition: Bool) -> String? {
        guard isAvailable else {
            return "当前设备语音识别服务暂不可用"
        }
        guard supportsOnDeviceRecognition else {
            return "当前设备或语言离线语音包未就绪，为保护隐私已停止录音（仅支持设备端本地识别）"
        }
        return nil
    }

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var interruptionObserver: NSObjectProtocol?
    private var prefixText: String = ""
    private var onTextChanged: ((String) -> Void)?
    private var isStopping: Bool = false

    public init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                  type == .began else { return }
            Task { @MainActor [weak self] in
                self?.stopRecording()
            }
        }
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func toggleRecording(
        currentText: String,
        isDemoMode: Bool = false,
        onTextChanged: @escaping (String) -> Void
    ) {
        if isRecording {
            stopRecording()
            return
        }
        errorMessage = nil
        if isDemoMode {
            let demoAddition = "帮我检查一下 NAS 上最近 24 小时的容器日志和磁盘占用。"
            let merged = Self.merge(prefix: currentText, spoken: demoAddition)
            liveTranscript = demoAddition
            isOnDevice = true
            onTextChanged(merged)
            return
        }

        Task {
            await requestPermissionsAndStart(prefix: currentText, onTextChanged: onTextChanged)
        }
    }

    public func cancelRecording() {
        let original = prefixText
        let callback = onTextChanged
        stopRecording()
        callback?(original)
    }

    public func stopRecording() {
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil

        if isRecording {
            isRecording = false
            audioLevel = 0
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func requestPermissionsAndStart(prefix: String, onTextChanged: @escaping (String) -> Void) async {
        let speechStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else {
            errorMessage = "未获得语音识别权限，请在系统设置中开启"
            return
        }

        let micGranted: Bool
        if #available(iOS 17.0, *) {
            micGranted = await AVAudioApplication.requestRecordPermission()
        } else {
            micGranted = await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
        }
        guard micGranted else {
            errorMessage = "未获得麦克风权限，请在系统设置中开启"
            return
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
            ?? SFSpeechRecognizer(locale: Locale.current)
            ?? SFSpeechRecognizer()
        if let capabilityError = Self.validateOnDeviceCapability(
            isAvailable: recognizer?.isAvailable ?? false,
            supportsOnDeviceRecognition: recognizer?.supportsOnDeviceRecognition ?? false
        ) {
            self.isOnDevice = false
            self.errorMessage = capabilityError
            return
        }
        guard let recognizer = recognizer else { return }
        self.speechRecognizer = recognizer
        self.prefixText = prefix
        self.onTextChanged = onTextChanged
        self.liveTranscript = ""

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            self.isOnDevice = true
            self.recognitionRequest = request

            let inputNode = audioEngine.inputNode
            inputNode.removeTap(onBus: 0)
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            guard recordingFormat.sampleRate > 0 else {
                errorMessage = "无法初始化麦克风音频流"
                stopRecording()
                return
            }

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self, weak request] buffer, _ in
                request?.append(buffer)
                let level = Self.computeNormalizedLevel(from: buffer)
                Task { @MainActor [weak self] in
                    guard let self = self, self.isRecording else { return }
                    self.audioLevel = self.audioLevel * 0.55 + level * 0.45
                }
            }

            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let formatted = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let errInfo: (code: Int, desc: String)? = error.map { (($0 as NSError).code, $0.localizedDescription) }
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    if let spoken = formatted {
                        self.liveTranscript = spoken
                        let merged = Self.merge(prefix: self.prefixText, spoken: spoken)
                        self.onTextChanged?(merged)
                        if isFinal {
                            self.stopRecording()
                        }
                    }
                    if let errInfo = errInfo {
                        if self.isRecording {
                            if errInfo.code != 216 && errInfo.code != 203 && errInfo.code != 1110 {
                                self.errorMessage = "语音识别中断: \(errInfo.desc)"
                            }
                            self.stopRecording()
                        }
                    }
                }
            }
        } catch {
            errorMessage = "无法启动麦克风: \(error.localizedDescription)"
            stopRecording()
        }
    }

    private static func merge(prefix: String, spoken: String) -> String {
        let p = prefix
        let s = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return p }
        guard !p.isEmpty else { return s }
        if p.hasSuffix(" ") || p.hasSuffix("\n") {
            return p + s
        }
        return p + " " + s
    }

    private nonisolated static func computeNormalizedLevel(from buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sumSquares: Float = 0
        let strideStep = max(1, frameLength / 128)
        var samples = 0
        var i = 0
        while i < frameLength {
            let v = channelData[i]
            sumSquares += v * v
            samples += 1
            i += strideStep
        }
        guard samples > 0 else { return 0 }
        let rms = sqrt(sumSquares / Float(samples))
        let db = 20 * log10(max(rms, 0.0001))
        let normalized = (db + 52) / 42
        return CGFloat(min(1, max(0, normalized)))
    }
}
