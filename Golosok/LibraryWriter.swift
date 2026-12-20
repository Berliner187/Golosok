import Foundation
import CryptoKit

struct LibraryTag: Identifiable, Hashable, Codable, Sendable {
    var id = UUID()
    var name: String

    static func normalize(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
    }

    static func key(_ name: String) -> String {
        normalize(name).folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct LibraryIndex: Codable, Sendable, Equatable {
    var version = 1
    var tags: [LibraryTag] = []
    var retentionDays = 0
    var autoEmptyTrash = false
    var trash: [TranscriptionItem] = []
    var pendingRemoval: Set<UUID> = []
}

struct LibrarySnapshot: Sendable, Equatable {
    var active: [TranscriptionItem] = []
    var index = LibraryIndex()

    func validate() throws {
        let ids = active.map(\.id) + index.trash.map(\.id) + index.pendingRemoval
        guard index.version == 1, [0, 30, 90, 180, 365].contains(index.retentionDays),
              Set(ids).count == ids.count, active.allSatisfy({ $0.deletedAt == nil }),
              index.trash.allSatisfy({ $0.deletedAt != nil }),
              Set(index.tags.map(\.id)).count == index.tags.count,
              Set(index.tags.map { LibraryTag.key($0.name) }).count == index.tags.count
        else { throw CocoaError(.fileReadCorruptFile) }
    }
}

extension TranscriptionItem {
    mutating func registerEdit(at now: Date = .now) {
        modifiedAt = now
        revision = (revision ?? 0) + 1
    }

    func expires(after days: Int, calendar: Calendar = .current) -> Date? {
        guard days > 0 else { return nil }
        let base: Date
        if let deletedAt { return calendar.date(byAdding: .day, value: days, to: deletedAt) }
        else {
            guard keepForever != true, let createdAt else { return nil }
            base = max(createdAt, modifiedAt ?? createdAt, restoredAt ?? createdAt)
        }
        return calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: base))
    }
}

