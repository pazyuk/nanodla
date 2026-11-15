import Foundation

/// Предложение «что это за сигнал»: декодер с готовыми настройками.
public struct Guess: Sendable, Identifiable {
    public let title: String              // «UART 115200 8N1», «I2C», «SPI mode 0», «Меандр 1 кГц, 50 %»
    public let decoder: String?           // id декодера sigrok; nil — меандр/ШИМ, декодер не нужен
    /// Канал декодера → номер канала анализатора, как в `Sigrok.decode`.
    /// Для decoder == nil — единственная запись ["signal": канал].
    public let channels: [String: Int]
    public let options: [String: String]  // опции декодера, отличающиеся от умолчаний
    public let names: [Int: String]       // предлагаемые имена каналов: [1: "SCL", 2: "SDA"]
    public let confidence: Double         // 0…1; автоматически применять от `Guess.autoApply`
    public let evidence: String           // объяснение для пользователя
    /// Младший из занятых каналов анализатора (каждый канал — максимум в одном предложении).
    public var id: Int { channels.values.min() ?? -1 }
    /// Порог уверенности, от которого предложение можно применять без вопроса.
    public static let autoApply = 0.8
}

/// Блокирует (звать вне главного потока). Предложения по убыванию уверенности; каждый канал
/// анализатора — максимум в одном. Не бросает: без sigrok-cli (или если он падает) работает
/// на одной статистике фронтов и занижает уверенность.
public func detectProtocols(_ capture: Capture) -> [Guess] {
    detectProtocols(capture, useSigrok: Sigrok.cli != nil)
}

/// Пороги эвристик. Подобраны на синтетике — на реальных сигналах придётся подкручивать.
enum Tune {
    /// Сколько первых фронтов канала анализировать: 200 тыс. — это ≥ 20 тыс. байт UART, а проход дешёвый.
    static let maxEdges = 200_000
    /// Фрагмент для проверки декодером: sigrok-cli тратит ~0,1–0,3 с на 1 М сэмплов.
    static let fragmentLimit = 1_000_000
    /// …и не больше стольких фронтов: разбор вывода sigrok-cli линеен по числу аннотаций.
    static let fragmentEdges = 20_000
    /// Сколько битов (полупериодов такта) оставлять во фрагменте по обе стороны от фронта: больше кадра UART.
    static let fragmentKeep = 20
    /// До стольких сэмплов на бит (полупериод) прореживаем фрагмент: декодерам этого хватает с запасом.
    static let fragmentSamplesPerUnit = 16
    /// Ниже — не показываем вовсе (один байт UART даёт ≈ 0,15).
    static let minConfidence = 0.2
    /// Множитель уверенности без проверки декодером: чтобы не доходила до `Guess.autoApply` (0,97 × 0,75 = 0,73).
    static let noSigrok = 0.75

    /// Стандартные скорости UART; соседние различаются минимум на 8,5 % (28800 и 31250).
    static let uartRates = [300, 600, 1200, 2400, 4800, 9600, 14400, 19200, 28800, 31250, 38400, 57600, 74880,
                            115200, 230400, 250000, 460800, 500000, 921600, 1_000_000, 1_500_000, 2_000_000, 3_000_000]
    /// Допуск до стандартной скорости: меньше половины минимального шага между соседними (8,5 %).
    static let uartRateTolerance = 0.035
    /// Меньше сэмплов на бит — кадр из 10 бит не выборается надёжно (3 М бод на 8 МГц — 2,67).
    static let uartMinSamplesPerBit = 2.5
    /// Допустимая доля кадров с ошибкой (захват начался посреди байта, помеха). При меньше чем
    /// 20 кадрах любая ошибка — отказ: одинокий SCL от I2C давал «UART 8E1» с 1 ошибкой на 16 кадров.
    static let uartMaxErrorRate = 0.05
    /// От стольких кадров требуем хотя бы `uartMinDistinct` разных байтов: такт (SCL, CLK),
    /// разобранный как UART, даёт одни 0x55 и ещё одно значение на хвосте пачки.
    static let uartDistinctFrames = 6, uartMinDistinct = 3
    /// Минимальная доля импульсов шире одного бита: у такта и одиночных импульсов их нет вовсе,
    /// у текста — около половины.
    static let uartMinWideShare = 0.1
    /// Потолок уверенности UART: с печатным текстом и без.
    static let uartCapText = 0.97, uartCap = 0.9
    /// Доля печатных байтов, с которой данные считаются текстом.
    static let uartTextShare = 0.9
    /// Уверенность растёт как 1 − 2^(−байт/4): 4 байта — половина потолка, 16 — 94 %.
    static let uartHalfFrames = 4.0
    /// Скорость не из списка — подозрительно.
    static let uartOddRate = 0.8
    /// 7E1/7O1: столько кадров и разных значений подряд с одинаковой чётностью случайно не бывает (2⁻¹⁶).
    static let uart7Frames = 16, uart7Distinct = 8

