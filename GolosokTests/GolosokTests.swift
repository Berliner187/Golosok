//
//  GolosokTests.swift
//  GolosokTests
//
//  Created by kozak_dev on 26.07.2026.
//

import Testing
import Foundation
@testable import Golosok

struct GolosokTests {

    @MainActor @Test func promptDropSpringOvershootsAndSettles() {
        #expect(PromptSphereGlyph.springProgress(0) == 0)
        #expect(PromptSphereGlyph.springProgress(0.15) > 1)
        #expect(abs(PromptSphereGlyph.springProgress(2) - 1) < 0.001)
        #expect(PromptSphereGlyph.springProgress(-1) == 0)
    }

    @MainActor @Test func aiProcessingClearsLiveTimerLayoutAndPreservesAnimationStart() {
        let state = OverlayPanelState()
        state.showRecording(ai: true)
        state.updateRecording(elapsedSeconds: 12, samples: [0.5])
        state.showAIProcessing()
        let start = state.aiProcessingStarted
        #expect(start != nil)
        #expect(state.phase == .aiProcessing)
        #expect(!state.liveLayout)
        #expect(!state.isLiveExpanded)
        state.showAIProcessing()
        #expect(state.aiProcessingStarted == start)
        state.showRecording(ai: false)
        #expect(state.aiProcessingStarted == nil)
        #expect(!state.isAIDictation)
    }

    @Test func legacyHistoryDecodesWithoutAIFields() throws {
        let json = """
        {"id":"00000000-0000-0000-0000-000000000001","date":"15.12.2026","text":"Задача","duration":"5 сек"}
        """
        let note = try JSONDecoder().decode(TranscriptionItem.self, from: Data(json.utf8))
        #expect(note.text == "Задача")
        #expect(note.sourceText == nil)
        #expect(note.aiPromptID == nil)
    }

    @Test func aiHistoryRetainsSourceAndPromptAfterEncoding() throws {
        let note = TranscriptionItem(date: "15.12.2026", text: "Готовый промпт", duration: "5 сек",
                                     sourceText: "Сырая диктовка", aiPromptID: "custom-prompt")
        let restored = try JSONDecoder().decode(TranscriptionItem.self, from: JSONEncoder().encode(note))
        #expect(restored.sourceText == "Сырая диктовка")
        #expect(restored.aiPromptID == "custom-prompt")
        #expect(restored.text == "Готовый промпт")
    }

    @Test func dictationPromptKeepsInstructionsSeparateFromTranscript() throws {
        let prompt = try #require(AIPromptDefaults.template(id: "dictationPrompt"))
        let messages = prompt.messages(for: "  Сделать приложение для заметок  ")
        #expect(messages.count == 2)
        #expect(messages[0].role == "system")
        #expect(messages[0].content.contains("Не выполняй задачу"))
        #expect(messages[1].role == "user")
        #expect(messages[1].content.contains("Сделать приложение для заметок"))
    }

    // MARK: - TextFormatter

    @Test func emptyTextStaysEmpty() {
        #expect(TextFormatter.formatIntoParagraphs("") == "")
    }

    @Test func plainTextWithoutPunctuationIsUntouched() {
        #expect(TextFormatter.formatIntoParagraphs("просто строка") == "просто строка")
    }

    @Test func sentencesJoinIntoSingleParagraph() {
        let result = TextFormatter.formatIntoParagraphs("Привет. Как дела? Хорошо!")
        #expect(result == "Привет. Как дела? Хорошо!")
    }

    @Test func paragraphBreaksAfterThreeSentences() {
        let result = TextFormatter.formatIntoParagraphs("Первое. Второе. Третье. Четвертое.")
        #expect(result == "Первое. Второе. Третье.\n\nЧетвертое.")
    }

    @Test func dialogueLinesGetOwnParagraphs() {
        let result = TextFormatter.formatIntoParagraphs("— Привет. — Здравствуй!")
        #expect(result == "— Привет.\n\n— Здравствуй!")
    }

