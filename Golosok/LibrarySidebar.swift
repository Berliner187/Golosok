import SwiftUI

struct LibrarySidebar: View {
    @ObservedObject var capture: AudioCapture
    @Bindable var library: LibraryBrowser
    let selected: UUID?
    let create: () -> Void
    let select: (UUID) -> Void
    let switchSection: (Bool) -> Void
    let remove: (TranscriptionItem) -> Void
    let restore: (UUID) -> Void
    @State private var filters = false
    @State private var managing = false
    private var tags: [LibraryTag] { capture.tags.alphabetized }
    private var source: [TranscriptionItem] { library.showTrash ? capture.trash : capture.history }

    private var title: String {
        if library.showTrash { return String(localized: "Корзина") }
        if library.filter.untagged { return String(localized: "Без тегов") }
        if library.filter.tags.count == 1,
           let tag = capture.tags.first(where: { library.filter.tags.contains($0.id) }) { return tag.name }
        return String(localized: "Все заметки")
    }

    var body: some View {
        let rowCount = library.rows.count
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Menu {
                    Button("Все заметки (\(capture.history.count))") {
                        if library.showTrash { switchSection(false) }
                        else { library.filter.select(nil) }
                    }
                    Button("Без тегов (\(library.untaggedCount))") { group(nil) }
                    ForEach(tags) { tag in
                        Button("\(tag.name) (\(library.counts[tag.id, default: 0]))") { group(tag.id) }
                    }
                    Divider()
                    Button("Управление тегами") { managing = true }
                    Button("Корзина (\(capture.trash.count))") { switchSection(true) }
                } label: { Text(verbatim: title).lineLimit(1) }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("library.group").popover(isPresented: $managing) { TagEditor(capture: capture) }
                Spacer(minLength: 0)
                Text("\(rowCount)").monospacedDigit().foregroundStyle(.secondary)
                    .font(.caption)
                    .accessibilityLabel("Результатов: \(rowCount)")
            }.padding(.horizontal, 16)
            searchBar
            if !library.showTrash && library.filter.active { chips }
            if library.showTrash && !capture.trash.isEmpty {
                Button("Очистить корзину…") { library.purge = Set(capture.trash.map(\.id)) }
            }
            if let id = library.lastDeleted, !library.showTrash, capture.trash.contains(where: { $0.id == id }) {
                HStack {
                    Text("В корзине")
                    Button("Вернуть") { restore(id) }
                    Button { library.lastDeleted = nil } label: { Label("Закрыть", systemImage: "xmark") }.labelStyle(.iconOnly)
                }
            }
            LibraryNoteList(capture: capture, library: library, selected: selected, sourceIsEmpty: source.isEmpty,
                            autoEmptyTrash: capture.autoEmptyTrash, select: select, group: group,
                            remove: remove, restore: restore)
        }
        .onChange(of: library.text) { library.refresh(source, debounce: true) }
        .onChange(of: library.filter) { library.refresh(source) }
        .onChange(of: library.showTrash) { library.refresh(source) }
        .onReceive(capture.$history) { items in
            library.countTags(items)
            if !library.showTrash { library.refresh(items) }
        }
        .onReceive(capture.$library) { index in
            if library.showTrash { library.refresh(index.trash) }
            library.filter.tags.formIntersection(index.tags.map(\.id))
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in library.refresh(source) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in library.refresh(source) }
    }

    private func group(_ id: UUID?) {
        library.filter.select(id, withoutTags: id == nil)
        if library.showTrash { switchSection(false) }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack {
                if library.searching { ProgressView().controlSize(.small) }
                else { Image(systemName: "magnifyingglass").foregroundColor(.uiMidGray) }
                TextField("Поиск…", text: $library.text).textFieldStyle(.plain)
                if !library.text.isEmpty {
                    Button { library.text = "" } label: { Label("Очистить поиск", systemImage: "xmark.circle.fill") }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }.padding(8).background(Color.uiPaper).cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.uiHairline))
            if !library.showTrash {
                Button { filters = true } label: {
                    Label("Фильтры", systemImage: "line.3.horizontal.decrease.circle")
                }.buttonStyle(.borderless)
                .frame(width: 28, height: 32)
                .accessibilityIdentifier("library.filters").help("Фильтры").popover(isPresented: $filters) {
                    LibraryFilterPicker(filter: $library.filter, tags: tags)
                }
                Button(action: create) { Label("Новая заметка", systemImage: "plus") }
                    .buttonStyle(.borderless).frame(width: 28, height: 32).help("Новая заметка")
            }
        }.labelStyle(.iconOnly).padding(.horizontal, 16)
    }

    private var chips: some View {
        let current = library.filter
        let count = current.tags.count + (current.untagged ? 1 : 0) + (current.date == .any ? 0 : 1)
            + (current.duration == .any ? 0 : 1) + (current.characters == .any ? 0 : 1)
            + (current.order == .newest ? 0 : 1)
        return HStack {
            ViewThatFits(in: .horizontal) {
                HStack {
                    if current.duration != .any || current.characters != .any || current.order != .newest {
                        Button { filters = true } label: { Label("Объём", systemImage: "line.3.horizontal.decrease") }
                    }
                    if current.date != .any {
                        Button { library.filter.date = .any } label: {
                            Label(dateLabel(current), systemImage: "xmark")
                        }
                    }
                    if current.untagged {
                        Button { library.filter.select(nil) } label: { Label("Без тегов", systemImage: "xmark") }
                    }
                    ForEach(tags.filter { current.tags.contains($0.id) }) { tag in
                        Button { library.filter.tags.remove(tag.id) } label: { Label(tag.name, systemImage: "xmark") }
                    }
                }.fixedSize()
                Button("Фильтры · \(count)") { filters = true }
            }
            Button { library.filter = LibraryFilter() } label: { Label("Сбросить фильтры", systemImage: "xmark.circle") }
                .labelStyle(.iconOnly).help("Сбросить фильтры")
        }.controlSize(.small).padding(.horizontal, 8)
    }

    private func dateLabel(_ filter: LibraryFilter) -> String {
        let first = filter.start.formatted(date: .numeric, time: .omitted)
        switch filter.date {
        case .day: return first
        case .range: return first + " – " + filter.end.formatted(date: .numeric, time: .omitted)
        default: return NSLocalizedString(filter.date.rawValue, comment: "")
        }
    }
}

