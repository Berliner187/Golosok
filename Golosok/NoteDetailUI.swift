import SwiftUI
import AppKit

struct SpeakerTranscriptView: View {
    let session: TranscriptSession
    let highlightedWordIndex: Int?
    let writable: Bool
    let onSeek: (Double) -> Void
    @FocusState private var focused: UUID?
    @State private var hovered: UUID?
    @State private var renameTarget: TranscriptTurn?
    @State private var name = ""

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            if let document = session.document {
                Text(document.linkedText == nil ? "Исправления изменят только стенограмму" : "Реплики из исходной расшифровки")
                    .font(.footnote)
                    .foregroundStyle(Color.uiMidGray)
                ForEach(Array(document.turns.enumerated()), id: \.element.id) { position, turn in
                    row(turn, position: position, document: document)
                }
            }
        }
        .onChange(of: session.focusID) { _, id in if session.editingID == nil { focused = id } }
        .onChange(of: session.editingID) { old, id in if id == nil { focused = old } }
        .alert("Переименовать участника", isPresented: Binding(
            get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }
        ), presenting: renameTarget) { turn in
            TextField("Имя", text: $name)
            Button("Отмена", role: .cancel) {}
            Button("Готово") {
                if let number = turn.speaker {
                    Task { await session.rename(turn.id, speaker: number, name: name) }
                }
            }
        }
    }

    private func row(_ turn: TranscriptTurn, position: Int, document: TranscriptDocument) -> some View {
        let label = document.name(turn.speaker)
        let previous = position > 0 ? document.turns[position - 1] : nil
        let next = position + 1 < document.turns.count ? document.turns[position + 1] : nil
        let active = hovered == turn.id || focused == turn.id
        return HStack(alignment: .top, spacing: 12) {
            speakerMarker(for: turn.speaker)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(label).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if writable && active && session.editingID != turn.id {
                        Button { Task { await session.begin(turn.id) } } label: {
                            Image(systemName: "pencil")
                        }.help("Исправить текст").accessibilityLabel("Исправить текст")
                    }
                    Spacer(minLength: 4)
                    if writable {
                        Menu { turnMenu(turn, previous: previous, next: next, document: document) } label: {
                            Image(systemName: "ellipsis").frame(width: 24, height: 24)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("Править реплику")
                        .accessibilityLabel("Править реплику · \(label) · \(timeLabel(turn.start))")
                    }
                    playbackButton(at: turn.start)
                }
                if session.editingID == turn.id {
                    TranscriptField(session: session, previous: previous?.id, next: next?.id)
                } else {
                    Text(highlightedText(for: turn.indices, words: document.timings.words))
                        .font(.system(size: NoteTypography.fontSize))
                        .foregroundStyle(Color.uiInk)
                        .lineSpacing(4).textSelection(.enabled)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if turn.speaker?.isMultiple(of: 2) == true {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.uiInk.opacity(0.045))
            }
        }
        .overlay(alignment: .topLeading) {
            if writable, active, let previous, previous.track == turn.track,
               previous.speaker != nil || turn.speaker != nil {
                joinButton(previous, turn, document: document)
                    .buttonStyle(.bordered).controlSize(.mini).offset(x: 10, y: -10)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = turn.id } else if hovered == turn.id { hovered = nil }
        }
        .focusable(writable && session.editingID != turn.id)
        .focused($focused, equals: turn.id)
        .onKeyPress(.return) {
            guard writable, focused == turn.id else { return .ignored }
            Task { await session.begin(turn.id) }
            return .handled
        }
        .contextMenu {
            Button("Скопировать как диалог") { session.copyDialogue() }
            if writable { turnMenu(turn, previous: previous, next: next, document: document) }
        }
    }

    @ViewBuilder
    private func joinButton(_ upper: TranscriptTurn, _ lower: TranscriptTurn, document: TranscriptDocument) -> some View {
        if upper.speaker != lower.speaker, upper.speaker != nil, lower.speaker != nil {
            Menu {
                mergeOption(lower, target: upper, previous: true, document: document)
                mergeOption(upper, target: lower, previous: false, document: document)
            } label: { Image(systemName: "link") }
            .fixedSize().help("Объединить реплики").accessibilityLabel("Объединить реплики")
        } else {
            let target = upper.speaker == nil ? lower : upper
            let source = upper.speaker == nil ? upper : lower
            let hint = upper.speaker == nil ? String(localized: "Объединить со следующей") : String(localized: "Объединить с предыдущей")
            Button { Task { await session.merge(source.id, into: target.id) } } label: {
                Image(systemName: "link")
            }
            .help("\(hint) · \(document.name(target.speaker))")
            .accessibilityLabel("\(hint) · \(document.name(target.speaker))")
        }
    }

    @ViewBuilder
    private func mergeOption(_ turn: TranscriptTurn, target: TranscriptTurn, previous: Bool, document: TranscriptDocument) -> some View {
        let title = previous ? String(localized: "С предыдущей") : String(localized: "Со следующей")
        if target.track != turn.track {
            Button("\(title) · другая дорожка") {}.disabled(true)
        } else if target.speaker != nil {
            Button("\(title) · \(document.name(target.speaker)) · \(String(target.text.prefix(28)))") {
                Task { await session.merge(turn.id, into: target.id) }
            }
        } else if turn.speaker == nil {
            Button("\(title) · сначала назначьте участника") {}.disabled(true)
        }
    }

    @ViewBuilder
    private func turnMenu(_ turn: TranscriptTurn, previous: TranscriptTurn?, next: TranscriptTurn?, document: TranscriptDocument) -> some View {
        Button("Исправить текст") { Task { await session.begin(turn.id) } }
        if let previous { mergeOption(turn, target: previous, previous: true, document: document) }
        if let next { mergeOption(turn, target: next, previous: false, document: document) }
        Divider()
        if let speaker = turn.speaker {
            Button("Переименовать участника…") {
                name = document.timings.speakerNames?[speaker] ?? ""
                renameTarget = turn
            }
        }
        Menu("Назначить участника") {
            ForEach(Array(Set(document.turns.compactMap(\.speaker))).sorted(), id: \.self) { number in
                Button(document.name(number)) { Task { await session.assign(turn.id, to: number) } }
                    .disabled(turn.speaker == number)
            }
            Button("Новый участник") {
                let number = (document.turns.compactMap(\.speaker).max() ?? 0) + 1
                Task { await session.assign(turn.id, to: number) }
            }
        }
    }

    private func highlightedText(for indices: [Int], words: [TimedWord]) -> AttributedString {
        var result = AttributedString()
        for (position, index) in indices.enumerated() {
            var word = AttributedString((position == 0 ? "" : " ") + words[index].text)
            if index == highlightedWordIndex { word.backgroundColor = Color.uiInk.opacity(0.18) }
            result += word
        }
        return result
    }

    @ViewBuilder
    private func speakerMarker(for number: Int?) -> some View {
        if let number {
            Text("\(number)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(number == 1 ? Color.uiPaper : Color.uiInk)
                .frame(width: 28, height: 28)
                .background(Circle().fill(number == 1 ? Color.uiInk : Color.uiInk.opacity(0.10)))
                .overlay(Circle().strokeBorder(number == 1 ? Color.clear : Color.uiHairline, lineWidth: 1))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "questionmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.uiMidGray)
                .frame(width: 28, height: 28)
                .overlay(Circle().strokeBorder(Color.uiHairline, lineWidth: 1))
                .accessibilityHidden(true)
        }
    }

    private func playbackButton(at seconds: Double) -> some View {
        let timestamp = timeLabel(seconds)
        return Button {
            onSeek(seconds)
        } label: {
            Label {
                Text(verbatim: timestamp).monospacedDigit()
            } icon: {
                Image(systemName: "play.fill")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help("Воспроизвести с этого места")
        .accessibilityLabel("Воспроизвести с \(timestamp)")
    }

    private func timeLabel(_ seconds: Double) -> String {
        let second = Int(max(0, seconds))
        if second >= 3600 {
            return String(format: "%d:%02d:%02d", second / 3600, second / 60 % 60, second % 60)
        }
        return String(format: "%02d:%02d", second / 60, second % 60)
    }
}

// MARK: - Типографика текста заметки

/// Единые параметры чтения: комфортная длина строки, воздух между строками и абзацами.
enum NoteTypography {
    static let fontSize: CGFloat = 16
    static let maxReadingWidth: CGFloat = 760

    static var font: NSFont { .systemFont(ofSize: fontSize, weight: .regular) }

    static var paragraphStyle: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 6
        p.paragraphSpacing = 10
        return p
    }
}

// MARK: - Кнопки-иконки действий

/// Круглая иконка 34 pt для второстепенных действий (Редактировать, Экспорт, Удалить).
/// Подпись — во всплывающей подсказке. Нужна и как «лицо» для UIDropdownMenu.
struct NoteIconLabel: View {
    let icon: String
    var tint: Color = .uiInk
    var hoverTint: Color? = nil
    @State private var hover = false

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(hover ? (hoverTint ?? tint) : tint)
            .frame(width: 34, height: 34)
            .background(Circle().fill(hover ? (hoverTint ?? Color.uiInk).opacity(0.08) : Color.clear))
            .overlay(Circle().stroke(hover ? (hoverTint ?? Color.uiHairline).opacity(hoverTint == nil ? 1 : 0.35) : Color.uiHairline,
                                     lineWidth: 1))
            .contentShape(Circle())
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
    }
}

