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

    func ordered(_ offsets: [Int], in items: [TranscriptionItem]) -> [Int] {
        guard order != .newest else { return offsets }
        let ranked = offsets.map { offset -> (Int, Double) in
            let item = items[offset]
            let value = order == .duration ? (item.durationSeconds ?? -1) : Double(item.text.count)
            return (offset, value)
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
    private(set) var rows: [TranscriptionItem] = []
    private(set) var matches: Set<UUID>?
    private(set) var searching = false
    private(set) var counts: [UUID: Int] = [:]
    private(set) var untaggedCount = 0
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var request: SearchRequest?
    @ObservationIgnored private var source: [TranscriptionItem] = []
    @ObservationIgnored private var offsets: [Int]?

    func refresh(_ items: [TranscriptionItem], debounce: Bool = false) {
        let criteria = showTrash ? LibraryFilter(start: .distantPast, end: .distantPast) : filter
        let next = SearchRequest(trash: showTrash, filter: criteria, term: text)
        if next == request,
           items.count == source.count,
           zip(items, source).allSatisfy({ next.hasSameSearchFields($0, $1) }) {
            source = items
            if let offsets { updateRows(offsets.map { items[$0] }) }
            return
        }

        let sectionChanged = request?.trash != next.trash
        request = next
        source = items
        offsets = nil
        search?.cancel()
        generation += 1
        let version = generation
        guard !next.term.isEmpty || criteria.active else {
            offsets = Array(items.indices)
            updateRows(items)
            searching = false
            matches = nil
            return
        }
        if sectionChanged {
            updateRows([])
            matches = nil
        } else if !rows.isEmpty {
            let itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            updateRows(rows.compactMap { itemsByID[$0.id] })
        }
        searching = true
        search = Task.detached(priority: .userInitiated) { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(220)) }
            var matches: [Int] = []
            for index in items.indices {
                if Task.isCancelled { return }
                if criteria.matches(items[index], text: next.term, interval: next.interval) {
                    matches.append(index)
                }
            }
            let ordered = criteria.ordered(matches, in: items)
            guard !Task.isCancelled else { return }
            let ids = Set(ordered.map { items[$0].id })
            await self?.publish(ordered, ids: ids, version: version)
        }
    }

    private func publish(_ ordered: [Int], ids: Set<UUID>, version: Int) {
        guard generation == version else { return }
        offsets = ordered
        updateRows(ordered.map { source[$0] })
        if matches != ids { matches = ids }
        searching = false
    }

    private func updateRows(_ items: [TranscriptionItem]) {
        if rows != items { rows = items }
    }

    private struct SearchRequest: Equatable, Sendable {
        let trash: Bool
        let filter: LibraryFilter
        let term: String
        let interval: Range<Date>?

        init(trash: Bool, filter: LibraryFilter, term: String) {
            self.trash = trash
            self.filter = filter
            self.term = term
            interval = filter.bounds()
        }

        func hasSameSearchFields(_ lhs: TranscriptionItem, _ rhs: TranscriptionItem) -> Bool {
            guard lhs.id == rhs.id else { return false }
            if !term.isEmpty || filter.characters != .any || filter.order == .characters {
                if lhs.text != rhs.text { return false }
            }
            if filter.duration != .any || filter.order == .duration {
                if lhs.duration != rhs.duration { return false }
            }
            if interval != nil, lhs.createdAt != rhs.createdAt || lhs.date != rhs.date { return false }
            if filter.untagged || !filter.tags.isEmpty {
                if lhs.tagIDs != rhs.tagIDs { return false }
            }
            return true
        }
    }

    func countTags(_ history: [TranscriptionItem]) {
        var totals: [UUID: Int] = [:]
        var empty = 0
        for item in history {
            let ids = item.tagIDs ?? []
            if ids.isEmpty { empty += 1 }
            for id in ids { totals[id, default: 0] += 1 }
        }
        if counts != totals { counts = totals }
        if untaggedCount != empty { untaggedCount = empty }
    }

    func reset() {
        text = ""
        if !showTrash { filter = LibraryFilter() }
    }
}