private struct LibraryNoteList: View {
    let capture: AudioCapture
    @Bindable var library: LibraryBrowser
    let selected: UUID?
    let sourceIsEmpty: Bool
    let autoEmptyTrash: Bool
    let select: (UUID) -> Void
    let group: (UUID?) -> Void
    let remove: (TranscriptionItem) -> Void
    let restore: (UUID) -> Void
    @FocusState private var focused: UUID?

    var body: some View {
        let rows = library.rows
        let trash = library.showTrash
        ScrollView {
            LazyVStack(spacing: 8) {
                if rows.isEmpty && !library.searching {
                    if sourceIsEmpty { Text(trash ? "Корзина пуста" : "Пока нет заметок") }
                    else {
                        Text("Ничего не найдено")
                        Button(trash ? "Сбросить поиск" : "Показать все заметки") { library.reset() }
                    }
                }
                ForEach(rows) { item in
                    LibraryRow(capture: capture, item: item, selected: selected == item.id, trash: trash,
                               autoEmptyTrash: autoEmptyTrash, open: { select(item.id) }, group: group,
                               remove: { remove(item) }, restore: { restore(item.id) },
                               purge: { library.purge = [item.id] })
                        .focused($focused, equals: item.id)
                        .onKeyPress(.delete, phases: .down) { event in
                            guard event.modifiers.contains(.command), !trash else { return .ignored }
                            remove(item)
                            return .handled
                        }
                }
            }.scrollTargetLayout().padding(.horizontal, 8)
        }.scrollPosition(id: $library.scrollID, anchor: .top)
    }
}

private struct LibraryRow: View {
    let capture: AudioCapture
    let item: TranscriptionItem
    let selected: Bool
    let trash: Bool
    let autoEmptyTrash: Bool
    let open: () -> Void
    let group: (UUID?) -> Void
    let remove: () -> Void
    let restore: () -> Void
    let purge: () -> Void
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HistoryCard(item: item, isSelected: selected)
            }.buttonStyle(TactileButtonStyle()).accessibilityIdentifier("library.note.\(item.id.uuidString)")
            if trash, let deleted = item.deletedAt {
                Text("Удалено \(deleted.formatted())").font(.caption).padding(.horizontal, 12)
                if autoEmptyTrash, let expiry = Calendar.current.date(byAdding: .day, value: 30, to: deleted) {
                    Text("Очистка \(expiry.formatted(date: .numeric, time: .omitted))").font(.caption).padding(.horizontal, 12)
                } else { Text("Автоочистка выключена").font(.caption).padding(.horizontal, 12) }
            } else if item.tagIDs?.isEmpty == false {
                NoteTags(capture: capture, item: item, compact: true, select: { group($0) }, editing: $editing)
                    .padding(.horizontal, 12)
            }
        }
        .contextMenu {
            if trash {
                Button("Восстановить", action: restore)
                Button("Удалить навсегда…", role: .destructive, action: purge)
            } else {
                Button("Теги…") { editing = true }
                Toggle("Хранить всегда", isOn: Binding(get: { item.keepForever == true },
                                                      set: { _ in capture.toggleKeepForever(item.id) }))
                Button("В корзину", role: .destructive, action: remove)
            }
        }
        .popover(isPresented: $editing) { TagEditor(capture: capture, id: item.id) }
    }
}

struct LibraryPurgePrompt: View {
    let ids: Set<UUID>
    let confirm: () -> Void
    let cancel: () -> Void
    @State private var loading = true
    @State private var bytes: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Удалить навсегда?").font(.headline)
            Text("Заметок: \(ids.count). Это действие нельзя отменить.")
            if loading { ProgressView().controlSize(.small) }
            else if let bytes { Text("Вложения: \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))") }
            else { Text("Размер вложений неизвестен") }
            HStack {
                Spacer()
                Button("Отмена", action: cancel).keyboardShortcut(.cancelAction)
                Button("Удалить навсегда", role: .destructive, action: confirm).disabled(loading)
            }
        }.padding(24).frame(width: 360)
            .task(id: ids) {
                bytes = await LibraryWriter.attachmentBytes(ids)
                loading = false
            }
    }
}
