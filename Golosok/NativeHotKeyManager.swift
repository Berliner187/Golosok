import Foundation
import Carbon
import AppKit

enum HotKeyKey: String {
    case space = "space"
    case command = "command"
}

enum HotKeyMode: String, CaseIterable, Identifiable {
    case toggle = "toggle"
    case pushToTalk = "pushToTalk"
    var id: String { rawValue }
}

@MainActor
final class NativeHotKeyManager {
    static let shared = NativeHotKeyManager()
    private let hotKeyID = EventHotKeyID(signature: OSType(0x474C534B), id: 1)
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private(set) var isPressed = false

    var onHotKeyPressed: (@MainActor () -> Void)?
    var onHotKeyReleased: (@MainActor () -> Void)?

    private init() {
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        InstallEventHandler(GetApplicationEventTarget(), { (_, eventRef, _) -> OSStatus in
            guard let eventRef, Thread.isMainThread else { return OSStatus(eventNotHandledErr) }
            var eventID = EventHotKeyID()
            guard GetEventParameter(eventRef, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &eventID) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let eventKind = GetEventKind(eventRef)
            // Обрабатываем события в порядке доставки Carbon, включая быстрые пары нажатий.
            return MainActor.assumeIsolated { [eventID] in
                let manager = NativeHotKeyManager.shared
                guard manager.hotKeyRef != nil, eventID.signature == manager.hotKeyID.signature,
                      eventID.id == manager.hotKeyID.id else { return OSStatus(eventNotHandledErr) }
                switch eventKind {
                case UInt32(kEventHotKeyPressed):
                    guard !manager.isPressed else { return noErr }
                    manager.isPressed = true
                    manager.onHotKeyPressed?()
                case UInt32(kEventHotKeyReleased):
                    manager.releaseIfPressed()
                default: return OSStatus(eventNotHandledErr)
                }
                return noErr
            }
        }, 2, &eventTypes, nil, &eventHandlerRef)
    }

    private func releaseIfPressed() {
        guard isPressed else { return }
        isPressed = false
        onHotKeyReleased?()
    }

    var keyCode: UInt32 {
        get { UInt32(UserDefaults.standard.integer(forKey: "hotkey.keyCode")) == 0 ? 49 : UInt32(UserDefaults.standard.integer(forKey: "hotkey.keyCode")) }
        set { UserDefaults.standard.set(Int(newValue), forKey: "hotkey.keyCode") }
    }

    var modifierFlags: UInt32 {
        get { UInt32(UserDefaults.standard.integer(forKey: "hotkey.modifiers")) == 0 ? UInt32(optionKey) : UInt32(UserDefaults.standard.integer(forKey: "hotkey.modifiers")) }
        set { UserDefaults.standard.set(Int(newValue), forKey: "hotkey.modifiers") }
    }

    var mode: HotKeyMode {
        get { HotKeyMode(rawValue: UserDefaults.standard.string(forKey: "hotkey.mode") ?? "") ?? .toggle }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "hotkey.mode") }
    }

    func register() {
        unregister()
        let status = RegisterEventHotKey(keyCode, modifierFlags, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            AppLogger.shared.error("HotKey", "Не удалось зарегистрировать горячую клавишу", details: "status \(status), комбинация \(displayName())")
            Telemetry.shared.event("hotkey_register_failed", ["error_detail": "status_\(status)"])
            NSLog("[HotKey] RegisterEventHotKey failed with status %d", status)
        } else {
            AppLogger.shared.info("HotKey", "Горячая клавиша зарегистрирована", details: displayName())
        }
    }

    func setHotKey(keyCode: UInt32, modifiers: UInt32) -> Bool {
        let probeID = EventHotKeyID(signature: hotKeyID.signature, id: 0)
        var testRef: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, probeID, GetApplicationEventTarget(), 0, &testRef)
        if status != noErr { return false }
        UnregisterEventHotKey(testRef!)
        self.keyCode = keyCode
        self.modifierFlags = modifiers
        register()
        return true
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        releaseIfPressed()
    }

    func displayName() -> String {
        let mods = modifierFlags
        var prefix = ""
        if mods & UInt32(controlKey) != 0 { prefix += "⌃" }
        if mods & UInt32(optionKey) != 0 { prefix += "⌥" }
        if mods & UInt32(shiftKey) != 0 { prefix += "⇧" }
        if mods & UInt32(cmdKey) != 0 { prefix += "⌘" }
        return prefix.isEmpty ? keyName(keyCode) : "\(prefix) + \(keyName(keyCode))"
    }

    private func keyName(_ keyCode: UInt32) -> String {
        let special: [UInt32: String] = [
            49: "Space", 48: "Tab", 51: "⌫", 53: "⎋", 36: "↩", 76: "⏎",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L",
            38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "N", 46: "M", 47: "."
        ]
        return special[keyCode] ?? String(format: "K%u", keyCode)
    }
}