/// Replayable redo log. Each entry carries its replacement bytes, so there are no
/// unreferenced staging files to discover or delete after a crash.
actor LibraryWriter {
    #if DEBUG
    private static let testRoot: URL? = {
        let process = ProcessInfo.processInfo
        if let path = process.environment["GOLOSOK_UI_TEST_LIBRARY"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if process.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appendingPathComponent("GolosokTests-\(process.processIdentifier)", isDirectory: true)
        }
        return nil
    }()
    #endif

    static var root: URL {
        #if DEBUG
        if let testRoot { return testRoot }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Golosok", isDirectory: true)
    }

    private let directory: URL
    private var previous: LibrarySnapshot?
    private let afterReplacement: (@Sendable (Int) throws -> Void)?

    init(directory: URL = LibraryWriter.root, afterReplacement: (@Sendable (Int) throws -> Void)? = nil) {
        self.directory = directory
        self.afterReplacement = afterReplacement
    }

    private struct Entry: Codable {
        let file: String
        let old: Data?
        let replacement: Data
        let checksum: Data
    }

    private struct Journal: Codable {
        let id: UUID
        let entries: [Entry]
    }

    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private static func check(_ url: URL) throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    private static func read(_ url: URL) throws -> Data? {
        try check(url)
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private static func verify(_ data: Data, file: String) throws {
        switch file {
        case "history.json": _ = try JSONDecoder().decode([TranscriptionItem].self, from: data)
        case "library.json":
            guard try JSONDecoder().decode(LibraryIndex.self, from: data).version == 1 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        default:
            guard let id = UUID(uuidString: String(file.dropFirst(6).prefix(36))),
                  file == "Audio/\(id.uuidString).segments.json" else { throw CocoaError(.fileReadCorruptFile) }
            _ = try JSONDecoder().decode(TimingFilePayload.self, from: data)
        }
    }

    private static func replay(in directory: URL, hook: (@Sendable (Int) throws -> Void)? = nil) throws {
        let url = directory.appendingPathComponent("library-journal.json")
        guard let bytes = try read(url) else { return }
        let journal = try JSONDecoder().decode(Journal.self, from: bytes)
        for entry in journal.entries {
            try verify(entry.replacement, file: entry.file)
            guard digest(entry.replacement) == entry.checksum else { throw CocoaError(.fileReadCorruptFile) }
        }
        for (index, entry) in journal.entries.enumerated() {
            let target = directory.appendingPathComponent(entry.file)
            try check(target.deletingLastPathComponent())
            let current = try read(target).map(digest)
            if current == entry.checksum { continue }
            guard current == entry.old else { throw CocoaError(.fileWriteFileExists) }
            try entry.replacement.write(to: target, options: .atomic)
            guard try read(target).map(digest) == entry.checksum else { throw CocoaError(.fileWriteUnknown) }
            try hook?(index)
        }
        try FileManager.default.removeItem(at: url)
    }

    private static func write(_ files: [(String, Data)], in directory: URL,
                              hook: (@Sendable (Int) throws -> Void)? = nil) throws {
        var entries: [Entry] = []
        for (file, data) in files {
            try verify(data, file: file)
            let target = directory.appendingPathComponent(file)
            try check(target.deletingLastPathComponent())
            let old = try read(target)
            if old != data { entries.append(Entry(file: file, old: old.map(digest), replacement: data, checksum: digest(data))) }
        }
        if entries.count == 1, let entry = entries.first {
            try entry.replacement.write(to: directory.appendingPathComponent(entry.file), options: .atomic)
        } else if !entries.isEmpty {
            let bytes = try JSONEncoder().encode(Journal(id: UUID(), entries: entries))
            try bytes.write(to: directory.appendingPathComponent("library-journal.json"), options: .atomic)
            try replay(in: directory, hook: hook)
        }
    }

    // Run once before publishing the initial state, while no writer is active.
    static func load(directory: URL = root, defaults: UserDefaults = .standard) throws -> LibrarySnapshot {
        try check(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try replay(in: directory)
        let historyURL = directory.appendingPathComponent("history.json")
        let history = try read(historyURL)
        let index = try read(directory.appendingPathComponent("library.json"))
        guard history != nil || index == nil else { throw CocoaError(.fileReadCorruptFile) }
        var legacy = defaults.data(forKey: "transcription_history")
        #if DEBUG
        if directory == testRoot { legacy = nil }
        #endif
        var snapshot = LibrarySnapshot()
        if let data = history ?? legacy {
            snapshot.active = try JSONDecoder().decode([TranscriptionItem].self, from: data)
        }
        if let index { snapshot.index = try JSONDecoder().decode(LibraryIndex.self, from: index) }
        try snapshot.validate()
        var datesChanged = false
        do {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.calendar = Calendar(identifier: .gregorian)
            parser.timeZone = .current
            parser.dateFormat = "dd.MM.yyyy, HH:mm"
            parser.isLenient = false
            for i in snapshot.active.indices where snapshot.active[i].createdAt == nil {
                let raw = snapshot.active[i].date
                if let date = parser.date(from: raw), parser.string(from: date) == raw {
                    snapshot.active[i].createdAt = date
                    datesChanged = true
                }
            }
        }
        if index == nil {
            try write([("history.json", try encode(snapshot.active)), ("library.json", try encode(snapshot.index))], in: directory)
            guard try JSONDecoder().decode([TranscriptionItem].self, from: Data(contentsOf: historyURL)) == snapshot.active
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if index != nil && datesChanged {
            try write([("history.json", try encode(snapshot.active))], in: directory)
        }
        if let legacy, let items = try? JSONDecoder().decode([TranscriptionItem].self, from: legacy),
           items.map(\.id) == snapshot.active.map(\.id), items.map(\.text) == snapshot.active.map(\.text) {
            defaults.removeObject(forKey: "transcription_history")
        }
        return snapshot
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    func save(_ snapshot: LibrarySnapshot, timings: [UUID: TimingFilePayload] = [:]) throws {
        try snapshot.validate()
        try Self.check(directory)
        try Self.replay(in: directory)
        var files: [(String, Data)] = []
        for (id, payload) in timings where !snapshot.index.pendingRemoval.contains(id) {
            files.append(("Audio/\(id.uuidString).segments.json", try Self.encode(payload)))
        }
        if previous?.active != snapshot.active { files.append(("history.json", try Self.encode(snapshot.active))) }
        if previous?.index != snapshot.index { files.append(("library.json", try Self.encode(snapshot.index))) }
        do {
            try Self.write(files, in: directory, hook: afterReplacement)
            previous = snapshot
        } catch {
            previous = nil
            if hasJournal() { throw PublishedWriteError() }
            throw error
        }
    }

    struct PublishedWriteError: Error {}

    private func hasJournal() -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("library-journal.json").path)
    }

    private static func attachments(_ id: UUID, in directory: URL) throws -> [URL] {
        let audio = directory.appendingPathComponent("Audio")
        try check(directory)
        try check(audio)
        return ["wav", "segments.json", "tracks"].map { audio.appendingPathComponent("\(id.uuidString).\($0)") }
    }

    func clean(_ requested: Set<UUID>) -> Set<UUID> {
        guard let previous else { return [] }
        var removed = Set<UUID>()
        for id in requested.intersection(previous.index.pendingRemoval) {
            do {
                for url in try Self.attachments(id, in: directory) {
                    try Self.check(url)
                    do { try FileManager.default.removeItem(at: url) }
                    catch CocoaError.fileNoSuchFile { continue }
                }
                removed.insert(id)
            } catch { continue }
        }
        return removed
    }

    static func attachmentBytes(_ ids: Set<UUID>) async -> Int64? {
        await Task.detached(priority: .utility) {
            func size(_ url: URL) throws -> Int64 {
                try check(url)
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values.isDirectory == true {
                    return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                        .reduce(Int64(0)) { try $0 + size($1) }
                }
                return Int64(values.fileSize ?? 0)
            }
            var total: Int64 = 0
            do {
                for id in ids {
                    try Task.checkCancellation()
                    for url in try attachments(id, in: root) where FileManager.default.fileExists(atPath: url.path) {
                        total += try size(url)
                    }
                }
                return total
            } catch { return nil }
        }.value
    }
}
