import AppKit
import Observation

@MainActor @Observable
final class TranscriptSession {
    static let shared = TranscriptSession()
    typealias Save = @MainActor (TimingFilePayload, String?, Bool) async throws -> Void

    private(set) var noteID: UUID?
    private(set) var document: TranscriptDocument?
    private(set) var editingID: UUID?
    private(set) var draft = ""
    private(set) var busy = false
    private(set) var failed = false
    private(set) var merged = false
    private(set) var message = ""
    private(set) var canUndo = false
    private(set) var canRedo = false
    var focusID: UUID?
    var hasPendingChanges: Bool { editingID != nil || busy || failed }
    var invalid: Bool { editingID != nil && TranscriptDocument.line(draft).isEmpty }
    var undoActionName: String { manager?.undoActionName ?? "" }
    var redoActionName: String { manager?.redoActionName ?? "" }
    private var save: Save?
    private var origin: TranscriptDocument?
    private var debounce: Task<Void, Never>?
    private var hideMessage: Task<Void, Never>?
    private var writing: Task<Bool, Never>?
    private var pendingAction: (() async -> Void)?
    private var histories = [UUID: UndoManager]()
    private var recency = [UUID]()
    private var manager: UndoManager? { noteID.flatMap { histories[$0] } }
    private var generation = UUID()

    func open(id: UUID, timings: TimingFilePayload, text: String, independent: Bool, save: @escaping Save) {
        guard !hasPendingChanges else { return }
        close()
        noteID = id
        self.save = save
        document = TranscriptDocument(timings: timings, text: text, independent: independent)
        recency.removeAll { $0 == id }
        recency.append(id)
        while recency.count > 4 { invalidate(id: recency.removeFirst()) }
        if histories[id] == nil {
            let undo = UndoManager()
            undo.groupsByEvent = false
            // Cap retained word arrays for long recordings as well as the number of actions.
            undo.levelsOfUndo = max(1, min(50, 150_000 / max(1, timings.words.count)))
            histories[id] = undo
        }
        updateUndo()
    }

    func close() {
        guard !hasPendingChanges else { return }
        debounce?.cancel()
        hideMessage?.cancel()
        save = nil
        document = nil
        noteID = nil
        focusID = nil
        merged = false
        message = ""
        generation = UUID()
        updateUndo()
    }

    func invalidate(id: UUID) {
        histories.removeValue(forKey: id)?.removeAllActions()
        recency.removeAll { $0 == id }
        updateUndo()
    }

    func detachText() {
        document?.linkedText = nil
    }

