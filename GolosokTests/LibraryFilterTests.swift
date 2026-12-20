import Foundation
import Testing
@testable import Golosok

struct LibraryFilterTests {
    @Test func dateRangeIncludesLastLocalDayAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 18)))
        let end = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let filter = LibraryFilter(date: .range, start: start, end: end)
        let bounds = try #require(filter.bounds(calendar: calendar))
        #expect(bounds.upperBound.timeIntervalSince(bounds.lowerBound) == 47 * 3600)
        var note = TranscriptionItem(date: "", text: "Café", duration: "")
        #expect(!filter.matches(note, text: "", interval: bounds))
        note.createdAt = bounds.upperBound.addingTimeInterval(-1)
        #expect(filter.matches(note, text: "", interval: bounds))
        #expect(filter.matches(note, text: "CAFE", interval: bounds))
        note.createdAt = bounds.upperBound
        #expect(!filter.matches(note, text: "", interval: bounds))
        #expect(LibraryFilter(date: .range, start: end, end: start).bounds(calendar: calendar)?.isEmpty == true)
        let week = try #require(LibraryFilter(date: .week).bounds(now: end, calendar: calendar))
        #expect(calendar.dateComponents([.day], from: week.lowerBound, to: week.upperBound).day == 7)
    }

    @Test func tagMatchingCombinesWithText() {
        let a = UUID(), b = UUID()
        var filter = LibraryFilter(tags: [a, b])
        var note = TranscriptionItem(date: "", text: "Проект", duration: "", tagIDs: [a])
        #expect(filter.matches(note, text: "проект", interval: nil))
        #expect(!filter.matches(note, text: "другое", interval: nil))
        filter.all = true
        #expect(!filter.matches(note, text: "", interval: nil))
        note.tagIDs = [b, a]
        #expect(filter.matches(note, text: "", interval: nil))
        filter.select(nil, withoutTags: true)
        #expect(!filter.matches(note, text: "", interval: nil))
        note.tagIDs = nil
        #expect(filter.matches(note, text: "", interval: nil))
        filter.select(nil)
        #expect(!filter.active)
    }

    @MainActor @Test func newerLibrarySnapshotSupersedesDebouncedSearch() async throws {
        let browser = LibraryBrowser()
        let old = TranscriptionItem(date: "", text: "abc", duration: "")
        let latest = TranscriptionItem(date: "", text: "abc", duration: "")
        browser.text = "abc"
        browser.refresh([old], debounce: true)
        browser.refresh([latest])
        for _ in 0..<100 where browser.searching { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.matches == [latest.id])
        browser.showTrash = true
        #expect(browser.text.isEmpty)
        browser.text = "другое"
        browser.showTrash = false
        #expect(browser.text == "abc")
    }

    @MainActor @Test func changingUnreadStateDoesNotRestartSizeFilteredHistory() async throws {
        let browser = LibraryBrowser()
        browser.filter.duration = .short
        browser.filter.order = .characters
        var short = TranscriptionItem(date: "", text: "Короткая", duration: "12 сек", isUnread: true)
        let larger = TranscriptionItem(date: "", text: "Больше символов", duration: "20 сек")
        let excluded = TranscriptionItem(date: "", text: "22 минуты", duration: "22 мин")
        browser.refresh([short, larger, excluded])
        for _ in 0..<100 where browser.searching { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.rows.map(\.id) == [larger.id, short.id])
        #expect(browser.matches == [short.id, larger.id])

        short.isUnread = false
        browser.refresh([short, larger, excluded])
        #expect(!browser.searching)
        #expect(browser.rows.map(\.id) == [larger.id, short.id])
        #expect(browser.rows.last?.isUnread == false)
    }
}
