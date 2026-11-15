import Foundation

/// Эмулятор: UART (кан. 0), I2C (1, 2), SPI (3, 4, 5) и два меандра (6, 7),
/// повторяются каждые 5 мс.
public final class DemoSource: Source {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() { lock.withLock { cancelled = true } }

    public func stream(samplerate: Int, chunk: (UnsafeBufferPointer<UInt8>) -> Bool) throws {
        lock.withLock { cancelled = false }
        // Порция — два периода (10 мс), в реальном темпе и без конца.
        let period = Self.period(samplerate)
        let buf = period + period
        let dt = Double(buf.count) / Double(samplerate)
        var next = Date()
        while true {
            next += dt
            Thread.sleep(until: next)
            if lock.withLock({ cancelled }) || !buf.withUnsafeBufferPointer(chunk) { return }
        }
    }

    /// Один период сигнала (5 мс — целое число сэмплов на любой частоте из `samplerates`).
    static func period(_ samplerate: Int) -> [UInt8] {
        let sr = Double(samplerate)
        let n = max(1, samplerate / 200)
        // Покой: UART, SCL, SDA, CS# — высокие; CLK, MOSI — низкие.
        var buf = [UInt8](repeating: 0b0010_0111, count: n)
        func put(_ ch: Int, _ high: Bool, _ t0: Double, _ t1: Double) {
            let a = min(n, Int((t0 * sr).rounded())), b = min(n, Int((t1 * sr).rounded()))
            guard a < b else { return }
            for i in a..<b {
                if high { buf[i] |= 1 << ch } else { buf[i] &= ~(1 << ch) }
            }
        }

        // UART 115200 8N1, младший бит первым; старт в 0.5 мс.
        var t = 0.0005
        let bit = 1.0 / 115200
        for byte in "Hello, nanoDLA!\r\n".utf8 {
            put(0, false, t, t + bit)
            for k in 0..<8 where byte & (1 << k) == 0 {
                put(0, false, t + Double(k + 1) * bit, t + Double(k + 2) * bit)
            }
            t += 10 * bit
        }

        // I2C 100 кГц: start, 0x50+W, 0x12, 0x34 (каждый байт с ACK), stop.
        let T = 10e-6
        var bits = [Bool]()
        for byte in [0x50 << 1, 0x12, 0x34] as [UInt8] {
            bits += (0..<8).map { byte & (0x80 >> $0) != 0 } + [false]
        }
        let i2c = 0.0005
        let first = i2c + T / 2                       // начало первого бита
        let last = first + Double(bits.count) * T     // конец последнего
        put(2, false, i2c, first + T / 4)             // start: SDA падает при высоком SCL
        put(1, false, first, last + T / 2)
        for (k, v) in bits.enumerated() {
            let tb = first + Double(k) * T
            put(2, v, tb + T / 4, tb + T * 5 / 4)     // SDA меняется при низком SCL
            put(1, true, tb + T / 2, tb + T)
        }
        put(2, false, last + T / 4, last + T)         // stop: SDA растёт при высоком SCL

        // SPI mode 0, 100 кГц, старший бит первым; старт в 3 мс.
        let spi = 0.003
        let bytes: [UInt8] = [0xDE, 0xAD, 0xBE, 0xEF]
        put(5, false, spi, spi + Double(bytes.count * 8 + 2) * T)
        for (j, byte) in bytes.enumerated() {
            for k in 0..<8 {
                let tb = spi + Double(j * 8 + k + 1) * T
                put(4, byte & (0x80 >> k) != 0, tb, tb + T)
                put(3, true, tb + T / 2, tb + T)
            }
        }

        // Меандры 1 кГц и 10 кГц.
        for i in 0..<n {
            if (i * 2_000 / samplerate) & 1 == 1 { buf[i] |= 1 << 6 }
            if (i * 20_000 / samplerate) & 1 == 1 { buf[i] |= 1 << 7 }
        }
        return buf
    }
}
