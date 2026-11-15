import XCTest
@testable import NanoDLAKit

final class KitTests: XCTestCase {
    func testEdges() {
        //                                   0     1     2     3     4     5
        let c = Capture(samplerate: 1000, samples: [0b00, 0b01, 0b01, 0b10, 0b10, 0b11])
        XCTAssertEqual(c.edges[0], [1, 3, 5])
        XCTAssertEqual(c.edges[1], [3])
        XCTAssertEqual(c.edges[2], [])
        XCTAssertTrue(c.level(1, at: 3))
        XCTAssertFalse(c.level(0, at: 3))
    }

    /// Захват без триггера в массив.
    private func grab(_ src: Source, _ samplerate: Int, _ count: Int) throws -> [UInt8] {
        var out = [UInt8]()
        _ = try acquire(from: src, samplerate: samplerate, count: count, trigger: nil, pre: 0) { out += $0 }
        return out
    }

    func testDemoChunksAndCount() throws {
        var calls = [Int]()
        _ = try acquire(from: DemoSource(), samplerate: 1_000_000, count: 34_567, trigger: nil, pre: 0) {
            calls.append($0.count)
        }
        XCTAssertEqual(calls, [10_000, 10_000, 10_000, 4_567])   // порции по 10 мс
        let period = DemoSource.period(1_000_000)
        XCTAssertEqual(try grab(DemoSource(), 1_000_000, 12_345), Array((period + period + period)[..<12_345]))
    }

    func testDemoCancel() throws {
        let demo = DemoSource()
        var got = 0
        _ = try acquire(from: demo, samplerate: 1_000_000, count: 1_000_000, trigger: nil, pre: 0) {
            got += $0.count
            demo.cancel()
        }
        XCTAssertEqual(got, 10_000)   // только первая порция
    }

    private func demo(_ samplerate: Int = 1_000_000) throws -> Capture {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        // 4 периода по 5 мс
        return Capture(samplerate: samplerate, samples: try grab(DemoSource(), samplerate, samplerate / 50))
    }

    func testUART() throws {
        for rate in [1_000_000, 24_000_000] {
            let anns = try Sigrok.decode(try demo(rate), decoder: "uart", channels: ["rx": 0],
                                         options: ["baudrate": "115200", "format": "ascii"])
            let text = anns.filter { $0.cls == "rx-data" }.map(\.text).joined()
            XCTAssertTrue(text.hasPrefix("Hello, nanoDLA![0D][0A]Hello"), "\(rate): \(text)")
            XCTAssertFalse(anns.contains { $0.cls.contains("warnings") })
            // Самый длинный вариант текста, номера сэмплов — по возрастанию и внутри захвата.
            XCTAssertTrue(anns.contains { $0.cls == "rx-start" && $0.text == "Start bit" })
            XCTAssertEqual(anns.map(\.start), anns.map(\.start).sorted())
            XCTAssertTrue(anns.allSatisfy { $0.start <= $0.end && $0.end <= rate / 50 })
            XCTAssertEqual(anns.first?.start, rate / 2000)   // первый старт-бит в 0.5 мс
        }
    }

    func testI2C() throws {
        let anns = try Sigrok.decode(try demo(), decoder: "i2c", channels: ["scl": 1, "sda": 2], options: [:])
        let one = anns.prefix { $0.cls != "stop" }
        // бит R/W ("Write") sigrok относит к тому же классу address-write
        XCTAssertEqual(one.filter { $0.cls == "address-write" }.map(\.text), ["Address write: 50", "Write"])
        XCTAssertEqual(one.filter { $0.cls == "data-write" }.map(\.text), ["Data write: 12", "Data write: 34"])
        XCTAssertEqual(one.filter { $0.cls == "ack" }.count, 3)
        XCTAssertEqual(anns.filter { $0.cls == "stop" }.count, 4)
        XCTAssertFalse(anns.contains { $0.cls == "warnings" || $0.cls == "nack" })
    }

