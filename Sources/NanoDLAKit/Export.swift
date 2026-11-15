import Foundation

/// CSV расшифровки: time,duration,decoder,class,text. Время и длительность — секунды с точкой,
/// 9 знаков; время — от триггера (до него отрицательное), без триггера — от начала захвата.
public func annotationsCSV(_ annotations: [Annotation], samplerate: Int, trigger: Int?) -> String {
    func seconds(_ n: Int) -> String { String(format: "%.9f", Double(n) / Double(samplerate)) }
    func field(_ s: String) -> String {
        s.contains { $0 == "\"" || $0 == "," || $0.isNewline }
            ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }
    var out = "time,duration,decoder,class,text\n"
    for a in annotations {
        out += [seconds(a.start - (trigger ?? 0)), seconds(a.end - a.start),
                field(a.decoder), field(a.cls), field(a.text)].joined(separator: ",") + "\n"
    }
    return out
}

/// Строка терминала: `samples[i]` — номер сэмпла начала i-го символа `text`.
public struct TerminalLine: Sendable, Equatable {
    public let text: String
    public let samples: [Int]
    /// Начало строки: первый её байт (у пустой строки — байт перевода строки).
    public let start: Int
}

/// Текст терминала из байтовых аннотаций uart класса `cls` ("rx-data" или "tx-data").
/// Понимает format=hex ("48") и format=ascii ("H", непечатные "[0D]"); dec/oct/bin — нет.
/// \n и \r\n заканчивают строку; прочие байты вне 0x20…0x7E — «·», так что на байт
/// всегда один символ. Последняя строка без перевода строки тоже отдаётся.
public func uartTerminal(_ annotations: [Annotation], cls: String = "rx-data") -> [TerminalLine] {
    var lines = [TerminalLine]()
    var text = "", samples = [Int](), start: Int?, cr: Int?   // cr — отложенный \r
    func put(_ c: Character, _ at: Int) { text.append(c); samples.append(at) }
    for a in annotations where a.cls == cls {
        // Один символ — он сам (ascii); иначе hex, возможно в скобках.
        let byte = a.text.count == 1 ? a.text.unicodeScalars.first.flatMap { UInt8(exactly: $0.value) }
            : UInt8(a.text.trimmingCharacters(in: ["[", "]"]), radix: 16)
        guard let byte else { continue }
        start = start ?? a.start
        if let at = cr, byte != 0x0A { put("·", at) }   // одиночный \r
        cr = nil
        switch byte {
        case 0x0A:
            lines.append(TerminalLine(text: text, samples: samples, start: start ?? a.start))
            text = ""; samples = []; start = nil
        case 0x0D: cr = a.start
        case 0x20...0x7E: put(Character(UnicodeScalar(byte)), a.start)
        default: put("·", a.start)
        }
    }
    if let cr { put("·", cr) }
    if let start { lines.append(TerminalLine(text: text, samples: samples, start: start)) }
    return lines
}
