import Foundation

struct TranscriptTurn: Identifiable, Sendable {
    let id: UUID
    let indices: [Int]
    let speaker: Int?
    let track: Int?
    let start: Double
    let text: String
}

struct TranscriptDocument: Sendable {
    private(set) var timings: TimingFilePayload
    private(set) var turns: [TranscriptTurn] = []
    var linkedText: String?

    init(timings: TimingFilePayload, text: String, independent: Bool) {
        var words = timings.words
        var ids = Set<UUID>()
        for i in words.indices {
            if let id = words[i].wordID, ids.insert(id).inserted { continue }
            words[i].wordID = UUID()
        }
        self.timings = timings
        if !independent, text.split(whereSeparator: \.isWhitespace).elementsEqual(words.map(\.text), by: { $0 == $1 }) {
            linkedText = text
        }
        rebuild(words)
    }

    private mutating func rebuild(_ words: [TimedWord]) {
        timings = TimingFilePayload(words: words, duration: timings.duration,
                                    schemaVersion: timings.schemaVersion, speakerNames: timings.speakerNames)
        var seen = Set<UUID>()
        turns = FileDiarization.turnWordIndices(in: words).map { indices in
            let first = words[indices[0]]
            let candidate = first.turnGroup ?? first.wordID!
            return TranscriptTurn(id: seen.insert(candidate).inserted ? candidate : first.wordID!,
                                  indices: indices, speaker: first.speaker, track: first.track, start: first.start,
                                  text: indices.map { words[$0].text }.joined(separator: " "))
        }
    }

    static func line(_ string: String) -> String {
        string.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func name(_ speaker: Int?) -> String {
        guard let speaker else { return String(localized: "Участник не определён") }
        let value = Self.line(timings.speakerNames?[speaker] ?? "")
        return value.isEmpty ? String(localized: "Участник \(speaker)") : value
    }

    func dialogue(draftID: UUID? = nil, draft: String = "") -> String {
        turns.compactMap { turn -> String? in
            let text = Self.line(turn.id == draftID ? draft : turn.text)
            return text.isEmpty ? nil : "\(name(turn.speaker)): \(text)"
        }.joined(separator: "\n")
    }

    mutating func rename(_ number: Int, to value: String) {
        var names = timings.speakerNames ?? [:]
        let trimmed = Self.line(value)
        names[number] = trimmed.isEmpty ? nil : trimmed
        timings.speakerNames = names
    }

    mutating func assign(_ id: UUID, to number: Int) -> UUID? {
        guard let turn = turns.first(where: { $0.id == id }), let firstIndex = turn.indices.first else { return nil }
        var words = timings.words
        for index in turn.indices { words[index].speaker = number }
        rebuild(words)
        return turns.first { $0.indices.contains(firstIndex) }?.id
    }

    mutating func merge(_ id: UUID, into target: UUID) -> UUID? {
        guard let i = turns.firstIndex(where: { $0.id == id }),
              let j = turns.firstIndex(where: { $0.id == target }), abs(i - j) == 1,
              turns[i].track == turns[j].track, let speaker = turns[j].speaker else { return nil }
        let group = UUID()
        var words = timings.words
        for index in turns[i].indices + turns[j].indices {
            words[index].speaker = speaker
            words[index].turnGroup = group
        }
        rebuild(words)
        return group
    }

    mutating func edit(_ id: UUID, text: String) {
        guard let turn = turns.first(where: { $0.id == id }) else { return }
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, tokens.joined(separator: " ") != turn.text else { return }
        let old = turn.indices.map { timings.words[$0] }
        let replacement = Self.align(tokens, with: old, group: id)
        let removed = Set(turn.indices)
        var words: [TimedWord] = []
        for i in timings.words.indices {
            if i == turn.indices.first { words.append(contentsOf: replacement) }
            if !removed.contains(i) { words.append(timings.words[i]) }
        }
        words.sort { $0.start < $1.start }
        // Change only a contiguous, verified token range. Never guess among repeated phrases.
        if let text = linkedText {
            let slices = text.split(whereSeparator: \.isWhitespace)
            let first = turn.indices[0], last = turn.indices.last!
            linkedText = nil
            if last - first + 1 == turn.indices.count, slices.indices.contains(last) {
                let range = slices[first].startIndex..<slices[last].endIndex
                let changed = text.replacingCharacters(in: range, with: tokens.joined(separator: " "))
                if changed.split(whereSeparator: \.isWhitespace).elementsEqual(words.map(\.text), by: { $0 == $1 }) {
                    linkedText = changed
                }
            }
        }
        rebuild(words)
    }

    private static func align(_ tokens: [String], with old: [TimedWord], group: UUID) -> [TimedWord] {
        let first = old[0]
        let end = old.map(\.end).max() ?? first.end
        var anchors: [Int: TimedWord] = [:]
        // Bound difference computation for large pastes. Keep common ends even for very long turns.
        if max(tokens.count, old.count) <= 512 {
            let changes = tokens.difference(from: old.map(\.text))
            let deleted = Set(changes.removals.map { change -> Int in
                if case let .remove(i, _, _) = change { return i }
                return -1
            })
            let added = Set(changes.insertions.map { change -> Int in
                if case let .insert(i, _, _) = change { return i }
                return -1
            })
            for (i, j) in zip(tokens.indices.filter { !added.contains($0) }, old.indices.filter { !deleted.contains($0) }) {
                anchors[i] = old[j]
            }
        } else {
            for (i, j) in zip(tokens.indices, old.indices) {
                guard tokens[i] == old[j].text else { break }
                anchors[i] = old[j]
            }
            for (i, j) in zip(tokens.indices.reversed(), old.indices.reversed()) {
                guard tokens[i] == old[j].text, anchors[i] == nil, anchors[j] == nil else { break }
                anchors[i] = old[j]
            }
        }
        var result: [TimedWord] = []
        while result.count < tokens.count {
            let start = result.count
            if var word = anchors[start] {
                word.turnGroup = group
                if start != 0 && word.wordID == first.wordID { word.wordID = UUID() }
                result.append(word)
                continue
            }
            var stop = start + 1
            while stop < tokens.count && anchors[stop] == nil { stop += 1 }
            let left = min(result.last?.end ?? first.start, anchors[stop]?.start ?? end)
            let step = max(0, (anchors[stop]?.start ?? end) - left) / Double(stop - start)
            for i in start..<stop {
                result.append(TimedWord(text: tokens[i], start: left + Double(i - start) * step,
                                        end: left + Double(i - start + 1) * step, speaker: first.speaker,
                                        track: first.track, turnGroup: group, wordID: UUID()))
            }
        }
        result[0].wordID = first.wordID
        return result
    }
}
