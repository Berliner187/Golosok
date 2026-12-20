import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum MainTab { case history, dashboard, settings }

struct NoteSelection: Equatable {
    let noteID: UUID
    let range: NSRange
    let screenRect: CGRect
    let fullText: String
    let selectedText: String

    static func == (lhs: NoteSelection, rhs: NoteSelection) -> Bool {
        lhs.noteID == rhs.noteID
            && NSEqualRanges(lhs.range, rhs.range)
            && lhs.screenRect == rhs.screenRect
            && lhs.selectedText == rhs.selectedText
            && lhs.fullText == rhs.fullText
    }
}

struct DateFormattingHelper {
    private static let inputFormatter: DateFormatter = { let df = DateFormatter(); df.dateFormat = "dd.MM.yyyy"; return df }()
    private static let outputFormatter: DateFormatter = { let df = DateFormatter(); df.locale = Locale.current; df.dateFormat = "d MMMM yyyy"; return df }()
    static func formatRussianDate(_ dateStr: String) -> (date: String, time: String) {
        let parts = dateStr.components(separatedBy: ", ")
        let datePart = parts.first ?? dateStr; let timePart = parts.count > 1 ? parts[1] : ""
        if let dateObj = inputFormatter.date(from: datePart) { return (outputFormatter.string(from: dateObj), timePart) }
        return (datePart, timePart)
    }
}

enum TranscriptSearch {
    static func matchedWordIndices(in words: [TimedWord], query: String) -> [Int] {
        guard !query.isEmpty else { return [] }
        let normalizedQuery = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
        return words.enumerated().compactMap { (i, w) in
            w.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU")).contains(normalizedQuery) ? i : nil
        }
    }

    static func matchedRanges(in text: String, query: String) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let nsText = text as NSString
        var ranges: [NSRange] = []
        var start = 0
        while start < nsText.length {
            let r = nsText.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: start, length: nsText.length - start))
            if r.location == NSNotFound { break }
            ranges.append(r)
            start = r.location + max(r.length, 1)
        }
        return ranges
    }
}

struct NativeTextView: NSViewRepresentable {
    let text: String
    var searchRanges: [NSRange] = []
    var currentMatchPosition: Int = -1
    var onSelectionChange: ((NSRange, CGRect?) -> Void)? = nil
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false; textView.isSelectable = true; textView.drawsBackground = false
        textView.font = NoteTypography.font; textView.textColor = NSColor(Color.uiInk)
        textView.defaultParagraphStyle = NoteTypography.paragraphStyle
        textView.textContainerInset = NSSize(width: 0, height: 12)
        textView.unregisterDraggedTypes()
        textView.delegate = context.coordinator
        context.coordinator.onSelectionChange = onSelectionChange
        return scrollView
    }
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        let storage = textView.textStorage

        let textChanged = textView.string != text
        if textChanged {
            textView.string = text
            textView.textColor = NSColor(Color.uiInk)
            textView.textStorage?.addAttribute(.paragraphStyle, value: NoteTypography.paragraphStyle,
                                               range: NSRange(location: 0, length: (text as NSString).length))
            coordinator.appliedSearchRanges.removeAll()
            coordinator.lastSearchRanges = []
            coordinator.lastMatchPosition = -1
        }
        coordinator.onSelectionChange = onSelectionChange

        let needsReapply = textChanged
            || coordinator.lastSearchRanges != searchRanges
            || coordinator.lastMatchPosition != currentMatchPosition
        guard needsReapply else { return }

        for range in coordinator.appliedSearchRanges where range.location != NSNotFound {
            storage?.removeAttribute(.backgroundColor, range: range)
        }
        coordinator.appliedSearchRanges.removeAll()

        for (pos, range) in searchRanges.enumerated() where range.location != NSNotFound {
            let color: NSColor = (pos == currentMatchPosition) ? .searchCurrentMatch : .searchMatch
            storage?.addAttribute(.backgroundColor, value: color, range: range)
            coordinator.appliedSearchRanges.append(range)
        }
        coordinator.lastSearchRanges = searchRanges
        coordinator.lastMatchPosition = currentMatchPosition

        if !searchRanges.isEmpty, currentMatchPosition >= 0, currentMatchPosition < searchRanges.count {
            let range = searchRanges[currentMatchPosition]
            if range.location != NSNotFound {
                textView.scrollRangeToVisible(range)
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onSelectionChange: ((NSRange, CGRect?) -> Void)?
        var appliedSearchRanges: [NSRange] = []
        var lastSearchRanges: [NSRange] = []
        var lastMatchPosition: Int = -1

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let range = tv.selectedRange()
            guard let cb = onSelectionChange else { return }
            if range.location == NSNotFound || range.length == 0 {
                cb(NSRange(location: NSNotFound, length: 0), nil)
                return
            }
            cb(range, Self.selectionScreenRect(in: tv, range: range))
        }

        static func selectionScreenRect(in tv: NSTextView, range: NSRange) -> CGRect? {
            let layoutManager = tv.layoutManager
            let textContainer = tv.textContainer
            guard let lm = layoutManager, let tc = textContainer else { return nil }
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            if glyphRange.length == 0 { return nil }
            let rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let origin = tv.textContainerOrigin
            let rectInView = NSRect(x: rect.origin.x + origin.x,
                                    y: rect.origin.y + origin.y,
                                    width: rect.size.width,
                                    height: rect.size.height)
            let rectInWindow = tv.convert(rectInView, to: nil)
            guard let window = tv.window else { return rectInWindow }
            return window.convertToScreen(rectInWindow)
        }
    }
}

struct SyncedPlayerView: View {
    let text: String
    let words: [TimedWord]
    let audioDuration: Double
    let itemID: UUID
    @ObservedObject var audioCapture = AudioCapture.shared
    var searchMatchWordIndices: [Int] = []
    var currentMatchPosition: Int = -1
    var onSelectionChange: ((NSRange, CGRect?) -> Void)? = nil
    var transcript: TranscriptSession?
    var writable = true

    private var isPlaying: Bool {
        audioCapture.playingItemId == itemID && audioCapture.isPlayerPlaying
    }

    private var playhead: Double {
        audioCapture.playingItemId == itemID ? audioCapture.playheadTime : 0
    }

    private var currentWordIndex: Int? {
        guard audioCapture.playingItemId == itemID else { return nil }
        let t = audioCapture.playheadTime
        guard !words.isEmpty else { return nil }
        var lo = 0, hi = words.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if t >= words[mid].start && t < words[mid].end { return mid }
            if t < words[mid].start { hi = mid - 1 } else { lo = mid + 1 }
        }
        if t >= words[words.count - 1].end { return words.count - 1 }
        return lo > 0 ? lo - 1 : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            NotePlayerBar(
                isPlaying: isPlaying,
                playhead: Binding(
                    get: { playhead },
                    set: { audioCapture.seekSynced(to: $0, for: itemID) }
                ),
                duration: audioDuration,
                playheadText: formatTime(playhead),
                durationText: formatTime(audioDuration),
                onToggle: { audioCapture.toggleSyncedPlayback(for: itemID) }
            )

