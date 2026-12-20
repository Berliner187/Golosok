import SwiftUI

struct LibraryBanner: View {
    @ObservedObject private var capture = AudioCapture.shared

    var body: some View {
        if let message = capture.libraryError ?? capture.libraryNotice {
            HStack {
                Text(message).textSelection(.enabled)
                if capture.libraryError != nil {
                    Button(capture.libraryReadOnly ? "Повторить чтение" : "Повторить") { capture.retryLibrary() }
                } else {
                    Button("Просмотреть") {
                        capture.libraryNotice = nil
                        NotificationCenter.default.post(name: .showLibraryTrash, object: nil)
                    }
                    Button("Закрыть", systemImage: "xmark") { capture.libraryNotice = nil }.labelStyle(.iconOnly)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 4)
            .padding()
        }
    }
}

struct LibrarySettings: View {
    @ObservedObject private var capture = AudioCapture.shared
    @State private var preview: Proposal?

    private enum Proposal: Identifiable, Equatable {
        case retention(Int), cleanup, all
        var id: Int {
            switch self { case .retention(let days): days; case .cleanup: -1; case .all: -2 }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Хранить заметки", selection: Binding(get: { capture.library.retentionDays }, set: { days in
                let old = capture.library.retentionDays
                if days > 0 && (old == 0 || old > days) { preview = .retention(days) }
                else {
                    capture.library.retentionDays = days
                    capture.saveHistory(immediate: true)
                }
            })) {
                Text("Всегда").tag(0)
                ForEach([30, 90, 180, 365], id: \.self) { days in Text("\(days) дней").tag(days) }
            }
            .fixedSize()
            Text("Срок отсчитывается от последней правки или восстановления. По истечении срока заметки перемещаются в корзину.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Очищать корзину автоматически через 30 дней", isOn: Binding(get: { capture.autoEmptyTrash }, set: { enabled in
                if enabled { preview = .cleanup }
                else {
                    capture.library.autoEmptyTrash = false
                    capture.saveHistory(immediate: true)
                }
            }))
            if !capture.autoEmptyTrash {
                Text("Записи в корзине продолжают занимать место.").font(.caption).foregroundStyle(.secondary)
            } else if let date = capture.trash.compactMap({ $0.expires(after: 30) }).min() {
                Text("Ближайшее удаление: \(date.formatted())").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Button("Переместить все заметки в корзину…", role: .destructive) { preview = .all }
                .disabled(capture.history.isEmpty)
        }
        .disabled(capture.libraryReadOnly)
        .sheet(item: $preview) { proposal in
            PreviewSheet(capture: capture, proposal: proposal)
        }
    }

    private struct PreviewSheet: View {
        @ObservedObject var capture: AudioCapture
        let proposal: Proposal
        @Environment(\.dismiss) private var dismiss
        @State private var reviewed: Set<UUID>?
        @State private var size: Int64?

        var items: [TranscriptionItem] {
            switch proposal {
            case .retention(let days): return capture.eligible(capture.history, days: days)
            case .cleanup: return capture.eligible(capture.trash, days: 30)
            case .all:
                let blocked = capture.unavailableIDs
                return capture.history.filter { !blocked.contains($0.id) }
            }
        }

        var body: some View {
            let candidates = items
            let ids = Set(candidates.map(\.id))
            VStack(alignment: .leading, spacing: 12) {
                Text(proposal == .cleanup ? "Безвозвратное удаление" : "Перемещение в корзину").font(.headline)
                if proposal == .all {
                    Text("Всего заметок: \(capture.history.count). Останутся занятые: \(capture.history.count - candidates.count).")
                }
                if proposal == .cleanup {
                    Text("Заметки и вложения старше 30 дней будут удалены без возможности восстановления.")
                } else {
                    Text(capture.autoEmptyTrash ? "Корзина очищается через 30 дней." : "Записи останутся в корзине до ручной очистки.")
                    if proposal == .all && candidates.contains(where: { $0.keepForever == true }) {
                        Text("Включены заметки с отметкой «Хранить всегда».").foregroundStyle(.orange)
                    }
                }
                HStack {
                    Text("Будет обработано: \(candidates.count)")
                    if reviewed != ids { ProgressView().controlSize(.small) }
                    else if let size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    else { Text("Размер неизвестен") }
                }
                List(candidates) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.text).lineLimit(2)
                            Text(item.deletedAt?.formatted() ?? item.date).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if case .retention = proposal {
                            Button("Хранить всегда") { capture.toggleKeepForever(item.id) }.buttonStyle(.bordered)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(role: proposal == .cleanup || proposal == .all ? .destructive : nil, action: approve) {
                        switch proposal {
                        case .cleanup: Text("Включить и удалить навсегда")
                        case .all: Text("Переместить в корзину")
                        case .retention: Text("Применить срок")
                        }
                    }
                    .disabled(ids != reviewed || (proposal == .all && ids.isEmpty))
                }
            }
            .padding(20).frame(width: 510, height: 420)
            .task(id: ids) {
                reviewed = nil
                let bytes = await LibraryWriter.attachmentBytes(ids)
                guard !Task.isCancelled else { return }
                size = bytes
                reviewed = ids
            }
        }

        private func approve() {
            let ids = Set(items.map(\.id))
            guard ids == reviewed else { reviewed = nil; return }
            switch proposal {
            case .retention(let days):
                capture.library.retentionDays = days
                capture.trashBatch(ids)
            case .cleanup:
                capture.library.autoEmptyTrash = true
                if !ids.isEmpty { capture.purgeNotes(ids) }
            case .all: capture.trashBatch(ids)
            }
            capture.saveHistory(immediate: true)
            dismiss()
        }
    }
}
