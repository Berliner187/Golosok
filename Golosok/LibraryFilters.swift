import Foundation
import Observation

enum LibraryDate: String, CaseIterable, Sendable {
    case any = "Любая дата", today = "Сегодня", yesterday = "Вчера"
    case week = "Последние 7 дней", day = "День", range = "Период"
}

enum LibrarySize: String, CaseIterable, Sendable {
    case any = "Любая", short = "Короткие", medium = "Средние", long = "Длинные"

    func contains(_ value: Double, first: Double, second: Double) -> Bool {
        switch self {
        case .any: return true
        case .short: return value < first
        case .medium: return value >= first && value < second
        case .long: return value >= second
        }
    }
}

enum LibraryOrder: String, CaseIterable, Sendable {
    case newest = "Сначала новые"
    case duration = "По длительности"
    case characters = "По числу символов"
}

struct LibraryFilter: Equatable, Sendable {
    var date = LibraryDate.any
    var start = Date()
    var end = Date()
    var tags = Set<UUID>()
    var all = false
    var untagged = false
    var duration = LibrarySize.any
    var characters = LibrarySize.any
    var order = LibraryOrder.newest

    func bounds(now: Date = Date(), calendar: Calendar = .current) -> Range<Date>? {
        let today = calendar.startOfDay(for: now)
        let first: Date
        let last: Date
        switch date {
        case .any: return nil
        case .today: first = today; last = today
        case .yesterday:
            first = calendar.date(byAdding: .day, value: -1, to: today)!
            last = first
        case .week:
            first = calendar.date(byAdding: .day, value: -6, to: today)!
            last = today
        case .day, .range:
            first = calendar.startOfDay(for: start)
            last = date == .day ? first : calendar.startOfDay(for: end)
        }
        let upper = calendar.date(byAdding: .day, value: 1, to: last)!
        return first..<max(first, upper)
    }

    var active: Bool { date != .any || untagged || !tags.isEmpty || duration != .any || characters != .any || order != .newest }

    func ordered(_ items: [TranscriptionItem]) -> [TranscriptionItem] {
        guard order != .newest else { return items }
        let ranked = items.map { item -> (TranscriptionItem, Double) in
            let value = order == .duration ? (item.durationSeconds ?? -1) : Double(item.text.count)
            return (item, value)
        }
        return ranked.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    mutating func select(_ id: UUID?, withoutTags: Bool = false) {
        tags = id.map { [$0] } ?? []
        untagged = withoutTags
        all = false
    }

    func matches(_ item: TranscriptionItem, text: String, interval: Range<Date>?) -> Bool {
        if duration != .any {
            guard let seconds = item.durationSeconds,
                  duration.contains(seconds, first: 60, second: 600) else { return false }
        }
        if characters != .any && !characters.contains(Double(item.text.count), first: 500, second: 3000) {
            return false
        }
        if let interval {
            guard let stamp = item.createdAt ?? Self.legacyDate(item.date), interval.contains(stamp) else { return false }
        }
        let ids = item.tagIDs ?? []
        if untagged && !ids.isEmpty { return false }
        if !tags.isEmpty && (all ? !tags.isSubset(of: ids) : tags.isDisjoint(with: ids)) { return false }
        return text.isEmpty || item.text.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    static func legacyDate(_ value: String) -> Date? {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = .current
        parser.dateFormat = "dd.MM.yyyy, HH:mm"
        parser.isLenient = false
        guard let date = parser.date(from: value), parser.string(from: date) == value else { return nil }
        return date
    }
}

extension TranscriptionItem {
    var durationSeconds: Double? {
        let numbers = duration.split(whereSeparator: { !$0.isNumber && $0 != ":" && $0 != "." })
            .first.map(String.init)
        guard let numbers else { return nil }
        let parts = numbers.split(separator: ":").compactMap { Double($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        guard let amount = parts.first else { return nil }
        let lower = duration.lowercased()
        if lower.contains("min") || lower.contains("мин") { return amount * 60 }
        if lower.contains("hour") || lower.contains("час") { return amount * 3600 }
        if lower.contains("sec") || lower.contains("сек") || lower.contains("с") { return amount }
        return nil
    }
}

@MainActor @Observable
final class LibraryBrowser {
    var showTrash = false
    var filter = LibraryFilter()
    var query = ""
    var trashQuery = ""
    var text: String {
        get { showTrash ? trashQuery : query }
        set { if showTrash { trashQuery = newValue } else { query = newValue } }
    }
    var topID: UUID?
    var trashTopID: UUID?
    var previousSelection: UUID?
    var scrollID: UUID? {
        get { showTrash ? trashTopID : topID }
        set { if showTrash { trashTopID = newValue } else { topID = newValue } }
    }
    var lastDeleted: UUID?
    var protectedID: UUID?
    var purge = Set<UUID>()
    private(set) var matches: Set<UUID>?
    private(set) var searching = false
    private(set) var counts: [UUID: Int] = [:]
    private(set) var untaggedCount = 0
    private var search: Task<Void, Never>?
    private var generation = 0

    func refresh(_ items: [TranscriptionItem], debounce: Bool = false) {
        search?.cancel()
        generation += 1
        let version = generation
        let criteria = showTrash ? LibraryFilter() : filter
        let term = text
        guard !term.isEmpty || criteria.active else {
            searching = false
            matches = nil
            return
        }
        searching = true
        search = Task.detached(priority: .userInitiated) { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(220)) }
            let interval = criteria.bounds()
            var ids = Set<UUID>()
            for item in items {
                if Task.isCancelled { return }
                if criteria.matches(item, text: term, interval: interval) { ids.insert(item.id) }
            }
            await self?.publish(ids, version: version)
        }
    }

    private func publish(_ ids: Set<UUID>, version: Int) {
        guard generation == version else { return }
        matches = ids
        searching = false
    }

    func countTags(_ history: [TranscriptionItem]) {
        var totals: [UUID: Int] = [:]
        var empty = 0
        for item in history {
            let ids = item.tagIDs ?? []
            if ids.isEmpty { empty += 1 }
            for id in ids { totals[id, default: 0] += 1 }
        }
        counts = totals
        untaggedCount = empty
    }

    func reset() {
        text = ""
        if !showTrash { filter = LibraryFilter() }
    }
}
