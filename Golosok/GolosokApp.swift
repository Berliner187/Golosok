import SwiftUI
import AppKit
import GolosokUpdates

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updates = UpdateCoordinator { AppActivity.shared.isBusy }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["GOLOSOK_UI_TEST_LIBRARY"] != nil { return }
        #endif
        // Один экземпляр на пользователя: два процесса дублируют горячую клавишу
        // и каждый рисует свой островок, из-за чего панель «пропадает».
        let pid = ProcessInfo.processInfo.processIdentifier
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == Bundle.main.bundleIdentifier && $0.processIdentifier != pid
        }) {
            AppLogger.shared.warn("App", "Уже запущен другой экземпляр — активирую его и завершаюсь",
                                  details: "pid \(running.processIdentifier)")
            running.activate(from: .current, options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(UserDefaults.standard.bool(forKey: "hideDockIcon") ? .accessory : .regular)
        startUpdates()
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { _ in
            AudioCapture.shared.scheduleRotation()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            AudioCapture.shared.scheduleRotation()
        }
        let mic = PermissionManager.shared.isMicGranted
        let ax = PermissionManager.shared.isAccessibilityGranted
        AppLogger.shared.info("App", "Запуск Golosok",
                              details: "версия \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"), микрофон: \(mic), доступ AX: \(ax)")

        // Прогрев на запуске (пока идёт сплэш): первый клик по «Борду» и «Настройкам» не тормозит.
        DashboardStatsStore.shared.refresh(history: AudioCapture.shared.history)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            _ = MicrophoneStore.shared
            _ = ModelStore.shared
        }

        let hotKey = NativeHotKeyManager.shared
        hotKey.onHotKeyPressed = {
            AudioCapture.shared.handleDictationHotKey(ai: false, released: false)
        }
        hotKey.onHotKeyReleased = {
            AudioCapture.shared.handleDictationHotKey(ai: false, released: true)
        }
        hotKey.onAIHotKeyPressed = { AudioCapture.shared.handleDictationHotKey(ai: true, released: false) }
        hotKey.onAIHotKeyReleased = { AudioCapture.shared.handleDictationHotKey(ai: true, released: true) }
        hotKey.register()

        // Если прошлый сеанс закрылся посреди записи с заглушённым звуком — вернуть его
        SystemAudioMuter.shared.restoreIfNeeded()

        // Закреплённый Space для островка создаём заранее, а не в момент первой записи.
        OverlayPanelManager.shared.warmUp()
    }

    func applicationWillTerminate(_ notification: Notification) {
        SystemAudioMuter.shared.restore()
    }
}

@main
struct GolosokApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject var theme = ThemeSettings.shared

    init() {
        LanguageSettings.shared.apply()
        SoundEngine.shared.warmUp()
    }
    
    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
                .frame(minWidth: 840, minHeight: 520)
                .overlay(alignment: .top) { LibraryBanner() }
                .environment(appDelegate.updates)
                .preferredColorScheme(theme.current.colorScheme)
        }
        
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("О программе") {
                    NSApp.activate(ignoringOtherApps: true)
                    NotificationCenter.default.post(name: NSNotification.Name("OpenAboutModal"), object: nil)
                }
            }

            CommandGroup(after: .appInfo) {
                UpdateCommand(updates: appDelegate.updates)
            }

            CommandGroup(replacing: .newItem) {
                Button("Открыть аудиофайл...") {
                    AudioCapture.shared.importAndTranscribeFile()
                }
                .keyboardShortcut("o", modifiers: .command)
            }

            TranscriptUndoCommands()

            CommandGroup(after: .textEditing) {
                Button("Найти в стенограмме…") {
                    NSApp.activate(ignoringOtherApps: true)
                    NotificationCenter.default.post(name: NSNotification.Name("ToggleTranscriptSearch"), object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Найти далее") {
                    NotificationCenter.default.post(name: NSNotification.Name("FindNextInTranscript"), object: nil)
                }
                .keyboardShortcut("g", modifiers: .command)

                Button("Найти ранее") {
                    NotificationCenter.default.post(name: NSNotification.Name("FindPreviousInTranscript"), object: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            }
        }

        .defaultSize(width: 990, height: 710)
        
        MenuBarExtra(content: {
            MenuBarMenuContent(updates: appDelegate.updates)
        }, label: {
            Image(nsImage: Self.menuBarIcon)
        })
    }

    /// MenuBarExtra draws a bare SF Symbol at a legacy fixed size, which reads
    /// too small on the taller Tahoe status bar. Draw the app logo — a filled
    /// dot — into a fixed canvas at a controlled size instead.
    private static let menuBarIcon: NSImage = {
        let canvas = NSSize(width: 22, height: 22)
        let radius: CGFloat = 8.6
        let count = 140
        let golden = Double.pi * (3 - 5.0.squareRoot())
        let pitch = 0.38, yaw = 0.6
        let cp = cos(pitch), sp = sin(pitch)
        let ca = cos(yaw), sa = sin(yaw)
        let alphas: [CGFloat] = [0.22, 0.40, 0.65, 1.0]

        let image = NSImage(size: canvas, flipped: false) { rect in
            let layers = (0..<4).map { _ in NSBezierPath() }
            for i in 0..<count {
                let y = 1 - 2 * (Double(i) + 0.5) / Double(count)
                let r = (1 - y * y).squareRoot()
                let a = golden * Double(i)
                let x = cos(a) * r, z = sin(a) * r

                // Поворот: сначала вокруг вертикали (yaw), затем наклон (pitch) — как в SphereOrb.
                let x1 = x * ca + z * sa
                let z1 = -x * sa + z * ca
                let y2 = y * cp - z1 * sp
                let z2 = y * sp + z1 * cp

                let depth = (z2 + 1) / 2
                let dia = CGFloat(0.7 + 0.9 * depth)
                let px = rect.midX + CGFloat(x1) * radius
                let py = rect.midY - CGFloat(y2) * radius
                let bucket = min(3, Int(depth * 4))
                layers[bucket].appendOval(in: NSRect(x: px - dia / 2, y: py - dia / 2,
                                                     width: dia, height: dia))
            }
            for (i, path) in layers.enumerated() {
                NSColor.black.withAlphaComponent(alphas[i]).setFill()
                path.fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }()
}

private struct MenuBarMenuContent: View {
    let updates: UpdateCoordinator
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var audioCapture = AudioCapture.shared

    var body: some View {
        Button("Скопировать последнюю запись") {
            if let last = audioCapture.history.first?.text {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(last, forType: .string)
            }
        }
        .disabled(audioCapture.history.isEmpty)

        Divider()

        Button("Транскрибировать аудиофайл...") {
            audioCapture.importAndTranscribeFile()
        }

        Button("Развернуть Голосок") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }

        Divider()

        UpdateCommand(updates: updates)
        Button("Завершить") { NSApplication.shared.terminate(nil) }
    }
}