    /// Потолок уверенности I2C; растёт как 1 − 2^(−байт).
    static let i2cCap = 0.95

    /// Пауза в такте SPI длиннее стольких полупериодов — граница пачки.
    static let spiGap = 3
    /// Минимум фронтов данных внутри пачек (случайное совпадение фазы шести фронтов — 2⁻⁵).
    static let spiMinDataEdges = 6
    /// Доля фронтов данных, привязанных к одному и тому же фронту такта.
    static let spiAligned = 0.95
    /// Потолок уверенности SPI с CS и без (без CS декодер может съехать по границе байта —
    /// автоматически такое не применяем).
    static let spiCapCS = 0.9, spiCap = 0.7

    /// Меандр: минимум периодов и допуск на ширину импульса (сэмплы / доля).
    static let squareMinPeriods = 5
    static let squareJitter = 1.5, squareJitterShare = 0.02
    static let squareCap = 0.9
}

/// useSigrok = false — только статистика (ветка «sigrok-cli не установлен»; нужна и тестам).
func detectProtocols(_ cap: Capture, useSigrok: Bool) -> [Guess] {
    guard cap.samples.count > 1 else { return [] }
    var free = (0..<channelCount).filter { !cap.edges[$0].isEmpty }.map { Chan(cap, $0) }
    var out = [Guess]()
    func take(_ g: Guess) {
        out.append(g)
        free.removeAll { g.channels.values.contains($0.ch) }
    }

    // I2C — первым: у него самая жёсткая структура (start/stop и 9 тактов на байт).
    func isFree(_ c: Chan) -> Bool { free.contains { $0.ch == c.ch } }
    for scl in free {
        for sda in free where sda.ch != scl.ch && isFree(scl) && isFree(sda) {
            if let st = i2cStats(scl: scl, sda: sda), let g = i2cGuess(cap, scl, sda, st, useSigrok) { take(g) }
        }
    }
    // SPI
    for clk in free where isFree(clk) {
        if let k = spiClock(clk), let g = spiGuess(cap, k, free.filter { $0.ch != clk.ch }, useSigrok) { take(g) }
    }
    // Одиночные каналы: сначала меандр (поток 'U' по UART от него неотличим), потом UART.
    for c in free {
        if let g = squareGuess(cap, c) ?? uartGuess(cap, c, useSigrok) { out.append(g) }
    }
    return out.filter { $0.confidence >= Tune.minConfidence }
        .sorted { ($1.confidence, $0.id) < ($0.confidence, $1.id) }
}

// MARK: - Канал

/// Фронты одного канала (не больше `Tune.maxEdges`) и окно, которое они покрывают.
private struct Chan {
    let ch: Int
    let e: [Int]
    let high0: Bool   // уровень в начале захвата
    let end: Int      // конец окна анализа, сэмпл

    init(_ c: Capture, _ ch: Int) {
        let all = c.edges[ch]
        self.ch = ch
        e = Array(all.prefix(Tune.maxEdges))
        end = all.count > Tune.maxEdges ? all[Tune.maxEdges] : c.samples.count
        high0 = c.samples[0] & (1 << ch) != 0
    }

