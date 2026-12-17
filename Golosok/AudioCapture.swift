import Foundation
import AVFoundation
import AppKit
import UniformTypeIdentifiers
import ServiceManagement
import Observation

// MARK: - Кастомная акустическая айдентика
struct SoundEffect {
    static func playStart() { LuxurySoundSynth.shared.playStart() }
    static func playSuccess() { LuxurySoundSynth.shared.playSuccess() }
    static func playCancel() { LuxurySoundSynth.shared.playCancel() }
    static func playCopy() { LuxurySoundSynth.shared.playCopy() }
    static func playDelete() { LuxurySoundSynth.shared.playDelete() }
    static func playWarning() { LuxurySoundSynth.shared.playWarning() }
    static func playStop() { LuxurySoundSynth.shared.playStop() }
}

/// Настройки поведения аудиозахвата и приложения, изолированные от состояния записи/истории.
final class AudioPreferencesStore: ObservableObject {
    static let shared = AudioPreferencesStore()

    @Published var soundEnabled: Bool = UserDefaults.standard.object(forKey: "soundEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(soundEnabled, forKey: "soundEnabled") }
    }
    /// Заглушать системный звук (музыку, видео) на время записи. По умолчанию выключено.
    @Published var muteSystemAudioWhileRecording: Bool = UserDefaults.standard.object(forKey: "muteSystemAudioWhileRecording") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(muteSystemAudioWhileRecording, forKey: "muteSystemAudioWhileRecording")
            if !muteSystemAudioWhileRecording { SystemAudioMuter.shared.restore() }
        }
    }
    @Published var autoPasteEnabled: Bool = UserDefaults.standard.object(forKey: "autoPasteEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPasteEnabled, forKey: "autoPasteEnabled") }
    }
    @Published var analyticsEnabled: Bool = UserDefaults.standard.object(forKey: "analyticsEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(analyticsEnabled, forKey: "analyticsEnabled") }
    }
    @Published var launchAtLoginEnabled: Bool = UserDefaults.standard.bool(forKey: "launchAtLoginEnabled") {
        didSet {
            UserDefaults.standard.set(launchAtLoginEnabled, forKey: "launchAtLoginEnabled")
            setLaunchAtLogin(enabled: launchAtLoginEnabled)
        }
    }
    @Published var autoOpenNoteEnabled: Bool = UserDefaults.standard.object(forKey: "autoOpenNoteEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoOpenNoteEnabled, forKey: "autoOpenNoteEnabled") }
    }

    private init() {
        if UserDefaults.standard.object(forKey: "analyticsEnabled") == nil {
            UserDefaults.standard.set(true, forKey: "analyticsEnabled")
        }
    }

    private func setLaunchAtLogin(enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try SMAppService.mainApp.unregister() }
            } catch {}
        }
    }
}

struct TranscriptionItem: Identifiable, Codable, Hashable {
    var id = UUID()
    let date: String
    let text: String
    let duration: String
    var speedup: Double?
    var isUnread: Bool? = false
    var sourceText: String? = nil
    var aiPromptID: String? = nil
    
    var formattedSpeedup: String {
        if let s = speedup, s > 0 { return String(format: "x%.0f", s) }
        return "x1"
    }
}

struct TimedWord: Codable, Hashable, Sendable {
    let text: String
    let start: Double
    let end: Double
    var speaker: Int? = nil
    var track: Int? = nil
    var turnGroup: UUID? = nil
}

struct TimingFilePayload: Codable, Sendable {
    let words: [TimedWord]
    let duration: Double
    var schemaVersion: Int? = nil
    var speakerNames: [Int: String]? = nil

    var canRetrySpeakerSeparation: Bool {
        schemaVersion == 2 && words.allSatisfy { $0.track == nil }
    }
}

struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

/// Состояние плеера отдельно от AudioCapture: тик playhead (10 Гц) не должен
/// инвалидировать всех, кто подписан на AudioCapture.
@Observable
final class PlaybackState {
    var playingItemId: UUID? = nil
    var playheadTime: Double = 0
    var isPlayerPlaying: Bool = false
}

@MainActor
@Observable
final class RecordingState {
    enum Phase { case idle, starting, recording, stopping, processing }
    fileprivate(set) var phase: Phase = .idle
    fileprivate(set) var diarizationStage: FileDiarization.Stage?
}

class AudioCapture: NSObject, ObservableObject {
    static let shared = AudioCapture()

    // Управление сессией сериализовано отдельно от обработки аудиобуферов.
    private let sessionQueue = DispatchQueue(label: "com.golosok.capture-session", qos: .userInitiated)
    private var captureSession: AVCaptureSession?
    private let captureQueue = DispatchQueue(label: "com.golosok.audiocapture")
    private var audioOutputFile: AVAudioFile?
    private var audioConverter: AVAudioConverter?
    private var capturedFrames: Int64 = 0
    private var captureErrors = 0
    @MainActor private var currentDeviceUID: String?
    @MainActor private var dictationAIRequest: DictationAIRequest?
    private let meterLock = NSLock()
    /// Живая расшифровка (экспериментально): создаётся на время записи, если включена и доступна.
    private let liveLock = NSLock()
    private var liveTranscriber: LiveTranscriber?
    private var liveProducedWords = false
    private var meterSquareSum: Double = 0
    private var meterSampleCount: Int = 0
    private var timer: Timer?
    private var startTime: Date?
    @MainActor private var startupTask: Task<Void, Never>?
    private var escMonitor: Any?
    private var escLocalMonitor: Any?
    private var pasteTarget: NSRunningApplication?
    /// Очередь импорта: файлы, которые не удалось распознать (имя, причина). Только main.
    private var queueFailures: [(name: String, reason: String)] = []
    private var queueDiarizationFailures = 0

    @MainActor
    func reserveMeeting() -> Bool {
        guard recordingState.phase == .idle, !AppActivity.shared.terminating else { return false }
        recordingState.phase = .processing
        return true
    }

    @MainActor
    func releaseMeeting() {
        recordingState.diarizationStage = nil
        recordingState.phase = .idle
    }

    private static func showDiarizationStage(_ stage: FileDiarization.Stage, file: OverlayFileContext) {
        DispatchQueue.main.async {
            let state = AudioCapture.shared.recordingState
            guard state.phase == .processing else { return }
            state.diarizationStage = stage
            var context = file
            context.diarizationStage = stage
            OverlayPanelManager.shared.showProcessing(progress: Double(context.index) / Double(context.total), file: context)
        }
    }

    @MainActor
    func saveMeeting(_ recording: RecordedMeeting, diarize: Bool) async throws -> Bool {
        let id = UUID()
        guard let audioURL = audioFileURL(for: id), let timingsURL = timingsFileURL(for: id) else {
            throw MeetingCaptureError.cannotWrite
        }
        let processed = try await Task.detached(priority: .utility) { [self] in
            let tracks = [recording.microphone, recording.systemAudio].compactMap { $0 }
            let mixedURL = recording.directory.appendingPathComponent("playback.wav")
            try self.mixMeetingTracks(tracks, to: mixedURL)
            var words: [TimedWord] = []
            var unalignedText: [String] = []
            var missingLabels = false
            var lastSpeaker = 0
            for (index, track) in tracks.enumerated() {
                let transcript = self.runCLIOnWav(wavURL: track)
                guard !transcript.text.isEmpty else { continue }
                let trackFile = try AVAudioFile(forReading: track)
                let duration = Double(trackFile.length) / trackFile.processingFormat.sampleRate
                var trackWords = Self.normalizedWords(transcript.words, duration: duration)
                if diarize, !trackWords.isEmpty {
                    do {
                        let intervals = try FileDiarization.intervals(
                            for: track, duration: duration,
                            onStage: { stage in
                                Self.showDiarizationStage(stage, file: OverlayFileContext(name: "", index: index + 1, total: tracks.count))
                            }, onDownload: OverlayPanelPresenter.updateModelDownload)
                        trackWords = FileDiarization.assignSpeakers(to: trackWords, intervals: intervals).map { word in
                            var word = word
                            word.speaker = word.speaker.map { $0 + lastSpeaker }
                            return word
                        }
                        if let largest = trackWords.compactMap(\.speaker).max() { lastSpeaker = largest }
                        else { missingLabels = true }
                    } catch {
                        missingLabels = true
                    }
                    if index + 1 < tracks.count {
                        DispatchQueue.main.async {
                            AudioCapture.shared.recordingState.diarizationStage = nil
                            OverlayPanelPresenter.showTranscribing()
                        }
                    }
                }
                if trackWords.isEmpty { unalignedText.append(transcript.text); missingLabels = missingLabels || diarize }
                words.append(contentsOf: trackWords.map {
                    var word = $0
                    word.track = index
                    return word
                })
            }
            words.sort { $0.start < $1.start }
            // Number participants in the order of their first word on the shared timeline.
            var numbers: [Int: Int] = [:]
            for index in words.indices {
                guard let speaker = words[index].speaker else { continue }
                let number = numbers[speaker] ?? numbers.count + 1
                numbers[speaker] = number
                words[index].speaker = number
            }
            let transcript = ([words.map(\.text).joined(separator: " ")] + unalignedText)
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            let fm = FileManager.default
            let audioDirectory = audioURL.deletingLastPathComponent()
            try fm.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
            let trackArchive = audioDirectory.appendingPathComponent("\(id.uuidString).tracks", isDirectory: true)
            do {
                try fm.createDirectory(at: trackArchive, withIntermediateDirectories: false)
                for track in tracks {
                    try fm.copyItem(at: track, to: trackArchive.appendingPathComponent(track.lastPathComponent))
                }
                try fm.copyItem(at: mixedURL, to: audioURL)
                if !words.isEmpty {
                    let timing = TimingFilePayload(words: words, duration: recording.duration,
                                                   schemaVersion: lastSpeaker > 0 ? 2 : nil)
                    try JSONEncoder().encode(timing).write(to: timingsURL, options: .atomic)
                }
            } catch {
                try? fm.removeItem(at: trackArchive)
                try? fm.removeItem(at: audioURL)
                try? fm.removeItem(at: timingsURL)
                throw error
            }
            return (transcript, missingLabels)
        }.value
        let date = DateFormatter()
        date.dateFormat = "dd.MM.yyyy, HH:mm"
        let text = processed.0.isEmpty ? String(localized: "Речь не распознана. Аудио встречи сохранено.") : processed.0
        history.insert(TranscriptionItem(id: id, date: date.string(from: Date()), text: TextFormatter.formatIntoParagraphs(text),
                                         duration: String(localized: "\(Int(recording.duration.rounded())) сек"), isUnread: true), at: 0)
        guard flushHistorySave() else { throw MeetingCaptureError.cannotWrite }
        try? FileManager.default.removeItem(at: recording.directory)
        NotificationCenter.default.post(name: NSNotification.Name("AutoSelectNote"), object: id)
        return processed.1 || recording.incomplete
    }