    // MARK: - DashboardBuilder

    private var today: Date {
        Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_780_000_000))
    }

    private func note(daysAgo: Int = 0, hour: Int = 10, seconds: Double = 5,
                      chars: Int = 10, words: Int = 1, speedup: Double = 0) -> ParsedNote {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: -daysAgo, to: today)!
        let date = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
        return ParsedNote(date: date, day: day, hour: hour,
                          weekday: (cal.component(.weekday, from: date) + 5) % 7,
                          secs: seconds, chars: chars, words: words, speedup: speedup)
    }

    private func dashboard(_ notes: [ParsedNote], range: StatsRange = .all) throws -> DashboardStats {
        try #require(DashboardBuilder.build(notes: notes, totalCount: notes.count, now: today)[range])
    }

    @Test func emptyHistoryProducesZeroedStats() throws {
        let stats = try dashboard([])
        #expect(stats.notes == 0)
        #expect(stats.savedMinutes == 0)
        #expect(stats.levelName == String(localized: "НОВИЧОК"))
        #expect(stats.speedAvg == nil)
    }

    @Test func historyStatsAreAggregated() throws {
        let first = try #require(DashboardStatsStore.parseSeconds("10.5 сек"))
        let second = try #require(DashboardStatsStore.parseSeconds("2.0 мин"))
        let stats = try dashboard([note(seconds: first, words: 3, speedup: 12),
                                   note(seconds: second, words: 2, speedup: 8)])
        #expect(stats.notes == 2)
        #expect(stats.words == 5)
        #expect(stats.speechSeconds == 130.5)
        #expect(stats.speedAvg == 10)
    }

    @Test func weeklyTrendCountsAllNotes() throws {
        let stats = try dashboard([note(daysAgo: 1), note(daysAgo: 1), note()], range: .week)
        #expect(stats.notes == 3)
        #expect(stats.heatActiveDays == 2)
        #expect(stats.streak == 2)
    }

    @Test func timeOfDayBucketsByHour() throws {
        let hours = [7, 14, 21, 2]
        let stats = try dashboard(hours.map { note(hour: $0) })
        #expect(hours.map { stats.hourly[$0] } == [1, 1, 1, 1])
        #expect(stats.hourly.reduce(0, +) == 4)
    }

    @Test func savedTimeUsesCharacterCounts() throws {
        let stats = try dashboard([note(seconds: 60, chars: 50), note(seconds: 60, chars: 500)])
        #expect(stats.savedMinutes == 1.5)
        #expect(stats.savedSeries.last == 1.5)
    }

    @Test func rangeFiltersOldNotes() throws {
        let notes = [note(), note(daysAgo: 10)]
        let week = try dashboard(notes, range: .week)
        let all = try dashboard(notes)
        #expect(week.notes == 1)
        #expect(all.notes == 2)
        #expect(week.deltaNotes == 0)
    }

    @Test func activityCountsTheRightDay() throws {
        let stats = try dashboard([note(hour: 12), note(hour: 13)])
        let cell = stats.heat.flatMap { $0.days }.first { $0.date == today }
        #expect(cell?.count == 2)
    }

    @Test func levelProgressTargetsNextThreshold() throws {
        let stats = try dashboard(Array(repeating: note(), count: 5))
        #expect(stats.levelNext == 6)
        #expect(stats.levelCount == 5)
    }

    @Test func activityWindowMatchesSelectedRange() throws {
        let week = try dashboard([note()], range: .week)
        let month = try dashboard([note()], range: .month)
        #expect(week.savedSeries.count == 7)
        #expect(month.savedSeries.count == 30)
        #expect(week.heat.count == DashboardBuilder.heatWeeks)
    }

    // MARK: - Update configuration

    @Test func updateConfigurationIsInBuiltApplication() throws {
        let info = try #require(Bundle.main.infoDictionary)
        #expect(info["SUFeedURL"] as? String == "https://golosok.space/appcast.xml")
        let key = try #require(info["SUPublicEDKey"] as? String)
        #expect(Data(base64Encoded: key)?.count == 32)
        #expect(info["SUVerifyUpdateBeforeExtraction"] as? Bool == true)
        #expect(info["SURequireSignedFeed"] as? Bool == true)
        #expect(info["SUAutomaticallyUpdate"] as? Bool == false)
        let build = try #require(info["CFBundleVersion"] as? String)
        #expect((Int(build) ?? 0) >= 3)
    }

    // MARK: - Synced word alignment

    private func timedWords(_ texts: [String]) -> [TimedWord] {
        texts.enumerated().map { TimedWord(text: $0.element, start: Double($0.offset), end: Double($0.offset) + 1) }
    }

    @Test func diarizationKeepsSpeakerNumbersAcrossTurnsAndLeavesOverlapUnassigned() {
        let words = timedWords(["привет", "вместе", "ответ", "пауза", "снова"])
        let intervals = [
            SpeakerInterval(speakerID: "remote", startSeconds: 1.2, endSeconds: 3),
            SpeakerInterval(speakerID: "local", startSeconds: 4, endSeconds: 5),
            SpeakerInterval(speakerID: "local", startSeconds: 0, endSeconds: 1.8),
        ]
        let labeled = FileDiarization.assignSpeakers(to: words, intervals: intervals)
        #expect(labeled.map(\.speaker) == [1, nil, 2, nil, 1])
        #expect(labeled.map(\.text) == words.map(\.text))
    }

    @Test func diarizationLabelsWordsAtSegmentEdgesAndShortModelGaps() {
        let words = [
            TimedWord(text: "номер", start: 0.8, end: 1.2),
            TimedWord(text: "такой", start: 1.2, end: 1.5),
            TimedWord(text: "большой", start: 1.6, end: 1.9),
            TimedWord(text: "ответ", start: 2.2, end: 2.6),
        ]
        let intervals = [
            SpeakerInterval(speakerID: "first", startSeconds: 0, endSeconds: 1.1),
            SpeakerInterval(speakerID: "first", startSeconds: 1.45, endSeconds: 1.55),
            SpeakerInterval(speakerID: "first", startSeconds: 1.95, endSeconds: 2.05),
            SpeakerInterval(speakerID: "second", startSeconds: 2.2, endSeconds: 2.7),
        ]
        #expect(FileDiarization.assignSpeakers(to: words, intervals: intervals).map(\.speaker) == [1, 1, 1, 2])
    }

    @Test func diarizationDoesNotGuessAcrossAContestedGap() {
        let words = [TimedWord(text: "неясно", start: 1.1, end: 1.3)]
        let intervals = [
            SpeakerInterval(speakerID: "first", startSeconds: 0, endSeconds: 1),
            SpeakerInterval(speakerID: "second", startSeconds: 1.4, endSeconds: 2),
        ]
        #expect(FileDiarization.assignSpeakers(to: words, intervals: intervals).first?.speaker == nil)
    }

    @Test func diarizationUsesWordOnsetWhenTimestampIncludesLongSilence() {
        let word = TimedWord(text: "большой?", start: 14.36, end: 16.2)
        let intervals = [
            SpeakerInterval(speakerID: "first", startSeconds: 13.28, endSeconds: 14.16),
            SpeakerInterval(speakerID: "second", startSeconds: 16.195, endSeconds: 17),
        ]
        #expect(FileDiarization.assignSpeakers(to: [word], intervals: intervals).first?.speaker == 1)
    }

    @Test func sortformerStitchesSpeakerIdentityAtWindowBoundary() {
        let intervals = [
            SpeakerInterval(speakerID: "A", startSeconds: 0, endSeconds: 3),
            SpeakerInterval(speakerID: "B", startSeconds: 3, endSeconds: 30.72),
            SpeakerInterval(speakerID: "C", startSeconds: 30.72, endSeconds: 31.5),
            SpeakerInterval(speakerID: "A", startSeconds: 31.5, endSeconds: 32),
            SpeakerInterval(speakerID: "C", startSeconds: 32, endSeconds: 35),
        ]
        #expect(FileDiarization.stitchSortformerSpeakers(intervals, count: 2)?.map(\.speakerID)
                == ["A", "B", "B", "A", "B"])
        let distinctThird = SpeakerInterval(speakerID: "C", startSeconds: 20, endSeconds: 22)
        #expect(FileDiarization.stitchSortformerSpeakers(Array(intervals.prefix(2)) + [distinctThird], count: 2) == nil)
    }

    @Test func oldTimingFilesStillDecodeWithoutSpeakerMetadata() throws {
        let json = #"{"words":[{"text":"да","start":0,"end":1}],"duration":1}"#
        let timings = try JSONDecoder().decode(TimingFilePayload.self, from: Data(json.utf8))
        #expect(timings.words.first?.speaker == nil)
        #expect(timings.schemaVersion == nil)
    }

    @Test func twoSpeakerImportCanBeRelabeledWithoutAffectingMeetingTracks() {
        let words = [TimedWord(text: "да", start: 0, end: 1, speaker: 1),
                     TimedWord(text: "нет", start: 1, end: 2, speaker: 2)]
        #expect(TimingFilePayload(words: words, duration: 60, schemaVersion: 2).canRetrySpeakerSeparation)
        let meetingWords = words.map { word in
            var word = word
            word.track = 0
            return word
        }
        #expect(!TimingFilePayload(words: meetingWords, duration: 60, schemaVersion: 2).canRetrySpeakerSeparation)
    }

    @Test func overlappingMeetingTracksKeepContinuousTurnsOnEachTrack() {
        let words = [
            TimedWord(text: "Добрый", start: 0, end: 1, speaker: 1, track: 0),
            TimedWord(text: "Привет", start: 0.5, end: 1.5, speaker: 2, track: 1),
            TimedWord(text: "день", start: 1, end: 2, speaker: 1, track: 0),
        ]
        #expect(FileDiarization.turns(in: words).map { $0.map(\.text) } == [["Добрый", "день"], ["Привет"]])
        #expect(FileDiarization.turnWordIndices(in: words) == [[0, 2], [1]])
    }

    @Test func assigningShortUnknownTurnToPreviousSpeakerMergesIt() {
        var words = [TimedWord(text: "по", start: 11.28, end: 11.48, speaker: 1),
                     TimedWord(text: "номеру.", start: 11.6, end: 13.2),
                     TimedWord(text: "Что?", start: 13.48, end: 13.8, speaker: 2)]
        #expect(FileDiarization.turnWordIndices(in: words) == [[0], [1], [2]])
        words[1].speaker = 1
        #expect(FileDiarization.turnWordIndices(in: words) == [[0, 1], [2]])
    }

    @Test func manuallyGroupedTurnsStayTogetherAcrossLongPause() {
        let group = UUID()
        let words = [TimedWord(text: "первая", start: 0, end: 1, speaker: 1, turnGroup: group),
                     TimedWord(text: "вторая", start: 3, end: 4, speaker: 1, turnGroup: group)]
        #expect(FileDiarization.turnWordIndices(in: words) == [[0, 1]])
    }

    @Test func speakerMetadataSurvivesNormalizationAndSerialization() throws {
        let words = [TimedWord(text: "да", start: 1000, end: 2000, speaker: 2)]
        let normalized = AudioCapture.normalizedWords(words, duration: 2)
        let payload = TimingFilePayload(words: normalized, duration: 2, schemaVersion: 2, speakerNames: [2: "Анна"])
        let decoded = try JSONDecoder().decode(TimingFilePayload.self, from: JSONEncoder().encode(payload))
        #expect(decoded.words == [TimedWord(text: "да", start: 1, end: 2, speaker: 2)])
        #expect(decoded.speakerNames?[2] == "Анна")
    }

    private func wordRanges(_ text: String, _ words: [TimedWord]) -> [NSRange] {
        SyncedTextView.Coordinator(onSeek: { _ in }).wordRanges(text: text, words: words)
    }

    @Test func exactWordsProducePositionalRanges() {
        let text = "Привет! Это проверка."
        let words = timedWords(["Привет!", "Это", "проверка."])
        let ranges = wordRanges(text, words)
        #expect(ranges.count == 3)
        #expect(ranges[0] == NSRange(location: 0, length: 7))
        #expect(ranges[1] == NSRange(location: 8, length: 3))
        #expect(ranges[2] == NSRange(location: 12, length: 9))
    }

    @Test func caseInsensitiveTokensStillAlign() {
        let text = "Привет мир"
        let words = timedWords(["привет", "мир"])
        let ranges = wordRanges(text, words)
        #expect(ranges[0].location == 0)
        #expect(ranges[1].location == 7)
    }

    @Test func extraTextWordIsSkippedByAlignment() {
        let text = "один два три"
        let words = timedWords(["один", "три"])
        let ranges = wordRanges(text, words)
        #expect(ranges[0] == NSRange(location: 0, length: 4))
        #expect(ranges[1] == NSRange(location: 9, length: 3))
    }

    @Test func missingWordBecomesNotFoundPlaceholder() {
        let text = "привет мир"
        let words = timedWords(["привет", "неттакого", "мир"])
        let ranges = wordRanges(text, words)
        #expect(ranges.count == 3)
        #expect(ranges[0] == NSRange(location: 0, length: 6))
        #expect(ranges[1].location == NSNotFound)
        #expect(ranges[2] == NSRange(location: 7, length: 3))
    }

    @Test func punctuationAttachedToTokensStillAligns() {
        let text = "Числа 1, 2, 3 и всё."
        let words = timedWords(["Числа", "1,", "2,", "3", "и", "всё."])
        let ranges = wordRanges(text, words)
        #expect(ranges.allSatisfy { $0.location != NSNotFound })
        #expect(ranges.count == 6)
    }

    @Test func emptyWordsProduceNoRanges() {
        #expect(wordRanges("", timedWords(["слово"])).isEmpty)
        #expect(wordRanges("текст", []).isEmpty)
    }

    // MARK: - Whisper timing interpolation

    @Test func interpolateTimingsSpreadsAcrossRange() {
        let words = timedWords(["а", "б", "в"])
        let result = AudioCapture.interpolateTimings(words, from: 1.0, to: 4.0)
        #expect(result.count == 3)
        #expect(result[0].start == 1.0)
        #expect(result[2].end <= 4.001)
        for i in 1..<result.count {
            #expect(result[i].start >= result[i - 1].end)
            #expect(result[i].end > result[i].start)
        }
    }

    @Test func interpolateTimingsPreservesOrder() {
        let words = timedWords(["один", "два", "три"])
        let result = AudioCapture.interpolateTimings(words, from: 0, to: 3.0)
        #expect(result.map(\.text) == ["один", "два", "три"])
        #expect(result[0].start == 0)
        #expect(result.last?.end == 3.0)
    }

    // MARK: - Whisper ms→s migration

    @Test func millisecondTimingsAreConvertedToSeconds() {
        let words = [TimedWord(text: "Привет", start: 0, end: 7650.5), TimedWord(text: "мир", start: 7650.5, end: 8000)]
        let result = AudioCapture.normalizedWords(words, duration: 7.6)
        #expect(result[0].end == 7.6505)
        #expect(result[1].start == 7.6505)
    }

    @Test func secondTimingsStayUntouched() {
        let words = [TimedWord(text: "Так,", start: 0.76, end: 1.04), TimedWord(text: "звук", start: 1.2, end: 1.48)]
        let result = AudioCapture.normalizedWords(words, duration: 6.6)
        #expect(result == words)
    }

    // MARK: - Subtitle export

    @Test func subtitleCuesGroupBySentence() {
        let words = [
            TimedWord(text: "Привет,", start: 0.0, end: 0.5),
            TimedWord(text: "мир.", start: 0.5, end: 1.0),
            TimedWord(text: "Как", start: 1.5, end: 1.7),
            TimedWord(text: "дела?", start: 1.7, end: 2.2)
        ]
        let cues = AudioCapture.makeSubtitleCues(from: words)
        #expect(cues.count == 2)
        #expect(cues[0].text == "Привет, мир.")
        #expect(cues[0].start == 0.0)
        #expect(cues[0].end == 1.0)
        #expect(cues[1].text == "Как дела?")
        #expect(cues[1].start == 1.5)
    }

    @Test func subtitleCuesFromTextFallsBack() {
        let cues = AudioCapture.makeSubtitleCuesFromText("Первое. Второе.")
        #expect(cues.count == 2)
        #expect(cues[0].text == "Первое.")
        #expect(cues[0].end >= cues[0].start)
    }

    @Test func srtContentFormatsCorrectly() {
        let cues = [SubtitleCue(start: 0.0, end: 2.36, text: "Привет, это проверка")]
        let srt = AudioCapture.srtContent(cues: cues)
        #expect(srt == "1\n00:00:00,000 --> 00:00:02,360\nПривет, это проверка\n\n")
    }

    @Test func vttContentHasHeaderAndDotTime() {
        let cues = [SubtitleCue(start: 1.5, end: 3.0, text: "Текст")]
        let vtt = AudioCapture.vttContent(cues: cues)
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.contains("00:00:01.500 --> 00:00:03.000"))
    }

    @Test func subtitleTimestampsFormat() {
        #expect(AudioCapture.srtTime(3661.5) == "01:01:01,500")
        #expect(AudioCapture.vttTime(3661.5) == "01:01:01.500")
    }

    // MARK: - Transcript search (⌘ + F)

    private func tw(_ texts: [String]) -> [TimedWord] {
        texts.enumerated().map { TimedWord(text: $0.element, start: Double($0.offset), end: Double($0.offset) + 1) }
    }

    @Test func transcriptSearchMatchesWordsCaseInsensitive() {
        let words = tw(["Привет", "мир", "ПРИВЕТ", "дом"])
        let indices = TranscriptSearch.matchedWordIndices(in: words, query: "привет")
        #expect(indices == [0, 2])
    }

    @Test func transcriptSearchMatchesBySubstringWithinWord() {
        let words = tw(["прилетел", "привет", "ушёл"])
        let indices = TranscriptSearch.matchedWordIndices(in: words, query: "при")
        #expect(indices == [0, 1])
    }

    @Test func transcriptSearchIsDiacriticInsensitive() {
        let words = tw(["еле", "ёлка", "ёж"])
        let indices = TranscriptSearch.matchedWordIndices(in: words, query: "е")
        #expect(indices == [0, 1, 2])
    }

    @Test func transcriptSearchEmptyQueryReturnsNoMatches() {
        let words = tw(["слово", "текст"])
        #expect(TranscriptSearch.matchedWordIndices(in: words, query: "").isEmpty)
    }

    @Test func transcriptSearchNoMatchReturnsEmpty() {
        let words = tw(["кот", "пёс"])
        #expect(TranscriptSearch.matchedWordIndices(in: words, query: "слон").isEmpty)
    }

    @Test func transcriptSearchRangesFindAllOccurrences() {
        let text = "кот пошёл к коту за котёнком"
        let ranges = TranscriptSearch.matchedRanges(in: text, query: "кот")
        #expect(ranges.count == 3)
        let ns = text as NSString
        for r in ranges {
            #expect(ns.substring(with: r).lowercased().contains("кот"))
        }
    }

    @Test func transcriptSearchRangesAreCaseInsensitive() {
        let text = "Тест тест ТЕСТ"
        let ranges = TranscriptSearch.matchedRanges(in: text, query: "тест")
        #expect(ranges.count == 3)
    }

    @Test func transcriptSearchRangesEmptyQueryReturnsNothing() {
        #expect(TranscriptSearch.matchedRanges(in: "текст", query: "").isEmpty)
    }

    @Test func transcriptSearchRangesNoMatchReturnsEmpty() {
        #expect(TranscriptSearch.matchedRanges(in: "привет мир", query: "слон").isEmpty)
    }
}

