import SwiftUI
import GolosokUpdates

enum SettingsSection: CaseIterable, Hashable {
    case general, recording, recognition, ai, account, data, about

    var title: LocalizedStringKey {
        switch self {
        case .general: "Общие"
        case .recording: "Запись и управление"
        case .recognition: "Распознавание"
        case .ai: "ИИ"
        case .account: "Аккаунт"
        case .data: "Данные"
        case .about: "О программе и логи"
        }
    }
}

struct SettingsScrollRequest: Identifiable {
    let id = UUID()
    let section: SettingsSection
}

private struct TopSettingsSection: PreferenceKey {
    static let defaultValue: SettingsSection? = nil

    static func reduce(value: inout SettingsSection?, nextValue: () -> SettingsSection?) {
        if let section = nextValue(), value != .about { value = section }
    }
}

private extension View {
    @ViewBuilder
    func onManualSettingsScroll(_ action: @escaping () -> Void) -> some View {
        if #available(macOS 15.0, *) {
            onScrollPhaseChange { _, phase in
                if phase == .interacting { action() }
            }
        } else {
            self
        }
    }

    func settingsTarget(_ section: SettingsSection) -> some View {
        background {
            GeometryReader { geometry in
                let top = geometry.frame(in: .named("settingsScroll")).minY
                // Последняя карточка, достигшая верхнего отступа экрана.
                Color.clear.preference(key: TopSettingsSection.self, value: top <= 20 ? section : nil)
            }
        }
        .id(section)
    }
}

struct SettingsView: View {
    @AppStorage("ai.dictationPromptID") private var dictationPromptID = "dictationPrompt"
    @ObservedObject private var dictationPrompts = PromptStore.shared
    @AppStorage("hideDockIcon") private var hideDockIcon = false
    @Binding var scrollRequest: SettingsScrollRequest?
    @Binding var activeSection: SettingsSection
    @State private var visibleSection: SettingsSection = .general
    @State private var completedRequestID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var prefs = AudioPreferencesStore.shared
    @ObservedObject var microphones = MicrophoneStore.shared
    @ObservedObject var permissions = PermissionManager.shared
    @Environment(UpdateCoordinator.self) private var updates
    @ObservedObject var language = LanguageSettings.shared
    @ObservedObject var theme = ThemeSettings.shared
    @ObservedObject var models = ModelStore.shared
    @ObservedObject var live = LiveTranscriptSettings.shared
    @Bindable var hotKey = HotKeySettings.shared
    @State private var showingClearHistoryAlert = false
    @State private var showingAboutSheet = false
    @State private var showingLogsSheet = false

