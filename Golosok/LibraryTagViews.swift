import SwiftUI

extension Array where Element == LibraryTag {
    var alphabetized: Self {
        sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct LibraryFilterPicker: View {
    @Binding var filter: LibraryFilter
    let tags: [LibraryTag]
    @State private var draft = LibraryFilter()
    private enum Section: String, CaseIterable {
        case date = "Дата", tags = "Теги", size = "Объём"
    }
    @State private var section = Section.date
    @State private var editingEnd = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Фильтры", selection: $section) {
                ForEach(Section.allCases, id: \.self) { value in
                    Text(LocalizedStringKey(value.rawValue)).tag(value)
                }
            }.pickerStyle(.segmented).labelsHidden()
            if section == .size {
                Picker("Длительность аудио", selection: $draft.duration) {
                    ForEach(LibrarySize.allCases, id: \.self) { size in
                        Text(LocalizedStringKey(size == .any ? "Любая" : size.rawValue)).tag(size)
                    }
                }
                Text("До 1 мин · 1–10 мин · от 10 мин").font(.caption).foregroundStyle(.secondary)
                Picker("Количество символов", selection: $draft.characters) {
                    ForEach(LibrarySize.allCases, id: \.self) { size in
                        Text(LocalizedStringKey(size == .any ? "Любое" : size.rawValue)).tag(size)
                    }
                }
                Text("До 500 · 500–2999 · от 3000").font(.caption).foregroundStyle(.secondary)
                Picker("Порядок", selection: $draft.order) {
                    ForEach(LibraryOrder.allCases, id: \.self) { order in
                        Text(LocalizedStringKey(order.rawValue)).tag(order)
                    }
                }
            } else if section == .tags {
                Toggle("Без тегов", isOn: $draft.untagged)
                    .onChange(of: draft.untagged) { if draft.untagged { draft.tags.removeAll() } }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(tags) { tag in
                            Toggle(tag.name, isOn: Binding(get: { draft.tags.contains(tag.id) }, set: {
                                if $0 { draft.untagged = false; draft.tags.insert(tag.id) }
                                else { draft.tags.remove(tag.id) }
                            }))
                        }
                    }
                }.frame(height: 170)
                Picker("Совпадение", selection: $draft.all) {
                    Text("Любой из выбранных").tag(false)
                    Text("Все выбранные").tag(true)
                }.labelsHidden()
            } else {
                Picker("Дата", selection: $draft.date) {
                    ForEach(LibraryDate.allCases, id: \.self) { option in
                        Text(LocalizedStringKey(option.rawValue)).tag(option)
                    }
                }.labelsHidden()
                if draft.date == .range {
                    Picker("Граница периода", selection: $editingEnd) {
                        Text("С \(draft.start.formatted(date: .numeric, time: .omitted))").tag(false)
                        Text("По \(draft.end.formatted(date: .numeric, time: .omitted))").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                if draft.date == .range || draft.date == .day {
                    DatePicker("Дата", selection: editingEnd && draft.date == .range ? $draft.end : $draft.start,
                               displayedComponents: .date)
                        .datePickerStyle(.graphical).labelsHidden()
                }
            }
            if draft.bounds()?.isEmpty == true {
                Text("Конец периода раньше начала").foregroundStyle(.red)
            }
            HStack {
                Button("Сбросить фильтры") { filter = LibraryFilter(); dismiss() }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Применить") { filter = draft; dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(draft.bounds()?.isEmpty == true)
            }
        }.padding().frame(width: 340).onAppear { draft = filter }
    }
}

struct NoteTags: View {
    @ObservedObject var capture: AudioCapture
    let item: TranscriptionItem
    var compact: Bool
    var select: (UUID) -> Void
    @Binding var editing: Bool

