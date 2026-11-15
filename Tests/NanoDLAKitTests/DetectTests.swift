import XCTest
@testable import NanoDLAKit

/// Генератор тестовых сигналов: уровень канала задаётся «с момента t и до конца», запись идёт вперёд по времени.
private struct Sig {
    let sr: Int
    private let idle: UInt8, count: Int
    private var events = [(s: Int, ch: Int, high: Bool)]()

    /// idle — уровни покоя всех каналов (по умолчанию все единицы, как у неподключённых входов)
    init(_ sr: Int, _ seconds: Double, idle: UInt8 = 0xFF) {
        self.sr = sr
        self.idle = idle
        count = Int(seconds * Double(sr))
    }

    /// Уровень канала с момента t (до следующего set для этого канала, более позднего по времени)
    mutating func set(_ ch: Int, _ high: Bool, _ t: Double) {
        events.append((min(count, max(0, Int((t * Double(sr)).rounded()))), ch, high))
    }

    var samples: [UInt8] {
        var buf = [UInt8](repeating: 0, count: count)
        var cur = idle, pos = 0
        // При равном времени побеждает более поздний вызов
        for (_, e) in events.enumerated().sorted(by: { ($0.element.s, $0.offset) < ($1.element.s, $1.offset) }) {
            if e.s > pos {
                for i in pos..<e.s { buf[i] = cur }
                pos = e.s
            }
            if e.high { cur |= 1 << e.ch } else { cur &= ~(1 << e.ch) }
        }
        for i in pos..<count { buf[i] = cur }
        return buf
    }

    var capture: Capture { Capture(samplerate: sr, samples: samples) }

    /// UART, младший бит первым; parity: 0 нет, 1 odd, 2 even; gap — пауза между байтами, с. Возвращает время конца.
    @discardableResult
    mutating func uart(_ ch: Int, _ baud: Double, _ bytes: [UInt8], at t0: Double, bits: Int = 8,
                       parity: Int = 0, invert: Bool = false, gap: Double = 0) -> Double {
        let bit = 1 / baud
        var t = t0
        set(ch, !invert, 0)
        for byte in bytes {
            var levels = [false] + (0..<bits).map { byte & (1 << $0) != 0 }
            if parity > 0 { levels.append((byte & (bits == 7 ? 0x7F : 0xFF)).nonzeroBitCount % 2 == (parity == 1 ? 0 : 1)) }
            levels.append(true)
            for (k, v) in levels.enumerated() { set(ch, v != invert, t + Double(k) * bit) }
            t += Double(levels.count) * bit + gap
        }
        return t
    }

    /// SPI, старший бит первым. mode = CPOL·2 + CPHA. Возвращает время конца.
    @discardableResult
    mutating func spi(clk: Int, mosi: Int, cs: Int? = nil, csHigh: Bool = false, miso: Int? = nil,
                      mode: Int, hz: Double, _ bytes: [UInt8], misoBytes: [UInt8] = [],
                      at t0: Double, first: Bool = true) -> Double {
        let T = 1 / hz, cpol = mode & 2 != 0, cpha = mode & 1 != 0
        if first {
            set(clk, cpol, 0)
            set(mosi, false, 0)
            if let miso { set(miso, false, 0) }
            if let cs { set(cs, !csHigh, 0) }
        }
        if let cs { set(cs, csHigh, t0) }
        var t = t0 + T
        for (j, byte) in bytes.enumerated() {
            for k in 0..<8 {
                // CPHA=0: данные — за полпериода до переднего фронта; CPHA=1: вместе с передним фронтом
                set(mosi, byte & (0x80 >> k) != 0, t)
                if let miso { set(miso, misoBytes[j] & (0x80 >> k) != 0, t) }
                set(clk, !cpol, cpha ? t : t + T / 2)
                set(clk, cpol, cpha ? t + T / 2 : t + T)
                t += T
            }
        }
        set(mosi, false, t)
        if let miso { set(miso, false, t) }
        if let cs { set(cs, !csHigh, t + T) }
        return t + 2 * T
    }

    enum I2C { case start, stop, byte(UInt8, ack: Bool) }

    /// I2C: SDA меняется через четверть периода после спада SCL. Возвращает время конца.
    @discardableResult
    mutating func i2c(scl: Int, sda: Int, hz: Double, _ items: [I2C], at t0: Double) -> Double {
        let T = 1 / hz
        var t = t0
        for item in items {
            switch item {
            case .start:   // (повторный) start: SDA и SCL вверх, затем SDA падает при высоком SCL
                set(sda, true, t)
                set(scl, true, t + T / 4)
                set(sda, false, t + T / 2)
                set(scl, false, t + T)
                t += T
            case .stop:
                set(sda, false, t + T / 4)
                set(scl, true, t + T / 2)
                set(sda, true, t + T)
                t += 1.5 * T
            case .byte(let v, let ack):
                for bit in (0..<8).map({ v & (0x80 >> $0) != 0 }) + [!ack] {
                    set(sda, bit, t + T / 4)
                    set(scl, true, t + T / 2)
                    set(scl, false, t + T)
                    t += T
                }
            }
        }
        return t
    }