    func inform(_ value: String) {
        hideMessage?.cancel()
        message = value
        hideMessage = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { message = ""; merged = false }
        }
    }

    func begin(_ id: UUID) async {
        guard id != editingID, await finish(), let turn = document?.turns.first(where: { $0.id == id }) else { return }
        origin = document
        editingID = id
        draft = turn.text
        focusID = id
    }

    func type(_ value: String) {
        guard editingID != nil else { return }
        merged = false
        draft = value
        debounce?.cancel()
        guard !invalid else { return }
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            _ = await flush()
        }
    }

    func restoreDraft() {
        if let turn = document?.turns.first(where: { $0.id == editingID }) { type(turn.text) }
    }

    private func persist(_ next: TranscriptDocument) async -> Bool {
        guard let save, let current = document else { return false }
        busy = true
        let job = Task { @MainActor in
            defer { busy = false; writing = nil }
            do {
                try await save(next.timings, next.linkedText == current.linkedText ? nil : next.linkedText, next.linkedText == nil)
                document = next
                failed = false
                pendingAction = nil
                inform(current.linkedText != nil && next.linkedText == nil ?
                        String(localized: "Исправлена только стенограмма") : String(localized: "Сохранено"))
                return true
            } catch {
                failed = true
                return false
            }
        }
        writing = job
        return await job.value
    }

    func flush() async -> Bool {
        while let writing { if !(await writing.value) { return false } }
        guard let id = editingID else { return !failed }
        guard !invalid, var next = origin, let current = document else { return false }
        let text = TranscriptDocument.line(draft)
        if current.turns.first(where: { $0.id == id })?.text == text {
            failed = false
            return true
        }
        // Every debounce aligns against the same original timings, independent of typing speed.
        next.edit(id, text: text)
        return await persist(next)
    }

    @discardableResult
    func finish() async -> Bool {
        debounce?.cancel()
        while true {
            let value = draft
            guard await flush() else { return false }
            if value == draft { break }
        }
        if let id = editingID, let origin, let document,
           origin.timings.words != document.timings.words {
            register(origin, focus: id, name: String(localized: "исправление текста"))
        }
        origin = nil
        editingID = nil
        draft = ""
        return true
    }

    func retry() async {
        if let pendingAction { failed = false; await pendingAction() }
        else { await finish() }
    }

    func discard() {
        guard !busy else { return }
        pendingAction = nil
        failed = false
        restoreDraft()
        Task { await finish() }
    }

    func copyDialogue() {
        Task {
            guard await finish() else { return }
            copy(draftIncluded: false)
        }
    }

    func copy(draftIncluded: Bool) {
        merged = false
        guard let text = document?.dialogue(draftID: draftIncluded ? editingID : nil, draft: draft), !text.isEmpty else {
            inform(String(localized: "Нет реплик для копирования"))
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        inform(board.setString(text, forType: .string) ? String(localized: "Диалог скопирован") :
               String(localized: "Не удалось скопировать. Повторите попытку"))
    }

    func merge(_ source: UUID, into target: UUID) async {
        await change(String(localized: "объединение"), source: source, merge: true) {
            $0.merge(source, into: target)
        }
    }

    func assign(_ id: UUID, to speaker: Int) async {
        await change(String(localized: "назначение участника"), source: id) { next in
            let turnsBefore = next.turns.count
            guard let focus = next.assign(id, to: speaker) else { return nil }
            if next.turns.count < turnsBefore {
                let prompt = NSAlert()
                prompt.messageText = String(localized: "Назначить участника и объединить реплики?")
                prompt.informativeText = String(localized: "Итоговый участник: \(next.name(speaker))")
                prompt.addButton(withTitle: String(localized: "Назначить"))
                prompt.addButton(withTitle: String(localized: "Отмена"))
                guard prompt.runModal() == .alertFirstButtonReturn else { return nil }
            }
            return focus
        }
    }

    func rename(_ id: UUID, speaker: Int, name: String) async {
        await change(String(localized: "переименование"), source: id) {
            $0.rename(speaker, to: name)
            return id
        }
    }

    private func change(_ name: String, source: UUID, merge: Bool = false,
                        mutate: @escaping (inout TranscriptDocument) -> UUID?) async {
        let token = generation
        guard await finish(), generation == token, let before = document else { return }
        var next = before
        guard let focus = mutate(&next), next.timings.words != before.timings.words ||
                next.timings.speakerNames != before.timings.speakerNames else { return }
        guard await persist(next) else {
            pendingAction = { [weak self] in await self?.change(name, source: source, merge: merge, mutate: mutate) }
            return
        }
        register(before, focus: source, name: name)
        focusID = focus
        merged = merge
    }

    private func updateUndo() {
        canUndo = manager?.canUndo == true
        canRedo = manager?.canRedo == true
    }

    private func register(_ snapshot: TranscriptDocument, focus: UUID?, name: String) {
        guard let manager else { return }
        let grouping = !manager.isUndoing && !manager.isRedoing
        if grouping { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { session in
            MainActor.assumeIsolated {
                guard let current = session.document else { return }
                session.register(current, focus: session.focusID, name: name)
                session.destination = (snapshot, focus)
            }
        }
        manager.setActionName(name)
        if grouping { manager.endUndoGrouping(); updateUndo() }
    }

    private var destination: (TranscriptDocument, UUID?)?
    @discardableResult
    func undo() -> Task<Void, Never> { Task { await travel(back: true) } }

    @discardableResult
    func redo() -> Task<Void, Never> { Task { await travel(back: false) } }

    private func travel(back: Bool) async {
        guard !busy, await finish(), let manager, back ? manager.canUndo : manager.canRedo else { return }
        if back { manager.undo() } else { manager.redo() }
        guard let (original, focus) = destination else { return }
        var snapshot = original
        destination = nil
        if document?.linkedText == nil { snapshot.linkedText = nil }
        if await persist(snapshot) {
            focusID = focus
            merged = false
        } else {
            // Reconstruct the original operation on the stack even though the saved
            // document has never advanced to the failed destination.
            let saved = document
            document = snapshot
            if back { manager.redo() } else { manager.undo() }
            document = saved
            destination = nil
            pendingAction = { [weak self] in await self?.travel(back: back) }
        }
        updateUndo()
    }
}