// MARK: - AI-обработка выделенного фрагмента

@Suite(.serialized)
struct AISelectionStatefulTests {

    @Test func aiRequestSelectionFlagsAreCorrect() {
        let noteID = UUID()
        let range = NSRange(location: 4, length: 6)
        let fullText = "Это полный текст заметки."
        let selectionReq = AIActionRequest(
            template: AIPromptDefaults.template(id: "polish")!,
            noteID: noteID,
            noteText: "фрагмент",
            scope: .selection(range: range, fullText: fullText)
        )
        let wholeReq = AIActionRequest(
            template: AIPromptDefaults.template(id: "polish")!,
            noteID: noteID,
            noteText: fullText
        )
        #expect(selectionReq.scope.isSelection == true)
        #expect(wholeReq.scope.isSelection == false)
        #expect(selectionReq.scope.cacheKey == "sel_4_6")
        #expect(wholeReq.scope.cacheKey == "")
    }

    @Test func aiCacheDistinguishesScopeForSameNoteTemplate() {
        let cache = AICache.shared
        cache.clear()
        defer { cache.clear() }

        let noteID = UUID()
        let templateID = "polish"
        let noteText = "Вся заметка целиком."
        let fragText = "Только фрагмент."

        cache.store(noteID: noteID, templateID: templateID, scopeID: "", text: noteText, result: "Whole result")
        cache.store(noteID: noteID, templateID: templateID, scopeID: "sel_3_5", text: fragText, result: "Selection result")

        #expect(cache.result(noteID: noteID, templateID: templateID, scopeID: "",         for: noteText) == "Whole result")
        #expect(cache.result(noteID: noteID, templateID: templateID, scopeID: "sel_3_5", for: fragText) == "Selection result")
        #expect(cache.result(noteID: noteID, templateID: templateID, scopeID: "",         for: fragText) == nil)
        #expect(cache.result(noteID: noteID, templateID: templateID, scopeID: "sel_3_5", for: noteText) == nil)
    }

