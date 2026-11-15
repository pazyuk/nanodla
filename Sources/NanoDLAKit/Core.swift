import Foundation

/// Частоты дискретизации fx2lafw, Гц (делители 48 и 30 МГц).
public let samplerates = [
    20_000, 25_000, 50_000, 100_000, 200_000, 250_000, 500_000,
    1_000_000, 2_000_000, 3_000_000, 4_000_000, 6_000_000, 8_000_000,
    12_000_000, 16_000_000, 24_000_000,
]

public let channelCount = 8

/// Локализация по стандартной схеме macOS: ключ — русская строка, перевод
/// лежит в Resources/en.lproj/Localizable.strings (в бандл кладёт build_app.sh).
public func L(_ key: String, _ args: CVarArg...) -> String {
    let f = NSLocalizedString(key, comment: "")
    return args.isEmpty ? f : String(format: f, arguments: args)
}

/// Источник сэмплов: реальный прибор (`FX2Device`) или эмулятор (`DemoSource`).
public protocol Source: AnyObject {
    /// Блокирует поток — вызывать НЕ из главного потока. Отдаёт сэмплы (байт на сэмпл,
    /// бит n = канал n) порциями, строго по порядку, пока `chunk` не вернёт false или не
    /// вызван `cancel()`; тогда нормально возвращается. Буфер порции жив только внутри вызова.
    func stream(samplerate: Int, chunk: (UnsafeBufferPointer<UInt8>) -> Bool) throws
    /// Можно звать из любого потока.
    func cancel()
}

public struct Trigger: Sendable, Equatable {
    public enum Kind: String, CaseIterable, Sendable { case rising, falling, high, low }
    public var channel: Int      // 0…7
    public var kind: Kind
    public init(channel: Int, kind: Kind) { self.channel = channel; self.kind = kind }
}

public struct DLAError: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Захват (в том числе ещё растущий). `edges[ch]` — номера сэмплов, на которых уровень
/// канала меняется (по возрастанию); по ним рисуется осциллограмма.
public struct Capture: Sendable {
    public let samplerate: Int
    public private(set) var samples: [UInt8]
    public private(set) var edges = [[Int]](repeating: [], count: channelCount)
    /// Номер сэмпла, на котором сработал триггер (для отметки на экране).
    public var trigger: Int?

    public init(samplerate: Int, samples: [UInt8] = []) {
        self.samplerate = samplerate
        self.samples = samples
        samples.withUnsafeBufferPointer { scan($0, at: 0) }
    }

    /// Дописывает сэмплы и их фронты (включая фронт на стыке с уже накопленным).
    public mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        let at = samples.count
        samples.append(contentsOf: bytes)
        scan(bytes, at: at)
    }

    public mutating func append(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { append($0) }
    }

    /// Фронты в `p`, которая лежит в samples начиная с номера `base`.
    private mutating func scan(_ p: UnsafeBufferPointer<UInt8>, at base: Int) {
        guard var prev = base > 0 ? samples[base - 1] : p.first else { return }
        var i = 0
        while i < p.count {
            let v = p[i]
            if v != prev {
                let diff = v ^ prev
                for ch in 0..<channelCount where diff & (1 << ch) != 0 { edges[ch].append(base + i) }
                prev = v
            }
            i += 1
        }
    }

    public var duration: Double { Double(samples.count) / Double(samplerate) }

    public func level(_ ch: Int, at sample: Int) -> Bool {
        samples.indices.contains(sample) && samples[sample] & (1 << ch) != 0
    }
}

// MARK: - Декодеры (реализация — Decoders.swift, через sigrok-cli)

public struct DecoderInfo: Sendable, Identifiable {
    public struct Channel: Sendable, Identifiable {
        public let id: String, name: String, desc: String, required: Bool
        public init(id: String, name: String, desc: String, required: Bool) {
            self.id = id; self.name = name; self.desc = desc; self.required = required
        }
    }
    public struct Option: Sendable, Identifiable {
        /// `values` пуст, если значение произвольное; иначе — список допустимых.
        public let id: String, desc: String, defaultValue: String, values: [String]
        public init(id: String, desc: String, defaultValue: String, values: [String]) {
            self.id = id; self.desc = desc; self.defaultValue = defaultValue; self.values = values
        }
    }
    /// Строка аннотаций (дорожка под осциллограммой) и классы, которые в неё попадают.
    public struct Row: Sendable, Identifiable {
        public let id: String, desc: String, classes: [String]
        public init(id: String, desc: String, classes: [String]) {
            self.id = id; self.desc = desc; self.classes = classes
        }
    }
    public let id: String, name: String, longName: String
    public let channels: [Channel], options: [Option], rows: [Row]
    /// Что декодер принимает и что отдаёт дальше по стеку ("logic", "i2c", "uart"…):
    /// декодер B можно поставить поверх A, если у них есть общий id в A.outputs и B.inputs.
    public let inputs: [String], outputs: [String]
    public init(id: String, name: String, longName: String,
                channels: [Channel], options: [Option], rows: [Row],
                inputs: [String] = ["logic"], outputs: [String] = []) {
        self.id = id; self.name = name; self.longName = longName
        self.channels = channels; self.options = options; self.rows = rows
        self.inputs = inputs; self.outputs = outputs
    }
}

public struct Annotation: Sendable {
    public let start: Int, end: Int   // номера сэмплов
    public let cls: String            // класс аннотации (например "rx-data")
    public let text: String
    public let decoder: String        // id декодера, выдавшего аннотацию (важно для стека)
    public init(start: Int, end: Int, cls: String, text: String, decoder: String = "") {
        self.start = start; self.end = end; self.cls = cls; self.text = text; self.decoder = decoder
    }
}
