import Foundation

/// Файл сессии sigrok (.sr, версия 2) — zip с файлами `version` ("2"), `metadata` (ini)
/// и сырыми сэмплами `logic-1-N`. Пишем и читаем штатными /usr/bin/zip и /usr/bin/unzip;
/// sigrok-cli для этого не нужен.
public enum Sr {
    /// names — имена 8 каналов (попадают в файл; PulseView их покажет)
    public static func save(_ capture: Capture, names: [String], to url: URL) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("nanodla-sr-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let sr = capture.samplerate
        let rate = sr % 1_000_000 == 0 ? "\(sr / 1_000_000) MHz" : sr % 1000 == 0 ? "\(sr / 1000) kHz" : "\(sr) Hz"
        var meta = "[global]\nsigrok version=0.5.2\n\n[device 1]\ncapturefile=logic-1\n"
            + "total probes=\(channelCount)\nsamplerate=\(rate)\ntotal analog=0\n"
        for (i, name) in names.prefix(channelCount).enumerated() { meta += "probe\(i + 1)=\(escape(name))\n" }
        meta += "unitsize=1\n"
        try Data("2".utf8).write(to: dir.appendingPathComponent("version"))
        try Data(meta.utf8).write(to: dir.appendingPathComponent("metadata"))
        // Один кусок на весь захват: sigrok читает его порциями сам.
        try Data(capture.samples).write(to: dir.appendingPathComponent("logic-1-1"))
        // -1: логические данные и так жмутся в десятки раз, а -6 в разы медленнее.
        _ = try run("/usr/bin/zip", ["-q", "-X", "-1", "out.sr", "version", "metadata", "logic-1-1"], in: dir)
        try? fm.removeItem(at: url)
        try fm.moveItem(at: dir.appendingPathComponent("out.sr"), to: url)
    }

    /// Открывает и файлы sigrok-cli/PulseView: unitsize 1 или больше (берём младшие 8 каналов),
    /// несколько кусков logic-1-N или один старый `logic-1`. Имён всегда 8 (нет в файле — "D<n>").
    public static func load(_ url: URL) throws -> (capture: Capture, names: [String]) {
        _ = try url.checkResourceIsReachable()
        let fm = FileManager.default, file = url.lastPathComponent
        // unzip понимает имя архива как шаблон ([, *, ?) — даём ему ссылку с безопасным именем.
        let link = fm.temporaryDirectory.appendingPathComponent("nanodla-sr-\(UUID().uuidString).zip")
        try fm.createSymbolicLink(at: link, withDestinationURL: url.absoluteURL)
        defer { try? fm.removeItem(at: link) }

        guard let list = try? run("/usr/bin/unzip", ["-Z1", link.path]) else {
            throw DLAError(L("%@ — не файл сессии sigrok (.sr)", file))
        }
        let entries = String(decoding: list, as: UTF8.self).split(separator: "\n").map(String.init)
        guard entries.contains("version"), entries.contains("metadata") else {
            throw DLAError(L("%@ — не файл сессии sigrok (.sr)", file))
        }

        // Ключи первого раздела [device N].
        var dev = [String: String](), section = ""
        let meta = String(decoding: try run("/usr/bin/unzip", ["-p", link.path, "metadata"]), as: UTF8.self)
        for line in meta.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { section = String(line); continue }
            guard section.hasPrefix("[device"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            if dev[key] == nil { dev[key] = unescape(line[line.index(after: eq)...].drop { $0 == " " || $0 == "\t" }) }
        }

        // capturefile — имя без номера куска: "logic-1" → logic-1 (старые файлы), logic-1-1, logic-1-2…
        let base = dev["capturefile"] ?? ""
        let chunks = entries.compactMap { name -> (n: Int, name: String)? in
            if name == base { return (0, name) }
            guard name.hasPrefix(base + "-"), let n = Int(name.dropFirst(base.count + 1)) else { return nil }
            return (n, name)
        }.sorted { $0.n < $1.n }
        guard !base.isEmpty, !chunks.isEmpty else {
            throw DLAError((Int(dev["total analog"] ?? "") ?? 0) > 0
                ? L("В файле %@ только аналоговые каналы — они не поддерживаются", file)
                : L("В файле %@ нет логических данных", file))
        }

        // "1 MHz", "500 kHz", "20000 Hz", "1000000"
        let s = (dev["samplerate"] ?? "").lowercased()
        let num = s.prefix { $0.isNumber || $0 == "." }
        let mult = s.dropFirst(num.count).first { $0 != " " }.flatMap { ["k": 1e3, "m": 1e6, "g": 1e9][$0] } ?? 1
        guard let value = Double(num), value * mult >= 1 else {
            throw DLAError(L("В файле %@ не указана частота дискретизации", file))
        }

        let unit = max(1, Int(dev["unitsize"] ?? "") ?? 1)
        var samples = [UInt8]()
        for chunk in chunks {
            let data = try run("/usr/bin/unzip", ["-p", link.path, chunk.name])
            if unit == 1 {
                samples.append(contentsOf: data)
            } else {
                // Сэмпл little-endian: каналы 0…7 — в первом байте.
                // ponytail: считаем, что кусок кратен unitsize (sigrok пишет именно так)
                data.withUnsafeBytes { p in
                    samples.append(contentsOf: stride(from: 0, to: p.count - unit + 1, by: unit).lazy.map { p[$0] })
                }
            }
        }
        let names = (0..<channelCount).map { dev["probe\($0 + 1)"] ?? "D\($0)" }
        return (Capture(samplerate: Int(value * mult), samples: samples), names)
    }

    // Значения GKeyFile: `\` и управляющие символы экранируются, пробел по краям — `\s`
    // (иначе его срежет разбор).
    private static func escape(_ s: String) -> String {
        var r = ""
        for u in s.unicodeScalars {
            switch u {
            case "\\": r += "\\\\"
            case "\n": r += "\\n"
            case "\r": r += "\\r"
            case "\t": r += "\\t"
            default: r.unicodeScalars.append(u)
            }
        }
        if r.hasPrefix(" ") { r = "\\s" + r.dropFirst() }
        if r.hasSuffix(" ") { r = r.dropLast() + "\\s" }
        return r
    }

    private static func unescape(_ s: Substring) -> String {
        let map: [Unicode.Scalar: Unicode.Scalar] = ["s": " ", "n": "\n", "r": "\r", "t": "\t"]
        var r = "", esc = false
        for u in s.unicodeScalars {
            if esc { r.unicodeScalars.append(map[u] ?? u); esc = false }
            else if u == "\\" { esc = true }
            else { r.unicodeScalars.append(u) }
        }
        return r
    }

    private static func run(_ tool: String, _ args: [String], in dir: URL? = nil) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.currentDirectoryURL = dir
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw DLAError(L("%@ завершился с кодом %d", (tool as NSString).lastPathComponent, p.terminationStatus))
        }
        return data
    }
}