    /// Сколько фронтов на сэмплах ≤ s
    func count(_ s: Int) -> Int {
        var lo = 0, hi = e.count
        while lo < hi {
            let m = (lo + hi) / 2
            if e[m] <= s { lo = m + 1 } else { hi = m }
        }
        return lo
    }

    /// Уровень после i фронтов
    func level(after i: Int) -> Bool { high0 != (i & 1 == 1) }

    /// Ширины участков между фронтами; участок i идёт после фронта i
    var widths: [Int] { zip(e.dropFirst(), e).map { $0 - $1 } }

    /// Уровень покоя — уровень самого длинного участка
    var idleHigh: Bool {
        var best = e[0], lvl = high0
        for i in e.indices {
            let w = (i + 1 < e.count ? e[i + 1] : end) - e[i]
            if w > best { best = w; lvl = level(after: i + 1) }
        }
        return lvl
    }
}

private func median(_ a: [Int]) -> Int { a.sorted()[a.count / 2] }

/// Кусок захвата для проверки декодером: участки вокруг фронтов каналов `chs`, длинные паузы выброшены. Номера сэмплов в аннотациях после этого не имеют
/// смысла — их только считаем. unit — длительность бита (полупериода такта) в сэмплах: вокруг
/// фронта оставляем по `fragmentKeep` таких, а если сэмплов на бит с избытком — прореживаем
/// (иначе медленный UART на 24 МГц не влезает во фрагмент; побочный эффект — иголки в один сэмпл
/// из фрагмента пропадают, и проверка их не видит). start — с какого сэмпла начинать;
/// truncated — захват вошёл не весь (последний кадр может быть оборван).
private func fragment(_ c: Capture, _ chs: [Int], unit: Int, start: Int) -> (Capture, truncated: Bool) {
    let n = c.samples.count, keep = max(Tune.fragmentKeep * unit, 2)
    var step = max(1, unit / Tune.fragmentSamplesPerUnit)
    while c.samplerate % step != 0 { step -= 1 }   // частота фрагмента должна остаться целой
    var out = [UInt8]()
    var idx = chs.map { ch in c.edges[ch].firstIndex { $0 >= start } ?? c.edges[ch].count }
    var from = -1, to = -1, used = 0, truncated = true
    func flush() { out += stride(from: from, to: to, by: step).map { c.samples[$0] } }
    while out.count + (to - from) / step < Tune.fragmentLimit, used < Tune.fragmentEdges {
        var next = Int.max, k = -1
        for (i, ch) in chs.enumerated() where idx[i] < c.edges[ch].count && c.edges[ch][idx[i]] < next {
            next = c.edges[ch][idx[i]]
            k = i
        }
        guard k >= 0 else { truncated = false; break }
        idx[k] += 1
        used += 1
        if from >= 0, next - keep > to {
            flush()
            from = -1
        }
        if from < 0 { from = max(start, next - keep) }
        to = min(n, next + keep)
    }
    if from >= 0 { flush() }
    return (Capture(samplerate: c.samplerate / step, samples: out), truncated)
}

private func decode(_ cap: Capture, _ decoder: String, _ channels: [String: Int],
                    _ options: [String: String], unit: Int, start: Int = 0) -> (ann: [Annotation], truncated: Bool)? {
    let (part, truncated) = fragment(cap, Array(channels.values), unit: unit, start: start)
    guard let ann = try? Sigrok.decode(part, decoder: decoder, channels: channels, options: options)
    else { return nil }
    return (ann, truncated)
}

private func unverified(_ evidence: String) -> String { L("%@; без проверки декодером sigrok", evidence) }

// MARK: - UART