    mutating func square(_ ch: Int, hz: Double, duty: Double = 0.5, phase: Double = 0) {
        set(ch, false, 0)
        for k in 0...Int(Double(count) / Double(sr) * hz) {
            set(ch, true, (Double(k) + phase) / hz)
            set(ch, false, (Double(k) + phase + duty) / hz)
        }
    }
}

/// Детерминированный генератор случайных чисел — чтобы тесты были воспроизводимы.
private struct LCG: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return s >> 11 ^ s << 31
    }
}

private let text = Array("The quick brown fox jumps over the lazy dog. 0123456789\r\n".utf8)
private func binary(_ n: Int, seed: UInt64 = 1) -> [UInt8] {
    var g = LCG(s: seed)
    return (0..<n).map { _ in UInt8.random(in: 0...255, using: &g) }
}

final class DetectTests: XCTestCase {
    private var sigrok = true

    /// Запуск и строка для таблицы в отчёте (grep '^ROW'; в stderr — чтобы не перемешивалась с выводом XCTest).
    private func run(_ name: String, _ cap: Capture) -> [Guess] {
        let t = Date()
        let g = detectProtocols(cap, useSigrok: sigrok)
        let ms = Int(Date().timeIntervalSince(t) * 1000)
        if g.isEmpty { fputs("ROW|\(name)|—|—|\(ms) мс|\n", stderr) }
        for x in g {
            let ch = x.channels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            let opt = x.options.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            fputs("ROW|\(name)|\(x.title) [\(ch)] {\(opt)}|\(String(format: "%.2f", x.confidence))|\(ms) мс|\(x.evidence)\n", stderr)
        }
        // Инвариант: каждый канал — максимум в одном предложении, порядок — по убыванию уверенности.
        let used = g.flatMap { $0.channels.values }
        XCTAssertEqual(used.count, Set(used).count, name)
        XCTAssertEqual(g.map(\.confidence), g.map(\.confidence).sorted(by: >), name)
        return g
    }

