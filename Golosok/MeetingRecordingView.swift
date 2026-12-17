import SwiftUI

@MainActor
struct MeetingRecordingView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var mode = MeetingMode.call
    @State private var separateSpeakers = FileDiarization.isAvailable
    @State private var capture: MeetingCapture?
    @State private var startedAt: Date?
    @State private var working = false
    @State private var warning: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Записать встречу")
                .font(UIStyleFont.display(size: 22, weight: .semibold))
            if let capture, let startedAt {
                MeetingRecordingMeters(capture: capture, startedAt: startedAt, includeSystem: mode == .call)
            } else {
                Picker("Источник", selection: $mode) {
                    Text("Звонок").tag(MeetingMode.call)
                    Text("В комнате").tag(MeetingMode.room)
                }
                .pickerStyle(.segmented)
                .disabled(working)
                if mode == .call {
                    Text("Микрофон и звук Mac записываются отдельно. Наушники помогают избежать эха.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Записывается только микрофон.")
                        .foregroundStyle(.secondary)
                }
                Toggle("Разделить по участникам", isOn: $separateSpeakers)
                    .disabled(working || !FileDiarization.isAvailable)
                if separateSpeakers {
                    Text("Разметка появится в заметке после остановки. При необходимости Голосок загрузит модель.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !FileDiarization.isAvailable {
                    Text("Разделение голосов доступно в macOS 15 и новее.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let warning {
                Text(warning)
                    .font(.callout)
                    .foregroundStyle(Color.uiEmber)
            }
            HStack {
                Spacer()
                if capture != nil {
                    Button("Завершить и расшифровать") { stop() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working)
                } else {
                    Button("Отмена") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(working)
                    Button("Начать запись") { start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(working)
                }
            }
            if working { ProgressView().controlSize(.small) }
        }
        .padding(24)
        .frame(width: 420)
        .interactiveDismissDisabled(capture != nil || working)
    }

    private func start() {
        guard AudioCapture.shared.reserveMeeting() else {
            warning = String(localized: "Дождитесь завершения текущей записи или расшифровки.")
            return
        }
        working = true
        warning = nil
        Task { @MainActor in
            defer { working = false }
            do {
                let recorder = try await MeetingCapture.start(mode: mode) { message in
                    Task { @MainActor in warning = message }
                }
                capture = recorder
                startedAt = Date()
            } catch {
                AudioCapture.shared.releaseMeeting()
                warning = error.localizedDescription
            }
        }
    }

    private func stop() {
        guard let capture else { return }
        working = true
        let expectSystemAudio = mode == .call
        let diarize = separateSpeakers && FileDiarization.isAvailable
        Task { @MainActor in
            defer { AudioCapture.shared.releaseMeeting() }
            var recording: RecordedMeeting?
            do {
                recording = try await capture.stop(expectSystemAudio: expectSystemAudio)
                guard let recording else { return }
                self.capture = nil
                dismiss()
                OverlayPanelPresenter.showTranscribing()
                let partial = try await AudioCapture.shared.saveMeeting(recording, diarize: diarize)
                if partial {
                    OverlayPanelPresenter.showWarning(message: String(localized: "Встреча сохранена частично"),
                        detail: String(localized: "Проверьте дорожки и подписи участников в заметке."))
                } else {
                    OverlayPanelPresenter.showSuccess(file: OverlayFileContext(name: "", index: 1, total: 1))
                    OverlayPanelPresenter.scheduleHide(after: OverlayTiming.fileSuccessHold)
                }
            } catch {
                self.capture = nil
                working = false
                if let recording {
                    OverlayPanelPresenter.showWarning(message: String(localized: "Аудио встречи сохранено в черновиках"),
                                                       detail: recording.directory.path)
                } else {
                    warning = error.localizedDescription
                }
            }
        }
    }
}

private struct MeetingRecordingMeters: View {
    let capture: MeetingCapture
    let startedAt: Date
    let includeSystem: Bool

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 0.2)) { context in
            let time = Int(max(0, context.date.timeIntervalSince(startedAt)))
            let levels = capture.meters()
            VStack(alignment: .leading, spacing: 12) {
                Text(String(format: "%02d:%02d", time / 60, time % 60))
                    .font(.system(size: 32, weight: .medium).monospacedDigit())
                    .accessibilityLabel("Длительность записи")
                meter("Микрофон", level: levels.mic)
                if includeSystem { meter("Звук Mac", level: levels.mac) }
            }
        }
    }

    private func meter(_ title: LocalizedStringKey, level: Float) -> some View {
        ProgressView(value: Double(level)) { Text(title) }
    }
}