/// Длительность бита (в сэмплах) по импульсам активного уровня — они всегда кратны биту,
/// в отличие от пауз между байтами. wide — доля импульсов шире одного бита.
private func uartBit(_ c: Chan, idleHigh: Bool) -> (bit: Double, wide: Double)? {
    let w = c.widths.enumerated().filter { c.level(after: $0.offset + 1) != idleHigh }.map(\.element).sorted()
    guard !w.isEmpty else { return nil }
    let lo = w[w.count / 50]   // 2-й процентиль: одиночная иголка не должна задавать скорость
    let short = w.filter { $0 >= lo && Double($0) <= 1.5 * Double(lo) }
    var bit = Double(short.reduce(0, +)) / Double(short.count)
    var wide = 0.0
    for _ in 0..<2 {   // уточнение: все импульсы до 10 бит — целое число бит
        var sw = 0.0, sk = 0.0, nw = 0.0, cnt = 0.0
        for x in w where x >= lo && Double(x) <= 10.5 * bit {
            let k = max(1, (Double(x) / bit).rounded())
            sw += Double(x); sk += k; cnt += 1
            if k >= 2 { nw += 1 }
        }
        bit = sw / sk
        wide = nw / cnt
    }
    return (bit, wide)
}

/// Номер первого фронта после паузы не короче кадра (11 бит): с него разбор заведомо синхронен.
/// Захват без триггера начинается посреди байта, и в плотном потоке разбор «с нуля» плодит
/// ошибки кадра до первой паузы. Паузы нет — 0.
private func uartSync(_ c: Chan, bit: Double, idleHigh: Bool) -> Int {
    let gap = Int(11 * bit)
    if c.high0 == idleHigh && c.e[0] >= gap { return 0 }
    return (1..<c.e.count).first { c.level(after: $0) == idleHigh && c.e[$0] - c.e[$0 - 1] >= gap } ?? 0
}

/// Разбор кадров по фронтам начиная с фронта `from`: выборка в середине каждого бита.
/// parity: 0 нет, 1 odd, 2 even.
private func uartFit(_ c: Chan, bit: Double, idleHigh: Bool, parity: Int, from: Int)
    -> (frames: Int, errors: Int, bytes: [UInt8]) {
    var frames = 0, errors = 0, bytes = [UInt8]()
    let n = c.e.count, nb = 10 + (parity > 0 ? 1 : 0)
    var i = from
    while i < n {
        guard c.level(after: i + 1) != idleHigh else { i += 1; continue }   // не стартовый фронт
        // Фронт записан на первом сэмпле с новым уровнем — в среднем он был на полсэмпла раньше.
        let t0 = Double(c.e[i]) - 0.5
        guard t0 + (Double(nb) - 0.5) * bit < Double(c.end) else { break }
        var j = i + 1, v = 0, ones = 0, bad = false
        for k in 0..<nb {
            let pos = Int((t0 + (Double(k) + 0.5) * bit).rounded())
            while j < n && c.e[j] <= pos { j += 1 }
            let one = c.level(after: j) == idleHigh
            if k == 0 { if one { bad = true; break } }                      // иголка вместо старта
            else if k <= 8 { if one { v |= 1 << (k - 1); ones += 1 } }
            else if parity > 0 && k == 9 { if (ones + (one ? 1 : 0)) % 2 != (parity == 1 ? 1 : 0) { bad = true } }
            else if !one { bad = true }                                     // стоп-бит
        }
        frames += 1
        if bad { errors += 1 } else { bytes.append(UInt8(v)) }
        i = max(j, i + 1)
    }
    return (frames, errors, bytes)
}

private func uartConfidence(frames: Int, errors: Int, bytes: [UInt8], standard: Bool) -> (Double, printable: Int) {
    let text = bytes.filter { (0x20...0x7E).contains($0) || [9, 10, 13].contains($0) }.count
    let share = bytes.isEmpty ? 0 : Double(text) / Double(bytes.count)
    // На границе допустимой доли ошибок уверенность падает вдвое.
    var conf = (share >= Tune.uartTextShare ? Tune.uartCapText : Tune.uartCap)
        * (1 - pow(2, -Double(frames - errors) / Tune.uartHalfFrames))
        * (1 - 0.5 * Double(errors) / (Tune.uartMaxErrorRate * Double(max(frames, 1))))
    if !standard { conf *= Tune.uartOddRate }
    return (conf, Int((share * 100).rounded()))
}

