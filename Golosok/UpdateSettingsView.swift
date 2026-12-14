import SwiftUI
import GolosokUpdates

struct UpdateCommand: View {
    let updates: UpdateCoordinator

    var body: some View {
        Button {
            updates.check()
        } label: {
            if let version = updates.availableVersion {
                Text("Доступна \(version)")
            } else {
                Text("Проверить обновления…")
            }
        }
        .disabled(!updates.canCheck || updates.policy.waiting)
    }
}

struct UpdateSettingsView: View {
    @Environment(UpdateCoordinator.self) private var updates

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Версия \(updates.version) (сборка \(updates.build))")
                        .font(UIStyleFont.body(size: 13, weight: .medium))
                    if let date = updates.lastCheck {
                        Text("Последняя проверка: \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(UIStyleFont.body(size: 11, weight: .regular))
                            .foregroundStyle(Color.uiMidGray)
                    }
                }
                Spacer()
                UIOutlineButton(title: "Проверить обновления…") { updates.check() }
                    .disabled(!updates.canCheck || updates.policy.waiting)
                    .opacity(updates.canCheck && !updates.policy.waiting ? 1 : 0.5)
            }
            if let error = updates.startupError {
                Text(error).foregroundStyle(Color.uiEmber)
            } else if updates.policy.waiting {
                Text("Голосок перезапустится, когда закончит работу.")
            } else if !updates.isRunning {
                Text("В этой сборке обновления отключены.")
            }

            if updates.isRunning {
                Toggle("Проверять обновления автоматически", isOn: Binding(
                    get: { updates.automaticChecks }, set: updates.setAutomaticChecks
                ))
                Toggle("Загружать обновления и устанавливать при выходе", isOn: Binding(
                    get: { updates.automaticChecks && updates.automaticDownloads },
                    set: updates.setAutomaticDownloads
                ))
                .disabled(!updates.automaticChecks)
            }
        }
        .toggleStyle(.switch)
        .font(UIStyleFont.body(size: 13, weight: .regular))
        .foregroundStyle(Color.uiInk)
    }
}