            if let transcript {
                ScrollViewReader { scroll in
                    ScrollView {
                        SpeakerTranscriptView(session: transcript, highlightedWordIndex: currentWordIndex, writable: writable) { time in
                            if audioCapture.playingItemId != itemID {
                                audioCapture.toggleSyncedPlayback(for: itemID)
                            }
                            audioCapture.seekSynced(to: time, for: itemID)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: transcript.focusID, initial: true) { _, id in
                        if let id { scroll.scrollTo(id) }
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                SyncedTextView(text: text, words: words, currentWordIndex: currentWordIndex,
                               searchMatchWordIndices: searchMatchWordIndices,
                               currentMatchPosition: currentMatchPosition,
                               onSelectionChange: onSelectionChange) { time in
                    audioCapture.seekSynced(to: time, for: itemID)
                }
            }
        }
        .frame(maxWidth: NoteTypography.maxReadingWidth, alignment: .leading)
        .frame(maxHeight: transcript != nil ? .infinity : nil, alignment: .top)
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

struct SyncedTextView: NSViewRepresentable {
    let text: String
    let words: [TimedWord]
    let currentWordIndex: Int?
    var searchMatchWordIndices: [Int] = []
    var currentMatchPosition: Int = -1
    var onSelectionChange: ((NSRange, CGRect?) -> Void)? = nil
    let onSeek: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSeek: onSeek) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.font = NoteTypography.font
        textView.textColor = NSColor(Color.uiInk)
        textView.defaultParagraphStyle = NoteTypography.paragraphStyle
        textView.textContainerInset = NSSize(width: 0, height: 12)
        textView.linkTextAttributes = [
            .foregroundColor: NSColor(Color.uiInk),
            .underlineStyle: 0,
            .cursor: NSCursor.pointingHand
        ]
        textView.delegate = context.coordinator
        textView.unregisterDraggedTypes()
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.onSeek = onSeek
        coordinator.onSelectionChange = onSelectionChange

        let textChanged = coordinator.cachedText != text || coordinator.cachedWords != words
        if textChanged {
            coordinator.cachedText = text
            coordinator.cachedWords = words
            coordinator.cachedRanges = coordinator.wordRanges(text: text, words: words)
            coordinator.highlightedIndex = nil
            coordinator.lastScrolledIndex = nil
            coordinator.yellowedWordIndices.removeAll()

            let attributed = NSMutableAttributedString(string: text, attributes: [
                .font: NoteTypography.font,
                .foregroundColor: NSColor(Color.uiInk),
                .paragraphStyle: NoteTypography.paragraphStyle
            ])
            for (i, range) in coordinator.cachedRanges.enumerated() where i < words.count && range.location != NSNotFound {
                let url = URL(string: "golosok://seek/\(words[i].start)")
                attributed.addAttribute(.link, value: url as Any, range: range)
                attributed.addAttribute(.underlineStyle, value: 0, range: range)
            }
            textView.textStorage?.setAttributedString(attributed)
        }

        let searchChanged = textChanged || coordinator.searchMatchWordIndices != searchMatchWordIndices
        let matchPosChanged = coordinator.currentMatchPosition != currentMatchPosition

        if searchChanged {
            coordinator.searchMatchWordIndices = searchMatchWordIndices
            coordinator.searchMatchSet = Set(searchMatchWordIndices)
            coordinator.searchMatchPositionMap = Dictionary(searchMatchWordIndices.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        }
        coordinator.currentMatchPosition = currentMatchPosition

        let needsSearchRefresh = searchChanged || (matchPosChanged && !searchMatchWordIndices.isEmpty)
        if needsSearchRefresh {
            coordinator.applySearchHighlights(in: textView)
            if searchChanged && searchMatchWordIndices.isEmpty {
                coordinator.lastScrolledIndex = nil
            }
        }

        coordinator.applyHighlight(in: textView, currentWordIndex: currentWordIndex)

        let isSearchActive = !searchMatchWordIndices.isEmpty
        if !isSearchActive, let index = currentWordIndex, index != coordinator.lastScrolledIndex, index < coordinator.cachedRanges.count {
            let range = coordinator.cachedRanges[index]
            if range.location != NSNotFound {
                textView.scrollRangeToVisible(range)
                coordinator.lastScrolledIndex = index
            }
        }

        if isSearchActive, !searchMatchWordIndices.isEmpty, currentMatchPosition >= 0, currentMatchPosition < searchMatchWordIndices.count,
           (searchChanged || matchPosChanged) {
            let wordIdx = searchMatchWordIndices[currentMatchPosition]
            if wordIdx < coordinator.cachedRanges.count {
                let range = coordinator.cachedRanges[wordIdx]
                if range.location != NSNotFound {
                    textView.scrollRangeToVisible(range)
                    coordinator.lastScrolledIndex = wordIdx
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onSeek: (Double) -> Void
        var onSelectionChange: ((NSRange, CGRect?) -> Void)?
        var cachedText: String?
        var cachedWords: [TimedWord]?
        var cachedRanges: [NSRange] = []
        var highlightedIndex: Int?
        var lastScrolledIndex: Int?
        var searchMatchWordIndices: [Int] = []
        var searchMatchSet: Set<Int> = []
        var searchMatchPositionMap: [Int: Int] = [:]
        var currentMatchPosition: Int = -1
        var yellowedWordIndices: Set<Int> = []

        init(onSeek: @escaping (Double) -> Void) { self.onSeek = onSeek }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, let cb = onSelectionChange else { return }
            let range = tv.selectedRange()
            if range.location == NSNotFound || range.length == 0 {
                cb(NSRange(location: NSNotFound, length: 0), nil)
                return
            }
            cb(range, NativeTextView.Coordinator.selectionScreenRect(in: tv, range: range))
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == "golosok",
                  let time = Double(url.lastPathComponent) else { return false }
            onSeek(time)
            return true
        }

        func applyHighlight(in textView: NSTextView, currentWordIndex: Int?) {
            let storage = textView.textStorage
            if let prev = highlightedIndex, prev != currentWordIndex, prev < cachedRanges.count {
                let range = cachedRanges[prev]
                if range.location != NSNotFound {
                    storage?.removeAttribute(.backgroundColor, range: range)
                    if searchMatchSet.contains(prev) {
                        let color: NSColor = (searchMatchPositionMap[prev] == currentMatchPosition) ? .searchCurrentMatch : .searchMatch
                        storage?.addAttribute(.backgroundColor, value: color, range: range)
                        yellowedWordIndices.insert(prev)
                    }
                }
            }
            highlightedIndex = currentWordIndex
            if let index = currentWordIndex, index < cachedRanges.count {
                let range = cachedRanges[index]
                if range.location != NSNotFound {
                    storage?.addAttribute(.backgroundColor, value: NSColor.transcriptHighlight, range: range)
                    yellowedWordIndices.remove(index)
                }
            }
        }

        func applySearchHighlights(in textView: NSTextView) {
            let storage = textView.textStorage
            for wordIdx in yellowedWordIndices {
                guard wordIdx < cachedRanges.count else { continue }
                let range = cachedRanges[wordIdx]
                if range.location != NSNotFound {
                    storage?.removeAttribute(.backgroundColor, range: range)
                }
            }
            yellowedWordIndices.removeAll()
            for (pos, wordIdx) in searchMatchWordIndices.enumerated() {
                guard wordIdx < cachedRanges.count else { continue }
                let range = cachedRanges[wordIdx]
                guard range.location != NSNotFound else { continue }
                if wordIdx == highlightedIndex { continue }
                let color: NSColor = (pos == currentMatchPosition) ? .searchCurrentMatch : .searchMatch
                storage?.addAttribute(.backgroundColor, value: color, range: range)
                yellowedWordIndices.insert(wordIdx)
            }
        }

        func wordRanges(text: String, words: [TimedWord]) -> [NSRange] {
            guard !words.isEmpty, !text.isEmpty else { return [] }
            let nsText = text as NSString
            let length = nsText.length

            func isWhitespace(_ c: unichar) -> Bool {
                CharacterSet.whitespacesAndNewlines.contains(UnicodeScalar(c) ?? " ")
            }
            func normalized(_ s: String) -> String {
                s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
                    .filter { $0.isLetter || $0.isNumber }
                    .lowercased()
            }

            var tokens: [NSRange] = []
            var scan = 0
            while scan < length {
                if isWhitespace(nsText.character(at: scan)) { scan += 1; continue }
                let start = scan
                while scan < length && !isWhitespace(nsText.character(at: scan)) { scan += 1 }
                tokens.append(NSRange(location: start, length: scan - start))
            }
            guard !tokens.isEmpty else { return [] }

            let n = words.count
            let m = tokens.count

            // Fast path: exact positional alignment.
            var pos = 0
            var strict = true
            for w in words {
                let word = w.text
                while pos < length && isWhitespace(nsText.character(at: pos)) { pos += 1 }
                guard pos < length else { strict = false; break }
                let found = nsText.range(of: word, options: .anchored, range: NSRange(location: pos, length: length - pos))
                if found.location != pos { strict = false; break }
                pos += found.length
            }
            if strict {
                var ranges: [NSRange] = []
                pos = 0
                for w in words {
                    while pos < length && isWhitespace(nsText.character(at: pos)) { pos += 1 }
                    let word = w.text as NSString
                    ranges.append(NSRange(location: pos, length: word.length))
                    pos += word.length
                }
                return ranges
            }

            // Robust path: longest-common-subsequence alignment on normalized tokens.
            let maxCells = 5_000_000
            if n * m <= maxCells {
                let textNorm = tokens.map { normalized(nsText.substring(with: $0)) }
                let wordNorm = words.map { normalized($0.text) }
                var dp = [[Int16]](repeating: [Int16](repeating: 0, count: m + 1), count: n + 1)
                var back = [[Int8]](repeating: [Int8](repeating: 0, count: m + 1), count: n + 1)
                for a in stride(from: n - 1, through: 0, by: -1) {
                    for b in stride(from: m - 1, through: 0, by: -1) {
                        let wn = wordNorm[a]
                        if !wn.isEmpty && wn == textNorm[b] {
                            dp[a][b] = dp[a + 1][b + 1] + 1
                            back[a][b] = 1
                        } else if dp[a + 1][b] >= dp[a][b + 1] {
                            dp[a][b] = dp[a + 1][b]
                            back[a][b] = 2
                        } else {
                            dp[a][b] = dp[a][b + 1]
                            back[a][b] = 3
                        }
                    }
                }
                var ranges = [NSRange](repeating: NSRange(location: NSNotFound, length: 0), count: n)
                var a = 0, b = 0
                while a < n && b < m {
                    if back[a][b] == 1 { ranges[a] = tokens[b]; a += 1; b += 1 }
                    else if back[a][b] == 2 { a += 1 }
                    else { b += 1 }
                }
                return ranges
            }

            // Greedy fallback for very large texts.
            var ranges = [NSRange](repeating: NSRange(location: NSNotFound, length: 0), count: n)
            pos = 0
            for (k, w) in words.enumerated() {
                let word = w.text
                guard !word.isEmpty else { continue }
                while pos < length && isWhitespace(nsText.character(at: pos)) { pos += 1 }
                guard pos < length else { break }
                let rest = NSRange(location: pos, length: length - pos)
                if nsText.range(of: word, options: .anchored, range: rest).location == pos {
                    ranges[k] = NSRange(location: pos, length: (word as NSString).length)
                    pos += (word as NSString).length
                } else if nsText.range(of: word, options: [.anchored, .caseInsensitive, .diacriticInsensitive], range: rest).location == pos {
                    ranges[k] = NSRange(location: pos, length: (word as NSString).length)
                    pos += (word as NSString).length
                }
            }
            return ranges
        }
    }
}

struct ContentView: View {
    @ObservedObject var audioCapture = AudioCapture.shared
    @ObservedObject var permissions = PermissionManager.shared
    @ObservedObject var promptStore = PromptStore.shared
    
    @State private var isSplashFinished = false
    @State private var currentTab: MainTab = .history
    @State private var settingsScrollRequest: SettingsScrollRequest?
    @State private var activeSettingsSection: SettingsSection = .general
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedItemId: UUID?
    @State private var showOnboarding = false
    
    @State private var library = LibraryBrowser()
    @State private var editingTags = false
    @State private var loadedTimings: TimingFilePayload?
    @State private var loadedTimingNoteID: UUID?
    @State private var loadedTimingRevision: Int?
    @State private var timingLoad: Task<Void, Never>?
    @State private var timingsUnavailable = false
    @State private var transcript = TranscriptSession.shared
    @State private var transcriptTransition: Task<Void, Never>?
    @State private var reservedTranscriptID: UUID?
    @State private var showSpeakerTranscript = true
    @State private var isRelabelingNote = false
    @State private var showingMeetingRecorder = false
    
    @State private var showAboutSheet = false
    @State private var isFileDropTargeted = false
    @State private var aiRequest: AIActionRequest?
    @State private var showPromptManager = false
    @State private var showCreatePrompt = false

    @State private var isEditing: Bool = false
    @State private var editableText: String = ""
    @State private var editingItemID: UUID?
    @State private var editSaveWorkItem: DispatchWorkItem?
    @State private var currentSelection: NoteSelection?

    @State private var isSearchBarVisible: Bool = false
    @State private var transcriptSearchText: String = ""
    @State private var currentMatchPosition: Int = 0
    @State private var cachedSyncedMatchIndices: [Int] = []
    @State private var cachedNativeMatchRanges: [NSRange] = []
    @FocusState private var isSearchFieldFocused: Bool

    private var isLoadingTimings: Bool { loadedTimingNoteID != selectedItemId }
    private var selectedTimings: TimingFilePayload? { isLoadingTimings ? nil : loadedTimings }

    private var selectedTimingNote: TranscriptionItem? {
        guard let id = selectedItemId else { return nil }
        return (library.showTrash ? audioCapture.trash : audioCapture.history).first { $0.id == id }
    }
    
    private var usesUITestLibrary: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["GOLOSOK_UI_TEST_LIBRARY"] != nil
        #else
        false
        #endif
    }

    var body: some View {
        ZStack {
            if usesUITestLibrary {
                mainInterface
            } else if !isSplashFinished {
                SplashView(isFinished: $isSplashFinished).transition(.opacity).zIndex(2)
            } else {
                Group {
                    if !permissions.onboardingCompleted { OnboardingView(isPresented: $showOnboarding) }
                    else { mainInterface }
                }
                .transition(.opacity).onAppear { permissions.checkPermissions() }
            }
        }
        .background {
            TranscriptWindowGuard(willClose: {
                guard await transcript.finish() else { return false }
                flushPendingEdits()
                guard await audioCapture.flushHistorySave() else { return false }
                audioCapture.openNoteID = nil
                return true
            }, wantsConfirmation: {
                transcript.hasPendingChanges || transcript.editingID != nil || isEditing
            })
        }
        // Автоматическое открытие заметки
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("AutoSelectNote"))) { notification in
            if audioCapture.autoOpenNoteEnabled, let newId = notification.object as? UUID {
                afterTranscriptSave {
                    currentTab = .history
                    library.showTrash = false
                    selectedItemId = newId
                    audioCapture.markAsRead(id: newId)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showLibraryTrash)) { _ in
            changeSection(true)
        }
        .onAppear {
            if isLoadingTimings && timingLoad == nil { loadSelectedTimings() }
        }
        .onDisappear {
            timingLoad?.cancel()
            timingLoad = nil
            audioCapture.openNoteID = nil
        }
        .onChange(of: selectedItemId, initial: true) {
            updateOpenedNote()
            audioCapture.stopSyncedPlayback()
            if isEditing, let prev = editingItemID, prev != selectedItemId {
                flushPendingEdits()
                isEditing = false
                editingItemID = nil
            }
            if currentSelection != nil { currentSelection = nil }
            AISelectionToolbarPresenter.shared.close()
            loadSelectedTimings()
            showSpeakerTranscript = true
            isSearchBarVisible = false
            transcriptSearchText = ""
            cachedSyncedMatchIndices = []
            cachedNativeMatchRanges = []
            currentMatchPosition = 0
        }
        .onChange(of: currentTab) {
            updateOpenedNote()
            if isEditing {
                flushPendingEdits()
                isEditing = false
                editingItemID = nil
                if let noteID = transcript.noteID, selectedItemId == noteID, let timings = selectedTimings {
                    loadSelectedTimings(using: timings)
                }
            } else if currentTab == .history,
                      let note = selectedTimingNote, loadedTimingNoteID == note.id,
                      loadedTimingRevision != note.revision {
                loadSelectedTimings()
            }
            if currentSelection != nil { currentSelection = nil }
            AISelectionToolbarPresenter.shared.close()
            isSearchBarVisible = false
            transcriptSearchText = ""
            cachedSyncedMatchIndices = []
            cachedNativeMatchRanges = []
            currentMatchPosition = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: .flushNoteEditor)) { _ in flushPendingEdits() }
        .sheet(isPresented: $showAboutSheet) {
            AboutView()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("OpenAboutModal"))) { _ in
            showAboutSheet = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ToggleTranscriptSearch"))) { _ in
            toggleSearchBar()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FindNextInTranscript"))) { _ in
            goToMatch(offset: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FindPreviousInTranscript"))) { _ in
            goToMatch(offset: -1)
        }
        .onChange(of: transcriptSearchText) {
            recomputeSearchMatches()
        }
        .background(
            Button("CloseSearch") { if isSearchBarVisible { closeSearchBar() } }
                .keyboardShortcut(.escape)
                .opacity(0)
                .frame(width: 0, height: 0)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isFileDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
        .overlay {
            if isFileDropTargeted {
                FileDropOverlay()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isFileDropTargeted)
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let fileType = UTType.fileURL.identifier
        let loaders = providers.filter { $0.hasItemConformingToTypeIdentifier(fileType) }
        guard !loaders.isEmpty else { return false }

        Task { @MainActor in
            let urls = await Self.loadDroppedURLs(from: loaders, fileType: fileType)
            if !urls.isEmpty {
                audioCapture.importFiles(urls)
            }
        }
        return true
    }

    private static func loadDroppedURLs(from providers: [NSItemProvider], fileType: String) async -> [URL] {
        await withTaskGroup(of: URL?.self) { group in
            for provider in providers {
                group.addTask {
                    await withCheckedContinuation { continuation in
                        provider.loadItem(forTypeIdentifier: fileType, options: nil) { item, _ in
                            let url = (item as? URL)
                                ?? ((item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                                ?? ((item as? String).flatMap { URL(string: $0) })
                            continuation.resume(returning: url)
                        }
                    }
                }
            }

            var urls: [URL] = []
            urls.reserveCapacity(providers.count)
            for await url in group {
                if let url { urls.append(url) }
            }
            return urls
        }
    }

    var mainInterface: some View {
        HStack(spacing: 0) {
            sidebarView
            Divider().background(Color.uiHairline)
            Group {
                switch currentTab {
                case .history: historyDetailView
                case .dashboard: DashboardView()
                case .settings:
                    SettingsView(scrollRequest: $settingsScrollRequest, activeSection: $activeSettingsSection)
                }
            }
        }.frame(minWidth: 840, minHeight: 520)
        .onChange(of: currentTab) {
            if currentTab != .settings {
                settingsScrollRequest = nil
                activeSettingsSection = .general
            }
        }
    }

    private var sidebarView: some View {
        VStack(alignment: .leading, spacing: 16) {
            sidebarHeader
            VStack(spacing: 4) {
                SidebarTabButton(title: "История", icon: "clock.fill", isActive: currentTab == .history) {
                    afterTranscriptSave { currentTab = .history }
                }
                SidebarTabButton(title: "Борд", icon: "chart.bar.fill", isActive: currentTab == .dashboard) {
                    afterTranscriptSave { currentTab = .dashboard }
                }
                SidebarTabButton(title: "Настройки", icon: "gearshape.fill", isActive: currentTab == .settings) {
                    openSettings()
                }
            }
            .padding(.horizontal, 8)
            Divider().background(Color.uiHairline)
            switch currentTab {
            case .history: historySearchAndList
            case .dashboard: Spacer()
            case .settings: settingsSectionList
            }
            RecordingStatusFooter()
        }.frame(width: 270).background(Color.uiSidebar)
    }

    private var settingsSectionList: some View {
        ScrollView {
            VStack(spacing: 4) {
                ForEach(SettingsSection.allCases, id: \.self) { section in
                    let active = activeSettingsSection == section
                    Button {
                        openSettings(section: section)
                    } label: {
                        Text(section.title)
                            .font(UIStyleFont.body(size: 13, weight: active ? .semibold : .medium))
                            .foregroundColor(.uiInk)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(active ? Color.uiInk.opacity(0.1) : Color.clear, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SettingsSectionButtonStyle(reduceMotion: reduceMotion))
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(.leading, 32)
            .padding(.trailing, 8)
        }
    }

    private struct SettingsSectionButtonStyle: ButtonStyle {
        let reduceMotion: Bool

        @ViewBuilder
        func makeBody(configuration: Configuration) -> some View {
            if reduceMotion {
                configuration.label
                    .opacity(configuration.isPressed ? 0.8 : 1)
                    .transaction { $0.animation = nil }
            } else {
                TactileButtonStyle().makeBody(configuration: configuration)
            }
        }
    }
    
    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            Image("AppLogo").resizable().aspectRatio(contentMode: .fit).frame(width: 22, height: 22).cornerRadius(4)
            VStack(alignment: .leading, spacing: -2) {
                Text("Голосок").font(UIStyleFont.display(size: 16, weight: .bold)).foregroundColor(.uiInk)
                HStack(spacing: 4) {
                    let versionStr = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                    Text(versionStr).font(UIStyleFont.body(size: 10, weight: .medium)).foregroundColor(.uiMidGray)
                }
            }
            Spacer()
        }.padding(.horizontal, 16).padding(.top, 16)
    }
    
    private var historySearchAndList: some View {
        LibrarySidebar(capture: audioCapture, library: library, selected: selectedItemId, create: createNote,
                       select: { id in
            afterTranscriptSave {
                selectedItemId = id
                if !library.showTrash { audioCapture.markAsRead(id: id) }
            }
        }, switchSection: changeSection, remove: requestRemoval, restore: restore)
    }

    private func changeSection(_ trash: Bool) {
        afterTranscriptSave {
            currentTab = .history
            guard library.showTrash != trash else { return }
            if trash { library.previousSelection = selectedItemId }
            library.showTrash = trash
            selectedItemId = trash ? nil : audioCapture.history.first { $0.id == library.previousSelection }?.id
        }
    }

    private func requestRemoval(_ note: TranscriptionItem) {
        if note.keepForever == true { library.protectedID = note.id }
        else { moveToTrash(note.id) }
    }

    private func moveToTrash(_ id: UUID) {
        afterTranscriptSave {
            flushPendingEdits()
            updateTranscriptReservation()
            let visible = audioCapture.history.filter { library.matches?.contains($0.id) != false }
            var next: UUID?
            if let index = visible.firstIndex(where: { $0.id == id }) {
                next = visible.dropFirst(index + 1).first?.id ?? visible.prefix(index).last?.id
            }
            if audioCapture.playingItemId == id { audioCapture.stopSyncedPlayback() }
            guard audioCapture.moveToTrash(id) else {
                audioCapture.libraryNotice = String(localized: "Не удалось переместить заметку. Дождитесь завершения обработки.")
                return
            }
            transcript.invalidate(id: id)
            SoundEffect.playDelete()
            library.lastDeleted = id
            if selectedItemId == id {
                isEditing = false
                editingItemID = nil
                selectedItemId = next
                if let next { audioCapture.markAsRead(id: next) }
            }
        }
    }

    private func restore(_ id: UUID) {
        afterTranscriptSave {
            flushPendingEdits()
            guard audioCapture.restoreNote(id) else { return }
            library.lastDeleted = nil
            library.showTrash = false
            if selectedItemId == id {
                loadSelectedTimings(using: selectedTimings)
            } else {
                selectedItemId = id
            }
        }
    }

    private var trashDetail: some View {
        UICard {
            if let item = audioCapture.trash.first(where: { $0.id == selectedItemId }) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(item.date).lineLimit(1)
                        Spacer()
                        CopyFeedbackButton(textToCopy: item.text)
                        Button("Восстановить") { restore(item.id) }
                        Button("Удалить навсегда…", role: .destructive) { library.purge = [item.id] }
                    }
                    if selectedTimings?.schemaVersion == 2 {
                        Button("Скопировать как диалог") { transcript.copyDialogue() }
                        if !transcript.message.isEmpty { Text(transcript.message).font(.caption) }
                    }
                    if isLoadingTimings {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let timings = selectedTimings {
                        syncedTranscript(for: item, timings: timings, writable: false)
                    } else {
                        if audioCapture.hasAudioFile(for: item) {
                            NoteListenButton(isPlaying: audioCapture.playingItemId == item.id) {
                                audioCapture.toggleAudioPlayback(for: item)
                            }
                        }
                        ScrollView { Text(verbatim: item.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }
            } else {
                ContentUnavailableView("Корзина", systemImage: "trash", description: Text("Выберите заметку для просмотра"))
            }
        }
    }

    var historyDetailView: some View {
        ZStack {
            Color.uiCanvas.ignoresSafeArea()
            VStack {
                if library.showTrash {
                    trashDetail
                } else if isLoadingTimings && !isEditing,
                          audioCapture.history.contains(where: { $0.id == selectedItemId }) {
                    UICard {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if let selected = audioCapture.history.first(where: { $0.id == selectedItemId }) {
                    UICard {
                        VStack(alignment: .leading, spacing: 16) {
                            let formattedDate = DateFormattingHelper.formatRussianDate(selected.date)
                            let dateHeader: () -> AnyView = {
                                AnyView(
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(formattedDate.date).font(UIStyleFont.display(size: 18, weight: .semibold)).foregroundColor(.uiInk).lineLimit(1)
                                        if !formattedDate.time.isEmpty { Text(formattedDate.time).font(UIStyleFont.body(size: 13, weight: .regular)).foregroundColor(.uiMidGray).monospacedDigit() }
                                    }
                                )
                            }
                            let buttonsRow: () -> AnyView = {
                                AnyView(
                                    HStack(spacing: 8) {
                                        CopyFeedbackButton(textToCopy: selected.text)
                                        if selectedTimings?.schemaVersion == 2 {
                                            Menu {
                                                Button("Скопировать как диалог") { transcript.copyDialogue() }
                                                if let source = selected.sourceText {
                                                    Button("Скопировать исходную диктовку") {
                                                        NSPasteboard.general.clearContents()
                                                        NSPasteboard.general.setString(source, forType: .string)
                                                    }
                                                }
                                            } label: {
                                                Image(systemName: "chevron.down")
                                            }
                                            .menuStyle(.borderlessButton)
                                            .fixedSize()
                                            .help("Варианты копирования")
                                            .accessibilityLabel("Варианты копирования")
                                            .accessibilityIdentifier("transcript.copy.options")
                                        }
                                        if let source = selected.sourceText {
                                            Menu {
                                                Button("Скопировать исходную диктовку") {
                                                    NSPasteboard.general.clearContents()
                                                    NSPasteboard.general.setString(source, forType: .string)
                                                }
                                                if let id = selected.aiPromptID,
                                                   let template = promptStore.templates.first(where: { $0.id == id }) {
                                                    Button("Повторить обработку ИИ") {
                                                        afterTranscriptSave {
                                                            aiRequest = AIActionRequest(template: template, noteID: selected.id, noteText: source)
                                                        }
                                                    }
                                                }
                                            } label: {
                                                Image(systemName: "waveform")
                                            }
                                            .help("Исходная диктовка и повтор ИИ")
                                        }
                                        if isEditing {
                                            EditToggleButton(isEditing: true) { commitEditing(for: selected) }
                                        } else {
                                            NoteIconButton(icon: "square.and.pencil", help: "Редактировать") { beginEditing(selected) }
                                        }
                                        UIDropdownMenu(items: {
                                            var arr: [UIDropdownItem] = promptStore.templates.map { t in
                                                let label: Text = t.isCustom ? Text(t.title) : Text(LocalizedStringKey(t.title))
                                                return .action(text: label, icon: t.icon) {
                                                    afterTranscriptSave {
                                                        guard let note = audioCapture.history.first(where: { $0.id == selected.id }) else { return }
                                                        aiRequest = AIActionRequest(template: t, noteID: note.id, noteText: note.text)
                                                    }
                                                }
                                            }
                                            arr.append(.divider)
                                            arr.append(.action("Новый промпт…", icon: "plus") { showCreatePrompt = true })
                                            arr.append(.action("Управлять промптами…", icon: "slider.horizontal.3") { showPromptManager = true })
                                            return arr
                                        }()) {
                                            HStack(spacing: 4) {
                                                Image(systemName: "sparkles").font(.system(size: 11, weight: .medium))
                                                Text("ИИ").font(UIStyleFont.body(size: 13, weight: .medium))
                                                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundColor(.uiMidGray)
                                            }
                                            .lineLimit(1).foregroundColor(.uiInk).padding(.vertical, 8).padding(.horizontal, 14).background(Color.uiPaper).cornerRadius(18).overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.uiHairline, lineWidth: 1))
                                        }.fixedSize(horizontal: true, vertical: false)
                                        UIDropdownMenu(items: [
                                            .action("Markdown (.md)") { audioCapture.exportTranscription(selected, format: "md") },
                                            .action("Текст (.txt)") { audioCapture.exportTranscription(selected, format: "txt") },
                                            .action("Excel (.csv)") { audioCapture.exportTranscription(selected, format: "csv") },
                                            .action("JSON (.json)") { audioCapture.exportTranscription(selected, format: "json") },
                                            .divider,
                                            .action("Субтитры (.srt)") { audioCapture.exportTranscription(selected, format: "srt") },
                                            .action("Субтитры (.vtt)") { audioCapture.exportTranscription(selected, format: "vtt") }
                                        ]) {
                                            NoteIconLabel(icon: "square.and.arrow.up")
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                        .help(String(localized: "Экспорт"))
                                        NoteIconButton(icon: "trash", help: "В корзину", tint: .uiMidGray, hoverTint: .uiEmber) { requestRemoval(selected) }
                                    }.fixedSize(horizontal: true, vertical: false).layoutPriority(1)
                                )
                            }
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .center) {
                                    dateHeader()
                                    Spacer(minLength: 12)
                                    buttonsRow()
                                }
                                VStack(alignment: .leading, spacing: 10) {
                                    dateHeader()
                                    HStack {
                                        Spacer(minLength: 0)
                                        buttonsRow()
                                    }
                                }
                            }
                            
                            HStack {
                                NoteTags(capture: audioCapture, item: selected, compact: false,
                                         select: { library.filter.select($0) }, editing: $editingTags)
                                    .popover(isPresented: $editingTags) { TagEditor(capture: audioCapture, id: selected.id) }
                                Spacer()
                                if !library.searching, library.matches?.contains(selected.id) == false {
                                    Text("Заметка вне фильтра").font(.caption)
                                    Button("Показать все заметки") { library.reset() }.controlSize(.small)
                                }
                            }
                            HStack(spacing: 12) {
                                let readMin = max(1, selected.text.count / 900)
                                NoteMetaLine(
                                    parts: (selectedTimings == nil ? [selected.duration] : []) + ["\(selected.text.count) " + String(localized: "зн")],
                                    tooltip: "\(selected.duration)  ·  \(selected.formattedSpeedup)  ·  ~\(readMin) " + String(localized: "мин чтения")
                                )
                                if selectedTimings == nil && audioCapture.hasAudioFile(for: selected) {
                                    NoteListenButton(isPlaying: audioCapture.playingItemId == selected.id) {
                                        audioCapture.toggleAudioPlayback(for: selected)
                                    }
                                }
                                Spacer(minLength: 8)
                                if !isEditing, !isSearchBarVisible,
                                   selectedTimings?.schemaVersion == 2 {
                                    speakerModeButton
                                    if selectedTimings?.canRetrySpeakerSeparation == true,
                                       FileDiarization.isAvailable, audioCapture.hasAudioFile(for: selected) {
                                        Button("Повторить разделение") { relabelNote(selected.id, retry: true) }
                                            .disabled(isRelabelingNote || audioCapture.recordingState.phase != .idle)
                                    }
                                } else if !isEditing, !isSearchBarVisible, selectedTimings != nil,
                                          FileDiarization.isAvailable, audioCapture.hasAudioFile(for: selected) {
                                    Button("Разделить по участникам") { relabelNote(selected.id) }
                                        .disabled(isRelabelingNote || audioCapture.recordingState.phase != .idle)
                                }
                                if !isEditing && !isSearchBarVisible {
                                    NoteSearchHint(action: toggleSearchBar)
                                }
                            }

                            if selectedTimings?.schemaVersion == 2 && !isEditing {
                                TranscriptControls(session: transcript)
                            }

                            if timingsUnavailable {
                                HStack {
                                    Text("Не удалось прочитать разметку").foregroundStyle(.secondary)
                                    Button("Повторить чтение", action: loadSelectedTimings)
                                }.font(.caption)
                            }

                            if isSearchBarVisible && !isEditing {
                                transcriptSearchBar
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                            if isEditing {
                                ZStack(alignment: .topLeading) {
                                    EditableTextView(text: $editableText) { _ in
                                        if let id = selectedItemId { scheduleEditSave(for: id) }
                                    }
                                    if editableText.isEmpty {
                                        Text("Начните вводить текст…")
                                            .font(UIStyleFont.body(size: 15, weight: .regular))
                                            .foregroundColor(.uiMidGray.opacity(0.55))
                                            .padding(.top, 10)
                                            .padding(.leading, 5)
                                            .allowsHitTesting(false)
                                    }
                                }
                            } else if let timings = selectedTimings {
                                syncedTranscript(for: selected, timings: timings)
                            } else {
                                NativeTextView(text: selected.text,
                                               searchRanges: cachedNativeMatchRanges,
                                               currentMatchPosition: cachedNativeMatchRanges.isEmpty ? -1 : currentMatchPosition,
                                               onSelectionChange: { range, rect in
                                    handleNoteSelectionChange(range: range, screenRect: rect)
                                })
                                .frame(maxWidth: NoteTypography.maxReadingWidth, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    UICard {
                        VStack(spacing: 24) {
                            VStack(spacing: 6) {
                                HStack(spacing: 8) {
                                    Image("AppLogo")
                                        .resizable()
                                        .frame(width: 26, height: 26)
                                        .cornerRadius(6)
                                    Text("Голосок")
                                        .font(UIStyleFont.display(size: 20, weight: .bold))
                                        .foregroundColor(.uiInk)
                                }
                                Text("Локальное приложение для надиктовки, расшифровки созвонов и работы с медиафайлами")
                                    .font(UIStyleFont.body(size: 13, weight: .regular))
                                    .foregroundColor(.uiMidGray)
                                    .multilineTextAlignment(.center)
                            }
                            VStack(spacing: 10) {
                                HeroActionRow(
                                    icon: "mic.fill",
                                    badge: NativeHotKeyManager.shared.displayName(),
                                    title: "Надиктовать",
                                    subtitle: "Текст сразу появится под курсором в любом приложении"
                                ) {
                                    audioCapture.toggleRecording()
                                }

                                HeroActionRow(
                                    icon: "video.fill",
                                    badge: String(localized: "⌘ + O"),
                                    title: "Расшифровать файл",
                                    subtitle: "Созвоны Zoom, Телемост и медиафайлы: MP3, MP4, WebM"
                                ) {
                                    audioCapture.importAndTranscribeFile()
                                }

                                HeroActionRow(
                                    icon: "waveform",
                                    badge: "",
                                    title: "Записать встречу",
                                    subtitle: "Микрофон и звук Mac на отдельных дорожках"
                                ) {
                                    showingMeetingRecorder = true
                                }
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Что ещё умеет")
                                    .font(UIStyleFont.body(size: 11, weight: .medium))
                                    .foregroundColor(.uiMidGray)

                                Button {
                                    openSettings(section: .account)
                                } label: {
                                    HStack(spacing: 12) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.uiCanvas)
                                                .frame(width: 34, height: 34)
                                            Image(systemName: "icloud.fill").font(.system(size: 15, weight: .semibold)).foregroundColor(.uiInk)
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("Голосок+").font(UIStyleFont.display(size: 13, weight: .semibold)).foregroundColor(.uiInk)
                                            Text("Облачный ИИ помогает редактировать заметки. Расшифровка — всегда локально").font(UIStyleFont.body(size: 11, weight: .regular)).foregroundColor(.uiMidGray)
                                        }
                                        Spacer(minLength: 8)
                                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundColor(.uiMidGray)
                                    }
                                    .padding(12)
                                    .background(Color.uiSidebar)
                                    .cornerRadius(14)
                                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.uiHairline, lineWidth: 1))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TactileButtonStyle())

                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.doc").font(.system(size: 11, weight: .medium)).foregroundColor(.uiMidGray)
                                    Text("Перетащите файл в окно программы, чтобы выбрать параметры расшифровки")
                                        .font(UIStyleFont.body(size: 11, weight: .regular))
                                        .foregroundColor(.uiMidGray)
                                }
                            }
                        }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }.padding(20)
        }
        .onChange(of: transcript.hasPendingChanges) { updateTranscriptReservation() }
        .onChange(of: transcript.editingID) { updateTranscriptReservation() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if transcript.hasPendingChanges { Task { await transcript.flush() } }
            flushPendingEdits()
        }
        .sheet(isPresented: $showingMeetingRecorder) {
            MeetingRecordingView()
        }
        .onChange(of: isEditing) { _, editing in
            if editing {
                if currentSelection != nil { currentSelection = nil }
                AISelectionToolbarPresenter.shared.close()
                isSearchBarVisible = false
                transcriptSearchText = ""
                cachedSyncedMatchIndices = []
                cachedNativeMatchRanges = []
                currentMatchPosition = 0
            }
        }
        .sheet(item: $aiRequest) { request in
            AIResultSheet(request: request) { newID in
                afterTranscriptSave {
                    withAnimation {
                        self.library.showTrash = false
                        self.selectedItemId = newID
                    }
                    audioCapture.markAsRead(id: newID)
                }
            }
        }
        .sheet(isPresented: $showPromptManager) {
            PromptManagerView()
        }
        .sheet(isPresented: $showCreatePrompt) {
            PromptEditorView(prompt: nil)
        }
        .alert("Переместить защищённую заметку в корзину?", isPresented: Binding(
            get: { library.protectedID != nil }, set: { if !$0 { library.protectedID = nil } }
        ), presenting: library.protectedID) { id in
            Button("В корзину", role: .destructive) { moveToTrash(id) }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text(audioCapture.autoEmptyTrash ? "Через 30 дней заметка будет удалена навсегда." : "Автоочистка корзины выключена.")
        }
        .sheet(isPresented: Binding(get: { !library.purge.isEmpty }, set: { if !$0 { library.purge = [] } })) {
            let ids = library.purge
            LibraryPurgePrompt(ids: ids, confirm: {
                library.purge = []
                afterTranscriptSave {
                    if let playing = audioCapture.playingItemId, ids.contains(playing) { audioCapture.stopSyncedPlayback() }
                    guard audioCapture.purgeNotes(ids) else {
                        audioCapture.libraryNotice = String(localized: "Содержимое корзины изменилось или занято. Повторите удаление.")
                        return
                    }
                    for id in ids { transcript.invalidate(id: id) }
                    if let id = selectedItemId, ids.contains(id) { selectedItemId = nil }
                }
            }, cancel: { library.purge = [] })
        }
    }

    private func loadSelectedTimings() {
        loadSelectedTimings(using: nil)
    }

    private func loadSelectedTimings(using updated: TimingFilePayload?) {
        timingLoad?.cancel()
        timingLoad = nil
        loadedTimingNoteID = nil
        loadedTimingRevision = nil
        loadedTimings = nil
        timingsUnavailable = false
        transcript.close()
        guard let note = selectedTimingNote else { return }
        timingLoad = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let result = await audioCapture.prepareTimings(for: note, using: updated)
            guard !Task.isCancelled, selectedItemId == note.id else { return }
            timingLoad = nil
            guard let latest = selectedTimingNote else { return }
            guard latest.revision == note.revision else {
                loadSelectedTimings()
                return
            }
            if let document = result.document { openTranscript(note, document: document) }
            if result.timings != nil { audioCapture.preloadAudio(for: note.id) }
            loadedTimings = result.timings
            timingsUnavailable = result.unavailable
            loadedTimingRevision = note.revision
            loadedTimingNoteID = note.id
            if isSearchBarVisible { recomputeSearchMatches() }
        }
    }

    private func openTranscript(_ note: TranscriptionItem, document: TranscriptDocument) {
        var revision = note.revision
        transcript.open(id: note.id, document: document) { payload, text, independent in
            revision = try await audioCapture.commitTranscript(id: note.id, timings: payload, text: text,
                                                                expectedRevision: revision, independent: independent)
            if selectedItemId == note.id {
                loadedTimings = payload
                loadedTimingRevision = revision
                if isSearchBarVisible { recomputeSearchMatches() }
            }
        }
    }

    private func afterTranscriptSave(_ action: @escaping @MainActor () -> Void) {
        guard transcriptTransition == nil else { return }
        transcriptTransition = Task { @MainActor in
            defer { transcriptTransition = nil }
            guard await transcript.finish() else { return }
            if isEditing {
                flushPendingEdits()
                guard await audioCapture.flushHistorySave() else { return }
            }
            action()
        }
    }

    private func updateOpenedNote() {
        audioCapture.openNoteID = currentTab == .history ? selectedItemId : nil
    }

    private func updateTranscriptReservation() {
        if let reservedTranscriptID { audioCapture.busyNoteIDs.remove(reservedTranscriptID) }
        reservedTranscriptID = transcript.hasPendingChanges || transcript.editingID != nil ? transcript.noteID : nil
        if let reservedTranscriptID { audioCapture.busyNoteIDs.insert(reservedTranscriptID) }
    }

    private var speakerModeButton: some View {
        let title = showSpeakerTranscript ? String(localized: "Обычный текст") : String(localized: "По участникам")
        return Button(title) {
            afterTranscriptSave {
                currentSelection = nil
                AISelectionToolbarPresenter.shared.close()
                showSpeakerTranscript.toggle()
            }
        }
    }

    @MainActor
    private func relabelNote(_ id: UUID, retry: Bool = false) {
        afterTranscriptSave { performRelabelNote(id, retry: retry) }
    }

    private func performRelabelNote(_ id: UUID, retry: Bool) {
        let alert = NSAlert()
        alert.messageText = retry ? String(localized: "Повторить разделение") : String(localized: "Разделить по участникам")
        alert.informativeText = retry
            ? String(localized: "Повторное разделение заменит ручную разметку, имена участников и историю отмены. Может потребоваться загрузка модели.")
            : String(localized: "Разметка добавится к этой заметке. Если модели нет на Mac, Голосок загрузит её.")
        let speakerCountPicker = AudioCapture.speakerCountPicker()
        alert.accessoryView = speakerCountPicker
        alert.addButton(withTitle: String(localized: "Разделить"))
        alert.addButton(withTitle: String(localized: "Отмена"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let speakerCount = AudioCapture.selectedSpeakerCount(speakerCountPicker)
        isRelabelingNote = true
        Task { @MainActor in
            defer { isRelabelingNote = false }
            do {
                if let timing = try await audioCapture.diarizeSavedNote(id, speakerCount: speakerCount) {
                    transcript.invalidate(id: id)
                    if selectedItemId == id {
                        loadSelectedTimings(using: timing)
                        showSpeakerTranscript = true
                    }
                    OverlayPanelPresenter.showSuccess(file: OverlayFileContext(name: "", index: 1, total: 1))
                    OverlayPanelPresenter.scheduleHide(after: OverlayTiming.fileSuccessHold)
                    return
                }
            } catch {
                AppLogger.shared.warn("Recognition", "Не удалось разделить участников сохранённой заметки")
            }
            OverlayPanelPresenter.showWarning(message: String(localized: "Не удалось разделить участников"),
                                              detail: String(localized: "Исходная заметка сохранена"))
        }
    }

    private func syncedTranscript(for note: TranscriptionItem, timings: TimingFilePayload, writable: Bool = true) -> some View {
        SyncedPlayerView(text: note.text, words: timings.words, audioDuration: timings.duration, itemID: note.id,
                         searchMatchWordIndices: cachedSyncedMatchIndices,
                         currentMatchPosition: cachedSyncedMatchIndices.isEmpty ? -1 : currentMatchPosition,
                         onSelectionChange: writable ? { range, rect in
                             handleNoteSelectionChange(range: range, screenRect: rect)
                         } : nil,
                         transcript: showSpeakerTranscript && !isSearchBarVisible && timings.schemaVersion == 2 ? transcript : nil,
                         writable: writable)
    }

    // MARK: - Поиск по стенограмме (⌘ + F)

    private var transcriptSearchBar: some View {
        let count = currentMatchCount
        let hasQuery = !transcriptSearchText.isEmpty
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.uiMidGray)
            TextField("Поиск в стенограмме", text: $transcriptSearchText)
                .textFieldStyle(PlainTextFieldStyle())
                .font(UIStyleFont.body(size: 13, weight: .regular))
                .foregroundColor(.uiInk)
                .focused($isSearchFieldFocused)
            if hasQuery {
                Text(count > 0 ? "\(currentMatchPosition + 1)/\(count)" : "0/0")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.uiMidGray)
                    .monospacedDigit()
                Button(action: { goToMatch(offset: -1) }) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(count > 0 ? .uiInk : .uiMidGray)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(count == 0)
                .help(String(localized: "Предыдущее совпадение (⇧⌘G)"))
                Button(action: { goToMatch(offset: 1) }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(count > 0 ? .uiInk : .uiMidGray)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .disabled(count == 0)
                .help(String(localized: "Следующее совпадение (⌘G)"))
            }
            Button(action: closeSearchBar) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.uiMidGray)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Закрыть поиск (Esc)"))
        }
        .padding(8)
        .background(Color.uiCanvas)
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.uiHairline, lineWidth: 1))
    }

    private var currentMatchCount: Int {
        selectedTimings != nil ? cachedSyncedMatchIndices.count : cachedNativeMatchRanges.count
    }

    private func recomputeSearchMatches() {
        guard !transcriptSearchText.isEmpty else {
            cachedSyncedMatchIndices = []
            cachedNativeMatchRanges = []
            currentMatchPosition = 0
            return
        }
        if let timings = selectedTimings {
            cachedSyncedMatchIndices = TranscriptSearch.matchedWordIndices(in: timings.words, query: transcriptSearchText)
            cachedNativeMatchRanges = []
        } else if let selected = audioCapture.history.first(where: { $0.id == selectedItemId }) {
            cachedNativeMatchRanges = TranscriptSearch.matchedRanges(in: selected.text, query: transcriptSearchText)
            cachedSyncedMatchIndices = []
        } else {
            cachedSyncedMatchIndices = []
            cachedNativeMatchRanges = []
        }
        currentMatchPosition = 0
    }

    private func goToMatch(offset: Int) {
        guard isSearchBarVisible else { return }
        let count = currentMatchCount
        guard count > 0 else { return }
        currentMatchPosition = (currentMatchPosition + offset + count) % count
        seekToCurrentMatch()
    }

    private func seekToCurrentMatch() {
        guard let id = selectedItemId, let timings = selectedTimings else { return }
        guard currentMatchPosition < cachedSyncedMatchIndices.count else { return }
        let wordIdx = cachedSyncedMatchIndices[currentMatchPosition]
        guard wordIdx < timings.words.count else { return }
        audioCapture.seekSynced(to: timings.words[wordIdx].start, for: id)
    }

    private func toggleSearchBar() {
        afterTranscriptSave { toggleSavedTranscriptSearch() }
    }

    private func toggleSavedTranscriptSearch() {
        guard selectedItemId != nil, !isEditing, !isLoadingTimings else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            isSearchBarVisible.toggle()
        }
        if isSearchBarVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { isSearchFieldFocused = true }
        } else {
            transcriptSearchText = ""
            cachedSyncedMatchIndices = []
            cachedNativeMatchRanges = []
            currentMatchPosition = 0
        }
    }