private func uartGuess(_ cap: Capture, _ c: Chan, _ useSigrok: Bool) -> Guess? {
    // Гипотезы: полярность × чётность; ничья — в пользу более простой (покой по самому длинному участку, 8N1).
    var best: (score: Int, idleHigh: Bool, baud: Int, std: Bool, parity: Int, sync: Int,
               fit: (frames: Int, errors: Int, bytes: [UInt8]))?
    for idleHigh in [c.idleHigh, !c.idleHigh] {
        guard let (t, wide) = uartBit(c, idleHigh: idleHigh),
              t >= Tune.uartMinSamplesPerBit, wide >= Tune.uartMinWideShare else { continue }
        let measured = Double(cap.samplerate) / t
        let near = Tune.uartRates.min { abs(Double($0) - measured) < abs(Double($1) - measured) }!
        let std = abs(Double(near) - measured) <= Tune.uartRateTolerance * measured
        let mag = pow(10, floor(log10(measured)) - 2)   // нестандартную округляем до трёх значащих цифр
        let baud = std ? near : Int((measured / mag).rounded() * mag)
        let bit = Double(cap.samplerate) / Double(baud)
        let sync = uartSync(c, bit: bit, idleHigh: idleHigh)
        for parity in [0, 2, 1] {
            let fit = uartFit(c, bit: bit, idleHigh: idleHigh, parity: parity, from: sync)
            let score = fit.frames - 20 * fit.errors   // ошибка кадра «стоит» 20 хороших кадров
            if fit.frames > 0, score > best?.score ?? Int.min {
                best = (score, idleHigh, baud, std, parity, sync, fit)
            }
        }
    }
    guard var b = best else { return nil }
    var frames = b.fit.frames, errors = b.fit.errors, bytes = b.fit.bytes
    // 7E1/7O1 читается как 8N1 без ошибок кадра; выдаёт его одинаковая чётность всех байтов.
    var dataBits = 8
    if b.parity == 0, errors == 0, frames >= Tune.uart7Frames, Set(bytes).count >= Tune.uart7Distinct {
        let odd = bytes.filter { $0.nonzeroBitCount % 2 == 1 }.count
        if odd == 0 || odd == bytes.count {
            dataBits = 7
            b.parity = odd == 0 ? 2 : 1
            bytes = bytes.map { $0 & 0x7F }
        }
    }
    func plausible() -> Bool {
        Double(errors) <= Tune.uartMaxErrorRate * Double(frames)
            && (frames < Tune.uartDistinctFrames || Set(bytes).count >= Tune.uartMinDistinct)
    }
    guard frames > 0, plausible() else { return nil }

    var options = [String: String]()
    if b.baud != 115200 { options["baudrate"] = String(b.baud) }
    if dataBits != 8 { options["data_bits"] = String(dataBits) }
    if b.parity > 0 { options["parity"] = b.parity == 1 ? "odd" : "even" }
    if !b.idleHigh { options["invert_rx"] = "yes" }

    var verified = false
    let bit = Double(cap.samplerate) / Double(b.baud)
    if useSigrok, let (ann, truncated) = decode(cap, "uart", ["rx": c.ch], options, unit: Int(bit),
                                                start: max(0, c.e[b.sync] - Int(10 * bit))) {
        frames = ann.filter { $0.cls == "rx-data" }.count
        errors = ann.filter { ["rx-warnings", "rx-parity-err", "rx-break"].contains($0.cls) }.count
        if truncated { errors = max(0, errors - 1) }   // оборванный на краю фрагмента кадр
        bytes = ann.filter { $0.cls == "rx-data" }.compactMap { UInt8($0.text, radix: 16) }
        guard frames > 0, plausible() else { return nil }
        verified = true
    }
    let rated = uartConfidence(frames: frames, errors: errors, bytes: bytes, standard: b.std)
    var conf = rated.0
    let printable = rated.printable
    var evidence = errors == 0
        ? L("%lld байт без ошибок кадра, %lld %% печатных", frames, printable)
        : L("%lld байт, ошибок кадра или чётности: %lld, %lld %% печатных", frames, errors, printable)
    if !b.std { evidence = L("%@; нестандартная скорость", evidence) }
    if !verified {
        conf *= Tune.noSigrok
        evidence = unverified(evidence)
    }
    let format = "UART \(b.baud) \(dataBits)\(["N", "O", "E"][b.parity])1"
    return Guess(title: b.idleHigh ? format : L("%@, инвертирован", format),
                 decoder: "uart", channels: ["rx": c.ch], options: options, names: [c.ch: "UART"],
                 confidence: conf, evidence: evidence)
}