struct NoteIconButton: View {
    let icon: String
    let help: LocalizedStringKey
    var tint: Color = .uiInk
    var hoverTint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            NoteIconLabel(icon: icon, tint: tint, hoverTint: hoverTint)
        }
        .buttonStyle(TactileButtonStyle())
        .help(help)
    }
}

// MARK: - Метаданные

/// Вместо четырёх цветных плашек — одна тихая строка. Скорость и время чтения остались в подсказке.
struct NoteMetaLine: View {
    let parts: [String]
    let tooltip: String

    var body: some View {
        Text(parts.joined(separator: "  ·  "))
            .font(UIStyleFont.body(size: 12, weight: .regular))
            .foregroundColor(.uiMidGray)
            .monospacedDigit()
            .help(tooltip)
    }
}

struct NoteSearchHint: View {
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                Text(LocalizedStringKey("Поиск")).font(UIStyleFont.body(size: 12, weight: .regular))
                Text("⌘F")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.uiHairline, lineWidth: 1))
            }
            .foregroundColor(hover ? .uiInk : .uiMidGray)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
        .help(String(localized: "Поиск по стенограмме (⌘F)"))
    }
}

struct NoteListenButton: View {
    let isPlaying: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.system(size: 9, weight: .bold))
                Text(isPlaying ? LocalizedStringKey("Пауза") : LocalizedStringKey("Слушать голос"))
                    .font(UIStyleFont.body(size: 12, weight: .medium))
            }
            .foregroundColor(.uiInk)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(Color.uiSidebar))
            .overlay(Capsule().stroke(Color.uiHairline, lineWidth: 1))
        }
        .buttonStyle(TactileButtonStyle())
    }
}

// MARK: - Плеер

/// Монохромный плеер: ink-кнопка вместо синей, тонкий трек, время моноширинным — всё в одной капсуле.
struct NotePlayerBar: View {
    let isPlaying: Bool
    @Binding var playhead: Double
    let duration: Double
    let playheadText: String
    let durationText: String
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Color.dynamic(light: "#ffffff", dark: "#000000"))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.uiInk))
            }
            .buttonStyle(TactileButtonStyle())

            Text(playheadText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(.uiMidGray)

            UISeekSlider(value: $playhead, range: 0...max(duration, 0.01))

            Text(durationText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(.uiMidGray)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.uiSidebar))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.uiHairline, lineWidth: 1))
    }
}
