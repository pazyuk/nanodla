import Foundation

/// Декодирование протоколов внешним `sigrok-cli` (проверено на 0.7.2).
public enum Sigrok {
    /// Путь к sigrok-cli (/opt/homebrew/bin, /usr/local/bin, PATH) или nil
    public static var cli: URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return (["/opt/homebrew/bin", "/usr/local/bin"] + path.split(separator: ":").map(String.init))
            .map { $0 + "/sigrok-cli" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Все декодеры: (id, краткое описание), отсортированы по id
    public static func list() throws -> [(id: String, name: String)] {
        // Секция «Supported protocol decoders:» — строки "  id   описание" до пустой строки.
        let lines = try run(["-L"]).split(separator: "\n", omittingEmptySubsequences: false)
        guard let head = lines.firstIndex(of: "Supported protocol decoders:") else { return [] }
        return lines[(head + 1)...].prefix { !$0.isEmpty }.compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), parts[1].trimmingCharacters(in: .whitespaces))
        }.sorted { $0.id < $1.id }
    }

    /// Каналы, опции и строки аннотаций декодера — разбор `sigrok-cli -P <id> --show`
    public static func info(_ id: String) throws -> DecoderInfo {
        var head = [String: String]()
        var channels = [DecoderInfo.Channel](), options = [DecoderInfo.Option](), rows = [DecoderInfo.Row]()
        var classes = [String](), inputs = [String](), outputs = [String]()
        var section = ""
        // "id (имя): остальное"
        func named(_ s: Substring) -> (id: String, name: String, rest: String)? {
            guard let a = s.range(of: " ("), let b = s.range(of: "):", range: a.upperBound..<s.endIndex)
            else { return nil }
            return (String(s[..<a.lowerBound]), String(s[a.upperBound..<b.lowerBound]),
                    s[b.upperBound...].trimmingCharacters(in: .whitespaces))
        }
        for line in try run(["-P", id, "--show"]).split(separator: "\n") {
            if section == "Documentation" { break }
            guard line.hasPrefix("- ") else {
                if let c = line.firstIndex(of: ":") {
                    section = String(line[..<c])
                    head[section] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            let item = line.dropFirst(2)
            switch section {
            // «None.» идёт без "- " и сюда не попадает.
            case "Possible decoder input IDs": inputs.append(String(item))
            case "Possible decoder output IDs": outputs.append(String(item))
            case "Annotation classes":
                if let c = item.range(of: ": ") { classes.append(String(item[..<c.lowerBound])) }
            case "Annotation rows":
                if let r = named(item) {
                    rows.append(.init(id: r.id, desc: r.name, classes: r.rest.components(separatedBy: ", ")))
                }
            case "Required channels", "Optional channels":
                if let c = named(item) {
                    channels.append(.init(id: c.id, name: c.name, desc: c.rest, required: section.hasPrefix("Req")))
                }
            case "Options":
                // "id: описание (v1, v2, default v)" или "id: описание (default v)"
                guard let c = item.range(of: ": "), let open = item.range(of: " (", options: .backwards),
                      item.hasSuffix(")") else { continue }
                var vals = item[open.upperBound...].dropLast().components(separatedBy: ", ")
                let quote = CharacterSet(charactersIn: "'")
                let def = vals.removeLast().dropFirst("default ".count).trimmingCharacters(in: quote)
                options.append(.init(id: String(item[..<c.lowerBound]),
                                     desc: String(item[c.upperBound..<open.lowerBound]),
                                     defaultValue: def,
                                     values: vals.map { $0.trimmingCharacters(in: quote) }))
            default: break
            }
        }
        // У части декодеров (i2s, swd, lm75…) строк нет — кладём все классы в одну.
        if rows.isEmpty, !classes.isEmpty {
            rows = [.init(id: id, desc: head["Name"] ?? id, classes: classes)]
        }
        return DecoderInfo(id: id, name: head["Name"] ?? id, longName: head["Long name"] ?? "",
                           channels: channels, options: options, rows: rows,
                           inputs: inputs, outputs: outputs)
    }

    /// Прогнать декодер по захвату. channels: id канала декодера → номер канала анализатора (0…7);
    /// options: id опции → значение; stack — декодеры поверх базового, по порядку (у них только опции).
    /// Возвращает аннотации всех декодеров стека; чей это вывод — в `Annotation.decoder`.
    public static func decode(_ capture: Capture, decoder: String,
                              channels: [String: Int], options: [String: String],
                              stack: [(id: String, options: [String: String])] = []) throws -> [Annotation] {
        // sigrok-cli на неизвестный канал только ругается в stderr и декодирует мусор.
        if let bad = channels.first(where: { !(0..<channelCount).contains($0.value) }) {
            throw DLAError(L("Канал %@: нет канала %lld", bad.key, bad.value))
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nanodla-\(UUID().uuidString).bin")
        try Data(capture.samples).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        // Каналы binary-входа называются "0"…"7".
        // Стек — через запятую в одном -P: "i2c:scl=1:sda=2,eeprom24xx:chip=generic".
        let spec = ([[decoder] + channels.map { "\($0)=\($1)" } + options.map { "\($0)=\($1)" }]
                    + stack.map { [$0.id] + $0.options.map { "\($0)=\($1)" } })
            .map { $0.joined(separator: ":") }.joined(separator: ",")
        // Класс аннотации и все варианты текста 0.7.2 печатает только при -l 4:
        //   509-579 uart-1: rx-data: "48"
        //   500-509 uart-1: rx-start: "Start bit" "Start" "S"
        //   510-590 eeprom24xx-1: control-word: "Control word" "Control" "CW" "C"
        let out = try run(["-i", file.path,
                           "-I", "binary:numchannels=\(channelCount):samplerate=\(capture.samplerate)",
                           "-P", spec, "--protocol-decoder-samplenum", "-l", "4"])
        var result = [Annotation]()
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3)
            guard parts.count == 4, parts[2].hasSuffix(":"), parts[3].hasPrefix("\""),
                  let dash = parts[0].firstIndex(of: "-"),
                  let start = Int(parts[0][..<dash]), let end = Int(parts[0][parts[0].index(after: dash)...])
            else { continue }
            // ponytail: кавычки в тексте не экранируются; текст с `" "` внутри разрежется надвое
            let text = parts[3].dropFirst().dropLast().components(separatedBy: "\" \"")
                .max { $0.count < $1.count } ?? ""
            // "uart-1:" → "uart" (в id декодеров дефисов нет)
            let inst = parts[1].dropLast()
            result.append(Annotation(start: start, end: end, cls: String(parts[2].dropLast()), text: text,
                                     decoder: String(inst[..<(inst.lastIndex(of: "-") ?? inst.endIndex)])))
        }
        // sigrok выдаёт аннотации не по порядку (биты I2C/SPI — задом наперёд).
        return result.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    private static func run(_ args: [String]) throws -> String {
        guard let cli else { throw DLAError(L("Установите sigrok-cli: brew install sigrok-cli")) }
        let p = Process()
        p.executableURL = cli
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // Оба pipe читаем до конца и одновременно, иначе заполненный буфер подвесит процесс.
        var errData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errData = err.fileHandleForReading.readDataToEndOfFile() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            // При -l 4 stderr забит отладкой; сама ошибка — в последней строке.
            let last = String(decoding: errData, as: UTF8.self).split(separator: "\n").last
            throw DLAError(last.map { "sigrok-cli: \($0)" } ?? L("sigrok-cli завершился с кодом %d", p.terminationStatus))
        }
        // Исключение в Python-декодере (не тот вход у верхнего декодера стека, нет нужного канала,
        // ошибка в самом декодере) кода возврата не меняет: вывод просто обрывается или неполон.
        if let fail = String(decoding: errData, as: UTF8.self).split(separator: "\n").first(where: {
            $0.hasPrefix("srd: ") && ($0.contains(" decode() failed: ") || $0.contains(": Protocol decoder instance "))
        }) {
            throw DLAError("sigrok-cli: \(fail.dropFirst(5))")
        }
        return String(decoding: outData, as: UTF8.self)
    }
}