// MARK: - I2C

/// Структура шины по фронтам: SDA при высоком SCL меняется только в start/stop, а между ними —
/// целое число байт по 9 тактов. good/bad — участки start…stop/повторный start.
private func i2cStats(scl: Chan, sda: Chan) -> (good: Int, bad: Int, bytes: Int)? {
    guard sda.e.count <= scl.e.count + 2, scl.idleHigh, sda.idleHigh else { return nil }
    let end = min(scl.end, sda.end)
    var good = 0, bad = 0, bytes = 0
    var startAt: Int?, stopAt: Int?   // сколько фронтов SCL было к моменту start/stop
    for (j, s) in sda.e.enumerated() {
        if s >= end { break }
        let c = scl.count(s)
        if c > 0 && scl.e[c - 1] == s { continue }      // фронты на одном сэмпле — считаем сменой данных
        guard scl.level(after: c) else { continue }     // SCL низкий: обычная смена данных
        if let a = startAt {
            let n = c - a - 2                           // спад после start и подъём перед stop — не такты
            if n >= 18 && n % 18 == 0 { good += 1; bytes += n / 18 } else { bad += 1 }   // 18 фронтов на байт с ACK
        } else if let z = stopAt, c != z {
            bad += 1                                    // такт между stop и start
        }
        let isStart = !sda.level(after: j + 1)          // SDA упала — start, выросла — stop
        startAt = isStart ? c : nil
        stopAt = isStart ? nil : c
        if bad > 3 && bad > good { return nil }
    }
    return good > 0 && bad * 10 <= good ? (good, bad, bytes) : nil
}

private func i2cGuess(_ cap: Capture, _ scl: Chan, _ sda: Chan,
                      _ st: (good: Int, bad: Int, bytes: Int), _ useSigrok: Bool) -> Guess? {
    let channels = ["scl": scl.ch, "sda": sda.ch]
    var bytes = st.bytes
    var evidence = L("транзакций: %lld, байт: %lld", st.good, bytes)
    var factor = Tune.noSigrok
    if useSigrok, let (ann, _) = decode(cap, "i2c", channels, [:], unit: median(scl.widths)) {
        func n(_ cls: String...) -> Int { ann.filter { cls.contains($0.cls) }.count }
        bytes = n("ack", "nack")   // классы address-* декодер выдаёт дважды (адрес и бит R/W) — считаем по ACK
        guard bytes > 0 else { return nil }
        evidence = L("транзакций: %lld, байт: %lld, ACK: %lld, NACK: %lld",
                     n("start", "repeat-start"), bytes, n("ack"), n("nack"))
        factor = 1
    } else {
        evidence = unverified(evidence)
    }
    let conf = Tune.i2cCap * (1 - pow(2, -Double(bytes))) * (1 - Double(st.bad) / Double(st.good + st.bad)) * factor
    return Guess(title: "I2C", decoder: "i2c", channels: channels, options: [:],
                 names: [scl.ch: "SCL", sda.ch: "SDA"], confidence: conf, evidence: evidence)
}

// MARK: - SPI

/// Такт SPI: пачки регулярных импульсов, в каждой — число импульсов, кратное 8.
private struct SPIClock {
    let c: Chan
    let half: Int               // полупериод, сэмплы
    let bursts: [Range<Int>]    // диапазоны номеров фронтов; включая оборванные краем захвата
    let idleHigh: Bool          // CPOL
    let bytes: Int
}

