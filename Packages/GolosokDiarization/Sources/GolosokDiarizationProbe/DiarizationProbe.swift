import Darwin
import FluidAudio
import Foundation

@main
struct DiarizationProbe {
    private enum ProbeError: LocalizedError {
        case usage
        case emptyAudio
        case sortformerClipTooLong

        var errorDescription: String? {
            switch self {
            case .usage:
                """
                Usage:
                  GolosokDiarizationProbe prepare <model-cache-directory>
                  GolosokDiarizationProbe prepare-sortformer <model-cache-directory>
                  GolosokDiarizationProbe process <model-cache-directory> <audio-file> [--speakers <count>] [--dense]
                  GolosokDiarizationProbe process-sortformer <model-cache-directory> <audio-file>
                """
            case .emptyAudio:
                "The audio file is empty."
            case .sortformerClipTooLong:
                "This Sortformer mode supports clips up to 60 seconds. Use process for longer audio."
            }
        }
    }

    private struct Segment: Encodable {
        let speakerID: String
        let startSeconds: Double
        let endSeconds: Double

        init?(speakerID: String, start: Float, end: Float, duration: Double) {
            guard start.isFinite, end.isFinite else { return nil }
            let startSeconds = max(0, Double(start))
            let endSeconds = min(duration, Double(end))
            guard endSeconds > startSeconds else { return nil }
            self.speakerID = speakerID
            self.startSeconds = startSeconds
            self.endSeconds = endSeconds
        }
    }

    private struct Result: Encodable {
        let schemaVersion = 1
        let durationSeconds: Double
        let elapsedSeconds: Double
        let peakMemoryBytes: UInt64?
        let segments: [Segment]
    }

    static func main() async {
        AppLogger.defaultSubsystem = "com.golosok.diarization"
        do {
            try await run(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch let error as DownloadError {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            if case .modelMissing = error { exit(3) }
            exit(EXIT_FAILURE)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run(arguments: [String]) async throws {
        switch arguments.first {
        case "prepare" where arguments.count == 2:
            let modelsURL = URL(fileURLWithPath: arguments[1], isDirectory: true)
            _ = try await OfflineDiarizerModels.load(from: modelsURL)
        case "prepare-sortformer" where arguments.count == 2:
            let modelsURL = URL(fileURLWithPath: arguments[1], isDirectory: true)
            _ = try await OfflineSortformerModels.loadFromHuggingFace(cacheDirectory: modelsURL)
        case "process" where arguments.count >= 3:
            let config = try configuration(options: arguments.dropFirst(3))
            ModelHub.offlineMode = true
            let modelsURL = URL(fileURLWithPath: arguments[1], isDirectory: true)
            let audioURL = URL(fileURLWithPath: arguments[2], isDirectory: false)
            try write(try await process(audioURL: audioURL, sampleRate: config.segmentation.sampleRate) { input, duration in
                let manager = OfflineDiarizerManager(config: config)
                let models = try await OfflineDiarizerModels.load(from: modelsURL)
                manager.initialize(models: models)
                let result = try await manager.process(audioSource: input.source, audioLoadingSeconds: input.loadDuration)
                return result.segments.compactMap {
                    Segment(speakerID: $0.speakerId, start: $0.startTimeSeconds, end: $0.endTimeSeconds, duration: duration)
                }
            })
        case "process-sortformer" where arguments.count == 3:
            ModelHub.offlineMode = true
            let modelsURL = URL(fileURLWithPath: arguments[1], isDirectory: true)
            let audioURL = URL(fileURLWithPath: arguments[2], isDirectory: false)
            let config = OfflineSortformerConfig.offlineV2_1
            try write(try await process(audioURL: audioURL, sampleRate: config.sampleRate) { input, duration in
                let sampleCount = input.source.sampleCount
                guard sampleCount <= config.sampleRate * 60 else { throw ProbeError.sortformerClipTooLong }
                var samples = [Float](repeating: 0, count: sampleCount)
                try samples.withUnsafeMutableBufferPointer { buffer in
                    if let start = buffer.baseAddress {
                        try input.source.copySamples(into: start, offset: 0, count: buffer.count)
                    }
                }
                let diarizer = OfflineSortformerDiarizer(config: config)
                let models = try await OfflineSortformerModels.loadFromHuggingFace(config: config, cacheDirectory: modelsURL)
                diarizer.initialize(models: models)
                let timeline = try diarizer.processComplete(samples)
                return timeline.speakers.values.flatMap(\.finalizedSegments).compactMap {
                    Segment(speakerID: $0.speakerLabel, start: $0.startTime, end: $0.endTime, duration: duration)
                }
            })
        default:
            throw ProbeError.usage
        }
    }

    private static func write(_ result: Result) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(result))
        FileHandle.standardOutput.write(Data([0x0a]))
    }

    private static func configuration(options: ArraySlice<String>) throws -> OfflineDiarizerConfig {
        var count: Int?
        var dense = false
        var options = options.makeIterator()
        while let option = options.next() {
            switch option {
            case "--speakers" where count == nil:
                guard let value = options.next(), let parsed = Int(value), parsed > 0 else {
                    throw ProbeError.usage
                }
                count = parsed
            case "--dense" where !dense:
                dense = true
            default:
                throw ProbeError.usage
            }
        }

        var config = OfflineDiarizerConfig(exclusiveSegments: false)
        if dense {
            config.segmentation.stepRatio = 0.1
            config.embedding.minSegmentDurationSeconds = 0.5
        }
        return count.map { config.withSpeakers(exactly: $0) } ?? config
    }

    private static func process(
        audioURL: URL, sampleRate: Int,
        diarize: ((source: DiskBackedAudioSampleSource, loadDuration: TimeInterval), Double) async throws -> [Segment]
    ) async throws -> Result {
        let start = ContinuousClock.now
        let input = try AudioSourceFactory().makeDiskBackedSource(from: audioURL, targetSampleRate: sampleRate)
        defer { input.source.cleanup() }

        let duration = Double(input.source.sampleCount) / Double(sampleRate)
        guard duration > 0 else { throw ProbeError.emptyAudio }

        let segments = try await diarize(input, duration).sorted {
            ($0.startSeconds, $0.endSeconds, $0.speakerID) < ($1.startSeconds, $1.endSeconds, $1.speakerID)
        }

        let elapsed = start.duration(to: .now).components
        var usage = rusage()
        let peakMemoryBytes = getrusage(RUSAGE_SELF, &usage) == 0 ? UInt64(exactly: usage.ru_maxrss) : nil
        return Result(
            durationSeconds: duration,
            elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
            peakMemoryBytes: peakMemoryBytes,
            segments: segments
        )
    }
}