    private func closeSearchBar() {
        withAnimation(.easeOut(duration: 0.18)) {
            isSearchBarVisible = false
        }
        transcriptSearchText = ""
        cachedSyncedMatchIndices = []
        cachedNativeMatchRanges = []
        currentMatchPosition = 0
        isSearchFieldFocused = false
    }

    // MARK: - Редактор заметок

    private func beginEditing(_ item: TranscriptionItem) {
        afterTranscriptSave { beginEditingNote(item) }
    }

    private func beginEditingNote(_ item: TranscriptionItem) {
        audioCapture.stopSyncedPlayback()
        editSaveWorkItem?.cancel()
        editSaveWorkItem = nil
        editableText = audioCapture.history.first(where: { $0.id == item.id })?.text ?? item.text
        editingItemID = item.id
        isEditing = true
    }

    private func commitEditing(for item: TranscriptionItem) {
        editSaveWorkItem?.cancel()
        editSaveWorkItem = nil
        if editableText != item.text {
            audioCapture.replaceNoteText(id: item.id, text: editableText)
        }
        loadSelectedTimings()
        editingItemID = nil
        isEditing = false
    }

    private func scheduleEditSave(for id: UUID) {
        editSaveWorkItem?.cancel()
        let snapshot = editableText
        let work = DispatchWorkItem { [weak audioCapture] in
            guard let audioCapture else { return }
            audioCapture.replaceNoteText(id: id, text: snapshot)
            Task { @MainActor in await audioCapture.flushHistorySave() }
        }
        editSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func flushPendingEdits() {
        guard isEditing, let id = editingItemID else { return }
        editSaveWorkItem?.cancel()
        editSaveWorkItem = nil
        audioCapture.replaceNoteText(id: id, text: editableText)
    }

    // MARK: - AI-обработка выделенного фрагмента

    private func handleNoteSelectionChange(range: NSRange, screenRect: CGRect?) {
        guard let selected = audioCapture.history.first(where: { $0.id == selectedItemId }) else {
            if currentSelection != nil { currentSelection = nil }
            AISelectionToolbarPresenter.shared.close()
            return
        }
        if range.location == NSNotFound || range.length == 0 {
            if currentSelection != nil { currentSelection = nil }
            AISelectionToolbarPresenter.shared.close()
            return
        }
        let fullText = selected.text
        let ns = fullText as NSString
        guard range.location + range.length <= ns.length else {
            if currentSelection != nil { currentSelection = nil }
            AISelectionToolbarPresenter.shared.close()
            return
        }
        let selectedText = ns.substring(with: range)
        guard let rect = screenRect else { return }

        let sel = NoteSelection(noteID: selected.id, range: range, screenRect: rect, fullText: fullText, selectedText: selectedText)
        currentSelection = sel

        AISelectionToolbarPresenter.shared.update(
            anchorScreenRect: rect,
            templates: promptStore.templates,
            onPick: { tpl in openSelectionAI(with: tpl) },
            onClose: { currentSelection = nil }
        )
    }

    private func openSelectionAI(with template: AIPromptTemplate) {
        guard let sel = currentSelection else { return }
        aiRequest = AIActionRequest(
            template: template,
            noteID: sel.noteID,
            noteText: sel.selectedText,
            scope: .selection(range: sel.range, fullText: sel.fullText)
        )
    }

    private func openSettings(section: SettingsSection? = nil) {
        afterTranscriptSave {
            if let section { activeSettingsSection = section }
            settingsScrollRequest = section.map { SettingsScrollRequest(section: $0) }
            currentTab = .settings
        }
    }

    private func createNote() {
        afterTranscriptSave { createSavedNote() }
    }

    private func createSavedNote() {
        if isEditing { flushPendingEdits(); isEditing = false; editingItemID = nil }
        let id = audioCapture.addNote(text: "")
        editSaveWorkItem?.cancel()
        editSaveWorkItem = nil
        withAnimation {
            library.showTrash = false
            selectedItemId = id
        }
        audioCapture.markAsRead(id: id)
        editableText = ""
        editingItemID = id
        isEditing = true
    }
}

// MARK: - ВСПОМОГАТЕЛЬНЫЕ КОМПОНЕНТЫ

private struct RecordingStatusFooter: View {
    var body: some View {
        let recording = AudioCapture.shared.recordingState
        let status: (color: Color, title: LocalizedStringKey) = switch (recording.phase, recording.diarizationStage) {
        case (.processing, .loadingModels): (.uiWarn, "Загружаем модели…")
        case (.processing, .separatingSpeakers): (.uiWarn, "Разделяем участников…")
        case (.idle, _): (.green, "Готов к работе")
        case (.starting, _): (.uiWarn, "Подключение...")
        case (.recording, _): (.uiEmber, "Запись...")
        case (.stopping, _), (.processing, _): (.uiWarn, "Расшифровка...")
        }

        HStack {
            Circle().fill(status.color).frame(width: 8, height: 8)
            Text(status.title)
                .font(UIStyleFont.body(size: 12, weight: .regular))
                .foregroundColor(.uiMidGray)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}

struct HeroActionRow: View {
    let icon: String
    let badge: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.uiCanvas)
                        .frame(width: 40, height: 40)
                    Image(systemName: icon).font(.system(size: 17, weight: .semibold)).foregroundColor(.uiInk)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(UIStyleFont.display(size: 14, weight: .semibold)).foregroundColor(.uiInk)
                    Text(subtitle).font(UIStyleFont.body(size: 12, weight: .regular)).foregroundColor(.uiMidGray).lineLimit(1)
                }
                Spacer(minLength: 8)
                if !badge.isEmpty {
                    Text(badge).font(UIStyleFont.body(size: 10, weight: .semibold)).tracking(0.5).foregroundColor(.uiMidGray)
                }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundColor(.uiMidGray)
            }
            .padding(14)
            .background(Color.uiSidebar)
            .cornerRadius(16)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.uiHairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle())
    }
}