private func spiClock(_ c: Chan) -> SPIClock? {
    guard c.e.count >= 16 else { return nil }
    let w = c.widths, half = median(w), gap = Tune.spiGap * half
    var bursts = [Range<Int>](), a = 0
    for i in w.indices where w[i] > gap {
        bursts.append(a..<(i + 1))
        a = i + 1
    }
    bursts.append(a..<c.e.count)
    // Пачки, оборванные началом/концом захвата, не проверяем. Единственная пачка обязана быть
    // с паузами по обе стороны: иначе это непрерывный меандр, а не такт SPI.
    var full = bursts
    let cutHead = c.e[0] <= gap, cutTail = c.end - c.e.last! <= gap
    if bursts.count == 1 {
        guard !cutHead, !cutTail else { return nil }
    } else {
        if cutTail, full.last!.count % 16 != 0 { full.removeLast() }
        if cutHead, full[0].count % 16 != 0 { full.removeFirst() }
    }
    guard let first = full.first else { return nil }
    let idleHigh = c.level(after: first.lowerBound)
    var bytes = 0
    for b in full {
        guard b.count % 16 == 0, c.level(after: b.lowerBound) == idleHigh,
              w[b.lowerBound..<(b.upperBound - 1)].allSatisfy({ $0 >= half / 2 - 1 }) else { return nil }
        bytes += b.count / 16
    }
    return SPIClock(c: c, half: half, bursts: bursts, idleHigh: idleHigh, bytes: bytes)
}

/// Линия данных: её фронты внутри пачек идут сразу за одним и тем же фронтом такта (сдвигающим).
/// Возвращает true, если сдвиг — по переднему фронту (CPHA = 1), и число фронтов внутри пачек.
private func spiData(_ d: Chan, _ k: SPIClock) -> (shiftOnLeading: Bool, edges: Int)? {
    guard d.end >= k.c.end else { return nil }
    // Фронт данных на сэмпл раньше фронта такта — тот же момент (перекос каналов); при такте
    // короче 4 сэмплов на полупериод такой допуск уже съел бы четверть периода.
    let slack = k.half >= 4 ? 1 : 0
    var lead = 0, trail = 0, outside = 0, b = 0
    for s in d.e {
        if s >= k.c.end { break }
        while b < k.bursts.count && k.c.e[k.bursts[b].upperBound - 1] < s { b += 1 }
        guard b < k.bursts.count, s + slack >= k.c.e[k.bursts[b].lowerBound] else { outside += 1; continue }
        // Предыдущий фронт такта передний, если до него такт был в покое.
        if k.c.level(after: k.c.count(s + slack) - 1) == k.idleHigh { lead += 1 } else { trail += 1 }
    }
    guard lead + trail >= Tune.spiMinDataEdges, outside <= 2 * k.bursts.count + 2,
          Double(max(lead, trail)) >= Tune.spiAligned * Double(lead + trail) else { return nil }
    return (lead > trail, lead + trail)
}

/// CS: не меняется внутри пачек, во всех пачках один уровень, и каждый его активный участок
/// содержит хотя бы одну пачку. Возвращает true для активного высокого.
private func spiCS(_ s: Chan, _ k: SPIClock) -> Bool? {
    guard s.end >= k.c.end, s.e.count <= 2 * k.bursts.count + 2 else { return nil }
    var hit = Set<Int>(), active: Bool?
    for b in k.bursts {
        let a = s.count(k.c.e[b.lowerBound])
        guard a == s.count(k.c.e[b.upperBound - 1] - 1) else { return nil }
        let lvl = s.level(after: a)
        guard active == nil || active == lvl else { return nil }
        active = lvl
        hit.insert(a)
    }
    let stretches = (0...s.count(k.c.end - 1)).filter { s.level(after: $0) == active }.count
    return stretches == hit.count ? active : nil
}

