import AppKit
import SwiftUI

extension Notification.Name {
    static let flushNoteEditor = Notification.Name("FlushNoteEditor")
}

/// Keeps the main window open until a pending transcript edit is durable.
struct TranscriptWindowGuard: NSViewRepresentable {
    let willClose: @MainActor () async -> Bool
    let wantsConfirmation: @MainActor () -> Bool

    func makeNSView(context: Context) -> GuardView {
        GuardView(frame: .zero)
    }

    func updateNSView(_ view: GuardView, context: Context) {
        view.guardDelegate.willClose = willClose
        view.guardDelegate.wantsConfirmation = wantsConfirmation
        view.installDelegate()
    }

    final class GuardView: NSView {
        let guardDelegate = GuardDelegate()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            installDelegate()
        }

        func installDelegate() {
            guard let window, window.delegate !== guardDelegate else { return }
            guardDelegate.original = window.delegate
            window.delegate = guardDelegate
        }
    }

    @MainActor
    final class GuardDelegate: NSObject, NSWindowDelegate {
        weak var original: (any NSWindowDelegate)?
        var willClose: (@MainActor () async -> Bool)?
        var wantsConfirmation: (@MainActor () -> Bool)?
        private var checking = false
        private var approved = false

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if approved || wantsConfirmation?() != true {
                return original?.windowShouldClose?(sender) ?? true
            }
            guard !checking else { return false }
            checking = true
            Task { @MainActor [weak self, weak sender] in
                guard let self else { return }
                let saved = await willClose?() ?? true
                checking = false
                guard saved, let sender else { return }
                approved = true
                sender.performClose(nil)
                approved = false
            }
            return false
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if original?.responds(to: selector) == true { return original }
            return super.forwardingTarget(for: selector)
        }
    }
}

struct TranscriptUndoCommands: Commands {
    @State private var transcript = TranscriptSession.shared

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(undoTitle) {
                if let nativeUndoManager { nativeUndoManager.undo() }
                else { transcript.undo() }
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!(nativeUndoManager?.canUndo ?? transcript.canUndo))

            Button(redoTitle) {
                if let nativeUndoManager { nativeUndoManager.redo() }
                else { transcript.redo() }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!(nativeUndoManager?.canRedo ?? transcript.canRedo))
        }
    }

    private var nativeUndoManager: UndoManager? {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable else { return nil }
        return editor.undoManager
    }

    private var undoTitle: String {
        if let nativeUndoManager { return nativeUndoManager.undoMenuItemTitle }
        if transcript.canUndo { return String(localized: "Отменить \(transcript.undoActionName)") }
        return String(localized: "Отменить")
    }

    private var redoTitle: String {
        if let nativeUndoManager { return nativeUndoManager.redoMenuItemTitle }
        if transcript.canRedo { return String(localized: "Повторить \(transcript.redoActionName)") }
        return String(localized: "Повторить")
    }
}
