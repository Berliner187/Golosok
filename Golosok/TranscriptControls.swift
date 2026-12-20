import SwiftUI

struct TranscriptControls: View {
    let session: TranscriptSession
    @State private var discard = false

    var body: some View {
        HStack(spacing: 6) {
            if session.invalid {
                Text("Введите текст или верните прежний").font(.caption)
                Button("Вернуть текст") { session.restoreDraft() }
            } else if session.failed {
                Menu("Не удалось сохранить") {
                    Button("Повторить") { Task { await session.retry() } }
                    Button("Скопировать из черновика") { session.copy(draftIncluded: true) }
                    Button("Отбросить изменения…", role: .destructive) { discard = true }
                }.fixedSize()
            } else if session.busy {
                Text("Сохраняется…").font(.caption)
            } else if session.merged {
                Text("Реплики объединены").font(.caption)
                Button("Отменить") { session.undo() }
            } else if !session.message.isEmpty {
                Text(session.message).font(.caption).lineLimit(2)
            }
            Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("Отменить").accessibilityLabel("Отменить")
                .disabled(!session.canUndo && session.editingID == nil)
            Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .help("Повторить").accessibilityLabel("Повторить")
                .disabled(!session.canRedo)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .alert("Отбросить несохранённые изменения?", isPresented: $discard) {
            Button("Отмена", role: .cancel) {}
            Button("Отбросить", role: .destructive) { session.discard() }
        }
    }
}

struct TranscriptField: View {
    let session: TranscriptSession
    let previous: UUID?
    let next: UUID?
    @FocusState private var focused: Bool
    @AppStorage("transcriptEditingHintSeen") private var seenHint = false

    var body: some View {
        TextField("Реплика", text: Binding(get: { session.draft }, set: session.type), axis: .vertical)
            .font(.system(size: NoteTypography.fontSize))
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.return, .escape, .tab]) { press in
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() {
                    return .ignored
                }
                if press.key == .tab {
                    if let target = press.modifiers.contains(.shift) ? previous : next {
                        Task { await session.begin(target) }
                    } else {
                        guard !session.invalid, !session.failed else { return .handled }
                        Task { await session.finish() }
                        return .ignored
                    }
                } else {
                    Task { await session.finish() }
                }
                return .handled
            }
        if !seenHint {
            Text("Изменения сохраняются автоматически · ⌘Z отменяет правку")
                .font(.caption).foregroundStyle(.secondary)
                .onDisappear { seenHint = true }
        }
    }
}
