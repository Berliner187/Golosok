import Foundation
import Testing
@testable import Golosok

struct TranscriptTests {
    private func example() -> TimingFilePayload {
        TimingFilePayload(words: [
            TimedWord(text: "Да.", start: 0, end: 0.4, speaker: 1),
            TimedWord(text: "Да.", start: 2, end: 2.4, speaker: 2),
            TimedWord(text: "Верно?", start: 2.8, end: 3, speaker: 2)
        ], duration: 3, schemaVersion: 2, speakerNames: [1: "  Анна\nБ. ", 2: "Иван"])
    }

    @Test func dialogueAndExactReplacement() {
        var doc = TranscriptDocument(timings: example(), text: "Да.\nДа. Верно?", independent: false)
        #expect(doc.dialogue() == "Анна Б.: Да.\nИван: Да. Верно?")
        let id = doc.turns[1].id
        doc.edit(id, text: "Нет.\nВерно?")
        #expect(doc.linkedText == "Да.\nНет. Верно?")
        #expect(doc.turns[1].id == id)
        #expect(doc.timings.words.last?.start == 2.8)
        doc.edit(id, text: "  ")
        #expect(doc.turns[1].text == "Нет. Верно?")
    }

    @Test func mergeRespectsExplicitBoundaries() {
        let words = (0..<82).map { i in
            TimedWord(text: "a", start: Double(i), end: Double(i + 1), speaker: i == 80 ? 2 : 1)
        }
        var doc = TranscriptDocument(timings: TimingFilePayload(words: words, duration: 82, schemaVersion: 2),
                                     text: "Отдельный текст", independent: true)
        let invalidMerge = doc.merge(doc.turns[2].id, into: doc.turns[0].id)
        #expect(invalidMerge == nil)
        let merged = doc.merge(doc.turns[1].id, into: doc.turns[0].id)
        #expect(doc.turns.map(\.indices.count) == [81, 1])
        #expect(doc.turns.first?.id == merged)
        #expect(doc.linkedText == nil)
    }

    @Test func interleavedTracksDetachText() {
        let words = [
            TimedWord(text: "a", start: 0, end: 1, speaker: 1, track: 1),
            TimedWord(text: "b", start: 0.2, end: 1, speaker: 2, track: 2),
            TimedWord(text: "c", start: 1, end: 2, speaker: 1, track: 1)
        ]
        var doc = TranscriptDocument(timings: TimingFilePayload(words: words, duration: 2, schemaVersion: 2),
                                     text: "a b c", independent: false)
        let invalidMerge = doc.merge(doc.turns[1].id, into: doc.turns[0].id)
        #expect(invalidMerge == nil)
        doc.edit(doc.turns[0].id, text: "A c")
        #expect(doc.linkedText == nil)
        #expect(doc.turns[1].text == "b")
    }

    @MainActor @Test func failedSaveKeepsDraftAndRetries() async throws {
        let session = TranscriptSession()
        var fail = true
        let document = TranscriptDocument(timings: example(), text: "Да. Да. Верно?", independent: false)
        session.open(id: UUID(), document: document) { _, _, _ in
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
        }
        let id = try #require(session.document?.turns.first?.id)
        await session.begin(id)
        session.type("Новое")
        let saved = await session.finish()
        #expect(!saved)
        #expect(session.failed && session.draft == "Новое")
        fail = false
        await session.retry()
        #expect(session.canUndo && !session.hasPendingChanges)
        #expect(session.document?.turns.first?.text == "Новое")
    }

    @MainActor @Test func undoStepsFollowEditThenMerge() async throws {
        let session = TranscriptSession()
        let original = "Да. Да. Верно?"
        var stored = original
        var writes = 0
        let document = TranscriptDocument(timings: example(), text: original, independent: false)
        session.open(id: UUID(), document: document) { _, text, _ in
            if let text { stored = text }
            writes += 1
        }
        let turns = try #require(session.document?.turns)
        await session.begin(turns[1].id)
        session.type("Нет. Верно?")
        #expect(await session.finish())
        await session.merge(turns[1].id, into: turns[0].id)
        #expect(session.document?.turns.count == 1)

        await session.undo().value
        #expect(session.document?.turns.count == 2)
        #expect(stored == "Да. Нет. Верно?")
        await session.undo().value
        #expect(stored == original)
        await session.redo().value
        await session.redo().value
        #expect(session.document?.turns.count == 1)
        #expect(stored == "Да. Нет. Верно?")
        #expect(writes == 6)
    }
}
