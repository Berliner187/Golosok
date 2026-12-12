import Foundation
import AVFoundation

// MARK: - Настройки

/// Экспериментальная «живая расшифровка» в островке. Работает только с русской моделью GigaAM.
final class LiveTranscriptSettings: ObservableObject {
    static let shared = LiveTranscriptSettings()

    /// Единственная модель, для которой режим включён.
    static let supportedModelID = RecognitionModel.russianGigaAM.id

    @Published var enabled: Bool = UserDefaults.standard.bool(forKey: "liveTranscriptEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "liveTranscriptEnabled") }
    }

    static var isModelSupported: Bool {
        ModelStore.shared.activeModelID == supportedModelID
    }

    /// Можно ли вообще включить режим (для состояния тумблера в настройках).
    static var isAvailable: Bool { isModelSupported }

    /// Включён и доступен прямо сейчас.
    var isActive: Bool { enabled && Self.isAvailable }

    private init() {}
}

// MARK: - Буфер аудио

/// Накопитель 16 кГц mono Float32. Пишет поток захвата, читает поток распознавания.
/// Старые сэмплы отбрасываются по мере фиксации слов, поэтому память не растёт на длинных записях.
final class LiveAudioBuffer {
    static let sampleRate = 16000.0

    private let lock = NSLock()
    private var samples: [Float] = []
    /// Абсолютный индекс первого сохранённого сэмпла.
    private var base = 0

    func append(_ pointer: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.lock()
        samples.append(contentsOf: UnsafeBufferPointer(start: pointer, count: count))
        lock.unlock()
    }

    var totalSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(base + samples.count) / Self.sampleRate
    }

    /// Копия аудио от секунды `seconds` (абсолютной) до конца. `start` — реальное начало копии.
    func snapshot(from seconds: Double) -> (samples: [Float], start: Double) {
        lock.lock(); defer { lock.unlock() }
        let wanted = max(Int(seconds * Self.sampleRate), base)
        let local = wanted - base
        guard local < samples.count else { return ([], Double(wanted) / Self.sampleRate) }
        return (Array(samples[local...]), Double(wanted) / Self.sampleRate)
    }

    /// Освобождает память: всё, что старше (seconds − 1 с), больше не понадобится.
    func trim(before seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        let keepFrom = Int(max(seconds - 1.0, 0) * Self.sampleRate)
        let drop = keepFrom - base
        // Режем крупными кусками, чтобы не копировать массив на каждом тике.
        guard drop > Int(Self.sampleRate) * 5, drop <= samples.count else { return }
        samples.removeFirst(drop)
        base += drop
    }
}

// MARK: - Движок

/// Живая расшифровка: раз в ~0,3 с распознаёт «хвост» записи и показывает слова в островке.
///
/// Алгоритм LocalAgreement-2: слова, совпавшие в двух подряд идущих гипотезах, фиксируются
/// («committed») и больше не меняются; остальное — черновик («draft»), он может перестраиваться.
///
/// Окно распознавания начинается за 1–4 зафиксированных слова до границы: у модели есть левый
/// контекст, а слова окна, которые уже зафиксированы, отбрасываются по времени (граница `boundary`).
/// Окно всегда начинается на начале слова, поэтому слова не режутся пополам.
///
/// В превью нет знаков препинания и заглавных: модель ставит их по каждому окну отдельно, без
/// контекста, и получается «Многие Работает Не Про». Итоговый текст остаётся с пунктуацией.
///
/// Это ТОЛЬКО превью. Итоговый текст, который вставляется и сохраняется в заметку, по-прежнему
/// даёт обычный полный проход после остановки записи.
///
/// Сейчас каждый тик запускает `transcribe-cli` отдельным процессом (модель загружается заново).
/// Это позволяет проверить идею без правок CLI; вся логика замены — в `transcribe(samples:offset:)`.
final class LiveTranscriber: @unchecked Sendable {