struct CopyFeedbackButton: View {
    let textToCopy: String
    @State private var isCopied = false
    var body: some View {
        Button(action: {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textToCopy, forType: .string)
            SoundEffect.playCopy()
            withAnimation(.spring()) { isCopied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withAnimation(.spring()) { isCopied = false } }
        }) {
            HStack(spacing: 6) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc").font(.system(size: 11, weight: .medium))
                Text(isCopied ? LocalizedStringKey("Готово!") : LocalizedStringKey("Скопировать"))
            }
            .lineLimit(1)
            .font(UIStyleFont.body(size: 13, weight: .medium))
            .foregroundColor(isCopied ? Color(hex: "#10B981") : .uiInk)
            .padding(.vertical, 8).padding(.horizontal, 14)
            .background(Color.uiPaper).cornerRadius(18)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(isCopied ? Color(hex: "#10B981").opacity(0.5) : Color.uiHairline, lineWidth: 1))
        }
        .buttonStyle(TactileButtonStyle())
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct EditToggleButton: View {
    let isEditing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isEditing ? "checkmark" : "square.and.pencil")
                    .font(.system(size: 11, weight: .medium))
                Text(isEditing ? LocalizedStringKey("Готово") : LocalizedStringKey("Редактировать"))
            }
            .lineLimit(1)
            .font(UIStyleFont.body(size: 13, weight: .medium))
            .foregroundColor(isEditing ? Color(hex: "#10B981") : .uiInk)
            .padding(.vertical, 8).padding(.horizontal, 14)
            .background(Color.uiPaper).cornerRadius(18)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(isEditing ? Color(hex: "#10B981").opacity(0.5) : Color.uiHairline, lineWidth: 1))
        }
        .buttonStyle(TactileButtonStyle())
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct SidebarTabButton: View {
    let title: LocalizedStringKey
    let icon: String
    let isActive: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) { Image(systemName: icon).font(.system(size: 13)); Text(title).font(UIStyleFont.body(size: 13, weight: .medium)); Spacer() }
            .foregroundColor(isActive ? .uiPaper : .uiInk).padding(.vertical, 8).padding(.horizontal, 12)
            .background(isActive ? Color.uiInk : Color.clear).cornerRadius(12).contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle())
    }
}
struct MetadataPill: View {
    let icon: String; let text: String; let color: Color
    var body: some View {
        HStack(spacing: 4) { Image(systemName: icon).font(.system(size: 9, weight: .bold)); Text(text).font(.system(size: 10, weight: .bold, design: .rounded)) }
        .foregroundColor(color).padding(.horizontal, 8).padding(.vertical, 4).background(color.opacity(0.12)).cornerRadius(6)
    }
}

