@preconcurrency import AVFoundation
import ScreenCaptureKit
import Foundation

enum MeetingMode: String, CaseIterable, Identifiable {
    case call, room
    var id: Self { self }
}

enum MeetingCaptureError: LocalizedError {
    case requiresNewerSystem, microphoneDenied, noMicrophone, noDisplay, noAudio, cannotWrite

    var errorDescription: String? {
        switch self {
        case .requiresNewerSystem: String(localized: "Для записи звонка нужна macOS 15 или новее.")
        case .microphoneDenied: String(localized: "Разрешите доступ к микрофону в настройках macOS.")
        case .noMicrophone: String(localized: "Микрофон недоступен.")
        case .noDisplay: String(localized: "Разрешите запись экрана и системного звука для Голоска в настройках macOS.")
        case .noAudio: String(localized: "Запись не получила аудио.")
        case .cannotWrite: String(localized: "Не удалось сохранить аудио встречи.")
        }
    }
}

struct RecordedMeeting: Sendable {
    let directory: URL
    let microphone: URL?
    let systemAudio: URL?
    let duration: Double
    let incomplete: Bool
}

/// The sample queue owns track writers and the shared recording clock.
final class MeetingCapture: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let sampleRate = 16_000.0
    private let queue = DispatchQueue(label: "com.golosok.meeting.audio", qos: .userInitiated)
    private let directory: URL
    private let micURL: URL
    private let systemURL: URL
    private let microphone: MeetingTrackWriter
    private let system: MeetingTrackWriter?
    private var origin: Double?
    private var writeFailed = false
    private var acceptingSamples = true
    private let meterLock = NSLock()
    private var levels = (mic: Float.zero, mac: Float.zero)
    @MainActor private var stream: SCStream?
    @MainActor private var session: AVCaptureSession?
    private let onInterruption: @Sendable (String) -> Void

    private init(directory: URL, mode: MeetingMode, onInterruption: @escaping @Sendable (String) -> Void) throws {
        self.directory = directory
        micURL = directory.appendingPathComponent("mic.wav")
        systemURL = directory.appendingPathComponent("mac.wav")
        microphone = try MeetingTrackWriter(url: micURL)
        system = try mode == .call ? MeetingTrackWriter(url: systemURL) : nil
        self.onInterruption = onInterruption
        super.init()
    }

    @MainActor
    static func start(mode: MeetingMode, onInterruption: @escaping @Sendable (String) -> Void) async throws -> MeetingCapture {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw MeetingCaptureError.microphoneDenied }
        guard let device = MicrophoneStore.shared.resolveDevice() else { throw MeetingCaptureError.noMicrophone }
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("Golosok/MeetingDrafts/\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let recorder = try MeetingCapture(directory: directory, mode: mode, onInterruption: onInterruption)
            switch mode {
            case .call:
                guard #available(macOS 15, *) else { throw MeetingCaptureError.requiresNewerSystem }
                try await recorder.startCall(microphoneID: device.uniqueID)
            case .room:
                try await recorder.startMicrophone(device: device)
            }
            return recorder
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    @available(macOS 15, *)
    @MainActor
    private func startCall(microphoneID: String) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw MeetingCaptureError.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = microphoneID
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 1
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        // Register audio outputs only. Screen frames are never received or written.
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    @MainActor
    private func startMicrophone(device: AVCaptureDevice) async throws {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw MeetingCaptureError.noMicrophone }
        session.addInput(input)
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        let started = await withCheckedContinuation { continuation in
            queue.async {
                session.startRunning()
                continuation.resume(returning: session.isRunning)
            }
        }
        guard started else { throw MeetingCaptureError.noMicrophone }
        self.session = session
    }

    @MainActor
    func stop(expectSystemAudio: Bool) async throws -> RecordedMeeting {
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        let session = self.session
        self.session = nil
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                session?.stopRunning()
                self.acceptingSamples = false
                let micFrames = self.microphone.close()
                let systemFrames = self.system?.close() ?? 0
                let frames = max(micFrames, systemFrames)
                guard frames > 0 else {
                    try? FileManager.default.removeItem(at: self.directory)
                    continuation.resume(throwing: MeetingCaptureError.noAudio)
                    return
                }
                continuation.resume(returning: RecordedMeeting(
                    directory: self.directory,
                    microphone: micFrames > 0 ? self.micURL : nil,
                    systemAudio: systemFrames > 0 ? self.systemURL : nil,
                    duration: Double(frames) / Self.sampleRate,
                    incomplete: self.writeFailed || micFrames == 0 || (expectSystemAudio && systemFrames == 0)
                ))
            }
        }
    }

    func meters() -> (mic: Float, mac: Float) {
        meterLock.withLock { levels }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onInterruption(String(localized: "Захват прерван. Завершите встречу, чтобы сохранить записанный фрагмент."))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            receive(sampleBuffer, fromSystem: true)
        } else if #available(macOS 15, *), type == .microphone {
            receive(sampleBuffer, fromSystem: false)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        receive(sampleBuffer, fromSystem: false)
    }

    private func receive(_ buffer: CMSampleBuffer, fromSystem: Bool) {
        let time = buffer.presentationTimeStamp.seconds
        guard acceptingSamples, time.isFinite, let writer = fromSystem ? system : microphone else { return }
        let origin = self.origin ?? time
        self.origin = origin
        do {
            let level = try writer.write(buffer, at: time - origin)
            meterLock.withLock {
                if fromSystem { levels.mac = level } else { levels.mic = level }
            }
        } catch {
            if !writeFailed {
                writeFailed = true
                onInterruption(String(localized: "Часть аудио не удалось записать. Завершите встречу, чтобы сохранить доступные дорожки."))
            }
        }
    }
}

