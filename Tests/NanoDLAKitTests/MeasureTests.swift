import XCTest
@testable import NanoDLAKit

final class MeasureTests: XCTestCase {
    /// Канал 0: уровни по сэмплам, например "0001000" → фронты на 3 и 4.
    private func capture(_ bits: String, samplerate: Int = 1000) -> Capture {
        Capture(samplerate: samplerate, samples: bits.map { $0 == "1" ? 1 : 0 })
    }

    func testPulse() {
        // Период 8 сэмплов, высокий 2 → 25 %. Фронты: 2, 4, 10, 12, 18.
        let c = capture("00110000001100000011")
        XCTAssertEqual(c.edges[0], [2, 4, 10, 12, 18])

        // В середине; сэмпл ровно на фронте относится к импульсу, который с него начинается.
        let high = Pulse(level: true, start: 2, end: 4, width: 2, period: 8, frequency: 125, duty: 0.25)
        XCTAssertEqual(c.pulse(0, at: 2), high)
        XCTAssertEqual(c.pulse(0, at: 3), high)
        let low = Pulse(level: false, start: 4, end: 10, width: 6, period: 8, frequency: 125, duty: 0.25)
        XCTAssertEqual(c.pulse(0, at: 4), low)
        XCTAssertEqual(c.pulse(0, at: 9), low)

        // Края: до первого фронта и после последнего ширины нет.
        XCTAssertEqual(c.pulse(0, at: 0),
                       Pulse(level: false, start: nil, end: 2, width: nil, period: nil, frequency: nil, duty: nil))
        XCTAssertEqual(c.pulse(0, at: 19),
                       Pulse(level: true, start: 18, end: nil, width: nil, period: nil, frequency: nil, duty: nil))
        // Последний целый импульс: ширина есть, периода нет.
        XCTAssertEqual(c.pulse(0, at: 12),
                       Pulse(level: false, start: 12, end: 18, width: 6, period: nil, frequency: nil, duty: nil))

        // Канал без фронтов, сэмпл и канал вне диапазона.
        XCTAssertEqual(c.pulse(1, at: 5),
                       Pulse(level: false, start: nil, end: nil, width: nil, period: nil, frequency: nil, duty: nil))
        XCTAssertNil(c.pulse(0, at: -1))
        XCTAssertNil(c.pulse(0, at: 20))
        XCTAssertNil(c.pulse(8, at: 0))
    }

    func testEdgeNavigation() {
        let c = capture("00110000001100000011")   // фронты 2, 4, 10, 12, 18
        XCTAssertEqual(c.edge(0, after: -5), 2)
        XCTAssertEqual(c.edge(0, after: 1), 2)
        XCTAssertEqual(c.edge(0, after: 2), 4)    // строго после
        XCTAssertEqual(c.edge(0, after: 17), 18)
        XCTAssertNil(c.edge(0, after: 18))
        XCTAssertEqual(c.edge(0, before: 100), 18)
        XCTAssertEqual(c.edge(0, before: 18), 12) // строго до
        XCTAssertEqual(c.edge(0, before: 3), 2)
        XCTAssertNil(c.edge(0, before: 2))
        XCTAssertNil(c.edge(1, after: 0))
        XCTAssertNil(c.edge(1, before: 10))
        XCTAssertNil(c.edge(9, after: 0))
    }

    func testStats() {
        let c = capture("00110000001100000011")   // фронты ↑2 ↓4 ↑10 ↓12 ↑18
        XCTAssertEqual(c.stats(0, from: 0, to: 19),
                       SpanStats(rising: 3, falling: 2, frequency: 125, minWidth: 2, maxWidth: 6))
        // Порядок концов не важен; фронт на левом конце не считается, на правом — считается.
        XCTAssertEqual(c.stats(0, from: 12, to: 2),
                       SpanStats(rising: 1, falling: 2, frequency: 125, minWidth: 2, maxWidth: 6))
        XCTAssertEqual(c.stats(0, from: 3, to: 10),
                       SpanStats(rising: 1, falling: 1, frequency: nil, minWidth: 6, maxWidth: 6))
        XCTAssertEqual(c.stats(0, from: 5, to: 9),
                       SpanStats(rising: 0, falling: 0, frequency: nil, minWidth: nil, maxWidth: nil))
        XCTAssertEqual(c.stats(0, from: 3, to: 4),
                       SpanStats(rising: 0, falling: 1, frequency: nil, minWidth: nil, maxWidth: nil))
        XCTAssertEqual(c.stats(1, from: 0, to: 19),
                       SpanStats(rising: 0, falling: 0, frequency: nil, minWidth: nil, maxWidth: nil))
    }

