import SwiftUI
import AppKit

struct SpeakerTranscriptView: View {
    @State private var editingStart: Int?
    @State private var draftText = ""
    let words: [TimedWord]
    let names: [Int: String]
    var onRename: ((Int) -> Void)?
    var onEditTurn: (([Int], String) -> Void)?
    var onAssignSpeaker: (([Int], Int) -> Void)?
    var onMergeTurn: (([Int], [Int]) -> Void)?
    var highlightedWordIndex: Int?
    let onSeek: (Double) -> Void

    private var turns: [[Int]] {
        FileDiarization.turnWordIndices(in: words)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            Text("Реплики из исходной расшифровки")
                .font(.footnote)
                .foregroundStyle(Color.uiMidGray)
                .padding(.bottom, 8)
            ForEach(Array(turns.enumerated()), id: \.offset) { position, indices in
                if let firstIndex = indices.first {
                    let first = words[firstIndex]
                    HStack(alignment: .top, spacing: 12) {
                        speakerMarker(for: first.speaker)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                speakerName(for: first.speaker)
                                Spacer(minLength: 8)
                                turnMenu(indices: indices, position: position)
                                playbackButton(at: first.start)
                            }
                            if editingStart == firstIndex {
                                TextEditor(text: $draftText)
                                    .font(.system(size: NoteTypography.fontSize))
                                    .foregroundStyle(Color.uiInk)
                                    .frame(height: max(90, CGFloat(draftText.count / 45 + 2) * 26))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.uiHairline))
                                HStack {
                                    Button("Отмена") { editingStart = nil }
                                    Button("Сохранить") {
                                        onEditTurn?(indices, draftText)
                                        editingStart = nil
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(Color.uiInk)
                                }
                            } else {
                                Text(highlightedText(for: indices))
                                    .font(.system(size: NoteTypography.fontSize))
                                    .foregroundStyle(Color.uiInk)
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        if first.speaker?.isMultiple(of: 2) == true {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.uiInk.opacity(0.045))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func turnMenu(indices: [Int], position: Int) -> some View {
        if onEditTurn != nil || onAssignSpeaker != nil {
            Menu {
                if onEditTurn != nil {
                    Button("Исправить текст…") {
                        draftText = indices.map { words[$0].text }.joined(separator: " ")
                        editingStart = indices.first
                    }
                }
                if let onAssignSpeaker {
                    let previous = position > 0 ? turns[position - 1] : nil
                    let next = position + 1 < turns.count ? turns[position + 1] : nil
                    if let previous, let first = previous.first, words[first].speaker != nil,
                       words[first].track == words[indices[0]].track, let onMergeTurn {
                        Button("Склеить с предыдущей") { onMergeTurn(indices, previous) }
                    }
                    if let next, let first = next.first, words[first].speaker != nil,
                       words[first].track == words[indices[0]].track, let onMergeTurn {
                        Button("Склеить со следующей") { onMergeTurn(indices, next) }
                    }
                    Divider()
                    ForEach(Array(Set(words.compactMap(\.speaker))).sorted(), id: \.self) { speaker in
                        Button(names[speaker] ?? String(localized: "Участник \(speaker)")) {
                            onAssignSpeaker(indices, speaker)
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Править реплику")
            .accessibilityLabel("Править реплику")
        }
    }

    private func highlightedText(for indices: [Int]) -> AttributedString {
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

    @ViewBuilder
    private func speakerName(for number: Int?) -> some View {
        if let number {
            let name = names[number] ?? String(localized: "Участник \(number)")
            HStack(spacing: 6) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.uiInk)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let onRename {
                    Button {
                        onRename(number)
                    } label: {
                        Label("Переименовать", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Переименовать участника")
                    .accessibilityLabel("Переименовать участника \(name)")
                }
            }
        } else {
            Text("Участник не определён")
                .font(.subheadline)
                .foregroundStyle(Color.uiMidGray)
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