    var body: some View {
        let tags = capture.tags.filter { item.tagIDs?.contains($0.id) == true }.alphabetized
        let names = tags.map(\.name).joined(separator: ", ")
        HStack(spacing: 5) {
            ForEach(tags.prefix(2)) { tag in
                Button { select(tag.id) } label: {
                    Text(verbatim: tag.name).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.uiHairline.opacity(0.45), in: Capsule())
                }.buttonStyle(.plain)
            }
            if tags.count > 2 { Button("+\(tags.count - 2)") { editing = true }.buttonStyle(.plain) }
            if !compact {
                Button("+ Тег") { editing = true }.buttonStyle(.borderless).fixedSize()
            }
        }.font(UIStyleFont.body(size: 11, weight: .medium)).foregroundColor(.uiInk)
            .help(names).accessibilityHint(names)
    }
}

struct TagEditor: View {
    @ObservedObject var capture: AudioCapture
    var id: UUID?
    @State private var name = ""
    @State private var managing = false
    @State private var renaming: UUID?
    @State private var newName = ""
    @State private var deleting: LibraryTag?
    @FocusState private var focus: Bool

    var body: some View {
        let key = LibraryTag.key(name)
        let tags = capture.tags.alphabetized
        let selected = capture.history.first { $0.id == id }?.tagIDs ?? []
        VStack(alignment: .leading, spacing: 10) {
            if managing || id == nil {
                Text("Управление тегами").font(.headline)
            } else if let id {
                TextField("Найти или создать тег", text: $name)
                    .focused($focus).onSubmit { assign(id) }
                if !key.isEmpty && !tags.contains(where: { LibraryTag.key($0.name) == key }) {
                    Button("Создать «\(LibraryTag.normalize(name))»") { assign(id) }.lineLimit(1)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(tags) { tag in
                        if managing || id == nil { managementRow(tag) }
                        else if let id, key.isEmpty || LibraryTag.key(tag.name).contains(key) {
                            Toggle(tag.name, isOn: Binding(get: { selected.contains(tag.id) },
                                                          set: { _ in capture.toggleTag(tag.id, for: id) }))
                        }
                    }
                    if tags.isEmpty { Text("Пока нет тегов").foregroundStyle(.secondary) }
                }
            }.frame(height: 180)
            if id != nil {
                Button(managing ? "К заметке" : "Управление тегами") { managing.toggle(); renaming = nil }
            }
        }.padding().frame(width: 300)
            .onAppear { focus = true }
            .alert("Удалить тег?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                   presenting: deleting) { tag in
                Button("Удалить", role: .destructive) { capture.deleteTag(tag.id) }
                Button("Отмена", role: .cancel) { }
            } message: { tag in
                let count = (capture.history + capture.trash).filter { $0.tagIDs?.contains(tag.id) == true }.count
                Text("Затронуто заметок, включая корзину: \(count). Заметки останутся.")
            }
    }

    private func assign(_ note: UUID) {
        guard !LibraryTag.normalize(name).isEmpty else { return }
        capture.assignTag(named: name, to: note)
        name = ""
        focus = true
    }

    @ViewBuilder private func managementRow(_ tag: LibraryTag) -> some View {
        if renaming == tag.id {
            let duplicate = capture.tags.contains { $0.id != tag.id && LibraryTag.key($0.name) == LibraryTag.key(newName) }
            HStack {
                TextField("Название", text: $newName)
                Button("Готово") {
                    if capture.renameTag(tag.id, to: newName) { renaming = nil }
                }.disabled(duplicate || LibraryTag.normalize(newName).isEmpty)
                Button("Отмена") { renaming = nil }
            }
            if duplicate { Text("Такой тег уже есть").foregroundStyle(.red) }
        } else {
            HStack {
                Text(verbatim: tag.name).lineLimit(1)
                Spacer()
                Button { renaming = tag.id; newName = tag.name } label: {
                    Label("Переименовать", systemImage: "pencil")
                }
                Button { deleting = tag } label: { Label("Удалить тег", systemImage: "trash") }
            }.labelStyle(.iconOnly)
        }
    }
}