// СИСТЕМНАЯ КАРТОЧКА С СИНЕЙ ТОЧКОЙ
// СКЕЛЕТОН КАРТОЧКИ ПРИ ПОИСКЕ
struct HistorySkeletonCard: View {
    private var bar: Color { Color.uiMidGray.opacity(0.16) }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Circle().fill(Color.blue.opacity(0.4)).frame(width: 6, height: 6).padding(.top, 5)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(bar).frame(width: 56, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(bar).frame(width: 30, height: 8)
                    Spacer()
                    RoundedRectangle(cornerRadius: 3).fill(bar).frame(width: 40, height: 8)
                }
                RoundedRectangle(cornerRadius: 3).fill(bar).frame(height: 9)
                RoundedRectangle(cornerRadius: 3).fill(bar).frame(width: 180, height: 9)
            }
            .shimmer()
        }
        .padding(12)
    }
}

struct HistoryCard: View {
    let item: TranscriptionItem
    let isSelected: Bool

    private var preview: String {
        let text = item.text
        guard let end = text.index(text.startIndex, offsetBy: 256, limitedBy: text.endIndex),
              end < text.endIndex else { return text }
        return String(text[..<end]) + "…"
    }

    var body: some View {
        let unread = item.isUnread == true
        let formatted = DateFormattingHelper.formatRussianDate(item.date)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                // Синяя точка непрочитанного. Она не пропадает из вёрстки, а плавно схлопывается:
                // гаснет и сжимается, а дата за ней так же плавно съезжает влево.
                Circle()
                    .fill(Color.blue)
                    .frame(width: 6, height: 6)
                    .scaleEffect(unread ? 1 : 0.3)
                    .opacity(unread ? 1 : 0)
                    .frame(width: unread ? 6 : 0, alignment: .leading)
                    .padding(.trailing, unread ? 8 : 0)
                Text(formatted.date).font(UIStyleFont.body(size: 12, weight: .semibold)).foregroundColor(isSelected ? .uiInk : .uiInkSoft)
                if !formatted.time.isEmpty {
                    Text(formatted.time).font(UIStyleFont.body(size: 10, weight: .regular)).foregroundColor(isSelected ? .uiMidGray : .uiMidGray.opacity(0.8)).padding(.leading, 8)
                }
                Spacer(minLength: 8)
                Text(item.duration).font(UIStyleFont.body(size: 10, weight: .regular)).foregroundColor(.uiMidGray)
            }
            .animation(.spring(response: 0.38, dampingFraction: 0.86), value: unread)
            Text(preview).font(UIStyleFont.body(size: 13, weight: .regular)).foregroundColor(isSelected ? .uiInk : .uiInkSoft).lineLimit(2)
        }
        .padding(12).background(isSelected ? Color.uiPaper : Color.clear).cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Color.uiHairline : Color.clear, lineWidth: 1))
        .shadow(color: isSelected ? Color.black.opacity(0.04) : Color.clear, radius: 4, x: 0, y: 2)
        .contentShape(Rectangle())
    }
}

struct FileDropOverlay: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
            LinearGradient(
                colors: [Color.blue.opacity(0.10), Color.blue.opacity(0.04)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(Color.blue.opacity(0.12))
                        .frame(width: 76, height: 76)
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundColor(.blue)
                }

                VStack(spacing: 6) {
                    Text(LocalizedStringKey("Отпустите файл, чтобы выбрать параметры расшифровки"))
                        .font(UIStyleFont.display(size: 17, weight: .bold))
                        .foregroundColor(.uiInk)
                        .multilineTextAlignment(.center)
                    Text(LocalizedStringKey("MP3, MP4, WebM, MKV, WAV и другие"))
                        .font(UIStyleFont.body(size: 12, weight: .regular))
                        .foregroundColor(.uiMidGray)
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 40)
            .background(
                RoundedRectangle(cornerRadius: 24)
                    .fill(Color.uiPaper)
                    .shadow(color: .black.opacity(0.14), radius: 28, x: 0, y: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .foregroundColor(Color.blue.opacity(0.55))
            )
        }
        .ignoresSafeArea()
    }
}