    private var liveTranscriptHint: LocalizedStringKey {
        if !LiveTranscriptSettings.isModelSupported { return "Пока работает только с русской моделью (GigaAM)" }
        return "Слова появляются в островке прямо во время диктовки. Итоговый текст не меняется"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 20) {
                    generalSection.settingsTarget(.general)
                    recordingSection.settingsTarget(.recording)
                    recognitionSection.settingsTarget(.recognition)

                    // РАЗДЕЛ 3.5: ИИ-ПРОВАЙДЕР
                    AIProviderSection().settingsTarget(.ai)

                    // РАЗДЕЛ 3.6: АККАУНТ
                    AccountSection().settingsTarget(.account)
                    dataSection.settingsTarget(.data)
                    aboutSection.settingsTarget(.about)
                }
                .padding(20)
                .background {
                    GeometryReader { geometry in
                        if let viewport = geometry.bounds(of: .named("settingsScroll")),
                           geometry.size.height > viewport.height,
                           viewport.maxY >= geometry.size.height - 1 {
                            Color.clear.preference(key: TopSettingsSection.self, value: .about)
                        }
                    }
                }
            }
            .coordinateSpace(name: "settingsScroll")
            .onPreferenceChange(TopSettingsSection.self) { section in
                guard let section else { return }
                visibleSection = section
                if let request = scrollRequest {
                    if completedRequestID == request.id { finishScroll(request) }
                } else if section != activeSection {
                    activeSection = section
                }
            }
            .onManualSettingsScroll {
                guard scrollRequest != nil else { return }
                scrollRequest = nil
                activeSection = visibleSection
            }
            .background(Color.uiCanvas)
            .task(id: scrollRequest?.id) { @MainActor in
                guard let request = scrollRequest else { return }
                await Task.yield()
                guard !Task.isCancelled, scrollRequest?.id == request.id else { return }
                withAnimation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.12), completionCriteria: .removed) {
                    proxy.scrollTo(request.section, anchor: .top)
                } completion: {
                    guard scrollRequest?.id == request.id else { return }
                    // Без анимации геометрия может обновиться уже после completion.
                    completedRequestID = request.id
                    finishScroll(request)
                }
                // При прерывании прокрутки на macOS 14 завершение анимации может не прийти.
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                finishScroll(request, interrupted: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                permissions.refreshPermissions()
            }
            .alert("Стереть всю историю?", isPresented: $showingClearHistoryAlert) {
                Button("Отмена", role: .cancel) { }
                Button("Стереть", role: .destructive) {
                    AudioCapture.shared.clearAllHistory()
                }
            } message: { Text("Все сохраненные транскрипции будут удалены безвозвратно. Это действие нельзя отменить.") }
        }
    }

    private func finishScroll(_ request: SettingsScrollRequest, interrupted: Bool = false) {
        guard scrollRequest?.id == request.id else { return }
        // Несколько коротких разделов могут иметь одну конечную позицию.
        // Сохраняем выбор до следующей смены видимого раздела при прокрутке.
        let sharedBottom = visibleSection == .about && (request.section == .data || request.section == .account)
        guard interrupted || visibleSection == request.section || sharedBottom else { return }
        scrollRequest = nil
        if !sharedBottom && activeSection != visibleSection { activeSection = visibleSection }
    }

    private func sectionCard<Content: View>(_ section: SettingsSection, @ViewBuilder content: () -> Content) -> some View {
        UICard {
            VStack(alignment: .leading, spacing: 14) {
                Text(section.title)
                    .textCase(.uppercase)
                    .font(UIStyleFont.body(size: 11, weight: .bold))
                    .tracking(1.0)
                    .foregroundColor(.uiMidGray)
                    .accessibilityAddTraits(.isHeader)

                content()
            }
        }
    }

    private var generalSection: some View {
        sectionCard(.general) {
            // РАЗДЕЛ 0: ЯЗЫК И ТЕМА
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Язык приложения")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Приложение перезапустится автоматически")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                UIDropdownPicker(selection: Binding(
                    get: { language.current },
                    set: { language.select($0) }
                ), options: [
                    .init("Система", value: AppLanguage.system),
                    .init("Русский", value: AppLanguage.ru),
                    .init("English", value: AppLanguage.en)
                ], width: 140)
                .disabled(updates.sessionInProgress || updates.policy.waiting || !updates.policy.canTerminate)
            }

            Divider().background(Color.uiHairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Тема")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Применяется сразу, без перезапуска")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                UIDropdownPicker(selection: Binding(
                    get: { theme.current },
                    set: { theme.rawTheme = $0.rawValue }
                ), options: [
                    .init("Система", value: AppTheme.system),
                    .init("Светлая", value: AppTheme.light),
                    .init("Тёмная", value: AppTheme.dark)
                ], width: 140)
            }

            Divider().background(Color.uiHairline)

            // РАЗДЕЛ 1: ОСНОВНЫЕ
            // 1. Автозапуск
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Запуск при входе")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Автоматически открывать в строке меню")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: $prefs.launchAtLoginEnabled)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
            }

            Divider().background(Color.uiHairline)

            HStack {
                Text("Скрывать иконку в Dock")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                Toggle("Скрывать иконку в Dock", isOn: $hideDockIcon)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
                    .onChange(of: hideDockIcon) { _, hidden in
                        NSApp.setActivationPolicy(hidden ? .accessory : .regular)
                        NSApp.activate(ignoringOtherApps: true)
                    }
            }

            Divider().background(Color.uiHairline)

            // 2. Авто-вставка
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Авто-вставка текста")
                            .font(UIStyleFont.body(size: 13, weight: .medium))
                            .foregroundColor(.uiInk)

                        if !permissions.isAccessibilityGranted {
                            Text("Разрешите доступ")
                                .font(UIStyleFont.body(size: 10, weight: .bold))
                                .foregroundColor(.uiWarn)
                        }
                    }

                    Text(permissions.isAccessibilityGranted ?
                         LocalizedStringKey("Печатать расшифровку прямо в место курсора") :
                         LocalizedStringKey("Выдайте доступ в Универсальном доступе macOS"))
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()

                if permissions.isAccessibilityGranted {
                    Toggle("", isOn: $prefs.autoPasteEnabled)
                        .labelsHidden()
                        .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
                } else {
                    UIOutlineButton(title: "Настройки") {
                        permissions.requestAccessibilityPermission()
                    }
                }
            }

            Divider().background(Color.uiHairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Сразу открывать в истории")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Автоматически открывать свежую заметку по завершении расшифровки")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: $prefs.autoOpenNoteEnabled)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
            }

            Divider().background(Color.uiHairline)

            // 4. Звуки
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Системные звуки")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Акустический отклик при активации, копировании и ошибках")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: $prefs.soundEnabled)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
            }
        }
    }

    private var recordingSection: some View {
        sectionCard(.recording) {
            // РАЗДЕЛ 2: УПРАВЛЕНИЕ
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Горячая клавиша")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    if hotKey.isCapturing {
                        Text(LocalizedStringKey("HotKey.Capture"))
                            .font(UIStyleFont.body(size: 11, weight: .regular))
                            .foregroundColor(.uiMidGray)
                    } else if hotKey.isTaken {
                        Text(LocalizedStringKey("HotKey.Taken"))
                            .font(UIStyleFont.body(size: 11, weight: .regular))
                            .foregroundColor(.uiWarn)
                    }
                }
                Spacer()
                if hotKey.isCapturing {
                    UIBadge(text: "…")
                } else {
                    UIBadge(text: hotKey.hotKeyName)
                }
                UIOutlineButton(title: hotKey.isCapturing ? LocalizedStringKey("Отмена") : LocalizedStringKey("Изменить")) {
                    if hotKey.isCapturing { hotKey.endCapture() } else { hotKey.beginCapture() }
                }
            }

            Divider().background(Color.uiHairline)

            HStack {
                Text("Режим диктовки")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                UIDropdownPicker(selection: $hotKey.mode, options: [
                    .init(LocalizedStringKey("HotKey.ModeToggle"), value: HotKeyMode.toggle),
                    .init(LocalizedStringKey("HotKey.ModePushToTalk"), value: HotKeyMode.pushToTalk)
                ], width: 160)
            }

            Divider().overlay(Color.uiHairline)

            HStack {
                Text("Отмена записи")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                UIBadge(text: "ESC")
            }

            Divider().background(Color.uiHairline)

            // 5. Заглушать звук системы во время записи
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Диктовка с обработкой ИИ")
                    Spacer()
                    UIBadge(text: "⌥⇧Space")
                }
                Text("Перед вставкой выбранный ИИ преобразует диктовку по этому промпту. Для Голосок+ используется модель, выбранная в аккаунте. Режим записи такой же, как у обычной диктовки.")
                    .font(UIStyleFont.body(size: 11, weight: .regular))
                    .foregroundColor(.uiMidGray)
                Picker("Промпт", selection: $dictationPromptID) {
                    if !dictationPrompts.templates.contains(where: { $0.id == dictationPromptID }) {
                        Text("Выберите промпт").tag(dictationPromptID)
                    }
                    ForEach(dictationPrompts.templates) { template in
                        Text(template.title).tag(template.id)
                    }
                }
                .accessibilityLabel("Промпт для диктовки с ИИ")
            }

            Divider().background(Color.uiHairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Заглушать звук на время записи")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Музыка и видео не попадут в микрофон. Звук вернётся, когда запись закончится")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: $prefs.muteSystemAudioWhileRecording)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
            }

            Divider().background(Color.uiHairline)

            // РАЗДЕЛ 2.5: МИКРОФОН
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Микрофон записи")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Устройство, с которого Голосок пишет звук")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                UIDropdownPicker(selection: $microphones.mode, options: [
                    .init(LocalizedStringKey("Mic.ModeSystem"), value: MicrophoneMode.systemDefault),
                    .init(LocalizedStringKey("Mic.ModeNoBluetooth"), value: MicrophoneMode.macBuiltInNoBluetooth),
                    .init(LocalizedStringKey("Mic.ModeSpecific"), value: MicrophoneMode.specific)
                ], width: 220)
            }

            if microphones.mode == .specific {
                Divider().background(Color.uiHairline)

                HStack {
                    Text("Устройство")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Spacer()
                    UIDropdownPicker(selection: Binding(
                        get: { microphones.specificDeviceUID },
                        set: { microphones.specificDeviceUID = $0 }
                    ), options: microphones.devices.map { .init($0.localizedName, value: $0.uniqueID) }, width: 220)
                }
            }
        }
    }

    private var recognitionSection: some View {
        sectionCard(.recognition) {
            // РАЗДЕЛ 3: ДВИЖОК
            HStack {
                Text("Языковая модель")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                UIDropdownPicker(selection: Binding(
                    get: { models.activeModelID },
                    set: { models.activeModelID = $0 }
                ), options: ModelStore.catalog.map { m in
                    .init(LocalizedStringKey(m.name), value: m.id)
                }, width: 200)
            }

            ActiveModelStatusRow()
                .padding(.vertical, 4)

            Divider().background(Color.uiHairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Живая расшифровка в островке")
                            .font(UIStyleFont.body(size: 13, weight: .medium))
                            .foregroundColor(.uiInk)
                        Text("ЭКСПЕРИМЕНТ")
                            .font(UIStyleFont.body(size: 10, weight: .bold))
                            .foregroundColor(.uiWarn)
                    }
                    Text(liveTranscriptHint)
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { live.enabled && LiveTranscriptSettings.isAvailable },
                    set: { live.enabled = $0 }
                ))
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
                    .disabled(!LiveTranscriptSettings.isAvailable)
            }

            Divider().background(Color.uiHairline)

            HStack {
                Text("Аппаратное ускорение")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                Text("Apple Metal (MTL0)")
                    .font(UIStyleFont.body(size: 12, weight: .regular))
                    .foregroundColor(.uiMidGray)
            }
        }
    }

    private var dataSection: some View {
        sectionCard(.data) {
            // РАЗДЕЛ 4: ДАННЫЕ
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Делиться аналитикой")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("Автоматическая отправка анонимных метрик производительности")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                Toggle("", isOn: $prefs.analyticsEnabled)
                    .labelsHidden()
                    .toggleStyle(SwitchToggleStyle(tint: Color(hex: "#10B981")))
            }

            Divider().background(Color.uiHairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Стереть историю")
                        .font(UIStyleFont.body(size: 13, weight: .bold))
                        .foregroundColor(.uiEmber)
                    Text("Безвозвратное удаление ВСЕХ заметок на устройстве")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                UIDestructiveButton(title: "Очистить") {
                    showingClearHistoryAlert = true
                }
            }
        }
    }

    private var aboutSection: some View {
        sectionCard(.about) {
            UpdateSettingsView()
            Divider().background(Color.uiHairline)

            HStack {
                Text("О программе Golosok")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                UIOutlineButton(title: "Открыть") {
                    showingAboutSheet = true
                }
            }
            .sheet(isPresented: $showingAboutSheet) {
                AboutView()
            }

            Divider().background(Color.uiHairline)

            HStack {
                Text("Логи приложения")
                    .font(UIStyleFont.body(size: 13, weight: .medium))
                    .foregroundColor(.uiInk)
                Spacer()
                UIOutlineButton(title: "Открыть") {
                    showingLogsSheet = true
                }
            }
            .sheet(isPresented: $showingLogsSheet) {
                LogsView()
            }
        }
    }
}

struct ActiveModelStatusRow: View {
    @ObservedObject var models = ModelStore.shared

    var body: some View {
        if let active = models.model(named: models.activeModelID), !active.isBundled {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(active.name))
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                        .foregroundColor(.uiInk)
                    Text("\(active.sizeMB) МБ — Apple Metal")
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
                Spacer()
                if models.downloadingID == active.id {
                    ProgressView(value: models.downloadProgress)
                        .frame(width: 90)
                    Text(LocalizedStringKey(models.downloadStatus))
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                    UIOutlineButton(title: "Отмена") { models.cancel() }
                } else if models.isDownloaded(active.id) {
                    Text(LocalizedStringKey("RecognitionModel.Installed"))
                        .font(UIStyleFont.body(size: 11, weight: .regular))
                        .foregroundColor(.uiMidGray)
                    UIOutlineButton(title: "Удалить") { models.remove(active.id) }
                } else {
                    if models.downloadFailed, models.failedModelID == active.id {
                        Text(LocalizedStringKey(models.downloadStatus))
                            .font(UIStyleFont.body(size: 11, weight: .regular))
                            .foregroundColor(.red)
                    }
                    UIOutlineButton(title: "Скачать") { models.download(active.id) }
                }
            }
        }
    }
}