private final class MeetingTrackWriter {
    private static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MeetingCapture.sampleRate,
                                               channels: 1, interleaved: false)!
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var frames: AVAudioFramePosition = 0

    init(url: URL) throws {
        file = try AVAudioFile(forWriting: url, settings: Self.format.settings)
    }

    func close() -> AVAudioFramePosition {
        file = nil
        return frames
    }

    func write(_ source: CMSampleBuffer, at seconds: Double) throws -> Float {
        guard let file, let description = source.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: asbd) else { return 0 }
        let count = AVAudioFrameCount(source.numSamples)
        guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { return 0 }
        input.frameLength = count
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(source, at: 0, frameCount: Int32(count),
                                                          into: input.mutableAudioBufferList) == noErr else {
            throw MeetingCaptureError.cannotWrite
        }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: Self.format)
        }
        let capacity = AVAudioFrameCount(ceil(Double(count) * MeetingCapture.sampleRate / format.sampleRate)) + 32
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else {
            throw MeetingCaptureError.cannotWrite
        }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            state.pointee = consumed ? .noDataNow : .haveData
            defer { consumed = true }
            return consumed ? nil : input
        }
        guard status != .error, error == nil else { throw MeetingCaptureError.cannotWrite }
        guard output.frameLength > 0, let samples = output.floatChannelData?[0] else { return 0 }
        let expected = AVAudioFramePosition(max(0, seconds) * MeetingCapture.sampleRate)
        let difference = expected - frames
        // Leave small callback/resampling jitter to the continuous converter.
        let tolerance = AVAudioFramePosition(MeetingCapture.sampleRate * 0.025)
        if difference > tolerance {
            guard difference <= AVAudioFramePosition(MeetingCapture.sampleRate * 600),
                  let silence = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 4_096),
                  let channel = silence.floatChannelData?[0] else { throw MeetingCaptureError.cannotWrite }
            channel.update(repeating: 0, count: Int(silence.frameCapacity))
            var remaining = difference
            while remaining > 0 {
                silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(silence.frameCapacity)))
                try file.write(from: silence)
                frames += AVAudioFramePosition(silence.frameLength)
                remaining -= AVAudioFramePosition(silence.frameLength)
            }
        }
        let available = Int(output.frameLength)
        let trim = difference < -tolerance ? min(available, Int(-difference)) : 0
        if trim == available { return 0 }
        if trim > 0 {
            for i in 0..<(available - trim) { samples[i] = samples[i + trim] }
            output.frameLength -= AVAudioFrameCount(trim)
        }
        try file.write(from: output)
        frames += AVAudioFramePosition(output.frameLength)
        var peak: Float = 0
        for i in 0..<Int(output.frameLength) { peak = max(peak, abs(samples[i])) }
        return min(1, peak)
    }
}
