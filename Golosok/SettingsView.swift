import SwiftUI

struct SettingsView: View {
    @ObservedObject var prefs = AudioPreferencesStore.shared
    @ObservedObject var microphones = MicrophoneStore.shared
    @ObservedObject var permissions = PermissionManager.shared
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
                
                // РАЗДЕЛ 0: ЯЗЫК И ТЕМА
                UICard {
                    VStack(spacing: 14) {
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
                    }
                }
                
                // РАЗДЕЛ 1: ОСНОВНЫЕ
                UICard {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("ОСНОВНЫЕ")
                            .font(UIStyleFont.body(size: 11, weight: .bold))
                            .tracking(1.0)
                            .foregroundColor(.uiMidGray)
                        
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

                        Divider().background(Color.uiHairline)

                        // 5. Заглушать звук системы во время записи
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
                    }
                }
                
                // РАЗДЕЛ 2: УПРАВЛЕНИЕ
                UICard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("УПРАВЛЕНИЕ")
                            .font(UIStyleFont.body(size: 11, weight: .bold))
                            .tracking(1.0)
                            .foregroundColor(.uiMidGray)
                        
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
                    }
                }
                
                // РАЗДЕЛ 2.5: МИКРОФОН
                UICard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("МИКРОФОН")
                            .font(UIStyleFont.body(size: 11, weight: .bold))
                            .tracking(1.0)
                            .foregroundColor(.uiMidGray)
                        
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
                
                // РАЗДЕЛ 3: ДВИЖОК
                UICard {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("ДВИЖОК И УСКОРЕНИЕ")
                            .font(UIStyleFont.body(size: 11, weight: .bold))
                            .tracking(1.0)
                            .foregroundColor(.uiMidGray)
                        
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
                
                // РАЗДЕЛ 3.5: ИИ-ПРОВАЙДЕР
                AIProviderSection()

                // РАЗДЕЛ 3.6: АККАУНТ
                AccountSection()
                    .id("account")

                // РАЗДЕЛ 4: ДАННЫЕ
                UICard {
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
            .padding(20)
        }
        .background(Color.uiCanvas)
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ScrollToAccount"))) { _ in
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("account", anchor: .top) }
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