    struct Token {
        var text: String
        var start: Double   // абсолютные секунды от начала записи
        var end: Double
    }

    private enum Tuning {
        /// Минимальная пауза между проходами.
        static let tickPause = 0.25
        /// Не запускать проход, пока не накопилось столько нового звука.
        static let minNewAudio = 0.25
        /// Короткие окна не распознаём.
        static let minWindow = 0.45
        /// Окно не растёт дольше этого: иначе принудительно фиксируем слова.
        static let maxWindow = 12.0
        /// Порог «это речь» по RMS блока 100 мс (шум ноутбучного микрофона ≈ 0.002–0.004).
        static let speechThreshold: Float = 0.005
        /// Сколько 100-мс блоков тишины в конце считаем паузой между фразами.
        static let tailSilenceBlocks = 7
        /// Левый контекст окна: слова, начавшиеся не раньше чем за столько секунд до границы (но не больше 4).
        static let contextSeconds = 1.4
        static let contextWords = 4
        /// Если прогоны стабильно медленнее — режим замирает (текст остаётся), чтобы не греть процессор впустую.
        static let slowLimit = 4.0
        static let slowRuns = 4
    }

    private let cliPath: String
    private let modelPath: String
    private let audio = LiveAudioBuffer()
    private let queue = DispatchQueue(label: "com.golosok.live", qos: .userInitiated)
    private let tempURL: URL

    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    private var committed: [Token] = []
    private var draft: [Token] = []
    private var windowStart = 0.0
    /// Конец последнего зафиксированного слова: всё, что левее, уже показано.
    private var boundary = 0.0
    /// Левее этой точки окно не начинается (после долгой тишины контекст не нужен).
    private var windowFloor = 0.0
    private var statRuns = 0
    private var statLatency = 0.0

    private init(cliPath: String, modelPath: String) {
        self.cliPath = cliPath
        self.modelPath = modelPath
        self.tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("temp_live_\(UUID().uuidString).wav")
    }

    /// nil — режим недоступен (не та модель или нет файлов в бандле).
    static func make() -> LiveTranscriber? {
        let store = ModelStore.shared
        guard let model = store.model(named: store.activeModelID),
              model.id == LiveTranscriptSettings.supportedModelID else { return nil }
        guard let cli = Bundle.main.path(forResource: "transcribe-cli", ofType: nil),
              let modelPath = Bundle.main.path(forResource: model.fileName, ofType: "gguf") else {
            AppLogger.shared.warn("Live", "transcribe-cli или модель не найдены в бандле — живая расшифровка отключена")
            return nil
        }
        return LiveTranscriber(cliPath: cli, modelPath: modelPath)
    }

    // MARK: API

    /// Вызывается из потока захвата. Потокобезопасно.
    func append(_ pointer: UnsafePointer<Float>, count: Int) {
        audio.append(pointer, count: count)
    }

    func start() {
        queue.async { [self] in loop() }
    }

    /// `flush: true` — черновые слова фиксируются и уходят в островок последним обновлением.
    func stop(flush: Bool) {
        lock.lock()
        let already = cancelled
        cancelled = true
        let running = process
        var finalWords: [String] = []
        if flush && !already {
            committed.append(contentsOf: draft)
            draft = []
            finalWords = committed.map { $0.text }
        }
        let runs = statRuns
        let avg = statRuns > 0 ? statLatency / Double(statRuns) : 0
        lock.unlock()

        if let running, running.isRunning { running.terminate() }
        guard !already else { return }
        if flush && !finalWords.isEmpty {
            OverlayPanelPresenter.updateLive(committed: finalWords, draft: [])
        }
        AppLogger.shared.info("Live", "Живая расшифровка остановлена",
                              details: String(format: "проходов %d, средняя задержка %.2f с, слов %d", runs, avg, finalWords.count))
    }

