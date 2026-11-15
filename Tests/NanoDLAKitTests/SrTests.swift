import XCTest
@testable import NanoDLAKit

final class SrTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("nanodla-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    /// 4 периода демо-сигнала (20 мс)
    private func demo(_ samplerate: Int = 1_000_000) -> Capture {
        let p = DemoSource.period(samplerate)
        return Capture(samplerate: samplerate, samples: p + p + p + p)
    }

    private func sigrok(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = try XCTUnwrap(Sigrok.cli)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "\(args)")
        return String(decoding: data, as: UTF8.self)
    }

    /// Наших временных файлов в общем каталоге не осталось
    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("nanodla-sr-") }
    }

    // MARK: - .sr

    func testRoundTrip() throws {
        let names = ["TX line", "Данные", "a=b", " пробелы по краям ", "back\\slash", "tab\tnl\n", "", "#;[x]"]
        // Имя файла с символами, которые unzip понял бы как шаблон.
        let url = dir.appendingPathComponent("захват [1] *.sr")
        for rate in [1_000_000, 24_000_000, 250_000, 12_345] {
            let c = demo(1_000_000)
            try Sr.save(Capture(samplerate: rate, samples: c.samples), names: names, to: url)   // второй раз — поверх
            let back = try Sr.load(url)
            XCTAssertEqual(back.capture.samplerate, rate)
            XCTAssertEqual(back.capture.samples, c.samples)
            XCTAssertEqual(back.capture.edges, c.edges)
            XCTAssertEqual(back.names, names)
        }
        XCTAssertEqual(try leftovers(), [])
    }

    func testEmptyAndShortNames() throws {
        let url = dir.appendingPathComponent("empty.sr")
        try Sr.save(Capture(samplerate: 20_000, samples: []), names: ["A"], to: url)
        let back = try Sr.load(url)
        XCTAssertEqual(back.capture.samples, [])
        XCTAssertEqual(back.capture.samplerate, 20_000)
        XCTAssertEqual(back.names, ["A", "D1", "D2", "D3", "D4", "D5", "D6", "D7"])
    }

    func testSigrokReadsOurs() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let url = dir.appendingPathComponent("our.sr")
        let names = ["UART TX", "Такт", "a=b", "CLK", "MOSI", "CS#", " x ", "D7"]
        try Sr.save(demo(), names: names, to: url)

        let show = try sigrok(["-i", url.path, "--show"])
        XCTAssertTrue(show.contains("Samplerate: 1000000"), show)
        XCTAssertTrue(show.contains("Logic sample count: 20000"), show)
        XCTAssertTrue(show.contains("Channels: 8\n" + names.map { "- \($0): logic\n" }.joined()), show)

        // Каналы теперь зовутся по именам из файла.
        let uart = try sigrok(["-i", url.path, "-P", "uart:rx=UART TX:baudrate=115200:format=ascii", "-A", "uart=rx-data"])
        let text = uart.split(separator: "\n").compactMap { $0.split(separator: " ").last }.joined()
        XCTAssertTrue(text.hasPrefix("Hello,"), text)

        // И сэмплы те же: sigrok-cli переписывает наш файл в сырой.
        let raw = dir.appendingPathComponent("raw.bin")
        _ = try sigrok(["-i", url.path, "-O", "binary", "-o", raw.path])
        XCTAssertEqual([UInt8](try Data(contentsOf: raw)), demo().samples)
    }

    func testWeReadSigrok() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let c = demo(2_000_000)
        let raw = dir.appendingPathComponent("raw.bin"), url = dir.appendingPathComponent("theirs.sr")
        try Data(c.samples).write(to: raw)
        _ = try sigrok(["-i", raw.path, "-I", "binary:numchannels=8:samplerate=2000000", "-o", url.path])
        let back = try Sr.load(url)
        XCTAssertEqual(back.capture.samplerate, 2_000_000)
        XCTAssertEqual(back.capture.samples, c.samples)
        XCTAssertEqual(back.names, (0..<8).map(String.init))

        // 16 каналов (unitsize 2): берём младшие 8.
        let wide = Data(c.samples.flatMap { [$0, 0xA5] })
        try wide.write(to: raw)
        _ = try sigrok(["-i", raw.path, "-I", "binary:numchannels=16:samplerate=500000", "-o", url.path])
        let back16 = try Sr.load(url)
        XCTAssertEqual(back16.capture.samplerate, 500_000)
        XCTAssertEqual(back16.capture.samples, c.samples)

        // 3 канала: имён всё равно 8.
        try Data(c.samples.map { $0 & 7 }).write(to: raw)
        _ = try sigrok(["-i", raw.path, "-I", "binary:numchannels=3:samplerate=20000", "-o", url.path])
        let back3 = try Sr.load(url)
        XCTAssertEqual(back3.capture.samplerate, 20_000)
        XCTAssertEqual(back3.capture.samples, c.samples.map { $0 & 7 })
        XCTAssertEqual(back3.names, ["0", "1", "2", "D3", "D4", "D5", "D6", "D7"])
    }

    /// Собрать .sr вручную: файлы в архиве идут в указанном порядке
    private func zip(_ files: [(name: String, data: Data)], to name: String) throws -> URL {
        let src = dir.appendingPathComponent("src-\(name)")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for f in files { try f.data.write(to: src.appendingPathComponent(f.name)) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.arguments = ["-q", "-X", "../\(name)"] + files.map(\.name)
        p.currentDirectoryURL = src
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return dir.appendingPathComponent(name)
    }

    func testChunksAndOldName() throws {
        let meta = "[global]\nsigrok version=0.5.2\n\n[device 1]\ncapturefile=logic-1\ntotal probes=2\n"
            + "samplerate=500 kHz\ntotal analog=0\nprobe1=SCL\nprobe2=SDA\nunitsize=1\n"
        let v = (name: "version", data: Data("2".utf8)), m = (name: "metadata", data: Data(meta.utf8))
        // Куски лежат в архиве не по порядку, номеров больше девяти.
        var files = [v, m]
        for n in [10, 2, 1, 11, 3, 4, 5, 6, 7, 8, 9] { files.append((name: "logic-1-\(n)", data: Data([UInt8(n), 0])) ) }
        let back = try Sr.load(try zip(files, to: "chunks.sr"))
        XCTAssertEqual(back.capture.samples, (1...11).flatMap { [UInt8($0), 0] })
        XCTAssertEqual(back.capture.samplerate, 500_000)
        XCTAssertEqual(back.names, ["SCL", "SDA", "D2", "D3", "D4", "D5", "D6", "D7"])

        let old = try Sr.load(try zip([v, m, (name: "logic-1", data: Data([1, 2, 3]))], to: "old.sr"))
        XCTAssertEqual(old.capture.samples, [1, 2, 3])
    }

    func testErrors() throws {
        func message(_ url: URL) -> String {
            var text = ""
            XCTAssertThrowsError(try Sr.load(url)) { text = $0.localizedDescription }
            return text
        }
        let junk = dir.appendingPathComponent("junk.sr")
        try Data("это не zip".utf8).write(to: junk)
        XCTAssertTrue(message(junk).contains("не файл сессии sigrok"), message(junk))

        let v = (name: "version", data: Data("2".utf8))
        let noMeta = try zip([v, (name: "logic-1-1", data: Data([1]))], to: "nometa.sr")
        XCTAssertTrue(message(noMeta).contains("не файл сессии sigrok"), message(noMeta))

        let head = "[global]\nsigrok version=0.5.2\n\n[device 1]\n"
        let noLogic = try zip([v, (name: "metadata", data: Data((head + "capturefile=logic-1\ntotal probes=8\nsamplerate=1 MHz\n").utf8))],
                              to: "nologic.sr")
        XCTAssertTrue(message(noLogic).contains("нет логических данных"), message(noLogic))

        let analog = try zip([v, (name: "metadata", data: Data((head + "samplerate=1 MHz\ntotal analog=1\nanalog1=CH1\n").utf8)),
                              (name: "analog-1-1-1", data: Data([0, 0, 0, 0]))], to: "analog.sr")
        XCTAssertTrue(message(analog).contains("аналоговые"), message(analog))

        XCTAssertThrowsError(try Sr.load(dir.appendingPathComponent("нет такого.sr")))
        XCTAssertThrowsError(try Sr.save(demo(), names: [], to: dir.appendingPathComponent("нет/каталога/x.sr")))
        XCTAssertEqual(try leftovers(), [])
    }

    func testLarge() throws {
        let n = 20_000_000
        let p = DemoSource.period(24_000_000)
        var samples = [UInt8]()
        samples.reserveCapacity(n)
        while samples.count < n { samples.append(contentsOf: p.prefix(n - samples.count)) }
        let c = Capture(samplerate: 24_000_000, samples: samples)
        let url = dir.appendingPathComponent("large.sr")

        var t = Date()
        try Sr.save(c, names: [], to: url)
        let saveTime = -t.timeIntervalSinceNow
        let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        t = Date()
        let back = try Sr.load(url)
        let loadTime = -t.timeIntervalSinceNow
        print(String(format: "20 М сэмплов: запись %.2f с, чтение %.2f с (с построением Capture), файл %d байт",
                     saveTime, loadTime, size))
        XCTAssertTrue(back.capture.samples == samples)
        XCTAssertLessThan(saveTime, 10)
        XCTAssertLessThan(loadTime, 10)
        XCTAssertLessThan(size, n / 10)
    }

    // MARK: - Стек декодеров

    func testStackInfo() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let i2c = try Sigrok.info("i2c")
        XCTAssertEqual(i2c.inputs, ["logic"])
        XCTAssertEqual(i2c.outputs, ["i2c"])
        let eeprom = try Sigrok.info("eeprom24xx")
        XCTAssertEqual(eeprom.inputs, ["i2c"])
        XCTAssertEqual(eeprom.outputs, [])     // «None.»
        XCTAssertTrue(eeprom.channels.isEmpty)
        XCTAssertEqual(try Sigrok.info("i2cfilter").outputs, ["i2c"])
        XCTAssertEqual(try Sigrok.info("uart").channels.count, 2)   // остальной разбор не сломан
    }

    func testStackI2C() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let c = demo()
        let base = try Sigrok.decode(c, decoder: "i2c", channels: ["scl": 1, "sda": 2], options: [:])
        XCTAssertTrue(base.allSatisfy { $0.decoder == "i2c" })

        let anns = try Sigrok.decode(c, decoder: "i2c", channels: ["scl": 1, "sda": 2], options: [:],
                                     stack: [(id: "eeprom24xx", options: [:])])
        // Базовый декодер выдаёт то же, что и без стека.
        let low = anns.filter { $0.decoder == "i2c" }
        XCTAssertEqual(low.map { "\($0.start) \($0.end) \($0.cls) \($0.text)" }.sorted(),
                       base.map { "\($0.start) \($0.end) \($0.cls) \($0.text)" }.sorted())
        let top = anns.filter { $0.decoder == "eeprom24xx" }
        XCTAssertEqual(low.count + top.count, anns.count)
        XCTAssertEqual(top.filter { $0.cls == "byte-write" }.map(\.text),
                       [String](repeating: "Byte write (addr=12, 1 byte): 34", count: 4))
        XCTAssertEqual(top.first { $0.cls == "byte-write" }.map { [$0.start, $0.end] }, [500, 785])
        XCTAssertEqual(anns.map(\.start), anns.map(\.start).sorted())

        // Три уровня; фильтр сам аннотаций не даёт, а с чужим адресом глушит и верхний декодер.
        let three = try Sigrok.decode(c, decoder: "i2c", channels: ["scl": 1, "sda": 2], options: [:],
                                      stack: [(id: "i2cfilter", options: ["address": "80"]), (id: "eeprom24xx", options: [:])])
        XCTAssertEqual(Set(three.map(\.decoder)), ["i2c", "eeprom24xx"])
        XCTAssertEqual(three.filter { $0.cls == "byte-write" }.count, 4)
        let filtered = try Sigrok.decode(c, decoder: "i2c", channels: ["scl": 1, "sda": 2], options: [:],
                                         stack: [(id: "i2cfilter", options: ["address": "81"]), (id: "eeprom24xx", options: [:])])
        XCTAssertEqual(Set(filtered.map(\.decoder)), ["i2c"])
    }

    func testStackSPIAndUART() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let c = demo()
        let spi = try Sigrok.decode(c, decoder: "spi", channels: ["clk": 3, "mosi": 4, "cs": 5], options: [:],
                                    stack: [(id: "rgb_led_spi", options: [:])])
        XCTAssertEqual(spi.first { $0.decoder == "rgb_led_spi" }?.text, "#deadbe")
        XCTAssertEqual(spi.filter { $0.decoder == "spi" && $0.cls == "mosi-data" }.count, 16)

        // Опции верхнего декодера доходят: modbus видит только выбранное направление.
        let uart: [String: String] = ["baudrate": "115200"]
        let rx = try Sigrok.decode(c, decoder: "uart", channels: ["rx": 0], options: uart,
                                   stack: [(id: "modbus", options: ["scchannel": "RX", "cschannel": "TX"])])
        XCTAssertEqual(rx.first { $0.decoder == "modbus" }?.text, "Slave ID: 72")   // 'H'
        XCTAssertTrue(rx.contains { $0.decoder == "uart" && $0.cls == "rx-data" })
        let tx = try Sigrok.decode(c, decoder: "uart", channels: ["rx": 0], options: uart,
                                   stack: [(id: "modbus", options: ["scchannel": "TX", "cschannel": "TX"])])
        XCTAssertFalse(tx.contains { $0.decoder == "modbus" })
        XCTAssertTrue(tx.contains { $0.decoder == "uart" })
    }

    func testStackErrors() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let c = demo()
        func message(_ stack: [(id: String, options: [String: String])], base: String = "i2c",
                     channels: [String: Int] = ["scl": 1, "sda": 2]) -> String {
            var text = ""
            XCTAssertThrowsError(try Sigrok.decode(c, decoder: base, channels: channels, options: [:], stack: stack)) {
                text = $0.localizedDescription
            }
            return text
        }
        // Неизвестные декодер и опция — sigrok-cli сам завершается с ошибкой.
        XCTAssertTrue(message([(id: "nosuch", options: [:])]).contains("nosuch"))
        XCTAssertTrue(message([(id: "eeprom24xx", options: ["bogus": "1"])]).contains("bogus"))
        XCTAssertFalse(message([(id: "eeprom24xx", options: ["chip": "bogus"])]).isEmpty)
        // А вот эти заканчиваются с кодом 0: не тот вход и нехватка канала у базового декодера.
        XCTAssertTrue(message([(id: "eeprom24xx", options: [:])], base: "uart", channels: ["rx": 0]).contains("eeprom24xx"))
        XCTAssertTrue(message([(id: "nrf24l01", options: [:])], base: "spi", channels: ["clk": 3, "mosi": 4, "cs": 5])
            .contains("MISO"))
    }
}
