import AppKit

extension Notification.Name {
    static let showLibraryTrash = Notification.Name("ShowLibraryTrash")
}

extension AudioCapture {
    var tags: [LibraryTag] { library.tags }
    var trash: [TranscriptionItem] { library.trash }
    var autoEmptyTrash: Bool { library.autoEmptyTrash }
    var unavailableIDs: Set<UUID> {
        var ids = busyNoteIDs.union(processingNoteIDs).union(pendingTimings.keys).union(initialTimings.keys)
        if let openNoteID { ids.insert(openNoteID) }
        if let playingItemId { ids.insert(playingItemId) }
        return ids
    }

    func loadHistory() {
        do {
            let data = try LibraryWriter.load()
            isLoadingHistory = true
            library = data.index
            history = data.active
            isLoadingHistory = false
            libraryReadOnly = false
            libraryError = nil
            DashboardStatsStore.shared.refresh(history: history)
            Task { @MainActor in
                self.retryCleanup()
                self.scheduleRotation()
            }
        } catch {
            libraryReadOnly = true
            libraryError = String(localized: "Не удалось открыть библиотеку. Запись и очистка остановлены.") + " " + LibraryWriter.root.path
        }
    }

    func saveHistory(immediate: Bool = false) {
        guard !libraryReadOnly else { return }
        libraryGeneration += 1
        pendingHistorySave?.cancel()
        pendingHistorySave = Task { @MainActor in
            if !immediate { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled else { return }
            _ = await self.flushHistorySave()
        }
    }

    @MainActor
    @discardableResult
    func flushHistorySave() async -> Bool {
        guard !libraryReadOnly else { return false }
        while let writerTask {
            guard await writerTask.value else { return false }
        }
        let task = Task { @MainActor in
            defer { self.writerTask = nil }
            while self.savedGeneration != self.libraryGeneration {
                let generation = self.libraryGeneration
                let snapshot = LibrarySnapshot(active: self.history, index: self.library)
                do {
                    let timings = self.initialTimings
                    try await self.libraryWriter.save(snapshot, timings: timings)
                    for id in timings.keys { self.initialTimings[id] = nil }
                    self.savedGeneration = generation
                    self.libraryError = nil
                } catch {
                    self.libraryError = String(localized: "Не удалось сохранить изменения.") + " " + LibraryWriter.root.path
                    AppLogger.shared.warn("Library", "Ошибка записи", details: String((error as NSError).code))
                    return false
                }
            }
            return true
        }
        writerTask = task
        return await task.value
    }

    @MainActor
    @discardableResult
    func commitTranscript(id: UUID, timings: TimingFilePayload, text: String?, expectedRevision: Int?,
                          independent: Bool) async throws -> Int {
        while let writerTask {
            guard await writerTask.value else { throw CocoaError(.fileWriteUnknown) }
        }
        if !initialTimings.isEmpty {
            guard await flushHistorySave() else { throw CocoaError(.fileWriteUnknown) }
        }
        guard !libraryReadOnly, let i = history.firstIndex(where: { $0.id == id }) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var item = history[i]
        let previous = expectedRevision ?? 0
        guard (item.revision ?? 0) == previous else { throw CocoaError(.fileWriteFileExists) }
        if let text, item.independentText != true, item.sourceText == nil { item.text = text }
        item.independentText = independent || item.independentText == true || item.sourceText != nil
        item.modifiedAt = .now
        item.revision = previous + 1
        var snapshot = LibrarySnapshot(active: history, index: library)
        snapshot.active[i] = item
        pendingTimings[id] = timings
        let task = Task { @MainActor in
            defer {
                self.pendingTimings[id] = nil
                self.writerTask = nil
            }
            do {
                try await self.libraryWriter.save(snapshot, timings: [id: timings])
            } catch {
                // Before publication, only the editor retains the draft. A published
                // redo log is irrevocable and must finish before any later write.
                guard error is LibraryWriter.PublishedWriteError else { return false }
                self.libraryError = String(localized: "Не удалось завершить запись. Требуется повторить сохранение.")
            }
            if let index = self.history.firstIndex(where: { $0.id == id }),
               (self.history[index].revision ?? 0) == previous {
                var latest = self.history[index]
                latest.text = item.text
                latest.independentText = item.independentText
                latest.modifiedAt = max(latest.modifiedAt ?? .distantPast, item.modifiedAt ?? .now)
                latest.revision = item.revision
                self.history[index] = latest
            }
            return true
        }
        writerTask = task
        guard await task.value else { throw CocoaError(.fileWriteUnknown) }
        return previous + 1
    }

    func toggleKeepForever(_ id: UUID) {
        guard !libraryReadOnly, let i = history.firstIndex(where: { $0.id == id }) else { return }
        history[i].keepForever = history[i].keepForever != true
    }

    func toggleTag(_ tagID: UUID, for id: UUID) {
        guard !libraryReadOnly, tags.contains(where: { $0.id == tagID }),
              let i = history.firstIndex(where: { $0.id == id }) else { return }
        var item = history[i]
        var ids = item.tagIDs ?? []
        if ids.contains(tagID) { ids.removeAll { $0 == tagID } } else { ids.append(tagID) }
        item.tagIDs = ids
        item.modifiedAt = .now
        history[i] = item
    }

    func assignTag(named name: String, to id: UUID) {
        let normalized = LibraryTag.normalize(name)
        guard !libraryReadOnly, !normalized.isEmpty, let item = history.first(where: { $0.id == id }) else { return }
        let existing = tags.first { LibraryTag.key($0.name) == LibraryTag.key(normalized) }
        let tag = existing ?? LibraryTag(name: normalized)
        if existing == nil { library.tags.append(tag) }
        if item.tagIDs?.contains(tag.id) != true { toggleTag(tag.id, for: id) }
    }

    @discardableResult
    func renameTag(_ id: UUID, to name: String) -> Bool {
        let normalized = LibraryTag.normalize(name)
        guard !libraryReadOnly, !normalized.isEmpty, let i = tags.firstIndex(where: { $0.id == id }),
              !tags.contains(where: { $0.id != id && LibraryTag.key($0.name) == LibraryTag.key(normalized) })
        else { return false }
        library.tags[i].name = normalized
        saveHistory()
        return true
    }

    func deleteTag(_ id: UUID) {
        guard !libraryReadOnly else { return }
        func removing(_ item: TranscriptionItem) -> TranscriptionItem {
            guard item.tagIDs?.contains(id) == true else { return item }
            var copy = item
            copy.tagIDs?.removeAll { $0 == id }
            copy.modifiedAt = .now
            return copy
        }
        library.tags.removeAll { $0.id == id }
        library.trash = trash.map(removing)
        history = history.map(removing)
    }

    @discardableResult
    func moveToTrash(_ id: UUID) -> Bool {
        guard !busyNoteIDs.contains(id), !processingNoteIDs.contains(id), pendingTimings[id] == nil else { return false }
        return trashBatch([id]) > 0
    }

    @discardableResult
    func trashBatch(_ ids: Set<UUID>, now: Date = .now) -> Int {
        guard !libraryReadOnly, !ids.isEmpty else { return 0 }
        var moved = history.filter { ids.contains($0.id) }
        guard !moved.isEmpty else { return 0 }
        if let playingItemId, ids.contains(playingItemId) { stopSyncedPlayback() }
        for i in moved.indices { moved[i].deletedAt = now }
        library.trash.insert(contentsOf: moved, at: 0)
        history.removeAll { ids.contains($0.id) }
        saveHistory(immediate: true)
        return moved.count
    }

    @discardableResult
    func restoreNote(_ id: UUID) -> Bool {
        guard !libraryReadOnly, let i = trash.firstIndex(where: { $0.id == id }) else { return false }
        var item = library.trash.remove(at: i)
        item.deletedAt = nil
        item.restoredAt = .now
        let at = history.firstIndex { ($0.createdAt ?? .distantPast) < (item.createdAt ?? .distantPast) } ?? history.endIndex
        history.insert(item, at: at)
        saveHistory(immediate: true)
        if item.duration != "—", !FileManager.default.fileExists(atPath: LibraryWriter.root
            .appendingPathComponent("Audio/\(id.uuidString).wav").path) {
            libraryNotice = String(localized: "Заметка восстановлена. Аудиофайл отсутствует.")
        }
        return true
    }

    @discardableResult
    func purgeNotes(_ ids: Set<UUID>) -> Bool {
        guard !libraryReadOnly, !ids.isEmpty, ids.isSubset(of: Set(trash.map(\.id))),
              ids.isDisjoint(with: processingNoteIDs.union(busyNoteIDs).union(pendingTimings.keys)) else { return false }
        if let playingItemId, ids.contains(playingItemId) { stopSyncedPlayback() }
        library.trash.removeAll { ids.contains($0.id) }
        library.pendingRemoval.formUnion(ids)
        saveHistory(immediate: true)
        retryCleanup()
        return true
    }

    @MainActor
    func retryLibrary() {
        if libraryReadOnly { loadHistory(); return }
        Task {
            if await flushHistorySave() { retryCleanup() }
        }
    }

    func retryCleanup() {
        guard !libraryReadOnly, !pendingCleanup, !library.pendingRemoval.isEmpty else { return }
        pendingCleanup = true
        Task { @MainActor in
            defer { self.pendingCleanup = false }
            while !self.library.pendingRemoval.isEmpty {
                let pending = self.library.pendingRemoval
                self.saveHistory(immediate: true)
                guard await self.flushHistorySave() else { return }
                let removed = await self.libraryWriter.clean(pending)
                self.library.pendingRemoval.subtract(removed)
                self.saveHistory(immediate: true)
                guard await self.flushHistorySave() else { return }
                if pending != removed {
                    self.libraryError = String(localized: "Не удалось удалить вложения. Осталось записей: \(pending.count - removed.count)")
                    return
                }
            }
        }
    }

    func eligible(_ items: [TranscriptionItem], days: Int, now: Date = .now) -> [TranscriptionItem] {
        let blocked = unavailableIDs
        return items.filter { !blocked.contains($0.id) && ($0.expires(after: days) ?? .distantFuture) <= now }
    }

    func scheduleRotation() {
        guard !rotationScheduled, !libraryReadOnly else { return }
        rotationScheduled = true
        Task { @MainActor in
            defer { self.rotationScheduled = false }
            guard await self.flushHistorySave() else { return }
            let now = Date()
            let expired = self.eligible(self.history, days: self.library.retentionDays, now: now)
            let removals = self.autoEmptyTrash ? self.eligible(self.trash, days: 30, now: now) : []
            let moved = self.trashBatch(Set(expired.map(\.id)), now: now)
            if moved > 0 { self.libraryNotice = String(localized: "В корзину перемещено заметок: \(moved)") }
            if !removals.isEmpty { self.purgeNotes(Set(removals.map(\.id))) }
        }
    }
}
