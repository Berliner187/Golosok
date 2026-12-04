import SwiftUI
import AppKit

/// Модалка «перейти и оплатить» для облачного ИИ Голосок+.
/// Открывает браузер (с токеном — сразу залогиненным), а когда человек
/// возвращается в приложение, сама повторяет запрос через `onRetry`.
struct PaywallSheet: View {
    let reason: PaywallReason
    var stillUnpaid: Bool = false
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var account = AccountStore.shared

    @State private var isOpening = false
    @State private var sentToBrowser = false
    @State private var leftApp = false
    @State private var tokenInput = ""
    @FocusState private var tokenFocused: Bool

    private var needsToken: Bool { reason != .noCredits }

    private var tokenIsEmpty: Bool {
        tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                ZStack {
                    Circle().fill(Color.uiInk.opacity(0.06)).frame(width: 44, height: 44)
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.uiInk)
                }
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.uiMidGray)
                        .frame(width: 28, height: 28)
                        .background(Color.uiSidebar)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color.uiHairline, lineWidth: 1))
                }
                .buttonStyle(TactileButtonStyle())
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(UIStyleFont.display(size: 17, weight: .bold))
                    .foregroundColor(.uiInk)
                Text(message)
                    .font(UIStyleFont.body(size: 13, weight: .regular))
                    .foregroundColor(.uiMidGray)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if stillUnpaid && !sentToBrowser {
                note("Оплата пока не дошла. Если вы уже заплатили, подождите минуту и нажмите «Повторить».",
                     color: .uiWarn)
            }

            if sentToBrowser {
                note("Браузер открыт. Как вернётесь в Голосок, запрос повторится сам.", color: .uiMidGray)
            }

            if needsToken {
                tokenRow
            }

            HStack(spacing: 8) {
                UIPrimaryButton(title: primaryTitle) { openBrowser() }
                    .disabled(isOpening)
                    .opacity(isOpening ? 0.6 : 1)
                UIOutlineButton(title: "Повторить") { retry() }
                Spacer()
            }
        }
        .padding(24)
        .frame(width: 460)
        .background(Color.uiPaper)
        .onAppear {
            // 401: обновим статус аккаунта в Настройках, чтобы там тоже было видно
            if reason == .unauthorized { account.verify() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if sentToBrowser { leftApp = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard sentToBrowser, leftApp else { return }
            sentToBrowser = false
            leftApp = false
            // Без токена повторять нечего: человек ещё не вставил его из кабинета
            guard !account.token.isEmpty else { return }
            account.verify()
            retry()
        }
    }

    // MARK: - Части

    private var tokenRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Токен из кабинета на golosok.space")
                .font(UIStyleFont.body(size: 11, weight: .semibold))
                .foregroundColor(.uiMidGray)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    SecureField("gls_…", text: $tokenInput)
                        .textFieldStyle(.plain)
                        .font(UIStyleFont.body(size: 13, weight: .regular))
                        .foregroundColor(.uiInk)
                        .focused($tokenFocused)
                        .onSubmit { saveToken() }
                    Button {
                        if let s = NSPasteboard.general.string(forType: .string) {
                            tokenInput = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 12))
                            .foregroundColor(.uiMidGray)
                    }
                    .buttonStyle(.plain)
                    .help("Вставить из буфера")
                }
                .padding(10)
                .background(Color.uiCanvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(tokenFocused ? Color.uiInk.opacity(0.5) : Color.uiHairline, lineWidth: 1)
                )

                UIOutlineButton(title: "Подключить") { saveToken() }
                    .disabled(tokenIsEmpty)
                    .opacity(tokenIsEmpty ? 0.45 : 1)
            }
        }
    }

    private func note(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(UIStyleFont.body(size: 12, weight: .medium))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.uiSidebar)
            .cornerRadius(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.uiHairline, lineWidth: 1))
    }

    // MARK: - Тексты

    private var icon: String {
        switch reason {
        case .noAccount: return "person.crop.circle.badge.plus"
        case .unauthorized: return "key.slash"
        case .noCredits: return "sparkles"
        }
    }

    private var title: LocalizedStringKey {
        switch reason {
        case .noAccount: return "Нужен аккаунт Голоска"
        case .unauthorized: return "Токен не подошёл"
        case .noCredits: return "ИИ-запросы закончились"
        }
    }

    private var message: LocalizedStringKey {
        switch reason {
        case .noAccount:
            return "Облачные модели работают по пакету ИИ-запросов, его покупают на golosok.space. Войдите или зарегистрируйтесь, пополните баланс и вставьте сюда токен из кабинета."
        case .unauthorized:
            return "Сервер его не принял. Скорее всего, токен перевыпустили в кабинете: вставьте новый или войдите на сайте заново."
        case .noCredits:
            return "Пополните баланс на сайте. Браузер откроется уже с выполненным входом, а когда вернётесь сюда, запрос повторится сам."
        }
    }

    private var primaryTitle: LocalizedStringKey {
        if isOpening { return "Открываю браузер…" }
        switch reason {
        case .noAccount: return "Войти и пополнить"
        case .unauthorized: return "Войти на сайте"
        case .noCredits: return "Пополнить в браузере"
        }
    }

    // MARK: - Действия

    private func openBrowser() {
        guard !isOpening else { return }
        isOpening = true
        leftApp = false
        account.openPaymentInBrowser {
            isOpening = false
            sentToBrowser = true
        }
    }

    private func saveToken() {
        guard !tokenIsEmpty else { return }
        account.save(token: tokenInput)
        tokenInput = ""
        retry()
    }

    private func retry() {
        dismiss()
        onRetry()
    }
}