    func testCSV() {
        let anns = [
            Annotation(start: 500, end: 1500, cls: "rx-data", text: "48", decoder: "uart"),
            Annotation(start: 2000, end: 2001, cls: "a,b", text: "say \"hi\", ok\nnext", decoder: "x"),
        ]
        XCTAssertEqual(annotationsCSV(anns, samplerate: 1_000_000, trigger: nil), """
            time,duration,decoder,class,text
            0.000500000,0.001000000,uart,rx-data,48
            0.002000000,0.000001000,x,"a,b","say ""hi"", ok
            next"

            """)
        XCTAssertEqual(annotationsCSV(Array(anns.prefix(1)), samplerate: 1_000_000, trigger: 1000), """
            time,duration,decoder,class,text
            -0.000500000,0.001000000,uart,rx-data,48

            """)
        XCTAssertEqual(annotationsCSV([], samplerate: 1, trigger: nil), "time,duration,decoder,class,text\n")
    }

    func testTerminalSynthetic() {
        func a(_ s: Int, _ t: String, _ cls: String = "rx-data") -> Annotation {
            Annotation(start: s, end: s + 1, cls: cls, text: t, decoder: "uart")
        }
        // hex и ascii вперемешку, чужие классы, одиночный \r, пустая строка, хвост без \n.
        let anns = [a(1, "41"), a(2, "Start bit", "rx-start"), a(3, "[0D]"), a(4, "B"), a(5, "0A"),
                    a(6, "[0A]"), a(7, "5A", "tx-data"), a(8, "FF"), a(9, " "), a(10, "0D")]
        XCTAssertEqual(uartTerminal(anns), [
            TerminalLine(text: "A·B", samples: [1, 3, 4], start: 1),
            TerminalLine(text: "", samples: [], start: 6),
            TerminalLine(text: "· ·", samples: [8, 9, 10], start: 8),
        ])
        XCTAssertEqual(uartTerminal(anns, cls: "tx-data"), [TerminalLine(text: "Z", samples: [7], start: 7)])
        XCTAssertEqual(uartTerminal([]), [])
    }

    func testTerminalDemoUART() throws {
        try XCTSkipIf(Sigrok.cli == nil, "нет sigrok-cli")
        let period = DemoSource.period(1_000_000)   // 5000 сэмплов
        let c = Capture(samplerate: 1_000_000, samples: period + period)
        // Начала байтов (после стартового бита) в первом периоде.
        let starts = [509, 596, 683, 769, 856, 943, 1030, 1117, 1203, 1290, 1377, 1464, 1551, 1637, 1724]
        let want = [TerminalLine(text: "Hello, nanoDLA!", samples: starts, start: 509),
                    TerminalLine(text: "Hello, nanoDLA!", samples: starts.map { $0 + 5000 }, start: 5509)]
        for format in ["hex", "ascii"] {
            let rx = try Sigrok.decode(c, decoder: "uart", channels: ["rx": 0],
                                       options: ["baudrate": "115200", "format": format])
            XCTAssertEqual(uartTerminal(rx), want, format)
            XCTAssertEqual(uartTerminal(rx, cls: "tx-data"), [], format)
            // Обе линии сразу: RX и TX не смешиваются.
            let both = try Sigrok.decode(c, decoder: "uart", channels: ["rx": 0, "tx": 0],
                                         options: ["baudrate": "115200", "format": format])
            XCTAssertEqual(uartTerminal(both), want, format)
            XCTAssertEqual(uartTerminal(both, cls: "tx-data"), want, format)
        }
    }
}