    func testSPI() throws {
        let anns = try Sigrok.decode(try demo(), decoder: "spi", channels: ["clk": 3, "mosi": 4, "cs": 5],
                                     options: [:])
        let data = anns.filter { $0.cls == "mosi-data" }.map(\.text)
        XCTAssertEqual(Array(data.prefix(4)), ["DE", "AD", "BE", "EF"])
        XCTAssertEqual(data.count, 16)
        XCTAssertFalse(anns.contains { $0.cls == "warnings" })
    }

    func testInfo() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let uart = try Sigrok.info("uart")
        XCTAssertEqual(uart.name, "UART")
        XCTAssertEqual(uart.channels.first { $0.id == "rx" }?.required, false)
        XCTAssertEqual(uart.options.first { $0.id == "baudrate" }?.defaultValue, "115200")
        XCTAssertEqual(uart.options.first { $0.id == "baudrate" }?.values, [])
        let parity = uart.options.first { $0.id == "parity" }
        XCTAssertEqual(parity?.defaultValue, "none")
        XCTAssertEqual(parity?.values, ["none", "odd", "even", "zero", "one", "ignore"])
        XCTAssertEqual(uart.options.first { $0.id == "rx_packet_delim" }?.desc, "RX packet delimiter (decimal)")
        XCTAssertEqual(uart.rows.first { $0.id == "rx-data" }?.classes,
                       ["rx-data", "rx-start", "rx-parity-ok", "rx-parity-err", "rx-stop"])
        XCTAssertTrue(uart.rows.allSatisfy { !$0.classes.isEmpty })

        let i2c = try Sigrok.info("i2c")
        XCTAssertEqual(i2c.channels.map(\.id), ["scl", "sda"])
        XCTAssertTrue(i2c.channels.allSatisfy(\.required))
    }

    func testList() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let list = try Sigrok.list()
        for id in ["uart", "i2c", "spi"] { XCTAssertTrue(list.contains { $0.id == id }, id) }
        XCTAssertEqual(list.first { $0.id == "spi" }?.name, "Serial Peripheral Interface")
        XCTAssertEqual(list.map(\.id), list.map(\.id).sorted())
    }

    func testErrors() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let c = Capture(samplerate: 1_000_000, samples: [0, 1, 0])
        XCTAssertThrowsError(try Sigrok.decode(c, decoder: "nosuch", channels: [:], options: [:])) {
            XCTAssertTrue("\($0.localizedDescription)".contains("nosuch"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try Sigrok.decode(c, decoder: "uart", channels: ["rx": 8], options: [:]))
    }

    func testStartCommand() {
        // flags, delay_h, delay_l — как command_start_acquisition в libsigrok
        XCTAssertEqual(startCommand(samplerate: 24_000_000), [0x40, 0, 1])
        XCTAssertEqual(startCommand(samplerate: 1_000_000), [0x40, 0, 47])
        XCTAssertEqual(startCommand(samplerate: 20_000), [0x00, 0x05, 0xdb])
        XCTAssertNil(startCommand(samplerate: 1000))  // делитель больше MAX_SAMPLE_DELAY
    }

    /// Реальный прибор: число сэмплов и длительность на разных частотах подряд
    /// (смена частоты между захватами — место, где порядок запуска уже ломался).
    func testHardware() throws {
        let dev = try fx2()
        for rate in [24_000_000, 20_000, 1_000_000, 25_000, 24_000_000, 50_000, 16_000_000, 8_000_000] {
            let n = rate / 4, t0 = Date()
            XCTAssertEqual(try grab(dev, rate, n).count, n, "\(rate) Гц")
            // 0.25 с данных + пауза до остановки GPIF в конце stream()
            XCTAssertEqual(Date().timeIntervalSince(t0), 0.25 + 4096 / Double(rate), accuracy: 0.15, "\(rate) Гц")
        }
    }
}
