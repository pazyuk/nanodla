import XCTest
@testable import NanoDLAKit

/// Реальный прибор (или пропуск теста, если он не подключён).
func fx2() throws -> FX2Device {
    try XCTSkipUnless(FX2Device.isConnected, "nanoDLA не подключён")
    let fw = URL(fileURLWithPath: #filePath)
        .appendingPathComponent("../../../Resources/fx2lafw-saleae-logic.fw").standardized
    return FX2Device(firmware: try Data(contentsOf: fw))
}

/// Отдаёт массив порциями размеров `sizes` (по кругу); `loop` — повторяет массив до cancel().
private final class ArraySource: Source {
    let data: [UInt8], sizes: [Int], loop: Bool
    private let lock = NSLock()
    private var cancelled = false
    private(set) var given = 0

    init(_ data: [UInt8], sizes: [Int], loop: Bool = false) {
        self.data = data; self.sizes = sizes; self.loop = loop
    }

    func cancel() { lock.withLock { cancelled = true } }

    func stream(samplerate: Int, chunk: (UnsafeBufferPointer<UInt8>) -> Bool) throws {
        data.withUnsafeBufferPointer { p in
            var at = 0, k = 0
            while !lock.withLock({ cancelled }) {
                if at == p.count {
                    guard loop else { return }
                    at = 0
                }
                let n = min(sizes[k % sizes.count], p.count - at)
                given += n
                guard chunk(UnsafeBufferPointer(rebasing: p[at..<at + n])) else { return }
                at += n; k += 1
            }
        }
    }
}

final class AcquireTests: XCTestCase {
    /// Канал 0: 0 на [0, 40), 1 на [40, 70), 0 дальше; биты 1…7 — номер сэмпла.
    private let wave: [UInt8] = (0..<100).map { UInt8($0 << 1) | (40..<70 ~= $0 ? 1 : 0) }
    private let chunkings = [[1], [3], [7], [40], [70], [3, 5, 11], [39, 2, 100], [100]]

    private func run(_ data: [UInt8], _ sizes: [Int], count: Int, _ kind: Trigger.Kind?, pre: Int)
        throws -> (out: [UInt8], trigger: Int?, waits: [Bool], given: Int) {
        let src = ArraySource(data, sizes: sizes)
        var out = [UInt8](), waits = [Bool]()
        let t = try acquire(from: src, samplerate: 1000, count: count,
                            trigger: kind.map { Trigger(channel: 0, kind: $0) }, pre: pre,
                            waiting: { waits.append($0) }) { out += $0 }
        return (out, t, waits, src.given)
    }

    func testAppendMatchesInit() {
        var seed: UInt32 = 1
        let data: [UInt8] = (0..<5000).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return seed >> 28 == 0 ? UInt8(truncatingIfNeeded: seed >> 8) : 0x55   // редкие смены
        }
        let whole = Capture(samplerate: 1000, samples: data)
        XCTAssertFalse(whole.edges[0].isEmpty)
        for sizes in [[1], [7], [1, 100, 3], [5000]] {
            var c = Capture(samplerate: 1000), at = 0, k = 0
            while at < data.count {
                let n = min(sizes[k % sizes.count], data.count - at)
                c.append(Array(data[at..<at + n]))
                at += n; k += 1
            }
            XCTAssertEqual(c.samples, data)
            XCTAssertEqual(c.edges, whole.edges, "\(sizes)")
        }
        // фронт ровно на стыке порций
        var c = Capture(samplerate: 1000)
        c.append([0, 0]); c.append([1, 1]); c.append([]); c.append([3])
        XCTAssertEqual(c.edges[0], [2])
        XCTAssertEqual(c.edges[1], [4])
        XCTAssertNil(c.trigger)
    }

    func testNoTrigger() throws {
        for sizes in chunkings {
            let r = try run(wave, sizes, count: 30, nil, pre: 10)
            XCTAssertEqual(r.out, Array(wave[..<30]), "\(sizes)")
            XCTAssertNil(r.trigger)
            XCTAssertEqual(r.waits, [])
            XCTAssertLessThan(r.given, 30 + sizes.max()!, "\(sizes)")   // источник остановлен сразу
        }
        XCTAssertEqual(try run(wave, [7], count: 0, nil, pre: 0).given, 0)
    }

    /// Все четыре вида, разная нарезка: [40] и [70] кладут фронт ровно на стык порций.
    func testTriggers() throws {
        let at: [Trigger.Kind: Int] = [.rising: 40, .falling: 70, .high: 40, .low: 0]
        for (kind, pos) in at {
            for sizes in chunkings {
                for pre in [0, 1, 10, 25] {
                    let r = try run(wave, sizes, count: 30, kind, pre: pre)
                    let history = min(pre, pos), what = "\(kind) \(sizes) pre \(pre)"
                    XCTAssertEqual(r.trigger, history, what)
                    XCTAssertEqual(r.out, Array(wave[(pos - history)..<(pos - history + 30)]), what)
                    XCTAssertEqual(r.waits, [true, false], what)
                }
            }
        }
    }

    func testEarlyTriggerAndLimits() throws {
        for sizes in chunkings {
            // триггер на сэмпле 3 — предыстории меньше, чем pre
            let early: [UInt8] = (0..<100).map { UInt8($0 << 1) | ($0 >= 3 ? 1 : 0) }
            var r = try run(early, sizes, count: 20, .rising, pre: 10)
            XCTAssertEqual(r.trigger, 3)
            XCTAssertEqual(r.out, Array(early[..<20]))
            // уровень уже высокий с первого сэмпла: это не фронт, но high срабатывает сразу
            let high = [UInt8](repeating: 1, count: 50)
            r = try run(high, sizes, count: 20, .rising, pre: 5)
            XCTAssertNil(r.trigger)
            XCTAssertEqual(r.out, [])
            XCTAssertEqual(r.waits, [true, false])   // данные кончились, не дождались
            XCTAssertEqual(try run(high, sizes, count: 20, .high, pre: 5).trigger, 0)
            // pre ≥ count: предыстория обрезается, сэмпл триггера всё равно отдаётся
            r = try run(wave, sizes, count: 20, .falling, pre: 50)
            XCTAssertEqual(r.trigger, 19)
            XCTAssertEqual(r.out, Array(wave[51...70]))
            // данные кончились раньше count
            r = try run(wave, sizes, count: 1000, .falling, pre: 5)
            XCTAssertEqual(r.trigger, 5)
            XCTAssertEqual(r.out, Array(wave[65...]))
        }
    }

    func testCancelWhileWaiting() throws {
        let src = ArraySource([UInt8](repeating: 0xff, count: 1000), sizes: [64], loop: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { src.cancel() }
        var emitted = 0, waits = [Bool]()
        let t = try acquire(from: src, samplerate: 1000, count: 100, trigger: Trigger(channel: 0, kind: .falling),
                            pre: 10, waiting: { waits.append($0) }) { emitted += $0.count }
        XCTAssertNil(t)
        XCTAssertEqual(emitted, 0)
        XCTAssertEqual(waits, [true, false])
        XCTAssertGreaterThan(src.given, 1000)
    }

    /// Реальный прибор: входы в воздухе читаются единицами, falling на канале 0 не случится.
    /// Ждём 2 с на 24 МГц (48 МБ мимо), отменяем — и сразу обычный захват на другой частоте.
    func testHardwareCancelWhileWaiting() throws {
        let dev = try fx2()
        var t0 = Date(), emitted = 0, waits = [Bool]()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { dev.cancel() }
        let t = try acquire(from: dev, samplerate: 24_000_000, count: 1_000_000,
                            trigger: Trigger(channel: 0, kind: .falling), pre: 100_000,
                            waiting: { waits.append($0) }) { emitted += $0.count }
        XCTAssertNil(t, "триггер сработал — на входе 0 не единицы?")
        XCTAssertEqual(emitted, 0)
        XCTAssertEqual(waits, [true, false])
        XCTAssertEqual(Date().timeIntervalSince(t0), 2, accuracy: 0.3)

        t0 = Date()
        var got = 0
        _ = try acquire(from: dev, samplerate: 1_000_000, count: 250_000, trigger: nil, pre: 0) { got += $0.count }
        XCTAssertEqual(got, 250_000)
        XCTAssertEqual(Date().timeIntervalSince(t0), 0.25 + 0.004, accuracy: 0.15)
    }
}