    private func mixMeetingTracks(_ tracks: [URL], to url: URL) throws {
        guard !tracks.isEmpty else { throw MeetingCaptureError.noAudio }
        if tracks.count == 1 {
            try FileManager.default.copyItem(at: tracks[0], to: url)
            return
        }
        let inputs = try tracks.map { try AVAudioFile(forReading: $0) }
        let format = inputs[0].processingFormat
        let output = try AVAudioFile(forWriting: url, settings: format.settings)
        let capacity: AVAudioFrameCount = 8_192
        let buffers = inputs.compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) }
        guard buffers.count == inputs.count,
              let mixed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let samples = mixed.floatChannelData?[0] else { throw MeetingCaptureError.cannotWrite }
        while true {
            for (input, buffer) in zip(inputs, buffers) {
                buffer.frameLength = 0
                if input.framePosition < input.length { try input.read(into: buffer) }
            }
            let frames = buffers.map(\.frameLength).max() ?? 0
            if frames == 0 { break }
            samples.update(repeating: 0, count: Int(frames))
            for buffer in buffers {
                guard let source = buffer.floatChannelData?[0] else { continue }
                for index in 0..<Int(buffer.frameLength) { samples[index] += source[index] }
            }
            for index in 0..<Int(frames) { samples[index] = max(-1, min(1, samples[index])) }
            mixed.frameLength = frames
            try output.write(from: mixed)
        }
    }
    
    @MainActor private(set) lazy var recordingState = RecordingState()
    @MainActor var isRecording: Bool { recordingState.phase == .recording }

    let playback = PlaybackState()
    var playingItemId: UUID? {
        get { playback.playingItemId }
        set { playback.playingItemId = newValue }
    }
    var playheadTime: Double {
        get { playback.playheadTime }
        set { playback.playheadTime = newValue }
    }
    var isPlayerPlaying: Bool {
        get { playback.isPlayerPlaying }
        set { playback.isPlayerPlaying = newValue }
    }
    
    private var audioPlayer: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var preloadedPlayerId: UUID?

    private var meterSamples: [Float] = Array(repeating: 0.15, count: 18)

    var soundEnabled: Bool {
        get { AudioPreferencesStore.shared.soundEnabled }
        set { AudioPreferencesStore.shared.soundEnabled = newValue }
    }
    var muteSystemAudioWhileRecording: Bool {
        get { AudioPreferencesStore.shared.muteSystemAudioWhileRecording }
        set { AudioPreferencesStore.shared.muteSystemAudioWhileRecording = newValue }
    }
    var autoPasteEnabled: Bool {
        get { AudioPreferencesStore.shared.autoPasteEnabled }
        set { AudioPreferencesStore.shared.autoPasteEnabled = newValue }
    }
    var analyticsEnabled: Bool {
        get { AudioPreferencesStore.shared.analyticsEnabled }
        set { AudioPreferencesStore.shared.analyticsEnabled = newValue }
    }
    var launchAtLoginEnabled: Bool {
        get { AudioPreferencesStore.shared.launchAtLoginEnabled }
        set { AudioPreferencesStore.shared.launchAtLoginEnabled = newValue }
    }
    var autoOpenNoteEnabled: Bool {
        get { AudioPreferencesStore.shared.autoOpenNoteEnabled }
        set { AudioPreferencesStore.shared.autoOpenNoteEnabled = newValue }
    }
    
    @Published var history: [TranscriptionItem] = [] {
        didSet {
            guard !isLoadingHistory else { return }
            saveHistory()
            DashboardStatsStore.shared.refresh(history: history)
        }
    }
    
    private var isLoadingHistory = false
    
    private let tempAudioURL = FileManager.default.temporaryDirectory.appendingPathComponent("temp_record.wav")
    
    override init() {
        super.init()
        _ = AudioPreferencesStore.shared

        loadHistory()
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.recordingState.phase == .starting || self.recordingState.phase == .recording,
                      let device = note.object as? AVCaptureDevice,
                      device.uniqueID == self.currentDeviceUID else { return }
                AppLogger.shared.warn("Recording", "Микрофон отключён во время записи — запись отменена", details: device.localizedName)
                Telemetry.shared.event("mic_disconnected_mid_recording", ["device_uid": device.uniqueID])
                self.cancelRecording()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard self != nil else { return }
            let launchCount = UserDefaults.standard.integer(forKey: "launch_count") + 1
            UserDefaults.standard.set(launchCount, forKey: "launch_count")
            Telemetry.shared.event("app_launch", [
                "launch_count": launchCount,
                "mic_granted": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                "accessibility_granted": PermissionManager.shared.isAccessibilityGranted,
                "model_id": ModelStore.shared.activeModelID
            ])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self else { return }
            DashboardStatsStore.shared.refresh(history: self.history)
        }
    }
    
    @MainActor
    func handleDictationHotKey(ai: Bool, released: Bool) {
        let manager = NativeHotKeyManager.shared
        if recordingState.phase != .idle {
            guard ai == (dictationAIRequest != nil) else { return }
            if released {
                if manager.mode == .pushToTalk { stopRecording() }
            } else if manager.mode == .toggle {
                if recordingState.phase == .starting { cancelRecording() }
                else if recordingState.phase == .recording { stopRecording() }
            }
            return
        }
        guard !released else { return }
        var request: DictationAIRequest?
        if ai {
            let store = AIProviderStore.shared
            store.refreshAppleLocalStatus()
            guard store.isConfigured else {
                OverlayPanelPresenter.showWarning(message: String(localized: "Настройте ИИ и подключите аккаунт в настройках"))
                SoundEffect.playWarning()
                return
            }
            let id = UserDefaults.standard.string(forKey: "ai.dictationPromptID") ?? "dictationPrompt"
            guard let template = PromptStore.shared.templates.first(where: { $0.id == id }),
                  !template.system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                OverlayPanelPresenter.showWarning(message: String(localized: "Выберите промпт для ⌥⇧Space в настройках"))
                return
            }
            request = DictationAIRequest(template: template, config: store.config)
        }
        startRecording(pushToTalk: manager.mode == .pushToTalk, aiRequest: request)
    }

    @MainActor
    func toggleRecording() {
        switch recordingState.phase {
        case .idle: startRecording()
        case .starting: cancelRecording()
        case .recording: stopRecording()
        case .stopping, .processing: SoundEffect.playCancel()
        }
    }

    @MainActor
    func cancelRecording() {
        switch recordingState.phase {
        case .starting:
            removeEscMonitor()
            // При запросе разрешения можно сразу начать заново. Если сессия уже
            // создаётся, задаче запуска нужно дождаться её и закрыть до нового старта.
            if currentDeviceUID == nil {
                startupTask?.cancel()
                startupTask = nil
                recordingState.phase = .idle
            } else {
                recordingState.phase = .stopping
            }
            SoundEffect.playCancel()
        case .recording:
            finishRecording(cancelled: true)
        default: break
        }
    }

    @MainActor
    func startRecording(pushToTalk: Bool = false, aiRequest: DictationAIRequest? = nil) {
        guard !AppActivity.shared.terminating, !SplashGate.shared.isActive, recordingState.phase == .idle else { return }
        dictationAIRequest = aiRequest
        recordingState.phase = .starting

        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.cancelRecording() }
        }
        // Глобальный монитор не видит события, пока фокус у самого Голосок —
        // для этого случая добавляем локальный монитор.
        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.cancelRecording() }
            return event
        }

        startupTask = Task { @MainActor [self] in
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    startupTask = nil
                    if recordingState.phase != .recording {
                        removeEscMonitor()
                        currentDeviceUID = nil
                        recordingState.phase = .idle
                    }
                }
            }

            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined:
                guard await AVCaptureDevice.requestAccess(for: .audio), !Task.isCancelled else { return }
            case .authorized: break
            case .denied, .restricted: return
            @unknown default: return
            }

            let hotKey = NativeHotKeyManager.shared
            guard !pushToTalk || (hotKey.mode == .pushToTalk && (aiRequest == nil ? hotKey.isPressed : hotKey.isAIPressed)) else { return }
            guard let device = MicrophoneStore.shared.resolveDevice() else {
                AppLogger.shared.warn("Recording", "Нет доступного микрофона для записи")
                return
            }

            currentDeviceUID = device.uniqueID
            do {
                try await startCaptureSession(deviceUID: device.uniqueID)
            } catch {
                AppLogger.shared.error("Recording", "Не удалось запустить захват аудио", details: String(describing: error))
                return
            }
            guard recordingState.phase == .starting,
                  !pushToTalk || (hotKey.mode == .pushToTalk && (aiRequest == nil ? hotKey.isPressed : hotKey.isAIPressed)) else {
                await teardownCaptureSession()
                return
            }

            startTime = Date()
            startLiveTranscriberIfNeeded()
            SoundEffect.playStart()
            SystemAudioMuter.shared.duck()
            recordingState.phase = .recording
            AppLogger.shared.info("Recording", "Запись началась", details: "микрофон: \(device.localizedName), режим: \(pushToTalk ? "рация" : "переключатель")")
            OverlayPanelPresenter.showRecording(ai: aiRequest != nil)
            let meteringTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMetering() }
            }
            RunLoop.main.add(meteringTimer, forMode: .common)
            timer = meteringTimer
        }
    }

    private func startCaptureSession(deviceUID: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try self.startSessionOnQueue(deviceUID: deviceUID)
                    continuation.resume()
                } catch {
                    self.stopSessionOnQueue()
                    try? FileManager.default.removeItem(at: self.tempAudioURL)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startSessionOnQueue(deviceUID: String) throws {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        if captureSession != nil { stopSessionOnQueue() }
        if FileManager.default.fileExists(atPath: tempAudioURL.path) {
            try FileManager.default.removeItem(at: tempAudioURL)
        }
        guard let device = AVCaptureDevice(uniqueID: deviceUID), device.isConnected else {
            throw NSError(domain: "Golosok", code: 3, userInfo: [NSLocalizedDescriptionKey: "Microphone disconnected"])
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NSError(domain: "Golosok", code: 1, userInfo: [NSLocalizedDescriptionKey: "canAddInput failed"])
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        guard session.canAddOutput(output) else {
            throw NSError(domain: "Golosok", code: 2, userInfo: [NSLocalizedDescriptionKey: "canAddOutput failed"])
        }
        session.addOutput(output)

        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        try captureQueue.sync {
            audioOutputFile = try AVAudioFile(forWriting: tempAudioURL, settings: targetFormat.settings)
            audioConverter = nil
            capturedFrames = 0
            captureErrors = 0
        }
        output.setSampleBufferDelegate(self, queue: captureQueue)
        captureSession = session
        session.startRunning()
        guard session.isRunning, device.isConnected else {
            throw NSError(domain: "Golosok", code: 4, userInfo: [NSLocalizedDescriptionKey: "Capture session failed to start"])
        }
    }

    private func teardownCaptureSession() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                self.stopSessionOnQueue()
                continuation.resume()
            }
        }
    }

    private func stopSessionOnQueue() {
        dispatchPrecondition(condition: .onQueue(sessionQueue))
        captureSession?.stopRunning()
        for case let output as AVCaptureAudioDataOutput in captureSession?.outputs ?? [] {
            output.setSampleBufferDelegate(nil, queue: nil)
        }
        // Drain: дожидаемся блоков captureOutput, уже стоящих в очереди,
        // чтобы хвост записи дописался в файл до его освобождения.
        captureQueue.sync {
            AppLogger.shared.info("Recording", "Аудиоданные захвачены", details: "семплов: \(capturedFrames), ошибок: \(captureErrors)")
            audioConverter = nil
            audioOutputFile = nil
        }
        captureSession = nil
    }

    @MainActor
    func stopRecording() {
        if recordingState.phase == .starting {
            cancelRecording()
            return
        }
        guard recordingState.phase == .recording else { return }
        finishRecording(cancelled: false)
    }

    @MainActor
    private func finishRecording(cancelled: Bool) {
        recordingState.phase = .stopping
        removeEscMonitor()
        timer?.invalidate()
        timer = nil
        currentDeviceUID = nil
        let durationSec = Date().timeIntervalSince(startTime ?? Date())
        startTime = nil
        pasteTarget = cancelled ? nil : NSWorkspace.shared.frontmostApplication
        // Живой движок гасим сразу: он не должен отнимать процессор у итогового прохода.
        stopLiveTranscriber(flush: !cancelled)
        if cancelled { OverlayPanelPresenter.hide() }
        else { OverlayPanelPresenter.showTranscribing() }

        Task { @MainActor in
            await teardownCaptureSession()
            SystemAudioMuter.shared.restore()
            if cancelled {
                SoundEffect.playCancel()
                recordingState.phase = .idle
                return
            }

            SoundEffect.playStop()
            AppLogger.shared.info("Recording", "Запись остановлена", details: String(format: "длительность %.1f с, цель вставки: %@", durationSec, pasteTarget?.localizedName ?? "?"))
            recordingState.phase = .processing
            let aiRequest = dictationAIRequest
            Task.detached(priority: .utility) {
                await self.processLongFileInChunks(fileURL: self.tempAudioURL, isFileImport: false, audioDurationSec: durationSec, aiRequest: aiRequest)
            }
        }
    }

    private func startLiveTranscriberIfNeeded() {
        stopLiveTranscriber(flush: false)
        let live = LiveTranscriptSettings.shared.isActive ? LiveTranscriber.make() : nil
        liveLock.lock()
        liveTranscriber = live
        liveProducedWords = false
        liveLock.unlock()
        live?.start()
    }

    private func stopLiveTranscriber(flush: Bool) {
        liveLock.lock()
        let live = liveTranscriber
        liveTranscriber = nil
        liveLock.unlock()
        guard let live else { return }
        live.stop(flush: flush)
        if flush && live.producedWords {
            liveLock.lock()
            liveProducedWords = true
            liveLock.unlock()
        }
    }

    private func removeEscMonitor() {
        if let monitor = escMonitor {
            NSEvent.removeMonitor(monitor)
            escMonitor = nil
        }
        if let monitor = escLocalMonitor {
            NSEvent.removeMonitor(monitor)
            escLocalMonitor = nil
        }
    }

    @MainActor
    private func updateMetering() {
        guard isRecording else { return }

        meterLock.lock()
        let squareSum = meterSquareSum
        let sampleCount = meterSampleCount
        meterSquareSum = 0
        meterSampleCount = 0
        meterLock.unlock()

        let elapsed = Int(Date().timeIntervalSince(startTime ?? Date()))
        let rms = sampleCount > 0 ? sqrt(squareSum / Double(sampleCount)) : 0
        let power = 20.0 * log10(max(rms, 0.00001))
        let level = max(0.15, min(1.0, (power + 40.0) / 35.0))
        let time = CACurrentMediaTime()

        var newSamples: [Float] = []
        newSamples.reserveCapacity(meterSamples.count)
        for index in meterSamples.indices {
            let shape = 0.76 + (0.24 * sin((time * 6.8) + Double(index) * 0.52))
            let target = max(0.15, min(1.0, Double(level) * shape))
            newSamples.append((meterSamples[index] * 0.35) + Float(target * 0.65))
        }
        meterSamples = newSamples

        OverlayPanelPresenter.updateRecording(elapsedSeconds: elapsed, samples: newSamples)
    }

    @MainActor
    func importAndTranscribeFile() {
        guard !AppActivity.shared.terminating, recordingState.phase == .idle else {
            SoundEffect.playCancel()
            return
        }
        
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        let webmType = UTType(filenameExtension: "webm") ?? .movie
        let mkvType = UTType(filenameExtension: "mkv") ?? .movie
        let oggType = UTType(filenameExtension: "ogg") ?? .audio
        panel.allowedContentTypes = [.audio, .movie, .mp3, .mpeg4Audio, .wav, webmType, mkvType, oggType]
        
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            importFiles(panel.urls)
        }
    }
    
    @MainActor
    func importFiles(_ urls: [URL]) {
        guard !AppActivity.shared.terminating, recordingState.phase == .idle else {
            SoundEffect.playCancel()
            return
        }
        let media = urls.filter { Self.isMediaURL($0) }
        guard !media.isEmpty else { return }
        let options = NSAlert()
        options.messageText = String(localized: "Расшифровать файл")
        let available = FileDiarization.isAvailable
        options.informativeText = available
            ? String(localized: "Разбивка по участникам подписывает, кто произнёс каждую реплику. При первой обработке Голосок может скачать модель. Ход работы виден в Островке.")
            : String(localized: "Разделение по участникам доступно в macOS 15 и новее при наличии движка.")
        if available {
            options.addButton(withTitle: String(localized: "Расшифровать по участникам"))
            options.accessoryView = Self.speakerCountPicker()
        }
        options.addButton(withTitle: String(localized: "Расшифровать без разделения"))
        options.addButton(withTitle: String(localized: "Отмена")).keyEquivalent = "\u{1b}"
        let choice = options.runModal()
        guard choice == .alertFirstButtonReturn || (available && choice == .alertSecondButtonReturn),
              !AppActivity.shared.terminating, recordingState.phase == .idle else { return }
        recordingState.phase = .processing
        queueFailures = []
        queueDiarizationFailures = 0
        let speakerCount = (options.accessoryView as? NSPopUpButton).flatMap(Self.selectedSpeakerCount)
        processNextInQueue(media, index: 0, diarize: available && choice == .alertFirstButtonReturn,
                           speakerCount: speakerCount)
    }

    @MainActor
    static func speakerCountPicker() -> NSPopUpButton {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 28), pullsDown: false)
        picker.addItems(withTitles: [String(localized: "Число участников: автоматически"),
                                     String(localized: "2 участника"), String(localized: "3 участника"),
                                     String(localized: "4 участника")])
        return picker
    }

    @MainActor
    static func selectedSpeakerCount(_ picker: NSPopUpButton) -> Int? {
        picker.indexOfSelectedItem == 0 ? nil : picker.indexOfSelectedItem + 1
    }

    @MainActor
    private func processNextInQueue(_ urls: [URL], index: Int, diarize: Bool, speakerCount: Int?) {
        recordingState.diarizationStage = nil
        guard index < urls.count else {
            recordingState.phase = .idle
            presentQueueResult(total: urls.count)
            return
        }
        let url = urls[index]
        let context = OverlayFileContext(name: url.lastPathComponent, index: index + 1, total: urls.count)
        var preparing = context
        preparing.isPreparingAudio = true
        OverlayPanelPresenter.showProcessing(progress: Double(index) / Double(urls.count), file: preparing)
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.processLongFileInChunks(fileURL: url, isFileImport: true, audioDurationSec: 0,
                                               fileContext: context, diarize: diarize,
                                               speakerCount: speakerCount) { failure, diarizationFailed in
                DispatchQueue.main.async {
                    if let failure { self.queueFailures.append((name: url.lastPathComponent, reason: failure)) }
                    if diarizationFailed { self.queueDiarizationFailures += 1 }
                    self.processNextInQueue(urls, index: index + 1, diarize: diarize, speakerCount: speakerCount)
                }
            }
        }
    }

    /// Единый итог по очереди: раньше таймер скрытия от последнего файла (0,8 с) перезаписывал
    /// предупреждение, и ошибка мигала секунду. Теперь итог показывается один раз и держится дольше.
    private func presentQueueResult(total: Int) {
        guard let first = queueFailures.first else {
            if queueDiarizationFailures > 0 {
                OverlayPanelPresenter.showWarning(
                    message: String(localized: "Текст сохранён без разделения по участникам"),
                    detail: String(localized: "Файлов без разметки: \(queueDiarizationFailures) из \(total)"))
                return
            }
            OverlayPanelPresenter.showSuccess(file: OverlayFileContext(name: "", index: total, total: total))
            SoundEffect.playSuccess()
            OverlayPanelPresenter.scheduleHide(after: OverlayTiming.fileSuccessHold)
            return
        }
        let context = OverlayFileContext(name: first.name, index: total, total: total)
        if total == 1 {
            OverlayPanelPresenter.showWarning(message: first.reason, detail: first.name, file: context)
        } else {
            let more = queueFailures.count > 1 ? " +\(queueFailures.count - 1)" : ""
            OverlayPanelPresenter.showWarning(
                message: String(localized: "Не распознано: \(queueFailures.count) из \(total)"),
                detail: first.name + more,
                file: context)
        }
    }
    
    private static func isMediaURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let mediaExts: Set<String> = ["mp3", "m4a", "wav", "aiff", "aif", "aac", "flac", "ogg", "opus", "mp4", "mov", "m4v", "webm", "mkv", "avi"]
        if mediaExts.contains(ext) { return true }
        if let values = try? url.resourceValues(forKeys: [.contentTypeKey]), let ut = values.contentType {
            return ut.conforms(to: .audio) || ut.conforms(to: .movie)
        }
        return false
    }
    
    private func processLongFileInChunks(fileURL: URL, isFileImport: Bool, audioDurationSec: Double,
                                         aiRequest: DictationAIRequest? = nil,
                                         fileContext: OverlayFileContext? = nil,
                                         diarize: Bool = false,
                                         speakerCount: Int? = nil,
                                         completion: ((String?, Bool) -> Void)? = nil) async {
        let processStartTime = Date()
        let tempWavURL = FileManager.default.temporaryDirectory.appendingPathComponent("golosok-import-\(UUID().uuidString).wav")
        let sourceURL = isFileImport ? tempWavURL : fileURL
        
        /// `failure` — причина неудачи (только импорт файла); nil — успех.
        func finish(failure: String? = nil, diarizationFailed: Bool = false) {
            if isFileImport { try? FileManager.default.removeItem(at: tempWavURL) }
            if let completion {
                completion(failure, diarizationFailed)
            } else {
                DispatchQueue.main.async { self.recordingState.phase = .idle }
            }
        }
        
        /// Импорт: причину покажет очередь одним итогом после последнего файла.
        /// Диктовка: предупреждение сразу.
        func fail(_ reason: String) {
            if isFileImport {
                finish(failure: reason)
            } else {
                OverlayPanelPresenter.showWarning(message: reason)
                finish()
            }
        }
        
        if isFileImport {
            var conversionSuccess = false
            conversionSuccess = await convertMediaTo16kHzWav(inputURL: fileURL, outputURL: tempWavURL)
            if !conversionSuccess { conversionSuccess = convertWithFFmpeg(inputURL: fileURL, outputURL: tempWavURL) }
            if !conversionSuccess { conversionSuccess = convertAudioTo16kHzWav(inputURL: fileURL, outputURL: tempWavURL) }
            
            if !conversionSuccess {
                fail(String(localized: "Не удалось извлечь аудио"))
                return
            }
        }

        guard let inputFile = try? AVAudioFile(forReading: sourceURL) else {
            fail(String(localized: "Ошибка чтения файла"))
            return
        }
        
        let totalFrames = inputFile.length
        let sampleRate = inputFile.processingFormat.sampleRate
        let realAudioSecs = Double(totalFrames) / sampleRate
        if !isFileImport && realAudioSecs < 0.02 {
            AppLogger.shared.error("Recording", "Микрофон не передал достаточно аудиоданных", details: "WAV: \(totalFrames) семплов, таймер: \(String(format: "%.1f", audioDurationSec)) с")
            fail(String(localized: "Не удалось записать звук с микрофона"))
            return
        }
        
        let durationFormatted: String
        if realAudioSecs >= 60.0 { durationFormatted = String(format: String(localized: "%.0f мин"), realAudioSecs / 60.0) }
        else { durationFormatted = String(format: String(localized: "%.0f сек"), realAudioSecs.rounded()) }
        
        if let fileContext {
            OverlayPanelPresenter.showProcessing(progress: Double(fileContext.index - 1) / Double(fileContext.total),
                                                 file: fileContext)
        }

        let activeModel = ModelStore.shared.model(named: ModelStore.shared.activeModelID)
        let isWhisper = activeModel.map { !$0.isBundled } ?? false

        var accumulatedText: [String] = []
        var accumulatedWords: [TimedWord] = []

        // Для диктовки прогоняем GigaAM целиком (прогресс-бар не нужен и выше качество на стыках),
        // а при импорте файла оставляем чанкование для плавного прогресса в островке.
        if isWhisper || (!isFileImport && activeModel?.isBundled == true) {
            if isFileImport {
                let context = fileContext ?? OverlayFileContext(name: fileURL.lastPathComponent, index: 1, total: 1)
                let overall = Double(context.index - 1) / Double(context.total)
                OverlayPanelPresenter.showProcessing(progress: overall, file: context)
            }
            let fullTempURL = FileManager.default.temporaryDirectory.appendingPathComponent("temp_asr_full_\(UUID().uuidString).wav")
            let needsConvert = inputFile.processingFormat.sampleRate != 16000 || inputFile.processingFormat.channelCount != 1
            let targetURL: URL
            if needsConvert {
                let ok = convertAudioTo16kHzWav(inputURL: sourceURL, outputURL: fullTempURL)
                targetURL = ok ? fullTempURL : sourceURL
            } else {
                targetURL = sourceURL
            }
            let result = runCLIOnWav(wavURL: targetURL, onProgress: (isFileImport && isWhisper) ? { p in
                let context = fileContext ?? OverlayFileContext(name: fileURL.lastPathComponent, index: 1, total: 1)
                let overall = (Double(context.index - 1) + p) / Double(context.total)
                OverlayPanelPresenter.showProcessing(progress: overall, file: context)
            } : nil)
            if needsConvert { try? FileManager.default.removeItem(at: fullTempURL) }
            if !result.text.isEmpty && result.text != String(localized: "Речь не распознана") {
                accumulatedText.append(result.text)
            }
            accumulatedWords = result.words
            if isFileImport {
                let context = fileContext ?? OverlayFileContext(name: fileURL.lastPathComponent, index: 1, total: 1)
                let overall = Double(context.index) / Double(context.total)
                OverlayPanelPresenter.showProcessing(progress: overall, file: context)
            }
        } else {
            let maxChunkSeconds: Double = 25.0
            let minChunkSeconds: Double = 20.0
            let maxFramesPerChunk = AVAudioFramePosition(maxChunkSeconds * sampleRate)
            let minFramesPerChunk = AVAudioFramePosition(minChunkSeconds * sampleRate)
            let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

            var startFrame: AVAudioFramePosition = 0
            var chunkIndex = 0
            while startFrame < totalFrames {
                autoreleasepool {
                    let remaining = totalFrames - startFrame
                    let endFrame: AVAudioFramePosition
                    if remaining <= maxFramesPerChunk {
                        endFrame = totalFrames
                    } else {
                        // Режем по самой тихой паузе в окне 20–25 с, но строго не длиннее 25 с.
                        let searchStart = startFrame + minFramesPerChunk
                        let searchEnd = startFrame + maxFramesPerChunk
                        endFrame = findQuietestSplitFrame(in: inputFile, from: searchStart, to: searchEnd, sampleRate: sampleRate)
                    }
                    let frameCountToRead = AVAudioFrameCount(max(1, endFrame - startFrame))

                    inputFile.framePosition = startFrame
                    guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: inputFile.processingFormat, frameCapacity: frameCountToRead) else {
                        startFrame = endFrame
                        chunkIndex += 1
                        return
                    }
                    try? inputFile.read(into: pcmBuffer, frameCount: frameCountToRead)

                    let chunkWavURL = FileManager.default.temporaryDirectory.appendingPathComponent("temp_chunk_\(chunkIndex).wav")
                    if writeBufferToWav(buffer: pcmBuffer, targetFormat: targetFormat, outputURL: chunkWavURL) {
                        let chunkResult = runCLIOnWav(wavURL: chunkWavURL)
                        let chunkText = chunkResult.text
                        if !chunkText.isEmpty && chunkText != String(localized: "Речь не распознана") { accumulatedText.append(chunkText) }
                        let chunkStart = Double(startFrame) / sampleRate
                        for word in chunkResult.words {
                            accumulatedWords.append(TimedWord(text: word.text, start: word.start + chunkStart, end: word.end + chunkStart))
                        }
                        try? FileManager.default.removeItem(at: chunkWavURL)
                    }

                    if isFileImport {
                        // Общий прогресс по всей очереди: кольцо идёт плавно через все файлы.
                        let fileProgress = Double(endFrame) / Double(max(1, totalFrames))
                        let context = fileContext ?? OverlayFileContext(name: fileURL.lastPathComponent, index: 1, total: 1)
                        let overall = (Double(context.index - 1) + fileProgress) / Double(context.total)
                        OverlayPanelPresenter.showProcessing(progress: overall, file: context)
                    }
                    startFrame = endFrame
                    chunkIndex += 1
                }
            }
        }
        
        let rawText = accumulatedText.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let prettyFormattedText = TextFormatter.formatIntoParagraphs(rawText)
        var outputText = prettyFormattedText
        var aiFailure: String?
        if let aiRequest, !prettyFormattedText.isEmpty {
            await MainActor.run {
                OverlayPanelPresenter.showAIProcessing()
                AppLogger.shared.info("AI", "Обработка диктовки", details: "промпт: \(aiRequest.template.id)")
            }
            let result: Result<String, AIError> = await withCheckedContinuation { continuation in
                AIService.shared.chat(messages: aiRequest.template.messages(for: prettyFormattedText), using: aiRequest.config) {
                    continuation.resume(returning: $0)
                }
            }
            switch result {
            case .success(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { aiFailure = AIError.emptyResponse.localizedDescription }
                else { outputText = trimmed }
            case .failure(let error): aiFailure = error.localizedDescription
            }
        }
        let finalText = outputText
        let aiWarning = aiFailure
        var diarizationFailed = false
        if diarize, !finalText.isEmpty {
            diarizationFailed = true
            if !accumulatedWords.isEmpty {
                do {
                    let intervals = try FileDiarization.intervals(
                        for: sourceURL, duration: realAudioSecs, speakerCount: speakerCount,
                        onStage: { stage in
                            if let fileContext { Self.showDiarizationStage(stage, file: fileContext) }
                        }, onDownload: OverlayPanelPresenter.updateModelDownload)
                    let normalized = Self.normalizedWords(accumulatedWords, duration: realAudioSecs)
                    accumulatedWords = FileDiarization.assignSpeakers(to: normalized, intervals: intervals)
                    diarizationFailed = !accumulatedWords.contains { $0.speaker != nil }
                } catch {
                    AppLogger.shared.warn("Recognition", "Не удалось разделить участников")
                }
            }
        }
        let noteWords = accumulatedWords
        let speakerWarning = diarizationFailed
        let processingTimeSecs = Date().timeIntervalSince(processStartTime)
        let calculatedSpeedup = max(1.0, realAudioSecs / max(0.1, processingTimeSecs))
        let noSpeechReason: String? = prettyFormattedText.isEmpty ? String(localized: "Речь не распознана") : nil
        
        DispatchQueue.main.async {
            if let noSpeechReason {
                AppLogger.shared.warn("Recognition", "Речь не распознана", details: String(format: "аудио %.1f с", realAudioSecs))
                Telemetry.shared.event("dictation_failed", ["audio_duration_sec": realAudioSecs])
                if !isFileImport { OverlayPanelPresenter.showWarning(message: noSpeechReason) }
            } else {
                let formatter = DateFormatter()
                formatter.dateFormat = "dd.MM.yyyy, HH:mm"
                let dateStr = formatter.string(from: Date())

                let newItem = TranscriptionItem(id: UUID(), date: dateStr, text: finalText, duration: durationFormatted, speedup: calculatedSpeedup, isUnread: true,
                                                sourceText: aiRequest == nil ? nil : prettyFormattedText, aiPromptID: aiRequest?.template.id)

                self.saveAudioForNote(id: newItem.id, sourceURL: sourceURL)
                if !noteWords.isEmpty && (aiRequest == nil || aiWarning != nil) {
                    self.saveTimingsForNote(id: newItem.id, words: noteWords, duration: realAudioSecs)
                }
                self.history.insert(newItem, at: 0)

                NotificationCenter.default.post(name: NSNotification.Name("AutoSelectNote"), object: newItem.id)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(finalText, forType: .string)

                // Импорт: итог и звук показывает очередь после последнего файла (presentQueueResult).
                if !isFileImport {
                    self.liveLock.lock()
                    let hadLivePreview = self.liveProducedWords
                    self.liveLock.unlock()
                    if let aiWarning {
                        AppLogger.shared.warn("AI", "Обработка диктовки не удалась", details: aiWarning)
                        OverlayPanelPresenter.showWarning(message: aiWarning, detail: String(localized: "Исходный текст сохранён и скопирован"))
                    } else {
                        OverlayPanelPresenter.showSuccess(characters: finalText.count)
                    }
                    if self.autoPasteEnabled {
                        self.pasteToActiveApp()
                        if aiWarning == nil {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { SoundEffect.playSuccess() }
                        }
                    } else if aiWarning == nil {
                        SoundEffect.playSuccess()
                    }
                    OverlayPanelPresenter.scheduleHide(
                        after: aiWarning != nil ? 6 : (hadLivePreview ? OverlayTiming.dictationLiveSuccessHold : OverlayTiming.dictationSuccessHold))
                }
            }

            self.sendTelemetry(eventType: isFileImport ? "file_import" : "dictation", audioDurationSec: realAudioSecs, characterCount: rawText.count, speedup: calculatedSpeedup)
            finish(failure: isFileImport ? noSpeechReason : nil, diarizationFailed: speakerWarning)
        }
    }
    
    func markAsRead(id: UUID) {
        if let idx = history.firstIndex(where: { $0.id == id }) {
            if history[idx].isUnread == true { history[idx].isUnread = false }
        }
    }

    func appendTextToNote(id: UUID, text: String) {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        let item = history[idx]
        let current = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let newText = current.isEmpty ? text : current + "\n\n----------------\n\n" + text
        history[idx] = TranscriptionItem(id: item.id, date: item.date, text: newText, duration: item.duration, speedup: item.speedup, isUnread: item.isUnread, sourceText: item.sourceText, aiPromptID: item.aiPromptID)
    }

    func replaceNoteText(id: UUID, text: String) {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        let item = history[idx]
        history[idx] = TranscriptionItem(id: item.id, date: item.date, text: text, duration: item.duration, speedup: item.speedup, isUnread: item.isUnread, sourceText: item.sourceText, aiPromptID: item.aiPromptID)
    }

    func replaceRangeInNote(id: UUID, range: NSRange, newText: String) {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return }
        let item = history[idx]
        let nsText = item.text as NSString
        guard range.location != NSNotFound, range.location + range.length <= nsText.length else { return }
        let result = nsText.replacingCharacters(in: range, with: newText)
        history[idx] = TranscriptionItem(id: item.id, date: item.date, text: result, duration: item.duration, speedup: item.speedup, isUnread: item.isUnread, sourceText: item.sourceText, aiPromptID: item.aiPromptID)
    }

    @discardableResult
    func addNote(text: String) -> UUID {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy, HH:mm"
        let dateStr = formatter.string(from: Date())
        let item = TranscriptionItem(id: UUID(), date: dateStr, text: text, duration: "—", speedup: nil, isUnread: false)
        history.insert(item, at: 0)
        return item.id
    }

    private func convertWithFFmpeg(inputURL: URL, outputURL: URL) -> Bool {
        let bundledFFmpeg = Bundle.main.path(forResource: "ffmpeg", ofType: nil)
        var ffmpegPaths: [String] = []
        if let bundledFFmpeg { ffmpegPaths.append(bundledFFmpeg) }
        ffmpegPaths.append(contentsOf: ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"])
        guard let ffmpegPath = ffmpegPaths.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            AppLogger.shared.warn("Import", "ffmpeg не найден (встроенный или системный)", details: inputURL.lastPathComponent)
            return false
        }
        do {
            if FileManager.default.fileExists(atPath: outputURL.path) { try FileManager.default.removeItem(at: outputURL) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ffmpegPath)
            process.arguments = ["-i", inputURL.path, "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_f32le", outputURL.path, "-y"]
            try process.run()
            process.waitUntilExit()
            let ok = process.terminationStatus == 0 && FileManager.default.fileExists(atPath: outputURL.path)
            if ok {
                AppLogger.shared.info("Import", "Конвертация аудио выполнена", details: "ffmpeg: \(ffmpegPath)")
            } else {
                AppLogger.shared.warn("Import", "ffmpeg не смог конвертировать файл", details: "\(inputURL.lastPathComponent), exit \(process.terminationStatus)")
            }
            return ok
        } catch { return false }
    }

    private func convertMediaTo16kHzWav(inputURL: URL, outputURL: URL) async -> Bool {
        let asset = AVURLAsset(url: inputURL)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return false }
        do {
            let reader = try AVAssetReader(asset: asset)
            let outputSettings: [String: Any] = [ AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000.0, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: true ]
            let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
            reader.add(readerOutput)
            let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            if FileManager.default.fileExists(atPath: outputURL.path) { try FileManager.default.removeItem(at: outputURL) }
            let outputFile = try AVAudioFile(forWriting: outputURL, settings: targetFormat.settings)
            reader.startReading()
            while reader.status == .reading {
                autoreleasepool {
                    if let sampleBuffer = readerOutput.copyNextSampleBuffer(), let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                        var length: Int = 0
                        var dataPointer: UnsafeMutablePointer<Int8>?
                        CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer)
                        if let ptr = dataPointer, length > 0 {
                            let frameCount = AVAudioFrameCount(length / 4)
                            if let pcmBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCount) {
                                pcmBuffer.frameLength = frameCount
                                memcpy(pcmBuffer.floatChannelData?[0], ptr, length)
                                try? outputFile.write(from: pcmBuffer)
                            }
                        }
                    }
                }
            }
            return reader.status == .completed
        } catch { return false }
    }

    private func convertAudioTo16kHzWav(inputURL: URL, outputURL: URL) -> Bool {
        guard let inputFile = try? AVAudioFile(forReading: inputURL) else { return false }
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        do {
            if FileManager.default.fileExists(atPath: outputURL.path) { try FileManager.default.removeItem(at: outputURL) }
            let outputFile = try AVAudioFile(forWriting: outputURL, settings: targetFormat.settings)
            guard let converter = AVAudioConverter(from: inputFile.processingFormat, to: targetFormat) else { return false }
            let bufferSize: AVAudioFrameCount = 8192
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFile.processingFormat, frameCapacity: bufferSize) else { return false }
            let ratio = 16000.0 / inputFile.processingFormat.sampleRate
            let outputCapacity = AVAudioFrameCount(Double(bufferSize) * ratio)
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else { return false }
            let totalFrames = inputFile.length
            var currentFrame: AVAudioFramePosition = 0
            var hasError = false
            while currentFrame < totalFrames && !hasError {
                autoreleasepool {
                    let framesToRead = min(bufferSize, AVAudioFrameCount(totalFrames - currentFrame))
                    if framesToRead == 0 { currentFrame = totalFrames; return }
                    do { try inputFile.read(into: inputBuffer, frameCount: framesToRead) } catch { hasError = true; return }
                    let framesRead = inputBuffer.frameLength
                    if framesRead == 0 { currentFrame = totalFrames; return }
                    currentFrame += Int64(framesRead)
                    var error: NSError?
                    var allConsumed = false
                    let status = converter.convert(to: outputBuffer, error: &error) { inNumPackets, outStatus in
                        if allConsumed { outStatus.pointee = .noDataNow; return nil }
                        allConsumed = true; outStatus.pointee = .haveData; return inputBuffer
                    }
                    if status != .error && error == nil { try? outputFile.write(from: outputBuffer) } else { hasError = true }
                }
            }
            return !hasError
        } catch { return false }
    }
    
    private func saveAudioForNote(id: UUID, sourceURL: URL) {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let audioDir = appSupport.appendingPathComponent("Golosok/Audio", isDirectory: true)
        try? fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let destURL = audioDir.appendingPathComponent("\(id.uuidString).wav")
        if fm.fileExists(atPath: destURL.path) { try? fm.removeItem(at: destURL) }
        try? fm.copyItem(at: sourceURL, to: destURL)
    }
    
    private func audioFileURL(for id: UUID) -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return appSupport.appendingPathComponent("Golosok/Audio/\(id.uuidString).wav")
    }
    
    private func timingsFileURL(for id: UUID) -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return appSupport.appendingPathComponent("Golosok/Audio/\(id.uuidString).segments.json")
    }
    
    private func saveTimingsForNote(id: UUID, words: [TimedWord], duration: Double) {
        guard let url = timingsFileURL(for: id),
              let data = try? JSONEncoder().encode(TimingFilePayload(
                words: words, duration: duration, schemaVersion: words.contains { $0.speaker != nil } ? 2 : nil
              )) else { return }
        try? data.write(to: url, options: .atomic)
        AppLogger.shared.info("Recognition", "Тайминги слов сохранены", details: "\(words.count) слов, длительность \(String(format: "%.1f с", duration))")
    }
    
    func timings(for id: UUID) -> TimingFilePayload? {
        guard let result = readTimings(for: id) else { return nil }
        preloadAudio(for: id)
        return result
    }

    @MainActor
    func diarizeSavedNote(_ id: UUID, speakerCount: Int? = nil) async throws -> TimingFilePayload? {
        guard recordingState.phase == .idle, let audioURL = audioFileURL(for: id),
              let timings = readTimings(for: id),
              timings.schemaVersion == nil || timings.canRetrySpeakerSeparation,
              let saveURL = timingsFileURL(for: id) else { return nil }
        recordingState.phase = .processing
        defer {
            recordingState.diarizationStage = nil
            recordingState.phase = .idle
        }
        let result = try await Task.detached(priority: .utility) {
            let intervals = try FileDiarization.intervals(
                for: audioURL, duration: timings.duration, speakerCount: speakerCount,
                onStage: { stage in
                    Self.showDiarizationStage(stage, file: OverlayFileContext(name: "", index: 1, total: 1))
                }, onDownload: OverlayPanelPresenter.updateModelDownload)
            let words = timings.words.map {
                var word = $0
                word.speaker = nil
                return word
            }
            return FileDiarization.assignSpeakers(to: words, intervals: intervals)
        }.value
        let detectedCount = Set(result.compactMap(\.speaker)).count
        let previousCount = Set(timings.words.compactMap(\.speaker)).count
        let minimumCount = speakerCount ?? (timings.canRetrySpeakerSeparation ? max(2, previousCount) : 1)
        guard detectedCount >= minimumCount,
              history.contains(where: { $0.id == id }) else { return nil }
        let labeled = TimingFilePayload(words: result, duration: timings.duration, schemaVersion: 2)
        try JSONEncoder().encode(labeled).write(to: saveURL, options: .atomic)
        return labeled
    }

    private func readTimings(for id: UUID) -> TimingFilePayload? {
        guard let url = timingsFileURL(for: id),
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(TimingFilePayload.self, from: data),
              !payload.words.isEmpty else { return nil }
        return TimingFilePayload(words: Self.normalizedWords(payload.words, duration: payload.duration),
                                 duration: payload.duration, schemaVersion: payload.schemaVersion,
                                 speakerNames: payload.speakerNames)
    }

    @MainActor
    func renameSpeaker(in id: UUID, number: Int, name: String) throws -> TimingFilePayload? {
        guard let url = timingsFileURL(for: id), var timings = readTimings(for: id),
              timings.words.contains(where: { $0.speaker == number }) else { return nil }
        var names = timings.speakerNames ?? [:]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[number] = trimmed.isEmpty ? nil : trimmed
        timings.speakerNames = names
        try JSONEncoder().encode(timings).write(to: url, options: .atomic)
        return timings
    }

    @MainActor
    func assignSpeaker(in id: UUID, wordIndices: [Int], to speaker: Int?) throws -> TimingFilePayload? {
        guard let url = timingsFileURL(for: id), let timings = readTimings(for: id),
              timings.schemaVersion == 2, !wordIndices.isEmpty,
              wordIndices.allSatisfy({ timings.words.indices.contains($0) }) else { return nil }
        var words = timings.words
        for index in wordIndices { words[index].speaker = speaker }
        let updated = TimingFilePayload(words: words, duration: timings.duration,
                                        schemaVersion: timings.schemaVersion, speakerNames: timings.speakerNames)
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        return updated
    }

    @MainActor
    func mergeSpeakerTurn(in id: UUID, wordIndices: [Int], into targetIndices: [Int]) throws -> TimingFilePayload? {
        guard let url = timingsFileURL(for: id), let timings = readTimings(for: id),
              let source = wordIndices.first, let target = targetIndices.first,
              (wordIndices + targetIndices).allSatisfy({ timings.words.indices.contains($0) }),
              let speaker = timings.words[target].speaker,
              timings.words[source].track == timings.words[target].track else { return nil }
        var words = timings.words
        let group = words[target].turnGroup ?? UUID()
        for index in targetIndices { words[index].turnGroup = group }
        for index in wordIndices {
            words[index].speaker = speaker
            words[index].turnGroup = group
        }
        let updated = TimingFilePayload(words: words, duration: timings.duration,
                                        schemaVersion: timings.schemaVersion, speakerNames: timings.speakerNames)
        try JSONEncoder().encode(updated).write(to: url, options: .atomic)
        return updated
    }

    @MainActor
    func editSpeakerTurn(in id: UUID, wordIndices: [Int], text: String) throws -> TimingFilePayload? {
        guard let url = timingsFileURL(for: id), var timings = readTimings(for: id),
              timings.schemaVersion == 2, let first = wordIndices.first,
              wordIndices == wordIndices.sorted(), Set(wordIndices).count == wordIndices.count,
              wordIndices.allSatisfy({ timings.words.indices.contains($0) }),
              let item = history.first(where: { $0.id == id }) else { return nil }
        let originals = wordIndices.map { timings.words[$0] }
        guard originals.allSatisfy({ $0.track == originals[0].track }) else { return nil }
        let oldText = originals.map(\.text).joined(separator: " ")
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let start = originals.map(\.start).min() ?? 0
        let end = originals.map(\.end).max() ?? start
        let seed = tokens.map { TimedWord(text: $0, start: start, end: end) }
        let replacement = Self.interpolateTimings(seed, from: start, to: end).map { word in
            TimedWord(text: word.text, start: word.start, end: word.end,
                      speaker: originals[0].speaker, track: originals[0].track,
                      turnGroup: originals[0].turnGroup)
        }
        let removed = Set(wordIndices)
        var updated: [TimedWord] = []
        for index in timings.words.indices {
            if index == first { updated.append(contentsOf: replacement) }
            if !removed.contains(index) { updated.append(timings.words[index]) }
        }
        updated.sort { $0.start < $1.start }
        timings = TimingFilePayload(words: updated, duration: timings.duration,
                                    schemaVersion: timings.schemaVersion, speakerNames: timings.speakerNames)
        try JSONEncoder().encode(timings).write(to: url, options: .atomic)
        if let range = item.text.range(of: oldText) {
            replaceNoteText(id: id, text: item.text.replacingCharacters(in: range, with: tokens.joined(separator: " ")))
        }
        return timings
    }

    static func normalizedWords(_ words: [TimedWord], duration: Double) -> [TimedWord] {
        guard let last = words.last, last.end > duration * 100 else { return words }
        return words.map {
            TimedWord(text: $0.text, start: $0.start / 1000, end: $0.end / 1000, speaker: $0.speaker, track: $0.track)
        }
    }

    private func preloadAudio(for id: UUID) {
        guard preloadedPlayerId != id else { return }
        preloadedPlayerId = id
        guard let fileURL = audioFileURL(for: id) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let player = try? AVAudioPlayer(contentsOf: fileURL) else { return }
            DispatchQueue.main.async {
                guard self?.preloadedPlayerId == id, self?.playingItemId == nil else { return }
                self?.audioPlayer = player
            }
        }
    }

    func toggleSyncedPlayback(for id: UUID) {
        guard audioFileURL(for: id) != nil else { return }
        if playingItemId == id {
            if audioPlayer?.isPlaying == true {
                audioPlayer?.pause(); stopPlaybackTimer(); isPlayerPlaying = false
            } else if let player = audioPlayer {
                player.play(); startPlaybackTimer(for: id); isPlayerPlaying = true
            }
            return
        }
        audioPlayer?.stop()
        if preloadedPlayerId != id, let url = audioFileURL(for: id) {
            do { audioPlayer = try AVAudioPlayer(contentsOf: url) } catch { return }
        }
        preloadedPlayerId = nil
        audioPlayer?.play()
        playingItemId = id
        playheadTime = 0
        isPlayerPlaying = true
        startPlaybackTimer(for: id)
    }
    
    func seekSynced(to time: Double, for id: UUID) {
        guard let player = audioPlayer else { return }
        player.currentTime = min(max(time, 0), player.duration)
        if playingItemId == id {
            if !player.isPlaying {
                player.play()
                startPlaybackTimer(for: id)
                isPlayerPlaying = true
            }
            playheadTime = time
        }
    }
    
    func stopSyncedPlayback() {
        audioPlayer?.stop()
        playingItemId = nil
        preloadedPlayerId = nil
        playheadTime = 0
        isPlayerPlaying = false
        stopPlaybackTimer()
    }
    
    private func startPlaybackTimer(for id: UUID) {
        stopPlaybackTimer()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let player = self.audioPlayer else {
                self?.stopPlaybackTimer()
                return
            }
            guard self.playingItemId == id else { self.stopPlaybackTimer(); return }
            if player.isPlaying {
                self.playheadTime = player.currentTime
            } else {
                if player.duration > 0 && player.currentTime >= player.duration - 0.05 {
                    self.stopSyncedPlayback()
                } else {
                    self.stopPlaybackTimer()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }
    
    private func stopPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
    }
    
    func hasAudioFile(for item: TranscriptionItem) -> Bool {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return false }
        let fileURL = appSupport.appendingPathComponent("Golosok/Audio/\(item.id.uuidString).wav")
        return FileManager.default.fileExists(atPath: fileURL.path)
    }
    
    func toggleAudioPlayback(for item: TranscriptionItem) {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let fileURL = appSupport.appendingPathComponent("Golosok/Audio/\(item.id.uuidString).wav")
        if playingItemId == item.id { audioPlayer?.stop(); playingItemId = nil; isPlayerPlaying = false; return }
        do { audioPlayer = try AVAudioPlayer(contentsOf: fileURL); audioPlayer?.play(); playingItemId = item.id; isPlayerPlaying = true } catch {}
    }
    
    private func findQuietestSplitFrame(in file: AVAudioFile, from minFrame: AVAudioFramePosition, to maxFrame: AVAudioFramePosition, sampleRate: Double) -> AVAudioFramePosition {
        let searchFrames = AVAudioFrameCount(max(0, maxFrame - minFrame))
        guard searchFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: searchFrames) else {
            return maxFrame
        }
        file.framePosition = minFrame
        do {
            try file.read(into: buffer, frameCount: searchFrames)
        } catch {
            return maxFrame
        }
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else {
            return maxFrame
        }
        let windowSize = max(1, Int(0.05 * sampleRate))
        let total = Int(buffer.frameLength)
        var bestMid = total
        var minEnergy = Double.greatestFiniteMagnitude
        var offset = 0
        while offset + windowSize <= total {
            var energy = 0.0
            for i in offset..<(offset + windowSize) {
                let s = Double(samples[i])
                energy += s * s
            }
            if energy < minEnergy {
                minEnergy = energy
                bestMid = offset + windowSize / 2
            }
            offset += windowSize
        }
        return min(maxFrame, minFrame + AVAudioFramePosition(bestMid))
    }

    private func writeBufferToWav(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat, outputURL: URL) -> Bool {
        do {
            if FileManager.default.fileExists(atPath: outputURL.path) { try FileManager.default.removeItem(at: outputURL) }
            let file = try AVAudioFile(forWriting: outputURL, settings: targetFormat.settings)
            try file.write(from: buffer)
            return true
        } catch { return false }
    }
    
    private func runCLIOnWav(wavURL: URL, onProgress: ((Double) -> Void)? = nil) -> (text: String, words: [TimedWord]) {
        let store = ModelStore.shared
        guard let model = store.model(named: store.activeModelID) else { return ("", []) }
        if model.isBundled {
            guard let cliPath = Bundle.main.path(forResource: "transcribe-cli", ofType: nil),
                  let modelPath = Bundle.main.path(forResource: model.fileName, ofType: "gguf") else {
                AppLogger.shared.error("Recognition", "transcribe-cli или встроенная модель не найдены в бандле")
                return ("", [])
            }
            let output = runCLIProcess(cliPath, arguments: ["-m", modelPath, "--timestamps", "word", wavURL.path])
            let words = Self.finalizeWords(parseGigaAMTokens(output))
            let lines = output.components(separatedBy: .newlines)
            if let textLine = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("text:") }) {
                let extracted = String(textLine.trimmingCharacters(in: .whitespaces).dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if extracted != "(empty)" { return (extracted, words) }
            } else {
                AppLogger.shared.warn("Recognition", "transcribe-cli не вернул строку text:", details: "файл: \(wavURL.lastPathComponent), длина stdout: \(output.count)")
            }
            return ("", words)
        } else {
            guard let cliPath = Bundle.main.path(forResource: "whisper-cli", ofType: nil),
                  let modelPath = store.localModelPath(for: model.id) else {
                AppLogger.shared.error("Recognition", "whisper-cli или модель \(model.id) не найдены", details: model.id)
                return ("", [])
            }
            var args = ["-m", modelPath, "-f", wavURL.path, "-l", model.languageCode, "-nt", "-ojf"]
            var lastPct = -1
            var stderrBuffer = ""
            let progressRegex = try? NSRegularExpression(pattern: #"(?i)progress\s*=\s*(\d{1,3})\s*%"#)
            let stderrHandler: ((String) -> Void)?
            if let onProgress {
                args.append("-pp")
                stderrHandler = { chunk in
                    stderrBuffer += chunk
                    let lines = stderrBuffer.components(separatedBy: CharacterSet.newlines)
                    stderrBuffer = lines.last ?? ""
                    for line in lines.dropLast() {
                        guard let regex = progressRegex else { continue }
                        let ns = line as NSString
                        if let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                           m.numberOfRanges == 2,
                           let pct = Int(ns.substring(with: m.range(at: 1))),
                           pct != lastPct {
                            lastPct = pct
                            onProgress(min(1.0, max(0.0, Double(pct) / 100.0)))
                        }
                    }
                }
            } else {
                stderrHandler = nil
            }
            let output = runCLIProcess(cliPath, arguments: args, onStderrChunk: stderrHandler)
            let parts = output.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("[") && !$0.lowercased().hasPrefix("whisper") }
            let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return (text, Self.finalizeWords(readWhisperWords(wavURL: wavURL)))
        }
    }

    private func parseGigaAMTokens(_ output: String) -> [TimedWord] {
        var words: [TimedWord] = []
        var currentText = ""
        var wordStart = -1.0
        var wordEnd = -1.0
        let pattern = #"\[\s*([0-9.]+)\s*->\s*([0-9.]+)\]\s*p=[0-9.eE+-]+\s*(.+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsOutput = output as NSString
        let matches = regex.matches(in: output, range: NSRange(location: 0, length: nsOutput.length))
        for m in matches where m.numberOfRanges == 4 {
            let s = Double(nsOutput.substring(with: m.range(at: 1))) ?? -1
            let e = Double(nsOutput.substring(with: m.range(at: 2))) ?? -1
            var body = nsOutput.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            if body.hasPrefix("[_") && body.hasSuffix("_]") { continue }
            let startsNewWord: Bool
            if body.hasPrefix("▁") {
                body = String(body.dropFirst())
                startsNewWord = true
            } else {
                startsNewWord = false
            }
            if currentText.isEmpty || startsNewWord {
                if !currentText.isEmpty { words.append(TimedWord(text: currentText, start: max(wordStart, 0), end: max(wordEnd, 0))) }
                currentText = body
                wordStart = s
                wordEnd = e
            } else {
                currentText += body
                wordEnd = e
            }
        }
        if !currentText.isEmpty { words.append(TimedWord(text: currentText, start: max(wordStart, 0), end: max(wordEnd, 0))) }
        return words
    }

    private static func finalizeWords(_ words: [TimedWord]) -> [TimedWord] {
        guard !words.isEmpty else { return [] }
        var result = words
        for i in 0..<(result.count - 1) {
            let nextStart = result[i + 1].start
            var end = result[i].end
            if end <= result[i].start || end >= nextStart { end = nextStart }
            if end <= result[i].start { end = result[i].start + 0.3 }
            result[i] = TimedWord(text: result[i].text, start: result[i].start, end: end)
        }
        let last = result.count - 1
        if result[last].end <= result[last].start {
            result[last] = TimedWord(text: result[last].text, start: result[last].start, end: result[last].start + 0.3)
        }
        return result
    }

    private func readWhisperWords(wavURL: URL) -> [TimedWord] {
        let jsonURL = wavURL.appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: jsonURL) }
        guard let data = try? Data(contentsOf: jsonURL) else {
            AppLogger.shared.warn("Recognition", "whisper JSON не найден", details: jsonURL.lastPathComponent)
            return []
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let transcription = json["transcription"] as? [[String: Any]] else { return [] }

        let wavEndSecs = Self.audioDurationSeconds(of: wavURL)
        var words: [TimedWord] = []

        for entry in transcription {
            guard let tokens = entry["tokens"] as? [[String: Any]] else { continue }

            var segmentWords: [TimedWord] = []
            var currentText = ""
            var wordStart = -1.0
            var wordEnd = -1.0
            var reliable = true
            var lastEnd = -1.0

            func appendSegmentWord(_ text: String, _ start: Double, _ end: Double) {
                let w = TimedWord(text: text, start: max(start, 0), end: max(end, 0))
                segmentWords.append(w)
                if start < 0 || end < 0 || end <= start || start < lastEnd { reliable = false }
                lastEnd = max(lastEnd, end)
            }

            for token in tokens {
                guard let raw = token["text"] as? String,
                      let offsets = token["offsets"] as? [String: Any],
                      let fromMs = offsets["from"] as? Double,
                      let toMs = offsets["to"] as? Double else { continue }
                let from = fromMs / 1000.0
                let to = toMs / 1000.0
                let body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if body.isEmpty || (body.hasPrefix("[_") && body.hasSuffix("_]")) { continue }
                if currentText.isEmpty || raw.hasPrefix(" ") {
                    if !currentText.isEmpty { appendSegmentWord(currentText, wordStart, wordEnd) }
                    currentText = body
                    wordStart = from
                    wordEnd = to
                } else {
                    currentText += body
                    wordEnd = to
                }
            }
            if !currentText.isEmpty { appendSegmentWord(currentText, wordStart, wordEnd) }

            if !reliable && segmentWords.count > 1 {
                let offsets = entry["offsets"] as? [String: Any]
                var fromSecs = ((offsets?["from"] as? Double) ?? 0) / 1000.0
                var toSecs = ((offsets?["to"] as? Double) ?? 0) / 1000.0
                if wavEndSecs > 0 {
                    fromSecs = min(max(fromSecs, 0), wavEndSecs)
                    toSecs = min(toSecs, wavEndSecs)
                }
                if toSecs <= fromSecs { toSecs = fromSecs + Double(segmentWords.count) * 0.3 }
                segmentWords = Self.interpolateTimings(segmentWords, from: fromSecs, to: toSecs)
            }
            words.append(contentsOf: segmentWords)
        }

        return Self.finalizeWords(words)
    }

    private static func audioDurationSeconds(of url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    static func interpolateTimings(_ words: [TimedWord], from startSecs: Double, to endSecs: Double) -> [TimedWord] {
        guard words.count > 1, endSecs > startSecs else { return words }
        let weights: [Double] = words.map { max(1.0, Double(($0.text as NSString).length)) }
        let total = weights.reduce(0, +)
        guard total > 0 else { return words }
        var result: [TimedWord] = []
        var cursor = startSecs
        var acc = 0.0
        for (i, w) in words.enumerated() {
            acc += weights[i]
            let wordEndSecs = startSecs + min(1.0, acc / total) * (endSecs - startSecs)
            result.append(TimedWord(text: w.text, start: cursor, end: max(wordEndSecs, cursor + 0.001)))
            cursor = max(wordEndSecs, cursor + 0.001)
        }
        return result
    }

    /// Удаляет переменные Metal API Validation, которые Xcode добавляет в Debug-сборках
    /// и которые вызывают SIGABRT в ggml-metal на длинных матрицах.
    static func sanitizedCLIEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("METAL_") || key.hasPrefix("MTL_") || key == "DYLD_INSERT_LIBRARIES" {
            env.removeValue(forKey: key)
        }
        return env
    }

    private func runCLIProcess(_ executable: String, arguments: [String], onStderrChunk: ((String) -> Void)? = nil) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Self.sanitizedCLIEnvironment()
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        let errorPipe = Pipe()
        var capturedStderr = Data()
        let stderrLock = NSLock()
        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                if let onStderrChunk, let text = String(data: chunk, encoding: .utf8) {
                    onStderrChunk(text)
                } else if onStderrChunk == nil {
                    stderrLock.lock()
                    if capturedStderr.count < 8192 { capturedStderr.append(chunk) }
                    stderrLock.unlock()
                }
            }
        }
        process.standardError = errorPipe
        do {
            try process.run()
            // Читаем до waitUntilExit(): иначе при большом выводе процесс блокируется на записи в pipe.
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            errorPipe.fileHandleForReading.readabilityHandler = nil
            if process.terminationStatus != 0 {
                stderrLock.lock()
                let errTail = String(decoding: capturedStderr, as: UTF8.self).suffix(400)
                stderrLock.unlock()
                let outTail = String(decoding: data, as: UTF8.self).suffix(200)
                AppLogger.shared.error("Recognition", "CLI завершился с ошибкой", details: "код \(process.terminationStatus), stdout: \(outTail), stderr: \(errTail)")
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            errorPipe.fileHandleForReading.readabilityHandler = nil
            AppLogger.shared.error("Recognition", "Не удалось запустить CLI", details: String(describing: error))
            return ""
        }
    }
    
    @MainActor
    private func pasteToActiveApp() {
        guard autoPasteEnabled else { return }
        guard AXIsProcessTrusted() else {
            AppLogger.shared.warn("Paste", "Доступ AX недоступен — пропускаем вставку. Пользователь должен включить её в Настройках.")
            Telemetry.shared.event("paste_skipped", ["paste_reason": "no_ax_access"])
            return
        }
        guard let target = pasteTarget else { return }
        let pid = target.processIdentifier
        target.activate()
        AppActivity.shared.beginTask()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            defer { AppActivity.shared.finishTask() }
            guard self.canAcceptPaste(pid: pid) else {
                AppLogger.shared.info("Paste", "Вставка пропущена: под фокусом нет редактируемого поля", details: target.localizedName)
                Telemetry.shared.event("paste_skipped", ["paste_reason": "no_focus"])
                return
            }
            AppLogger.shared.info("Paste", "Cmd+V отправлен", details: target.localizedName)
            Telemetry.shared.event("paste_success", ["paste_method": "cgkey"])
            let source = CGEventSource(stateID: .combinedSessionState)
            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false) else { return }
            keyDown.flags = .maskCommand; keyUp.flags = .maskCommand
            keyDown.postToPid(pid)
            keyUp.postToPid(pid)
        }
    }

    private func canAcceptPaste(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedElement = focusedRef else { return true }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElement as! AXUIElement, kAXRoleAttribute as CFString, &roleRef) == .success,
              let roleString = roleRef as? String else { return true }
        switch roleString {
        case "AXTextField", "AXTextArea", "AXTextView", "AXComboBox", "AXSearchField",
             "AXDocument", "AXScrollArea", "AXWebArea":
            return true
        default:
            return false
        }
    }
    
    private func sendTelemetry(eventType: String, audioDurationSec: Double, characterCount: Int, speedup: Double) {
        Telemetry.shared.event(eventType, [
            "audio_duration_sec": audioDurationSec,
            "character_count": characterCount,
            "speedup_factor": speedup
        ])
    }
    
    // MARK: - Субтитры

    static func makeSubtitleCues(from words: [TimedWord]) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var buffer: [String] = []
        var cueStart = 0.0
        var cueEnd = 0.0

        func flush() {
            guard !buffer.isEmpty else { return }
            let end = max(cueEnd, cueStart + 0.5)
            cues.append(SubtitleCue(start: cueStart, end: end, text: buffer.joined(separator: " ")))
            buffer.removeAll()
        }

        for word in words {
            if buffer.isEmpty { cueStart = word.start }
            buffer.append(word.text)
            cueEnd = max(word.end, word.start + 0.2)
            let last = word.text.last
            let isSentenceEnd = last == "." || last == "!" || last == "?" || last == "…"
            if isSentenceEnd || buffer.count >= 12 || (word.end - cueStart) >= 6.0 {
                flush()
            }
        }
        flush()
        return cues
    }

    static func makeSubtitleCuesFromText(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var t = 0.0
        for sentence in Self.splitIntoSentences(text) {
            let words = sentence.split(separator: " ").count
            let dur = max(1.2, Double(words) * 0.4)
            cues.append(SubtitleCue(start: t, end: t + dur, text: sentence))
            t += dur + 0.05
        }
        return cues
    }

    static func splitIntoSentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" || ch == "…" {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { result.append(trimmed) }
        return result
    }

    static func srtContent(cues: [SubtitleCue]) -> String {
        var out = ""
        for (i, cue) in cues.enumerated() {
            out += "\(i + 1)\n"
            out += "\(srtTime(cue.start)) --> \(srtTime(cue.end))\n"
            out += "\(cue.text)\n\n"
        }
        return out
    }

    static func vttContent(cues: [SubtitleCue]) -> String {
        var out = "WEBVTT\n\n"
        for cue in cues {
            out += "\(vttTime(cue.start)) --> \(vttTime(cue.end))\n"
            out += "\(cue.text)\n\n"
        }
        return out
    }

    static func srtTime(_ t: Double) -> String {
        let ms = Int((t * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let millis = ms % 1000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, millis)
    }

    static func vttTime(_ t: Double) -> String {
        let ms = Int((t * 1000).rounded())
        let h = ms / 3_600_000
        let m = (ms % 3_600_000) / 60_000
        let s = (ms % 60_000) / 1000
        let millis = ms % 1000
        return String(format: "%02d:%02d:%02d.%03d", h, m, s, millis)
    }

    // ЭКСПОРТ В ВАЛИДНЫЙ UTF-8 С BOM ДЛЯ MS EXCEL / NUMBERS
    func exportTranscription(_ item: TranscriptionItem, format: String) {
        let panel = NSSavePanel()
        panel.title = "Сохранить транскрипцию"
        panel.nameFieldStringValue = "Заметка_\(item.date.replacingOccurrences(of: ":", with: "-")).\(format)"
        if panel.runModal() == .OK, let saveURL = panel.url {
            var content = ""
            let prettyText = TextFormatter.formatIntoParagraphs(item.text)
            switch format.lowercased() {
            case "md": content = "# Транскрипция Голосок\n**Дата:** \(item.date)\n**Длительность:** \(item.duration)\n\n---\n\n\(prettyText)"
            case "txt": content = "Голосок — Транскрипция\nДата: \(item.date)\nДлительность: \(item.duration)\n\n\(prettyText)"
            case "csv":
                // \u{FEFF} — это BOM маркер для того, чтобы Excel открывал русский язык в идеальном UTF-8!
                content = "\u{FEFF}\"Дата\",\"Длительность\",\"Текст\"\n\"\(item.date)\",\"\(item.duration)\",\"\(item.text.replacingOccurrences(of: "\"", with: "\"\""))\""
            case "json":
                let dict: [String: Any] = ["id": item.id.uuidString, "date": item.date, "duration": item.duration, "text": item.text]
                if let data = try? JSONSerialization.data(withJSONObject: dict, options: .prettyPrinted) { content = String(data: data, encoding: .utf8) ?? "" }
            case "srt", "vtt":
                let cues: [SubtitleCue]
                if let timings = readTimings(for: item.id), !timings.words.isEmpty {
                    cues = Self.makeSubtitleCues(from: timings.words)
                } else {
                    cues = Self.makeSubtitleCuesFromText(item.text)
                }
                content = format.lowercased() == "srt" ? Self.srtContent(cues: cues) : Self.vttContent(cues: cues)
            default: content = prettyText
            }
            try? content.write(to: saveURL, atomically: true, encoding: .utf8)
        }
    }
    
    func deleteItem(at index: Int) {
        let item = history[index]
        history.remove(at: index)
        deleteAudioFile(for: item.id)
    }
    func clearAllHistory() {
        history.forEach { deleteAudioFile(for: $0.id) }
        history.removeAll()
    }
    private func historyStoreURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = appSupport.appendingPathComponent("Golosok", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }
    
    private let historySaveQueue = DispatchQueue(label: "com.golosok.history.save", qos: .utility)
    private var pendingHistorySave: DispatchWorkItem?

    private func saveHistory() {
        guard let url = historyStoreURL() else { return }
        let snapshot = history   // копия по значению, дёшево
        pendingHistorySave?.cancel()
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
        pendingHistorySave = work
        historySaveQueue.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    /// Дописать на диск немедленно (вызывается при выходе из приложения).
    @discardableResult
    func flushHistorySave() -> Bool {
        guard let url = historyStoreURL() else { return false }
        pendingHistorySave?.cancel()
        pendingHistorySave = nil
        let snapshot = history
        return historySaveQueue.sync {
            do {
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }
    }
    
    private func loadHistory() {
        guard let url = historyStoreURL() else { return }
        var items: [TranscriptionItem] = []
        var needsSave = false
        if !FileManager.default.fileExists(atPath: url.path),
           let udData = UserDefaults.standard.data(forKey: "transcription_history"),
           let dec = try? JSONDecoder().decode([TranscriptionItem].self, from: udData) {
            items = dec
            UserDefaults.standard.removeObject(forKey: "transcription_history")
            needsSave = true
        } else if let data = try? Data(contentsOf: url),
                  let dec = try? JSONDecoder().decode([TranscriptionItem].self, from: data) {
            items = dec
        }
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        self.history = items.map { item in
            if !item.text.contains("\n\n") && item.text.count > 120 {
                needsSave = true
                let pretty = TextFormatter.formatIntoParagraphs(item.text)
                return TranscriptionItem(id: item.id, date: item.date, text: pretty, duration: item.duration, speedup: item.speedup, isUnread: item.isUnread, sourceText: item.sourceText, aiPromptID: item.aiPromptID)
            }
            return item
        }
        if needsSave { saveHistory() }
    }

    private func deleteAudioFile(for id: UUID) {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let fileURL = appSupport.appendingPathComponent("Golosok/Audio/\(id.uuidString).wav")
        if FileManager.default.fileExists(atPath: fileURL.path) { try? FileManager.default.removeItem(at: fileURL) }
        let segURL = appSupport.appendingPathComponent("Golosok/Audio/\(id.uuidString).segments.json")
        if FileManager.default.fileExists(atPath: segURL.path) { try? FileManager.default.removeItem(at: segURL) }
        let tracksURL = appSupport.appendingPathComponent("Golosok/Audio/\(id.uuidString).tracks")
        if FileManager.default.fileExists(atPath: tracksURL.path) { try? FileManager.default.removeItem(at: tracksURL) }
    }
}

extension AudioCapture: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let bufferFormat = AVAudioFormat(streamDescription: asbdPointer) else { return }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: frameCount) else { return }
        inputBuffer.frameLength = frameCount
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0,
                                                                      frameCount: Int32(frameCount),
                                                                      into: inputBuffer.mutableAudioBufferList)
        guard copyStatus == noErr else {
            captureErrors += 1
            if captureErrors <= 3 { AppLogger.shared.error("Recording", "Ошибка копирования аудиобуфера", details: "OSStatus \(copyStatus), каналов: \(bufferFormat.channelCount)") }
            return
        }

        guard let file = audioOutputFile else { return }
        // У USB-гарнитур и системных aggregate-устройств формат может измениться
        // уже после первого буфера. Конвертер привязан к формату при создании.
        if audioConverter == nil || audioConverter?.inputFormat != bufferFormat {
            AppLogger.shared.info("Recording", "Формат входного аудио", details: "предыдущий: \(String(describing: audioConverter?.inputFormat)), новый: \(bufferFormat)")
            audioConverter = AVAudioConverter(from: bufferFormat, to: file.processingFormat)
        }
        guard let converter = audioConverter else {
            captureErrors += 1
            if captureErrors <= 3 { AppLogger.shared.error("Recording", "Не удалось создать конвертер аудио", details: "вход: \(bufferFormat)") }
            return
        }

        let ratio = file.processingFormat.sampleRate / bufferFormat.sampleRate
        let outputCapacity = AVAudioFrameCount((Double(frameCount) * ratio) + 1)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(outputCapacity, 1)) else { return }

        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, conversionError == nil else {
            captureErrors += 1
            if captureErrors <= 3 { AppLogger.shared.error("Recording", "Ошибка конвертации аудио", details: "\(String(describing: conversionError)), вход: \(bufferFormat), конвертер: \(converter.inputFormat)") }
            // После ошибки следующий буфер должен получить новый конвертер.
            audioConverter = nil
            return
        }
        // Ресемплер может буферизовать вход и временно не выдавать семплы.
        guard outputBuffer.frameLength > 0 else { return }

        if let channelData = outputBuffer.floatChannelData {
            let frames = Int(outputBuffer.frameLength)
            var squareSum: Float = 0
            let samples = channelData[0]
            for i in 0..<frames { squareSum += samples[i] * samples[i] }
            meterLock.lock()
            meterSquareSum += Double(squareSum)
            meterSampleCount += frames
            meterLock.unlock()

            liveLock.lock()
            let live = liveTranscriber
            liveLock.unlock()
            live?.append(samples, count: frames)
        }

        do {
            try file.write(from: outputBuffer)
            capturedFrames += Int64(outputBuffer.frameLength)
        } catch {
            AppLogger.shared.error("Recording", "Ошибка записи аудиофайла", details: String(describing: error))
            audioConverter = nil
            audioOutputFile = nil
        }
    }
}