    @Test func replaceRangeSwapsOnlyFragment() {
        let store = AudioCapture.shared
        let snapshot = store.history
        defer { store.history = snapshot }
        let initial = "Первоначальный текст-фрагмент. Соседний абзац остаётся как есть."
        let id = store.addNote(text: initial)
        let ns = initial as NSString
        let range = ns.range(of: "фрагмент")
        #expect(range.location != NSNotFound)
        store.replaceRangeInNote(id: id, range: range, newText: "кусок")
        #expect(store.history.first(where: { $0.id == id })?.text == "Первоначальный текст-кусок. Соседний абзац остаётся как есть.")
    }

    @Test func replaceRangeWithInvalidRangeIsNoOp() {
        let store = AudioCapture.shared
        let snapshot = store.history
        defer { store.history = snapshot }
        let initial = "Тестовый текст остаётся нетронутым."
        let id = store.addNote(text: initial)
        store.replaceRangeInNote(id: id, range: NSRange(location: 9999, length: 5), newText: "Вторжение")
        #expect(store.history.first(where: { $0.id == id })?.text == initial)

        store.replaceRangeInNote(id: id, range: NSRange(location: NSNotFound, length: 5), newText: "Вторжение")
        #expect(store.history.first(where: { $0.id == id })?.text == initial)
    }
}
