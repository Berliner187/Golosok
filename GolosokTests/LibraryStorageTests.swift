import Foundation
import Testing
@testable import Golosok

struct LibraryStorageTests {
    private func note(_ date: String = "01.03.2026, 10:01") -> TranscriptionItem {
        TranscriptionItem(date: date, text: String(repeating: "Да. ", count: 100), duration: "60")
    }

    @Test func migrationAndInvalidStorage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let original = [note(), note("31.02.2024, 12:00")]
        defaults.set(try JSONEncoder().encode(original), forKey: "transcription_history")
        let loaded = try LibraryWriter.load(directory: folder, defaults: defaults)
        #expect(loaded.active.map(\.text) == original.map(\.text))
        #expect(loaded.active.map(\.id) == original.map(\.id))
        #expect(loaded.active[0].createdAt != nil)
        #expect(loaded.active[1].createdAt == nil)
        #expect(defaults.data(forKey: "transcription_history") == nil)
        let url = folder.appendingPathComponent("history.json")
        let corrupt = Data("{".utf8)
        try corrupt.write(to: url)
        #expect(throws: (any Error).self) { try LibraryWriter.load(directory: folder, defaults: defaults) }
        #expect(try Data(contentsOf: url) == corrupt)
    }

    @Test func expirationAndTagKeys() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        var item = note()
        #expect(item.expires(after: 30, calendar: calendar) == nil)
        item.createdAt = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 11))
        let expected = calendar.date(from: DateComponents(year: 2026, month: 3, day: 31))
        #expect(item.expires(after: 30, calendar: calendar) == expected)
        item.restoredAt = expected
        #expect(item.expires(after: 30, calendar: calendar) == calendar.date(from: DateComponents(year: 2026, month: 4, day: 30)))
        item.keepForever = true
        #expect(item.expires(after: 30, calendar: calendar) == nil)
        item.deletedAt = item.createdAt
        #expect(item.expires(after: 30, calendar: calendar) == calendar.date(from: DateComponents(year: 2026, month: 3, day: 31, hour: 11)))
        #expect(LibraryTag.key(" Проект  A ") == LibraryTag.key("проект A"))
        #expect(LibraryTag.normalize("e\u{301}") == "é")
    }

    @Test func existingLibraryBackfillsMissingDates() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let initial = try LibraryWriter.load(directory: folder, defaults: defaults)
        _ = initial
        try JSONEncoder().encode([note()]).write(to: folder.appendingPathComponent("history.json"))
        let loaded = try LibraryWriter.load(directory: folder, defaults: defaults)
        #expect(loaded.active.first?.createdAt != nil)
    }

    @Test func recoverAfterReplacementAndRetryCleanup() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let audio = folder.appendingPathComponent("Audio")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: folder)
        }
        try fm.createDirectory(at: audio, withIntermediateDirectories: true)
        let item = note()
        var snapshot = LibrarySnapshot(active: [item])
        let writer = LibraryWriter(directory: folder)
        try await writer.save(snapshot)
        let interrupted = LibraryWriter(directory: folder, afterReplacement: { _ in throw CocoaError(.fileWriteUnknown) })
        var removed = item
        removed.deletedAt = .now
        snapshot.active = []
        snapshot.index.trash = [removed]
        await #expect(throws: (any Error).self) { try await interrupted.save(snapshot) }
        let recovered = try LibraryWriter.load(directory: folder, defaults: defaults)
        #expect(recovered == snapshot)
        let original = folder.appendingPathComponent("source.wav")
        let tracks = audio.appendingPathComponent("\(item.id.uuidString).tracks")
        try Data("source".utf8).write(to: original)
        try fm.createSymbolicLink(at: tracks, withDestinationURL: original)
        snapshot.index.trash = []
        snapshot.index.pendingRemoval.insert(item.id)
        let retry = LibraryWriter(directory: folder)
        try await retry.save(snapshot)
        #expect(await retry.clean([item.id]).isEmpty)
        try fm.removeItem(at: tracks)
        #expect(await retry.clean([item.id]) == [item.id])
        #expect(try Data(contentsOf: original) == Data("source".utf8))
    }
}