private func spiGuess(_ cap: Capture, _ k: SPIClock, _ others: [Chan], _ useSigrok: Bool) -> Guess? {
    // Линии данных — не больше двух, с тем же сдвигающим фронтом, что у самой «живой».
    let data = others.compactMap { d in spiData(d, k).map { (d, $0.shiftOnLeading, $0.edges) } }
    guard let main = data.max(by: { $0.2 < $1.2 }) else { return nil }
    let lines = data.filter { $0.1 == main.1 }.sorted { $0.2 > $1.2 }.prefix(2).map(\.0).sorted { $0.ch < $1.ch }
    let cs = others.lazy.filter { o in !lines.contains { $0.ch == o.ch } }
        .compactMap { o in spiCS(o, k).map { (o, $0) } }.first

    var channels = ["clk": k.c.ch, "mosi": lines[0].ch], names = [k.c.ch: "CLK", lines[0].ch: "MOSI"]
    var options = [String: String]()
    var notes = [L("байт: %lld, пачек: %lld", k.bytes, k.bursts.count)]
    if lines.count > 1 {
        channels["miso"] = lines[1].ch
        names[lines[1].ch] = "MISO"
        notes.append(L("MOSI и MISO различить нельзя — возможно, их надо поменять местами"))
    } else {
        notes.append(L("линия данных названа MOSI условно — может быть и MISO"))
    }
    if let (c, activeHigh) = cs {
        channels["cs"] = c.ch
        names[c.ch] = "CS"
        if activeHigh { options["cs_polarity"] = "active-high" }
        notes.append(activeHigh ? L("CS активен высоким") : L("CS активен низким"))
    } else {
        notes.append(L("CS не найден — границы байтов могут съехать"))
    }
    if k.idleHigh { options["cpol"] = "1" }
    if main.1 { options["cpha"] = "1" }

    // Декодер SPI ошибок не выдаёт: уверенность — из структуры, декодер лишь подтверждает, что
    // с этими настройками получаются байты.
    var conf = (cs != nil ? Tune.spiCapCS : Tune.spiCap) * (1 - pow(2, -Double(k.bytes)))
    var evidence = notes.joined(separator: "; ")
    if useSigrok, let (ann, _) = decode(cap, "spi", channels, options, unit: k.half) {
        let words = ann.filter { $0.cls == "mosi-data" }.map(\.text)
        guard !words.isEmpty else { return nil }
        evidence += "; " + L("начало: %@", words.prefix(8).joined(separator: " "))
    } else {
        conf *= Tune.noSigrok
        evidence = unverified(evidence)
    }
    return Guess(title: "SPI mode \((k.idleHigh ? 2 : 0) + (main.1 ? 1 : 0))", decoder: "spi",
                 channels: channels, options: options, names: names, confidence: conf, evidence: evidence)
}

// MARK: - Меандр / ШИМ

private func squareGuess(_ cap: Capture, _ c: Chan) -> Guess? {
    let w = c.widths
    guard w.count >= 2 * Tune.squareMinPeriods else { return nil }
    // Участки чередуются: чётные — один уровень, нечётные — другой; внутри уровня все ширины равны.
    let a = median(stride(from: 0, to: w.count, by: 2).map { w[$0] })
    let b = median(stride(from: 1, to: w.count, by: 2).map { w[$0] })
    func same(_ x: Int, _ m: Int) -> Bool {
        abs(Double(x - m)) <= max(Tune.squareJitter, Tune.squareJitterShare * Double(m))
    }
    // …и сигнал идёт весь захват: пачка импульсов — не меандр (это, например, такт SPI).
    guard w.indices.allSatisfy({ same(w[$0], $0 % 2 == 0 ? a : b) }),
          c.e[0] <= a + b + 2, c.end - c.e.last! <= a + b + 2 else { return nil }
    let pairs = w.count / 2   // целое число периодов
    let period = Double(c.e[2 * pairs] - c.e[0]) / Double(pairs)
    let high = c.level(after: 1) ? a : b
    let duty = Int((100 * Double(high) / Double(a + b)).rounded())
    let hz = Double(cap.samplerate) / period
    let v = String(format: "%.3g", hz >= 999_500 ? hz / 1e6 : hz >= 999.5 ? hz / 1e3 : hz)
    let freq = hz >= 999_500 ? L("%@ МГц", v) : hz >= 999.5 ? L("%@ кГц", v) : L("%@ Гц", v)
    return Guess(title: (48...52).contains(duty) ? L("Меандр %@, %lld %%", freq, duty) : L("ШИМ %@, %lld %%", freq, duty),
                 decoder: nil, channels: ["signal": c.ch], options: [:], names: [:],
                 confidence: Tune.squareCap * (1 - pow(2, -Double(pairs) / 2)),
                 evidence: L("%lld периодов подряд без сбоев", pairs))
}