    private func needSigrok() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
    }

    /// Ровно одно предложение UART с такими опциями; возвращает уверенность.
    @discardableResult
    private func expectUART(_ name: String, _ s: Sig, ch: Int, _ title: String, _ options: [String: String],
                            file: StaticString = #filePath, line: UInt = #line) -> Double {
        let g = run(name, s.capture)
        XCTAssertEqual(g.count, 1, name, file: file, line: line)
        guard let u = g.first else { return 0 }
        XCTAssertEqual(u.decoder, "uart", name, file: file, line: line)
        XCTAssertEqual(u.title, title, name, file: file, line: line)
        XCTAssertEqual(u.channels, ["rx": ch], name, file: file, line: line)
        XCTAssertEqual(u.options, options, name, file: file, line: line)
        return u.confidence
    }

    // MARK: Демо

    private func demo(_ sr: Int, periods: Int) -> Capture {
        Capture(samplerate: sr, samples: Array((0..<periods).map { _ in DemoSource.period(sr) }.joined()))
    }

    private func checkDemo(_ name: String, _ g: [Guess], auto: Bool) {
        XCTAssertEqual(g.count, 5, name)
        let by = Dictionary(uniqueKeysWithValues: g.map { ($0.id, $0) })
        XCTAssertEqual(by[0]?.title, "UART 115200 8N1", name)
        XCTAssertEqual(by[0]?.decoder, "uart", name)
        XCTAssertEqual(by[0]?.channels, ["rx": 0], name)
        XCTAssertEqual(by[0]?.options, [:], name)
        XCTAssertEqual(by[1]?.decoder, "i2c", name)
        XCTAssertEqual(by[1]?.channels, ["scl": 1, "sda": 2], name)
        XCTAssertEqual(by[1]?.names, [1: "SCL", 2: "SDA"], name)
        XCTAssertEqual(by[3]?.title, "SPI mode 0", name)
        XCTAssertEqual(by[3]?.channels, ["clk": 3, "mosi": 4, "cs": 5], name)
        XCTAssertEqual(by[3]?.options, [:], name)
        XCTAssertEqual(by[6]?.title, "Меандр 1 кГц, 50 %", name)
        XCTAssertEqual(by[7]?.title, "Меандр 10 кГц, 50 %", name)
        XCTAssertNil(by[6]?.decoder, name)
        XCTAssertEqual(by[7]?.channels, ["signal": 7], name)
        for x in g where x.decoder != nil {
            XCTAssertEqual(x.confidence >= Guess.autoApply, auto, "\(name): \(x.title) \(x.confidence)")
        }
    }

    func testDemo() throws {
        try needSigrok()
        checkDemo("демо 1 МГц × 4 периода", run("демо 1 МГц × 4 периода", demo(1_000_000, periods: 4)), auto: true)
        checkDemo("демо 24 МГц × 3 периода", run("демо 24 МГц × 3 периода", demo(24_000_000, periods: 3)), auto: true)
        // Один период (5 мс): протоколы найдены, а меандр 1 кГц — нет: в захвате меньше 5 его полных периодов.
        let one = run("демо 1 МГц × 1 период", demo(1_000_000, periods: 1))
        XCTAssertEqual(Set(one.map(\.id)), [0, 1, 3, 7])
    }

    /// Захват без триггера начинается где попало: посреди транзакции I2C, пачки SPI, байта UART.
    func testDemoFromTheMiddle() throws {
        try needSigrok()
        for (name, skip) in [("посреди I2C", 600), ("посреди SPI", 3100), ("посреди UART", 1000)] {
            let cap = Capture(samplerate: 1_000_000, samples: Array(demo(1_000_000, periods: 5).samples.dropFirst(skip)))
            checkDemo("демо, захват начат \(name)", run("демо, захват начат \(name)", cap), auto: true)
        }
    }

    /// Ветка «sigrok-cli не установлен»: те же предложения, но ни одно не дотягивает до автоприменения.
    func testDemoWithoutSigrok() {
        sigrok = false
        let g = run("демо 1 МГц × 4, без sigrok", demo(1_000_000, periods: 4))
        checkDemo("демо без sigrok", g, auto: false)
        XCTAssertTrue(g.filter { $0.decoder != nil }.allSatisfy { $0.confidence >= 0.5 })
    }

    // MARK: UART

    func testUARTRates() throws {
        try needSigrok()
        var s = Sig(1_000_000, 0.5)
        s.uart(3, 9600, text + text, at: 0.01)
        XCTAssertGreaterThanOrEqual(expectUART("UART 9600 @ 1 МГц", s, ch: 3, "UART 9600 8N1", ["baudrate": "9600"]), 0.9)

        s = Sig(1_000_000, 0.1)
        s.uart(5, 57600, text + text, at: 0.01)
        XCTAssertGreaterThanOrEqual(expectUART("UART 57600 @ 1 МГц", s, ch: 5, "UART 57600 8N1", ["baudrate": "57600"]), 0.9)

        s = Sig(8_000_000, 0.02)
        s.uart(0, 1_000_000, text + text, at: 0.001)
        XCTAssertGreaterThanOrEqual(expectUART("UART 1 М @ 8 МГц", s, ch: 0, "UART 1000000 8N1", ["baudrate": "1000000"]), 0.9)

        s = Sig(24_000_000, 0.02)
        s.uart(7, 2_000_000, text + text, at: 0.001)
        XCTAssertGreaterThanOrEqual(expectUART("UART 2 М @ 24 МГц", s, ch: 7, "UART 2000000 8N1", ["baudrate": "2000000"]), 0.9)

        s = Sig(1_000_000, 0.1)
        s.uart(2, 31250, binary(60), at: 0.01)
        let midi = expectUART("UART 31250 (MIDI), двоичные данные", s, ch: 2, "UART 31250 8N1", ["baudrate": "31250"])
        XCTAssertGreaterThanOrEqual(midi, Guess.autoApply)
        XCTAssertLessThanOrEqual(midi, Tune.uartCap)   // без текста — потолок ниже
    }

    func testUARTFormats() throws {
        try needSigrok()
        var s = Sig(1_000_000, 0.05, idle: 0)
        s.uart(1, 115200, text + text, at: 0.005, invert: true)
        XCTAssertGreaterThanOrEqual(expectUART("UART инвертированный", s, ch: 1, "UART 115200 8N1, инвертирован",
                                               ["invert_rx": "yes"]), 0.9)

        s = Sig(1_000_000, 0.05)
        s.uart(1, 115200, text + text, at: 0.005, parity: 2)
        XCTAssertGreaterThanOrEqual(expectUART("UART 8E1", s, ch: 1, "UART 115200 8E1", ["parity": "even"]), 0.9)

        s = Sig(1_000_000, 0.05)
        s.uart(1, 115200, text + text, at: 0.005, parity: 1)
        XCTAssertGreaterThanOrEqual(expectUART("UART 8O1", s, ch: 1, "UART 115200 8O1", ["parity": "odd"]), 0.9)

        s = Sig(1_000_000, 0.05)
        s.uart(1, 115200, text + text, at: 0.005, bits: 7, parity: 2)
        XCTAssertGreaterThanOrEqual(expectUART("UART 7E1", s, ch: 1, "UART 115200 7E1",
                                               ["parity": "even", "data_bits": "7"]), 0.9)

        // 8E1 с паузами между байтами: бит чётности не сливается со следующим стартом
        s = Sig(1_000_000, 0.5)
        s.uart(4, 19200, Array(text.prefix(40)), at: 0.005, parity: 2, gap: 0.005)
        XCTAssertGreaterThanOrEqual(expectUART("UART 19200 8E1 с паузами", s, ch: 4, "UART 19200 8E1",
                                               ["parity": "even", "baudrate": "19200"]), 0.9)
    }

    func testUARTSparseAndShort() throws {
        try needSigrok()
        // Редкие байты: 20 байт с паузами 45 мс
        var s = Sig(1_000_000, 1)
        s.uart(0, 115200, Array(text.prefix(20)), at: 0.02, gap: 0.045)
        XCTAssertGreaterThanOrEqual(expectUART("UART редкие байты (пауза 45 мс)", s, ch: 0, "UART 115200 8N1", [:]), 0.9)

        // Один байт: отказ или уверенность заведомо ниже автоприменения
        for (name, byte) in [("'A'", UInt8(0x41)), ("0x00", 0), ("'U'", 0x55)] {
            s = Sig(1_000_000, 0.05)
            s.uart(0, 115200, [byte], at: 0.01)
            let g = run("UART один байт \(name)", s.capture)
            XCTAssertTrue(g.allSatisfy { $0.confidence < 0.5 }, name)
        }
        // Три байта: предложение есть, но слабое
        s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, Array("OK\n".utf8), at: 0.01)
        let c = expectUART("UART три байта", s, ch: 0, "UART 115200 8N1", [:])
        XCTAssertLessThan(c, Guess.autoApply)

        // Захват начался посреди потока
        s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, text + text + text, at: 0)
        let cut = run("UART, захват с середины байта", Capture(samplerate: s.sr, samples: Array(s.samples.dropFirst(4321))))
        XCTAssertEqual(cut.map(\.title), ["UART 115200 8N1"])
        XCTAssertGreaterThanOrEqual(cut.first?.confidence ?? 0, 0.9)
    }

    func testUARTOddities() throws {
        try needSigrok()
        // Иголки в один сэмпл (наводки) посреди пауз и посреди байтов
        var s = Sig(24_000_000, 0.05)
        s.uart(0, 115200, text + text, at: 0.005)
        var buf = s.samples
        for i in [50_000, 130_007, 400_123, 700_001, 1_100_000] { buf[i] ^= 1 }
        var g = run("UART 115200 @ 24 МГц с пятью иголками", Capture(samplerate: s.sr, samples: buf))
        XCTAssertEqual(g.map(\.title), ["UART 115200 8N1"])
        // Фрагмент для проверки прорежен (208 сэмплов на бит → 16), иголки из него выпадают, поэтому
        // уверенность высокая, хотя на полном захвате декодер покажет на иголках ложные кадры.
        XCTAssertGreaterThan(g.first?.confidence ?? 0, 0.5)

        // Один и тот же байт с паузами: по правилу «мало разных байтов» — отказ (известное ограничение)
        s = Sig(1_000_000, 0.5)
        s.uart(0, 115200, [UInt8](repeating: 0x41, count: 30), at: 0.005, gap: 0.01)
        g = run("UART: 30 одинаковых байтов 'A'", s.capture)
        XCTAssertTrue(g.isEmpty)

        // Двоичные данные без текста и с парами одинаковых битов — определяется верно
        s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, [0x33, 0xCC, 0x0C, 0x30, 0xC3, 0x3C, 0xF0, 0x0F, 0x33, 0xCC, 0x0C, 0x30], at: 0.005, gap: 0.001)
        g = run("UART 115200: 12 байт 0x33, 0xCC… с паузами", s.capture)
        XCTAssertEqual(g.map(\.title), ["UART 115200 8N1"])
    }

    /// Известный провал: если во всех байтах все серии битов чётной длины (старт + младший бит = 0 и т. д.),
    /// сигнал — корректный UART на вдвое меньшей скорости, и выбирается именно она. Принципиально
    /// неразличимо; в реальных данных такого набора байтов практически не бывает.
    func testUARTHalfRateAmbiguity() throws {
        try needSigrok()
        var s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, [0xE6, 0x86, 0x9E, 0xF8, 0x98, 0xE0, 0x80, 0xFE, 0xE6, 0x86, 0x9E, 0xF8, 0x98, 0xE0, 0x80, 0xFE], at: 0.005, gap: 0.001)
        let g = run("UART 115200, все серии битов чётные (0xE6, 0x86…)", s.capture)
        XCTExpectFailure("неотличимо от UART 57600", strict: true)
        XCTAssertEqual(g.map(\.title), ["UART 115200 8N1"])
    }

    func testUARTLowOversampling() throws {
        try needSigrok()
        var s = Sig(500_000, 0.1)
        s.uart(0, 115200, text + text, at: 0.005)
        XCTAssertGreaterThanOrEqual(expectUART("UART 115200 @ 500 кГц (4,3×)", s, ch: 0, "UART 115200 8N1", [:]),
                                    Guess.autoApply)
        s = Sig(1_000_000, 0.05)
        s.uart(0, 250000, text + text, at: 0.005)
        XCTAssertGreaterThanOrEqual(expectUART("UART 250000 @ 1 МГц (4×)", s, ch: 0, "UART 250000 8N1",
                                               ["baudrate": "250000"]), Guess.autoApply)
        s = Sig(3_000_000, 0.02)
        s.uart(0, 921600, text + text, at: 0.001)
        XCTAssertGreaterThanOrEqual(expectUART("UART 921600 @ 3 МГц (3,3×)", s, ch: 0, "UART 921600 8N1",
                                               ["baudrate": "921600"]), Guess.autoApply)
        // 2,2 сэмпла на бит — слишком мало: отказ
        s = Sig(250_000, 0.1)
        s.uart(0, 115200, text + text, at: 0.005)
        XCTAssertTrue(run("UART 115200 @ 250 кГц (2,2×)", s.capture).allSatisfy { $0.confidence < Guess.autoApply })
    }

    func testUARTPair() throws {
        try needSigrok()
        var s = Sig(1_000_000, 0.1)
        s.uart(2, 115200, Array("AT+GMR\r\nAT+CWMODE?\r\n".utf8), at: 0.005)
        s.uart(5, 115200, Array("AT version:1.7.4\r\nOK\r\n+CWMODE:1\r\n".utf8), at: 0.03)
        let g = run("UART RX и TX на 2 и 5", s.capture)
        XCTAssertEqual(g.count, 2)
        XCTAssertEqual(Set(g.map(\.channels)), [["rx": 2], ["rx": 5]])
        XCTAssertTrue(g.allSatisfy { $0.title == "UART 115200 8N1" && $0.confidence >= 0.9 })
    }

    func testUARTOddRate() throws {
        try needSigrok()
        var s = Sig(4_000_000, 0.05)
        s.uart(0, 100_000, text + text, at: 0.005)
        let c = expectUART("UART 100000 (нестандартная)", s, ch: 0, "UART 100000 8N1", ["baudrate": "100000"])
        XCTAssertLessThan(c, Guess.autoApply)
        XCTAssertGreaterThan(c, 0.5)
    }

    // MARK: SPI

    func testSPIModes() throws {
        try needSigrok()
        for mode in 0...3 {
            var s = Sig(4_000_000, 0.02, idle: 0)
            var t = 0.002
            for _ in 0..<3 {
                t = s.spi(clk: 0, mosi: 1, cs: 2, mode: mode, hz: 250_000, [0x9F, 0x12, 0xA5, 0x3C], at: t, first: t == 0.002) + 0.002
            }
            let g = run("SPI mode \(mode) с CS", s.capture)
            XCTAssertEqual(g.count, 1, "mode \(mode)")
            XCTAssertEqual(g.first?.title, "SPI mode \(mode)")
            XCTAssertEqual(g.first?.channels, ["clk": 0, "mosi": 1, "cs": 2])
            var opt = [String: String]()
            if mode & 2 != 0 { opt["cpol"] = "1" }
            if mode & 1 != 0 { opt["cpha"] = "1" }
            XCTAssertEqual(g.first?.options, opt, "mode \(mode)")
            XCTAssertGreaterThanOrEqual(g.first?.confidence ?? 0, Guess.autoApply, "mode \(mode)")
            // Декодер с предложенными настройками выдаёт исходные байты
            if let x = g.first {
                let ann = try Sigrok.decode(s.capture, decoder: "spi", channels: x.channels, options: x.options)
                XCTAssertEqual(ann.filter { $0.cls == "mosi-data" }.map(\.text).prefix(4), ["9F", "12", "A5", "3C"], "mode \(mode)")
            }
        }
    }

    func testSPIVariants() throws {
        try needSigrok()
        // Без CS: найдено, но ниже порога автоприменения
        var s = Sig(4_000_000, 0.02, idle: 0)
        s.spi(clk: 3, mosi: 6, mode: 0, hz: 500_000, [0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02], at: 0.002)
        var g = run("SPI без CS", s.capture)
        XCTAssertEqual(g.count, 1)
        XCTAssertEqual(g.first?.channels, ["clk": 3, "mosi": 6])
        XCTAssertEqual(g.first?.title, "SPI mode 0")
        XCTAssertLessThan(g.first?.confidence ?? 1, Guess.autoApply)
        XCTAssertGreaterThan(g.first?.confidence ?? 0, 0.5)

        // CS активен высоким, каналы вразнобой, есть MISO
        s = Sig(4_000_000, 0.02, idle: 0)
        var t = s.spi(clk: 7, mosi: 2, cs: 0, csHigh: true, miso: 5, mode: 3, hz: 500_000,
                      [0x03, 0x00, 0x10, 0x00], misoBytes: [0xFF, 0xA5, 0x5A, 0xC3], at: 0.002)
        t = s.spi(clk: 7, mosi: 2, cs: 0, csHigh: true, miso: 5, mode: 3, hz: 500_000,
                  [0x03, 0x00, 0x20, 0x00], misoBytes: [0x00, 0x11, 0x22, 0x33], at: t + 0.001, first: false)
        g = run("SPI mode 3, CS высоким, MISO, каналы 7/2/5/0", s.capture)
        XCTAssertEqual(g.count, 1)
        XCTAssertEqual(g.first?.title, "SPI mode 3")
        XCTAssertEqual(g.first?.channels, ["clk": 7, "mosi": 2, "miso": 5, "cs": 0])
        XCTAssertEqual(g.first?.options, ["cpol": "1", "cpha": "1", "cs_polarity": "active-high"])
        XCTAssertEqual(g.first?.names, [7: "CLK", 2: "MOSI", 5: "MISO", 0: "CS"])
        XCTAssertGreaterThanOrEqual(g.first?.confidence ?? 0, Guess.autoApply)

        // Паузы между байтами внутри одного CS
        s = Sig(4_000_000, 0.02, idle: 0)
        s.set(2, true, 0)
        s.set(2, false, 0.002)
        t = 0.002
        for (i, b) in ([0x9F, 0xEF, 0x40, 0x18] as [UInt8]).enumerated() {
            t = s.spi(clk: 0, mosi: 1, mode: 0, hz: 1_000_000, [b], at: t, first: i == 0) + 20e-6
        }
        s.set(2, true, t)
        g = run("SPI: паузы между байтами под одним CS", s.capture)
        XCTAssertEqual(g.first?.channels, ["clk": 0, "mosi": 1, "cs": 2])
        XCTAssertEqual(g.count, 1)

        // Такт 1 МГц на 4 МГц: 2 сэмпла на полупериод
        s = Sig(4_000_000, 0.01, idle: 0)
        s.spi(clk: 0, mosi: 1, cs: 2, mode: 0, hz: 1_000_000, [0x9F, 0x12, 0xA5, 0x3C, 0x77, 0x01], at: 0.002)
        g = run("SPI 1 МГц @ 4 МГц", s.capture)
        XCTAssertEqual(g.map(\.title), ["SPI mode 0"])
        XCTAssertEqual(g.first?.channels, ["clk": 0, "mosi": 1, "cs": 2])

        // Один байт — мало
        s = Sig(4_000_000, 0.01, idle: 0)
        s.spi(clk: 0, mosi: 1, cs: 2, mode: 0, hz: 250_000, [0xA5], at: 0.002)
        g = run("SPI: одна транзакция из одного байта", s.capture)
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })
    }

    // MARK: I2C

    func testI2C() throws {
        try needSigrok()
        // Запись регистра, повторный старт, чтение с NACK на последнем байте; каналы 6 (SCL) и 3 (SDA)
        var s = Sig(2_000_000, 0.02)
        let items: [Sig.I2C] = [.start, .byte(0xD0, ack: true), .byte(0x3B, ack: true),
                                .start, .byte(0xD1, ack: true), .byte(0x12, ack: true), .byte(0x34, ack: false), .stop]
        var t = s.i2c(scl: 6, sda: 3, hz: 100_000, items, at: 0.002)
        var g = run("I2C: повторный старт и NACK, SCL=6 SDA=3", s.capture)
        XCTAssertEqual(g.count, 1)
        XCTAssertEqual(g.first?.channels, ["scl": 6, "sda": 3])
        XCTAssertEqual(g.first?.names, [6: "SCL", 3: "SDA"])
        XCTAssertGreaterThanOrEqual(g.first?.confidence ?? 0, Guess.autoApply)

        // Опрос шины: адреса без ответа (одни NACK)
        s = Sig(2_000_000, 0.05)
        t = 0.002
        for a in 0x20..<0x30 { t = s.i2c(scl: 0, sda: 1, hz: 100_000, [.start, .byte(UInt8(a << 1), ack: false), .stop], at: t) + 100e-6 }
        g = run("I2C: скан шины, одни NACK", s.capture)
        XCTAssertEqual(g.first?.channels, ["scl": 0, "sda": 1])
        XCTAssertEqual(g.count, 1)
        XCTAssertGreaterThanOrEqual(g.first?.confidence ?? 0, Guess.autoApply)

        // 400 кГц на 2 МГц (5 сэмплов на период)
        s = Sig(2_000_000, 0.02)
        s.i2c(scl: 4, sda: 5, hz: 400_000, items + items, at: 0.002)
        g = run("I2C 400 кГц @ 2 МГц", s.capture)
        XCTAssertEqual(g.first?.channels, ["scl": 4, "sda": 5])
        XCTAssertEqual(g.count, 1)

        // Одна транзакция из одного адреса — слабое предложение
        s = Sig(2_000_000, 0.01)
        s.i2c(scl: 0, sda: 1, hz: 100_000, [.start, .byte(0xA0, ack: false), .stop], at: 0.002)
        g = run("I2C: один адрес с NACK", s.capture)
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })
    }

    /// Всё сразу, каналы вперемешку
    func testMixed() throws {
        try needSigrok()
        var s = Sig(4_000_000, 0.05)
        s.uart(6, 9600, Array("temp=23.5\r\n".utf8), at: 0.002)
        var t = 0.004
        for _ in 0..<3 {
            t = s.i2c(scl: 4, sda: 1, hz: 100_000,
                      [.start, .byte(0x90, ack: true), .byte(0x00, ack: true), .start, .byte(0x91, ack: true),
                       .byte(0x17, ack: true), .byte(0x80, ack: false), .stop], at: t) + 0.003
        }
        t = 0.006
        for i in 0..<3 {
            t = s.spi(clk: 5, mosi: 0, cs: 7, miso: 2, mode: 0, hz: 500_000, [0x0B, 0x00, 0x00, 0x00],
                      misoBytes: [0x00, 0x1C, 0x40, 0x16], at: t, first: i == 0) + 0.004
        }
        s.square(3, hz: 2_000, duty: 0.25)
        let g = run("смесь: UART 6, I2C 4/1, SPI 5/0/2/7, ШИМ 3", s.capture)
        let by = Dictionary(uniqueKeysWithValues: g.map { ($0.decoder ?? "-", $0) })
        XCTAssertEqual(g.count, 4)
        XCTAssertEqual(by["uart"]?.channels, ["rx": 6])
        XCTAssertEqual(by["uart"]?.options, ["baudrate": "9600"])
        XCTAssertEqual(by["i2c"]?.channels, ["scl": 4, "sda": 1])
        XCTAssertEqual(by["spi"]?.channels, ["clk": 5, "mosi": 0, "miso": 2, "cs": 7])
        XCTAssertEqual(by["-"]?.title, "ШИМ 2 кГц, 25 %")
        XCTAssertTrue(g.allSatisfy { $0.confidence >= Guess.autoApply })
    }

    // MARK: Отрицательные случаи

    func testNothing() {
        XCTAssertTrue(run("пустой захват", Capture(samplerate: 1_000_000)).isEmpty)
        XCTAssertTrue(run("один сэмпл", Capture(samplerate: 1_000_000, samples: [0xFF])).isEmpty)
        XCTAssertTrue(run("все каналы — единицы", Capture(samplerate: 1_000_000, samples: [UInt8](repeating: 0xFF, count: 100_000))).isEmpty)
        XCTAssertTrue(run("все каналы — нули", Capture(samplerate: 1_000_000, samples: [UInt8](repeating: 0, count: 100_000))).isEmpty)
        var s = Sig(1_000_000, 0.1)
        s.set(3, false, 0.05)
        XCTAssertTrue(run("один фронт", s.capture).isEmpty)
        s.set(3, true, 0.06)
        XCTAssertTrue(run("один импульс", s.capture).isEmpty)
    }

    func testNoise() {
        for seed in 1...5 as ClosedRange<UInt64> {
            var g = LCG(s: seed)
            let buf = (0..<200_000).map { _ in UInt8.random(in: 0...255, using: &g) }
            XCTAssertTrue(run("белый шум, seed \(seed)", Capture(samplerate: 1_000_000, samples: buf)).isEmpty)
        }
        // Шум пореже: случайные интервалы 1…50 сэмплов на каждом канале
        for seed in 1...5 as ClosedRange<UInt64> {
            var g = LCG(s: seed)
            var buf = [UInt8](repeating: 0, count: 300_000)
            for ch in 0..<8 {
                var i = 0, lvl = false
                while i < buf.count {
                    let n = Int.random(in: 1...50, using: &g)
                    if lvl { for j in i..<min(buf.count, i + n) { buf[j] |= 1 << ch } }
                    i += n
                    lvl.toggle()
                }
            }
            XCTAssertTrue(run("редкий шум, seed \(seed)", Capture(samplerate: 1_000_000, samples: buf)).isEmpty)
        }
    }

    func testSquaresStaySquares() throws {
        // Меандр не должен становиться UART-ом — в том числе на «битовой» частоте
        for (hz, title) in [(1_000.0, "Меандр 1 кГц, 50 %"), (4_800, "Меандр 4.8 кГц, 50 %"), (57_600, "Меандр 57.6 кГц, 50 %")] {
            var s = Sig(1_000_000, 0.05)
            s.square(2, hz: hz)
            let g = run("меандр \(Int(hz)) Гц", s.capture)
            XCTAssertEqual(g.map(\.title), [title])
            XCTAssertNil(g.first?.decoder)
        }
        var s = Sig(1_000_000, 0.05)
        s.square(0, hz: 20_000, duty: 0.1)
        XCTAssertEqual(run("ШИМ 20 кГц 10 %", s.capture).map(\.title), ["ШИМ 20 кГц, 10 %"])

        // Два несвязанных (и два кратных) меандра — не I2C и не SPI
        for (a, b) in [(1_000.0, 10_000.0), (3_000, 7_000), (1_000, 18_000), (12_345, 777)] {
            s = Sig(1_000_000, 0.05)
            s.square(1, hz: a)
            s.square(2, hz: b, phase: 0.13)
            let g = run("два меандра \(Int(a)) и \(Int(b)) Гц", s.capture)
            XCTAssertEqual(g.count, 2)
            XCTAssertTrue(g.allSatisfy { $0.decoder == nil })
        }
    }

    func testUARTIsNotSquare() throws {
        try needSigrok()
        var s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, binary(200), at: 0.001)
        let g = run("UART, сплошной двоичный поток", s.capture)
        XCTAssertEqual(g.map(\.decoder), ["uart"])
        XCTAssertEqual(g.first?.title, "UART 115200 8N1")
    }

    /// Известная неоднозначность: поток байтов 0x55 по UART — это и есть меандр.
    func testUARTOfUsIsSquare() {
        var s = Sig(1_000_000, 0.05)
        s.uart(0, 115200, [UInt8](repeating: 0x55, count: 600), at: 0)
        let g = run("UART из одних 'U' (неотличим от меандра)", s.capture)
        XCTAssertTrue(g.allSatisfy { $0.decoder == nil })
    }

    func testSPIClockIsNotSquareOrUART() throws {
        try needSigrok()
        // Такт внутри SPI отдельно не предлагается
        var s = Sig(4_000_000, 0.02, idle: 0)
        s.spi(clk: 0, mosi: 1, cs: 2, mode: 0, hz: 250_000, [0x9F, 0x12, 0xA5, 0x3C], at: 0.002)
        var g = run("SPI: одна транзакция 4 байта", s.capture)
        XCTAssertEqual(g.map(\.decoder), ["spi"])

        // Один такт без данных (и такт + CS без данных): ни меандр, ни UART, ни SPI
        s = Sig(4_000_000, 0.02, idle: 0)
        s.spi(clk: 0, mosi: 1, cs: 2, mode: 0, hz: 250_000, [0, 0, 0, 0], at: 0.002)
        g = run("такт SPI и CS без данных (MOSI = 0)", s.capture)
        XCTAssertTrue(g.isEmpty)
    }

    /// Сигналы, которые похожи на что-то знакомое, но им не являются. Уверенного предложения быть не должно.
    func testLookalikes() throws {
        try needSigrok()
        // MOSI без такта: синхронные данные, не UART
        var s = Sig(4_000_000, 0.05, idle: 0)
        var t = 0.002
        for i in 0..<6 { t = s.spi(clk: 0, mosi: 1, mode: 0, hz: 250_000, binary(8, seed: UInt64(i + 1)), at: t, first: i == 0) + 0.002 }
        var g = run("MOSI без такта", Capture(samplerate: s.sr, samples: s.samples.map { $0 & ~1 }))   // такт убрали
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })

        // Только SDA и только SCL
        for keep in [1, 0] {
            s = Sig(2_000_000, 0.05)
            t = 0.002
            for i in 0..<6 {
                t = s.i2c(scl: 0, sda: 1, hz: 100_000, [.start, .byte(0xA0, ack: true)] + binary(4, seed: UInt64(i + 7)).map { .byte($0, ack: true) } + [.stop], at: t) + 0.001
            }
            g = run(keep == 1 ? "только SDA от I2C" : "только SCL от I2C",
                    Capture(samplerate: s.sr, samples: s.samples.map { $0 | 1 << (1 - keep) }))
            XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })
        }

        // Только SCL от скана шины: пачки по 9 импульсов
        s = Sig(2_000_000, 0.05)
        t = 0.002
        for a in 0x20..<0x30 { t = s.i2c(scl: 0, sda: 1, hz: 100_000, [.start, .byte(UInt8(a << 1), ack: false), .stop], at: t) + 100e-6 }
        g = run("только SCL от скана шины I2C", Capture(samplerate: s.sr, samples: s.samples.map { $0 | 2 }))
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })

        // То же для короткой транзакции с повторным стартом (на ней SCL в одиночку похож на UART 8E1)
        for keep in [1, 0] {
            s = Sig(2_000_000, 0.02)
            s.i2c(scl: 0, sda: 1, hz: 100_000, [.start, .byte(0xD0, ack: true), .byte(0x3B, ack: true), .start,
                                                .byte(0xD1, ack: true), .byte(0x12, ack: true), .byte(0x34, ack: false), .stop], at: 0.002)
            g = run(keep == 1 ? "только SDA от I2C, одна транзакция" : "только SCL от I2C, одна транзакция",
                    Capture(samplerate: s.sr, samples: s.samples.map { $0 | 1 << (1 - keep) }))
            XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })
        }

        // Сервоимпульсы: 50 Гц, ширина плавает 1…2 мс
        s = Sig(1_000_000, 1, idle: 0)
        var rng = LCG(s: 3)
        for k in 0..<50 {
            s.set(0, true, Double(k) * 0.02)
            s.set(0, false, Double(k) * 0.02 + Double.random(in: 0.001...0.002, using: &rng))
        }
        g = run("сервоимпульсы 50 Гц, 1…2 мс", s.capture)
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })

        // Манчестер 10 кбит/с
        s = Sig(1_000_000, 0.1, idle: 0)
        // тип замыкания указан явно: Swift 6.2 на CI сам его не выводит
        let bits = binary(100, seed: 9).flatMap { (b: UInt8) -> [Bool] in (0..<8).map { b & (1 << $0) != 0 } }
        for (k, bit) in bits.enumerated() {
            s.set(0, bit, 0.005 + Double(k) * 100e-6)
            s.set(0, !bit, 0.005 + Double(k) * 100e-6 + 50e-6)
        }
        g = run("манчестерский код 10 кбит/с", s.capture)
        XCTAssertTrue(g.allSatisfy { $0.confidence < Guess.autoApply })
    }

    /// Замер времени: NANODLA_TIMING=1 swift test -c release --filter DetectTests/testTiming
    func testTiming() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NANODLA_TIMING"] != nil, "только по запросу")
        for (sr, periods) in [(1_000_000, 200), (2_000_000, 1000), (24_000_000, 834)] {
            let cap = demo(sr, periods: periods)
            let name = "демо \(sr / 1_000_000) МГц, \(cap.samples.count / 1_000_000) М сэмплов"
            checkDemo(name, run(name, cap), auto: true)
        }
        // Худший для фрагмента случай: редкий UART на 100 М сэмплов
        var s = Sig(24_000_000, 4.2)
        s.uart(0, 9600, Array(text.prefix(40)), at: 0.05, gap: 0.1)
        let name = "редкий UART 9600 на 100 М сэмплов"
        XCTAssertGreaterThanOrEqual(expectUART(name, s, ch: 0, "UART 9600 8N1", ["baudrate": "9600"]), 0.9)
    }
}