    /// Были ли показаны слова (для длительности финальной анимации).
    var producedWords: Bool {
        lock.lock(); defer { lock.unlock() }
        return !committed.isEmpty || !draft.isEmpty
    }

    // MARK: Цикл

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    private func currentWindowStart() -> Double {
        lock.lock(); defer { lock.unlock() }
        return windowStart
    }

    private func hasDraft() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !draft.isEmpty
    }

    private func currentBoundary() -> Double {
        lock.lock(); defer { lock.unlock() }
        return boundary
    }

    /// После паузы начинаем окно не раньше чем за секунду до «сейчас»: прошлая фраза в контексте не нужна.
    private func raiseFloor(to seconds: Double, limit: Double) {
        lock.lock(); defer { lock.unlock() }
        windowFloor = max(windowFloor, min(seconds, limit))
        windowStart = max(windowStart, windowFloor)
    }

    /// Движок не успевает: останавливаемся, но уже показанный текст не пропадает — черновик фиксируется.
    private func giveUp(_ reason: String) {
        lock.lock()
        let already = cancelled
        cancelled = true
        committed.append(contentsOf: draft)
        draft = []
        let words = committed.map { $0.text }
        lock.unlock()
        guard !already else { return }
        AppLogger.shared.warn("Live", "Живая расшифровка остановлена на эту запись", details: reason)
        if !words.isEmpty { OverlayPanelPresenter.updateLive(committed: words, draft: []) }
    }

    private func loop() {
        AppLogger.shared.info("Live", "Живая расшифровка запущена")
        var lastWindowEnd = 0.0
        var failures = 0
        var latencies: [Double] = []

        while !isCancelled {
            let total = audio.totalSeconds
            let start = currentWindowStart()
            if total - lastWindowEnd < Tuning.minNewAudio || total - start < Tuning.minWindow {
                Thread.sleep(forTimeInterval: 0.06)
                continue
            }

            let snap = audio.snapshot(from: start)
            guard !snap.samples.isEmpty else {
                Thread.sleep(forTimeInterval: 0.06)
                continue
            }
            let windowEnd = snap.start + Double(snap.samples.count) / LiveAudioBuffer.sampleRate
            lastWindowEnd = windowEnd
            // Речь ищем только в НОВОМ звуке (после границы): контекст слева речь содержит всегда.
            let newFrom = Int(max(currentBoundary() - snap.start, 0) * LiveAudioBuffer.sampleRate)
            let info = Self.analyze(snap.samples, speechFrom: newFrom)

            // Нового голоса нет и черновика нет: процесс не запускаем, окно не растёт.
            if !info.hasSpeech && !hasDraft() {
                raiseFloor(to: windowEnd - 1.0, limit: windowEnd)
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }

            let began = Date()
            let tokens = transcribe(samples: snap.samples, offset: snap.start)
            let took = Date().timeIntervalSince(began)
            if isCancelled { break }

            guard let tokens else {
                failures += 1
                if failures >= 3 {
                    giveUp("transcribe-cli не отвечает (3 неудачи подряд)")
                    break
                }
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }
            failures = 0
            latencies.append(took)
            if latencies.count > 20 { latencies.removeFirst() }

            let runIndex = apply(tokens, windowEnd: windowEnd, tailSilent: info.tailSilent, took: took)
            if runIndex == 1 || runIndex % 20 == 0 {
                let avg = latencies.reduce(0, +) / Double(latencies.count)
                AppLogger.shared.info("Live", "Проход #\(runIndex)",
                                      details: String(format: "окно %.1f с, прогон %.2f с (среднее %.2f с), слов в гипотезе %d",
                                                      windowEnd - snap.start, took, avg, tokens.count))
            }

            // Первые прогоны могут быть медленными (холодный старт) — оцениваем после четвёртого.
            if runIndex >= Tuning.slowRuns + 1 {
                let recent = latencies.suffix(Tuning.slowRuns)
                if recent.reduce(0, +) / Double(recent.count) > Tuning.slowLimit {
                    giveUp(String(format: "прогоны дольше %.1f с — для живого режима нужен резидентный движок", Tuning.slowLimit))
                    break
                }
            }

            let pause = Tuning.tickPause - took
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
        }
    }

    // MARK: LocalAgreement-2

    /// Возвращает номер прохода (с 1).
    private func apply(_ tokens: [Token], windowEnd: Double, tailSilent: Bool, took: Double) -> Int {
        lock.lock()
        guard !cancelled else { lock.unlock(); return statRuns }
        statRuns += 1
        statLatency += took
        let runIndex = statRuns

        // 1. Слова левого контекста уже зафиксированы — отбрасываем по времени (середина слова левее границы).
        var hyp = tokens.filter { ($0.start + $0.end) / 2 >= boundary }
        // Страховка: тайминги в соседних окнах могут чуть «плыть» — тогда то же слово вернулось бы дублем.
        if let first = hyp.first, let last = committed.last,
           Self.norm(first.text) == Self.norm(last.text), first.start < boundary + 0.35 {
            hyp.removeFirst()
        }

        // 2. LocalAgreement-2: общий префикс с прошлой гипотезой фиксируется.
        var agreed = 0
        let common = min(hyp.count, draft.count)
        while agreed < common && Self.norm(hyp[agreed].text) == Self.norm(draft[agreed].text) { agreed += 1 }

        if tailSilent {
            // Пауза в речи: слова уже не изменятся.
            agreed = hyp.count
        } else if windowEnd - windowStart > Tuning.maxWindow {
            // Окно слишком длинное: фиксируем всё, кроме трёх последних слов.
            agreed = max(agreed, hyp.count - 3)
        }
        agreed = max(0, min(agreed, hyp.count))

        if agreed > 0 {
            committed.append(contentsOf: hyp[0..<agreed])
            boundary = max(boundary, hyp[agreed - 1].end)
            hyp.removeFirst(agreed)
            updateContextStartLocked()
        }
        draft = hyp

        let committedTexts = committed.map { $0.text }
        let draftTexts = draft.map { $0.text }
        let trimPoint = windowStart
        lock.unlock()

        audio.trim(before: trimPoint)
        OverlayPanelPresenter.updateLive(committed: committedTexts, draft: draftTexts)
        return runIndex
    }

    /// Окно начинается на начале одного из последних зафиксированных слов (не режем слово пополам).
    /// Вызывать под замком.
    private func updateContextStartLocked() {
        var k = committed.count
        let limit = max(0, committed.count - Tuning.contextWords)
        while k > limit && boundary - committed[k - 1].start <= Tuning.contextSeconds { k -= 1 }
        let candidate = k < committed.count ? committed[k].start - 0.06 : boundary
        windowStart = max(windowStart, candidate, windowFloor, 0)
    }

    // MARK: Распознавание окна

    /// Единственное место, зависящее от движка. Сейчас — отдельный процесс `transcribe-cli`.
    /// nil — сбой (не запустился / отменён).
    private func transcribe(samples: [Float], offset: Double) -> [Token]? {
        guard Self.writeWav(samples, to: tempURL) else { return nil }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = ["-m", modelPath, "--timestamps", "word", tempURL.path]
        process.environment = AudioCapture.sanitizedCLIEnvironment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { return nil }

        lock.lock()
        self.process = process
        let wasCancelled = cancelled
        lock.unlock()
        if wasCancelled { process.terminate() }

        // Читаем до завершения процесса: иначе при большом выводе процесс блокируется на записи в pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        lock.lock()
        self.process = nil
        let nowCancelled = cancelled
        lock.unlock()
        if nowCancelled { return nil }

        let output = String(data: data, encoding: .utf8) ?? ""
        let duration = Double(samples.count) / LiveAudioBuffer.sampleRate
        return Self.parseTokens(output, offset: offset, duration: duration)
    }

    private static let tokenRegex = try? NSRegularExpression(
        pattern: #"\[\s*([0-9.]+)\s*->\s*([0-9.]+)\]\s*p=[0-9.eE+-]+\s*(.+)"#)

    /// Разбор строк вида `[ 0.20 -> 0.28] p=0.98 ▁при` в слова с таймингами.
    private static func parseTokens(_ output: String, offset: Double, duration: Double) -> [Token] {
        guard let regex = tokenRegex else { return [] }
        let ns = output as NSString
        var words: [Token] = []
        var current = ""
        var wStart = -1.0
        var wEnd = -1.0

        for m in regex.matches(in: output, range: NSRange(location: 0, length: ns.length)) where m.numberOfRanges == 4 {
            let s = Double(ns.substring(with: m.range(at: 1))) ?? -1
            let e = Double(ns.substring(with: m.range(at: 2))) ?? -1
            var body = ns.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            if body.hasPrefix("[_") && body.hasSuffix("_]") { continue }
            var newWord = false
            if body.hasPrefix("▁") {
                body = String(body.dropFirst())
                newWord = true
            }
            if current.isEmpty || newWord {
                if !current.isEmpty { words.append(Token(text: current, start: max(wStart, 0), end: max(wEnd, 0))) }
                current = body
                wStart = s
                wEnd = e
            } else {
                current += body
                wEnd = e
            }
        }
        if !current.isEmpty { words.append(Token(text: current, start: max(wStart, 0), end: max(wEnd, 0))) }

        // Страховка: если тайминги пришли в миллисекундах.
        if let last = words.last, last.end > max(duration, 1) * 20 {
            words = words.map { Token(text: $0.text, start: $0.start / 1000, end: $0.end / 1000) }
        }
        return words.compactMap { w in
            let cleaned = clean(w.text)
            guard !cleaned.isEmpty else { return nil }
            return Token(text: cleaned, start: w.start + offset, end: max(w.end, w.start + 0.08) + offset)
        }
    }

    // MARK: Помощники

    /// Слово для превью: строчные буквы, без знаков препинания (дефис внутри слова остаётся).
    private static func clean(_ text: String) -> String {
        let kept = text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return kept.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Слово без регистра и знаков препинания: «Привет,» и «привет» — одно и то же.
    private static func norm(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Есть ли речь в звуке начиная с `speechFrom` (индекс сэмпла) и тихо ли в самом конце окна.
    /// Блоки по 100 мс считаются от конца окна.
    private static func analyze(_ s: [Float], speechFrom: Int) -> (hasSpeech: Bool, tailSilent: Bool) {
        let block = 1600
        guard s.count >= block else { return (false, true) }
        var hasSpeech = false
        var tailLoud = false
        var index = 0
        var end = s.count
        while end - block >= 0 {
            var sum: Float = 0
            for j in (end - block)..<end { sum += s[j] * s[j] }
            let rms = (sum / Float(block)).squareRoot()
            if rms > Tuning.speechThreshold {
                if end > speechFrom { hasSpeech = true }
                if index < Tuning.tailSilenceBlocks { tailLoud = true }
            }
            index += 1
            end -= block
            // Дальше только контекст слева: хвост уже оценён, нового голоса там быть не может.
            if end <= speechFrom && index >= Tuning.tailSilenceBlocks { break }
        }
        let tailSilent = index >= Tuning.tailSilenceBlocks && !tailLoud
        return (hasSpeech, tailSilent)
    }

    private static func writeWav(_ samples: [Float], to url: URL) -> Bool {
        guard !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: LiveAudioBuffer.sampleRate,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else { return false }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                memcpy(destination, base, samples.count * MemoryLayout<Float>.size)
            }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try? FileManager.default.removeItem(at: url)
            // Файл закрывается при выходе из области видимости — до запуска CLI.
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return true
        } catch {
            return false
        }
    }
}
