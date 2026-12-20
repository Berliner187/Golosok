import Foundation

struct SpeakerInterval: Decodable, Sendable {
    let speakerID: String
    let startSeconds: Double
    let endSeconds: Double
}

enum FileDiarization {
    struct DownloadStatus: Sendable {
        let downloadedBytes: Int64
        let estimatedTotalBytes: Int64
        let remainingSeconds: TimeInterval?
    }
    enum Stage: Equatable, Sendable {
        case loadingModels
        case separatingSpeakers
    }

    private struct Response: Decodable {
        let schemaVersion: Int
        let segments: [SpeakerInterval]
    }

    private enum WorkerError: Error {
        case unavailable
        case failed
        case invalidResponse
    }

    static var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/GolosokDiarizationProbe")
    }

    static var isAvailable: Bool {
        guard #available(macOS 15, *) else { return false }
        return FileManager.default.isExecutableFile(atPath: helperURL.path)
    }

    /// Called from the import worker. Only the prepare commands may use the network.
    static func intervals(
        for audioURL: URL, duration: Double, speakerCount: Int? = nil, onStage: (Stage) -> Void = { _ in },
        onDownload: (DownloadStatus) -> Void = { _ in }
    ) throws -> [SpeakerInterval] {
        guard isAvailable else { throw WorkerError.unavailable }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let models = support.appendingPathComponent("Golosok/Models/Diarization/fluidaudio-0.18.7")
        if duration <= (speakerCount == nil ? 30.72 : 60) {
            do {
                let result = try intervals(for: audioURL, models: models, engineSuffix: "-sortformer",
                                           onStage: onStage, onDownload: onDownload)
                if !result.isEmpty {
                    if let speakerCount {
                        if let stitched = stitchSortformerSpeakers(result, count: speakerCount) { return stitched }
                    } else {
                        return result
                    }
                }
            } catch {
                // The full-file worker can still recover labels if the short-file worker fails.
                AppLogger.shared.warn("Recognition", "Sortformer завершился с ошибкой")
            }
        }
        let primary = try intervals(for: audioURL, models: models, engineSuffix: "", dense: duration <= 60,
                                    speakerCount: speakerCount,
                                    onStage: onStage, onDownload: onDownload)
        if speakerCount == nil, supportsShortClipRetry(duration), hasAtMostOneSpeaker(primary) {
            do {
                let retry = try intervals(for: audioURL, models: models, engineSuffix: "-sortformer",
                                          onStage: onStage, onDownload: onDownload)
                if !hasAtMostOneSpeaker(retry) { return retry }
            } catch {
                AppLogger.shared.warn("Recognition", "Повторная проверка голосов завершилась с ошибкой")
            }
        }
        return primary
    }

    static func supportsShortClipRetry(_ duration: Double) -> Bool {
        duration > 30.72 && duration <= 60
    }

    private static func hasAtMostOneSpeaker(_ intervals: [SpeakerInterval]) -> Bool {
        let bySpeaker = Dictionary(grouping: intervals, by: \.speakerID)
        let sustained = bySpeaker.values.filter { segments in
            segments.reduce(0) { $0 + max(0, $1.endSeconds - $1.startSeconds) } >= 1
        }
        return sustained.count <= 1
    }

    static func stitchSortformerSpeakers(_ intervals: [SpeakerInterval], count: Int) -> [SpeakerInterval]? {
        guard count > 0 else { return nil }
        let sorted = intervals.sorted {
            ($0.startSeconds, $0.endSeconds) < ($1.startSeconds, $1.endSeconds)
        }
        var known: [String: String] = [:]
        var stitched: [SpeakerInterval] = []
        for segment in sorted {
            if known[segment.speakerID] == nil {
                if known.count < count {
                    known[segment.speakerID] = segment.speakerID
                } else {
                    let boundary = (segment.startSeconds / 30.72).rounded() * 30.72
                    guard boundary > 0, abs(segment.startSeconds - boundary) <= 0.08,
                          let previous = stitched.last, abs(previous.endSeconds - segment.startSeconds) <= 0.08
                    else { return nil }
                    known[segment.speakerID] = previous.speakerID
                }
            }
            guard let mapped = known[segment.speakerID] else { return nil }
            stitched.append(SpeakerInterval(speakerID: mapped,
                                            startSeconds: segment.startSeconds, endSeconds: segment.endSeconds))
        }
        return Set(known.values).count == count ? stitched : nil
    }

    private static func intervals(
        for audioURL: URL, models: URL, engineSuffix: String, dense: Bool = false,
        speakerCount: Int? = nil, onStage: (Stage) -> Void,
        onDownload: (DownloadStatus) -> Void
    ) throws -> [SpeakerInterval] {
        let arguments = ["process" + engineSuffix, models.path, audioURL.path]
            + (speakerCount.map { ["--speakers", String($0)] } ?? []) + (dense ? ["--dense"] : [])
        onStage(.separatingSpeakers)
        var result = try run(arguments)
        if result.status == 3 {
            onStage(.loadingModels)
            let estimate: Int64 = engineSuffix == "-sortformer" ? 254_000_000 : 24_000_000
            let cache = models.appendingPathComponent(engineSuffix == "-sortformer" ? "sortformer" : "speaker-diarization")
            guard try run(["prepare" + engineSuffix, models.path], downloadDirectory: cache,
                          estimatedBytes: estimate, onDownload: onDownload).status == 0 else {
                throw WorkerError.failed
            }
            onStage(.separatingSpeakers)
            result = try run(arguments)
        }
        guard result.status == 0 else { throw WorkerError.failed }
        let response = try JSONDecoder().decode(Response.self, from: result.output)
        guard response.schemaVersion == 1 else { throw WorkerError.invalidResponse }
        return response.segments
    }

    private static func run(
        _ arguments: [String], downloadDirectory: URL? = nil, estimatedBytes: Int64 = 0,
        onDownload: (DownloadStatus) -> Void = { _ in }
    ) throws -> (status: Int32, output: Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = helperURL
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let initialBytes = downloadDirectory.map(directorySize) ?? 0
        let started = ProcessInfo.processInfo.systemUptime
        try process.run()
        if let downloadDirectory {
            while process.isRunning {
                let downloaded = max(0, directorySize(downloadDirectory) - initialBytes)
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                let rate = elapsed > 1 && downloaded > 0 ? Double(downloaded) / elapsed : 0
                let remaining = rate > 0 ? Double(max(0, estimatedBytes - downloaded)) / rate : nil
                onDownload(DownloadStatus(downloadedBytes: downloaded,
                                          estimatedTotalBytes: estimatedBytes, remainingSeconds: remaining))
                Thread.sleep(forTimeInterval: 0.35)
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let status = process.terminationReason == .exit ? process.terminationStatus : -1
        return (status, data)
    }

    private static func directorySize(_ directory: URL) -> Int64 {
        guard let files = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var bytes: Int64 = 0
        for case let url as URL in files {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            bytes += Int64(values.fileSize ?? 0)
        }
        return bytes
    }

    static func assignSpeakers(to words: [TimedWord], intervals: [SpeakerInterval]) -> [TimedWord] {
        let sorted = intervals.filter {
            !$0.speakerID.isEmpty && $0.startSeconds.isFinite && $0.endSeconds.isFinite &&
            $0.endSeconds > $0.startSeconds && $0.startSeconds >= 0
        }.sorted {
            ($0.startSeconds, $0.endSeconds, $0.speakerID) < ($1.startSeconds, $1.endSeconds, $1.speakerID)
        }
        var indices: [String: Int] = [:]
        var nextInterval = 0
        var active: [SpeakerInterval] = []
        var previous: SpeakerInterval?
        return words.map { word in
            guard word.start.isFinite, word.end.isFinite, word.end > word.start else { return word }
            while nextInterval < sorted.count, sorted[nextInterval].startSeconds < word.end {
                active.append(sorted[nextInterval])
                nextInterval += 1
            }
            active.removeAll { interval in
                guard interval.endSeconds <= word.start else { return false }
                if let last = previous {
                    if interval.endSeconds > last.endSeconds { previous = interval }
                } else {
                    previous = interval
                }
                return true
            }

            let duration = word.end - word.start
            var overlap: [String: Double] = [:]
            for interval in active {
                let shared = min(interval.endSeconds, word.end) - max(interval.startSeconds, word.start)
                if shared > 0 { overlap[interval.speakerID, default: 0] += shared }
            }
            let ranked = overlap.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            let speaker: String
            if let best = ranked.first, best.value >= duration * 0.1 {
                let runnerUp = ranked.dropFirst().first?.value ?? 0
                // Leave genuinely overlapping voices unassigned instead of inventing a speaker.
                guard best.value >= runnerUp * 1.5,
                      best.value - runnerUp >= duration * 0.1 else { return word }
                speaker = best.key
            } else {
                // Diarizer boundaries can miss a short word between two speech intervals.
                if !ranked.isEmpty && duration <= 1.2 { return word }
                let before = previous.map { ($0.speakerID, word.start - $0.endSeconds) }
                let after = nextInterval < sorted.count
                    ? (sorted[nextInterval].speakerID, sorted[nextInterval].startSeconds - word.end) : nil
                if duration > 1.2 {
                    // Some ASR word timings include a long silence after the spoken word.
                    guard let before, before.1 <= 0.25,
                          active.allSatisfy({ $0.startSeconds - word.start > 0.6 }),
                          nextInterval == sorted.count || sorted[nextInterval].startSeconds - word.start > 0.6
                    else { return word }
                    speaker = before.0
                } else {
                    let candidates = [before, after].compactMap { $0 }.sorted { $0.1 < $1.1 }
                    guard let closest = candidates.first, closest.1 <= 0.25 else { return word }
                    if candidates.count > 1, candidates[1].0 != closest.0,
                       candidates[1].1 - closest.1 < 0.15 { return word }
                    speaker = closest.0
                }
            }

            let number = indices[speaker] ?? indices.count + 1
            indices[speaker] = number
            var labeled = word
            labeled.speaker = number
            return labeled
        }
    }

    static func turnWordIndices(in words: [TimedWord]) -> [[Int]] {
        let tracks = Dictionary(grouping: words.indices, by: { words[$0].track })
        return tracks.values.flatMap { track -> [[Int]] in
            guard !track.isEmpty else { return [] }
            var turns: [[Int]] = []
            var start = 0
            for position in track.indices.dropFirst() {
                let previous = words[track[position - 1]]
                let next = words[track[position]]
                let automaticBreak = next.turnGroup == nil &&
                    (next.start - previous.end > 1.2 || position - start >= 80)
                if next.speaker != previous.speaker || next.turnGroup != previous.turnGroup || automaticBreak {
                    turns.append(Array(track[start..<position]))
                    start = position
                }
            }
            turns.append(Array(track[start...]))
            return turns
        }.sorted {
            let left = words[$0[0]]
            let right = words[$1[0]]
            return (left.start, left.track ?? -1, $0[0]) < (right.start, right.track ?? -1, $1[0])
        }
    }

    static func turns(in words: [TimedWord]) -> [ArraySlice<TimedWord>] {
        turnWordIndices(in: words).map { ArraySlice($0.map { words[$0] }) }
    }
}
