// Состояние приложения: источник, захват, вид (масштаб, маркеры), декодеры, файл.
// Всё живёт в главном потоке; захват, файлы и sigrok-cli — в фоне, результат через main.async.
import AppKit
import SwiftUI
import UniformTypeIdentifiers
#if canImport(NanoDLAKit)
import NanoDLAKit
#endif

let appName = "nanoDLA"
let maxSamples = 200_000_000
let durations: [Double] = [0.01, 0.1, 1, 5, 10]
let trigKinds: [(kind: Trigger.Kind, name: String)] = [
    (.rising, "фронт ↑"), (.falling, "спад ↓"), (.high, "высокий"), (.low, "низкий"),
]
let trigPres: [Double] = [0, 0.1, 0.5, 0.9]   // доля предыстории от длины захвата

/// Первый индекс i ≥ from, для которого pred(i) истинно (pred монотонен: ложь…ложь, истина…истина).
func partition(_ n: Int, from: Int = 0, _ pred: (Int) -> Bool) -> Int {
    var lo = from, hi = n
    while lo < hi {
        let mid = (lo + hi) / 2
        if pred(mid) { hi = mid } else { lo = mid + 1 }
    }
    return lo
}

func lowerBound(_ a: [Int], _ v: Int, from: Int = 0) -> Int { partition(a.count, from: from) { a[$0] >= v } }

private func scaled(_ v: Double, _ units: [(Double, String)]) -> String {
    let u = units.first { abs(v) >= $0.0 } ?? units[units.count - 1]
    return String(format: "%.6g %@", v / u.0, L(u.1))
}

func fmtTime(_ t: Double) -> String {
    t == 0 ? "0 " + L("с") : scaled(t, [(1, "с"), (1e-3, "мс"), (1e-6, "мкс"), (1e-9, "нс")])
}

func fmtFreq(_ f: Double) -> String { scaled(f, [(1e6, "МГц"), (1e3, "кГц"), (1, "Гц")]) }

/// Тексты аннотаций одной строкой: посимвольный вывод (UART ascii: «H», «e», «[0D]») — слитно,
/// остальное — через пробел.
func joinedText(_ texts: [String]) -> String { texts.joined(separator: isPerChar(texts) ? "" : " ") }

/// Посимвольный вывод декодера: каждый текст — один символ или код в скобках («[0D]»).
func isPerChar(_ texts: [String]) -> Bool {
    texts.allSatisfy { $0.count <= 1 || ($0.hasPrefix("[") && $0.hasSuffix("]") && $0.count <= 5) }
}

func fmtCount(_ n: Int) -> String { scaled(Double(n), [(1e6, "М"), (1e3, "к"), (1, "")]) }

// ---- геометрия вида: чистые функции (вид = время у левого края t0 и секунд на точку scale) ----

/// Вид в допустимых пределах: не мельче «весь захват», не крупнее 50 точек на сэмпл, без выхода за края.
func clampedView(t0: Double, scale: Double, duration: Double, width: Double, rate: Double) -> (t0: Double, scale: Double) {
    guard duration > 0, width > 0 else { return (t0, scale) }
    let s = min(max(scale, 1 / (rate * 50)), duration / width)
    return (max(0, min(t0, duration - width * s)), s)
}

/// Множитель масштаба на шаг колеса мыши: ×1.25 за «щелчок» (вверх — приблизить), не больше 4 щелчков за событие.
func wheelZoomFactor(_ deltaY: Double) -> Double {
    guard deltaY != 0 else { return 1 }
    // первый щелчок macOS часто отдаёт дробным (0.1) — считаем его целым
    return pow(1.25, -max(-4, min(4, deltaY < 0 ? min(deltaY, -1) : max(deltaY, 1))))
}

/// Рамка видимой области на полосе-обзоре шириной `width`: не уже `minWidth` (центр сохраняется)
/// и не вылезает за полосу.
func overviewFrame(t0: Double, span: Double, duration: Double, width: Double, minWidth: Double = 14) -> (x0: Double, x1: Double) {
    guard duration > 0, width > 0 else { return (0, 0) }
    let k = width / duration
    var x0 = t0 * k, x1 = (t0 + span) * k
    if x1 - x0 < minWidth {
        let mid = (x0 + x1) / 2
        x0 = max(0, min(mid - minWidth / 2, width - minWidth))
        x1 = x0 + minWidth
    }
    return (max(0, x0), min(width, x1))
}

/// Декодер на экране: настройки и результат последнего прогона. Базовый декодер (base == nil)
/// держит стек `upper`; у верхних каналов нет, а running/gen не используются.
struct DecoderTrack: Identifiable {
    let id = UUID()
    var info: DecoderInfo
    var base: UUID?                          // для верхнего — id базового декодера
    var channels: [String: Int] = [:]        // id канала декодера → номер канала прибора
    var options: [String: String] = [:]
    var rows: [(title: String, anns: [Annotation])] = []   // только непустые, по start
    var error: String?
    var upper: [DecoderTrack] = []
    var running = false
    var gen = 0                              // отсекает результат устаревшего прогона

    var ready: Bool { info.channels.allSatisfy { !$0.required || channels[$0.id] != nil } }
    var layers: [DecoderTrack] { [self] + upper }
    /// sigrok-cli получает только изменённые опции — остальные он знает сам.
    var changedOptions: [String: String] {
        options.filter { k, v in info.options.first { $0.id == k }?.defaultValue != v }
    }
}

private func layoutRows(_ anns: [Annotation], _ info: DecoderInfo) -> [(title: String, anns: [Annotation])] {
    var rowOf: [String: Int] = [:]
    for (i, r) in info.rows.enumerated() { for c in r.classes { rowOf[c] = i } }
    var buckets = [[Annotation]](repeating: [], count: info.rows.count + 1)
    for a in anns { buckets[rowOf[a.cls] ?? info.rows.count].append(a) }
    return zip(info.rows.map(\.desc) + [L("прочее")], buckets)
        .filter { !$1.isEmpty }
        .map { (title: $0, anns: $1.sorted { $0.start < $1.start }) }
}

/// Накопитель порций живого захвата: поток захвата дописывает, главный забирает всё разом.
/// Больше длины захвата в нём не окажется, даже если главный поток надолго занят.
private final class LiveBuffer {
    let lock = NSLock()
    var pending = [UInt8]()
    var waiting = false      // ждём триггер
}

@Observable final class AppModel {
    static let shared = AppModel()

    let demo = CommandLine.arguments.contains("--demo")
    let hasSigrok = Sigrok.cli != nil

    var samplerate = 1_000_000 { didSet { persist() } }
    var duration = 1.0 { didSet { persist() } }
    var count: Int { min(Int(duration * Double(samplerate)), maxSamples) }
    var trigChannel = -1 { didSet { persist() } }   // −1 — без триггера
    var trigKind = Trigger.Kind.rising { didSet { persist() } }
    var trigPre = 0.1 { didSet { persist() } }
    var connected = false
    var capturing = false
    var waitingTrigger = false
    var progress = 0.0
    var busy: String?                        // идёт открытие/сохранение файла
    var error: String?
    var fileURL: URL?
    var names = (0..<channelCount).map { "D\($0)" } { didSet { persist() } }
    // дорожки каналов: порядок на экране и скрытые (декодерам и триггеру доступны все)
    var order = Array(0..<channelCount) { didSet { persist() } }
    var hidden: Set<Int> = [] { didSet { persist() } }
    var visible: [Int] { order.filter { !hidden.contains($0) } }

    // Захват растёт на месте (append раз в кадр), поэтому хранится вне Observation, а вью
    // узнают об изменениях по `frame`. Копию Capture нельзя держать дольше одного вызова
    // (в замыкании Canvas, в @State…): лишняя ссылка — и append скопирует весь буфер.
    @ObservationIgnored private var store: Capture?
    private(set) var frame = 0
    var capture: Capture? {
        _ = frame
        return store
    }

    // вид: время у левого края (с) и секунд на точку экрана
    var t0 = 0.0
    var scale = 1e-3
    var markerA: Double?
    var markerB: Double?
    @ObservationIgnored var width: CGFloat = 1000 {
        didSet {
            // показан был весь захват — после смены ширины (панель, окно) показываем его же
            if let c = store, abs(Double(oldValue) * scale - c.duration) < c.duration * 1e-9 { scale = .infinity }
            clampView()
        }
    }
    @ObservationIgnored var following = true   // во время захвата вид сам показывает всё набранное

    var decoders: [DecoderTrack] = []
    var editing: DecoderTrack?
    var decoderList: [(id: String, name: String)] = []
    var infos: [String: DecoderInfo] = [:]   // кэш описаний всех декодеров (нужен inputs/outputs)

    // панель расшифровки и навигация (логика — Panels.swift)
    var panelOpen = false { didSet { rebuildPanel() } }
    var panelTab = 0
    var query = "" { didSet { rebuildPanel() } }
    var tableLayer: UUID? { didSet { rebuildPanel() } }
    var classOn: [String: Bool] = [:] { didSet { rebuildPanel() } }   // "декодер:класс" → показывать (иначе правило по умолчанию)
    var termLayer: UUID? { didSet { rebuildPanel() } }
    var table: [TableRow] = []
    var classes: [(key: String, name: String, on: Bool)] = []
    var term: [TermRow] = []
    var termHint: String?
    var selected: AnnKey?          // выбранная аннотация: подсвечена и в таблице, и на осциллограмме
    var hovered: AnnKey?           // аннотация под курсором на осциллограмме
    var scrollRow = 0              // к какой строке прокрутить таблицу; scrollTick — «прокрути сейчас»
    var scrollTick = 0
    var focusSearch = 0            // ⌘F: счётчик-сигнал поставить фокус в поиск
    var activeCh: Int?             // канал, по которому ходят стрелки ← →
    // автоопределение протоколов (логика и лист — Panels.swift)
    var detecting = false
    var guesses: [Guess]?          // не nil — открыт лист с предложениями
    var guessOn: Set<Int> = []     // отмеченные предложения (Guess.id)
    var renameOnApply = true
    var hintDetect = false         // первый захват без декодеров — подсветить кнопку «Что это?»
    @ObservationIgnored var activeAnns: [Annotation] = []   // дорожка, по которой ходят ⌥← ⌥→
    @ObservationIgnored var panelGen = 0

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var live: LiveBuffer?
    @ObservationIgnored private var liveTimer: Timer?
    @ObservationIgnored private var liveStarted = false   // пришли первые данные, прежний захват заменён
    @ObservationIgnored private var liveRate = 0
    @ObservationIgnored private var liveCount = 0
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var loadingDecoders = false
    @ObservationIgnored private var detectOffered = false
    @ObservationIgnored private var loaded = false          // настройки прочитаны — можно записывать
    // Пока открыт файл, на экране его имена каналов; свои лежат здесь, в настройки пишутся
    // только они, а на экран возвращаются со следующим захватом.
    @ObservationIgnored private var userNames: [String]?

    private init() {
        if hasSigrok { loadDecoders() }
        if !demo { restore() }   // демо всегда открывается одинаково и настройки не трогает
        if demo {
            // демо показывает всё сразу: захват и UART на канале 0
            DispatchQueue.main.async { [self] in
                toggleCapture()
                if hasSigrok { addDecoder("uart", channels: ["rx": 0]) }
            }
        } else {
            connected = FX2Device.isConnected
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [unowned self] _ in
                if !capturing { connected = FX2Device.isConnected }
            }
        }
    }

    var title: String { fileURL.map { "\($0.lastPathComponent) — \(appName)" } ?? appName }

    // ---- захват ----------------------------------------------------------

    private func makeSource() throws -> Source {
        if let source { return source }
        if demo { return DemoSource() }
        let name = "fx2lafw-saleae-logic"
        let urls = [Bundle.main.url(forResource: name, withExtension: "fw")]
            + ["/opt/homebrew", "/usr/local"].map { URL(fileURLWithPath: "\($0)/share/sigrok-firmware/\(name).fw") }
        for case let url? in urls {
            if let fw = try? Data(contentsOf: url) { return FX2Device(firmware: fw) }
        }
        throw DLAError(L("Не найдена прошивка %@.fw — положите её в /opt/homebrew/share/sigrok-firmware/", name))
    }

    func toggleCapture() {
        if capturing { return stop() }
        guard busy == nil else { return }
        error = nil
        let src: Source
        do { src = try makeSource() } catch {
            self.error = error.localizedDescription
            return
        }
        source = src
        let buf = LiveBuffer(), rate = samplerate, n = count
        let trigger = trigChannel >= 0 ? Trigger(channel: trigChannel, kind: trigKind) : nil
        let pre = Int(Double(n) * trigPre)
        live = buf
        liveRate = rate
        liveCount = n
        liveStarted = false
        stopRequested = false
        following = true
        capturing = true
        waitingTrigger = false
        progress = 0
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [unowned self] _ in drain() }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
        DispatchQueue.global(qos: .userInitiated).async {
            // в emit только копирование: на 24 МГц прибор не прощает задержек
            let result = Result {
                try acquire(from: src, samplerate: rate, count: n, trigger: trigger, pre: pre,
                            waiting: { w in buf.lock.withLock { buf.waiting = w } },
                            emit: { p in buf.lock.withLock { buf.pending.append(contentsOf: p) } })
            }
            DispatchQueue.main.async { self.finishCapture(result) }
        }
    }

    /// Раз в кадр: забирает накопленное и дописывает в захват на экране.
    private func drain() {
        guard let buf = live else { return }
        // cancel() до входа источника в stream теряется — повторяем, пока захват не кончится
        if stopRequested { source?.cancel() }
        var chunk = [UInt8]()
        let waiting = buf.lock.withLock { () -> Bool in
            swap(&chunk, &buf.pending)
            return buf.waiting
        }
        if waiting != waitingTrigger { waitingTrigger = waiting }
        guard !chunk.isEmpty else { return }
        if !liveStarted {
            liveStarted = true
            var samples = [UInt8]()
            samples.reserveCapacity(liveCount)   // иначе рост массива копировал бы десятки МБ
            store = Capture(samplerate: liveRate, samples: samples)
            fileURL = nil
            if let own = userNames {
                userNames = nil
                names = own
            }
            markerA = nil
            markerB = nil
            for d in decoders { run(d.id) }      // во время захвата это только очищает результаты
        }
        store?.append(chunk)
        progress = Double(store?.samples.count ?? 0) / Double(max(liveCount, 1))
        frame += 1
        if following { fit() }
    }

    private func finishCapture(_ result: Result<Int?, Error>) {
        drain()
        liveTimer?.invalidate()
        liveTimer = nil
        live = nil
        capturing = false
        waitingTrigger = false
        switch result {
        case .failure(let e):
            error = e.localizedDescription
            source = nil   // после ошибки прибор открываем заново
        case .success(let trigger):
            if liveStarted { store?.trigger = trigger }
        }
        guard liveStarted else { return }   // «Стоп» до первых данных — остаётся прежний захват
        if decoders.isEmpty && !detectOffered {
            detectOffered = true
            hintDetect = true
        }
        frame += 1
        if following { fit() }
        for d in decoders { run(d.id) }
    }

    func stop() {
        stopRequested = true
        source?.cancel()
    }

    // ---- файл ------------------------------------------------------------

    private static let srType = UTType(filenameExtension: "sr") ?? .data

    func openPanel() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [Self.srType]
        if p.runModal() == .OK, let url = p.url { open(url) }
    }

    func open(_ url: URL) {
        guard !capturing, busy == nil else { return }
        error = nil
        busy = L("Открываю %@…", url.lastPathComponent)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Sr.load(url) }
            DispatchQueue.main.async {
                self.busy = nil
                switch r {
                case .failure(let e): self.error = e.localizedDescription
                case .success(let f):
                    self.store = f.capture
                    self.frame += 1
                    if self.userNames == nil { self.userNames = self.names }
                    self.names = f.names
                    if samplerates.contains(f.capture.samplerate) { self.samplerate = f.capture.samplerate }
                    self.fileURL = url
                    self.markerA = nil
                    self.markerB = nil
                    self.fit()
                    for d in self.decoders { self.run(d.id) }
                }
            }
        }
    }

    func savePanel() {
        guard !capturing, busy == nil, let cap = store, !cap.samples.isEmpty else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmmss"
        let p = NSSavePanel()
        p.allowedContentTypes = [Self.srType]
        p.nameFieldStringValue = fileURL?.lastPathComponent ?? "nanodla_\(f.string(from: Date())).sr"
        if p.runModal() == .OK, let url = p.url { save(cap, to: url) }
    }

    private func save(_ cap: Capture, to url: URL) {
        let names = names
        error = nil
        busy = L("Сохраняю %@…", url.lastPathComponent)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Sr.save(cap, names: names, to: url) }
            DispatchQueue.main.async {
                self.busy = nil
                switch r {
                case .failure(let e): self.error = e.localizedDescription
                case .success: self.fileURL = url
                }
            }
        }
    }

    // ---- настройки между запусками (UserDefaults) --------------------------

    private func persist() {
        guard loaded, !demo else { return }
        let d = UserDefaults.standard
        d.set(samplerate, forKey: "samplerate")
        d.set(duration, forKey: "duration")
        d.set(trigChannel, forKey: "trigChannel")
        d.set(trigKind.rawValue, forKey: "trigKind")
        d.set(trigPre, forKey: "trigPre")
        d.set(userNames ?? names, forKey: "names")
        d.set(order, forKey: "order")
        d.set(hidden.sorted(), forKey: "hidden")
        d.set(decoders.map { b in
            ["id": b.info.id, "channels": b.channels, "options": b.options,
             "upper": b.upper.map { ["id": $0.info.id, "options": $0.options] }] as [String: Any]
        }, forKey: "decoders")
    }

    private func restore() {
        let d = UserDefaults.standard
        if let v = d.object(forKey: "samplerate") as? Int, samplerates.contains(v) { samplerate = v }
        if let v = d.object(forKey: "duration") as? Double, durations.contains(v) { duration = v }
        if let v = d.object(forKey: "trigChannel") as? Int, (-1..<channelCount).contains(v) { trigChannel = v }
        if let v = d.string(forKey: "trigKind").flatMap(Trigger.Kind.init(rawValue:)) { trigKind = v }
        if let v = d.object(forKey: "trigPre") as? Double, trigPres.contains(v) { trigPre = v }
        if let v = d.stringArray(forKey: "names"), v.count == channelCount { names = v }
        if let v = d.array(forKey: "order") as? [Int], v.sorted() == Array(0..<channelCount) { order = v }
        if let v = d.array(forKey: "hidden") as? [Int] { hidden = Set(v).intersection(0..<channelCount) }
        let saved = d.array(forKey: "decoders") as? [[String: Any]] ?? []
        guard hasSigrok, !saved.isEmpty else {
            loaded = true
            return
        }
        // Описания декодеров берём у sigrok-cli заново; чего там больше нет — молча пропускаем.
        DispatchQueue.global(qos: .userInitiated).async {
            func track(_ s: [String: Any], base: UUID?) -> DecoderTrack? {
                guard let id = s["id"] as? String, let info = try? Sigrok.info(id),
                      info.channels.isEmpty == (base != nil) else { return nil }
                var t = DecoderTrack(info: info, base: base)
                let options = s["options"] as? [String: String] ?? [:]
                for o in info.options { t.options[o.id] = options[o.id] ?? o.defaultValue }
                for (k, v) in s["channels"] as? [String: Int] ?? [:]
                where info.channels.contains(where: { $0.id == k }) && (0..<channelCount).contains(v) {
                    t.channels[k] = v
                }
                return t
            }
            var result = [DecoderTrack]()
            for s in saved {
                guard var t = track(s, base: nil) else { continue }
                for u in s["upper"] as? [[String: Any]] ?? [] {
                    guard let layer = track(u, base: t.id) else { break }   // выше несработавшего уровня стек не строим
                    t.upper.append(layer)
                }
                result.append(t)
            }
            DispatchQueue.main.async {
                self.decoders = result + self.decoders
                self.loaded = true
                for d in result { self.run(d.id) }
            }
        }
    }

    // ---- каналы на экране ------------------------------------------------

    func name(_ ch: Int) -> String { names[ch].isEmpty ? "D\(ch)" : names[ch] }

    /// Сдвинуть дорожку канала на `by` позиций среди видимых.
    func move(_ ch: Int, by: Int) {
        let vis = visible
        guard let i = vis.firstIndex(of: ch), by != 0 else { return }
        let target = vis[max(0, min(vis.count - 1, i + by))]
        guard target != ch else { return }
        var o = order
        o.removeAll { $0 == ch }
        o.insert(ch, at: o.firstIndex(of: target)! + (by > 0 ? 1 : 0))
        order = o
    }

    // ---- вид -------------------------------------------------------------

    func clampView() {
        guard let c = store, c.duration > 0 else { return }
        (t0, scale) = clampedView(t0: t0, scale: scale, duration: c.duration, width: Double(max(width, 1)),
                                  rate: Double(c.samplerate))
    }

    /// Длительность захвата и видимый отрезок времени — для полосы-обзора.
    var duration0: Double { capture?.duration ?? 0 }
    var span: Double { Double(width) * scale }

    func fit() {
        following = true
        scale = .infinity
        t0 = 0
        clampView()
    }

    /// factor < 1 — приблизить; время под точкой x остаётся на месте.
    func zoom(by factor: Double, at x: CGFloat) {
        following = false
        let t = t0 + Double(x) * scale
        scale *= factor
        clampView()
        t0 = t - Double(x) * scale
        clampView()
    }

    func pan(to t: Double) {
        following = false
        t0 = t
        clampView()
    }

    /// Показать отрезок времени a…b (перетаскивание края рамки обзора); keepRight — на месте остаётся
    /// правый край, если масштаб упёрся в предел.
    func setRange(_ a: Double, _ b: Double, keepRight: Bool) {
        guard let c = store, c.duration > 0 else { return }
        following = false
        let lo = max(0, min(a, b)), hi = min(c.duration, max(a, b))
        scale = (hi - lo) / Double(max(width, 1))
        clampView()
        t0 = keepRight ? hi - span : lo
        clampView()
    }

    // ---- декодеры --------------------------------------------------------

    /// Список декодеров и (≈2 с в фоне) описания всех — по ним видно, кто на кого ставится.
    func loadDecoders() {
        guard decoderList.isEmpty, !loadingDecoders else { return }
        loadingDecoders = true
        DispatchQueue.global(qos: .utility).async {
            let r = Result { try Sigrok.list() }
            DispatchQueue.main.async {
                switch r {
                case .success(let l): self.decoderList = l
                case .failure(let e):
                    self.error = L("Список декодеров: %@", e.localizedDescription)
                    self.loadingDecoders = false
                }
            }
            guard let list = try? r.get() else { return }
            var infos = [String: DecoderInfo]()
            for d in list { infos[d.id] = try? Sigrok.info(d.id) }   // на некоторых sigrok-cli падает — пропускаем
            DispatchQueue.main.async { self.infos = infos }
        }
    }

    /// Базовые декодеры для списка «Добавить декодер»; пока кэш не готов — все.
    var baseDecoders: [(id: String, name: String)] {
        infos.isEmpty ? decoderList : decoderList.filter { infos[$0.id]?.inputs == ["logic"] }
    }

    /// Что можно поставить поверх стека декодера d.
    func stackable(on d: DecoderTrack) -> [(id: String, name: String)] {
        let outputs = Set(d.layers[d.layers.count - 1].info.outputs)
        return decoderList.filter { infos[$0.id].map { !outputs.isDisjoint(with: $0.inputs) } ?? false }
    }

    /// base — id базового декодера, поверх стека которого ставим. С channels добавляет сразу,
    /// без них открывает лист настройки (если настраивать есть что).
    func addDecoder(_ id: String, channels: [String: Int]? = nil, options: [String: String] = [:], on base: UUID? = nil) {
        let cached = infos[id]
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try cached ?? Sigrok.info(id) }
            DispatchQueue.main.async {
                switch r {
                case .failure(let e): self.error = L("Декодер %@: %@", id, e.localizedDescription)
                case .success(let info) where base == nil && info.channels.isEmpty:
                    self.error = L("Декодер %@ работает только поверх другого декодера", id)
                case .success(let info):
                    var d = DecoderTrack(info: info, base: base)
                    for o in info.options { d.options[o.id] = o.defaultValue }
                    // у UART данные по умолчанию в hex — текстом читать удобнее
                    if id == "uart", info.options.contains(where: { $0.id == "format" && $0.values.contains("ascii") }) {
                        d.options["format"] = "ascii"
                    }
                    d.options.merge(options.filter { d.options[$0.key] != nil }) { $1 }
                    if let channels {
                        d.channels = channels
                        self.commit(d)
                    } else if base != nil && info.options.isEmpty {
                        self.commit(d)
                    } else {
                        self.editing = d
                    }
                }
            }
        }
    }

    /// Добавляет новый или заменяет изменённый декодер (любого уровня) и перезапускает стек.
    func commit(_ d: DecoderTrack) {
        if let base = d.base {
            guard let i = decoders.firstIndex(where: { $0.id == base }) else { return }
            if let j = decoders[i].upper.firstIndex(where: { $0.id == d.id }) {
                decoders[i].upper[j] = d
            } else {
                decoders[i].upper.append(d)
            }
            run(base)
        } else {
            if let i = decoders.firstIndex(where: { $0.id == d.id }) { decoders[i] = d } else { decoders.append(d) }
            run(d.id)
        }
        persist()
    }

    /// Удаление уровня стека убирает и всё, что стоит выше него.
    func remove(_ id: UUID) {
        if let i = decoders.firstIndex(where: { $0.id == id }) {
            decoders.remove(at: i)
            rebuildPanel()
        } else if let i = decoders.firstIndex(where: { $0.upper.contains { $0.id == id } }),
                  let j = decoders[i].upper.firstIndex(where: { $0.id == id }) {
            decoders[i].upper.removeSubrange(j...)
            run(decoders[i].id)
        }
        persist()
    }

    private func run(_ id: UUID) {
        guard let i = decoders.firstIndex(where: { $0.id == id }) else { return }
        decoders[i].gen += 1
        decoders[i].rows = []
        decoders[i].error = nil
        decoders[i].running = false
        for j in decoders[i].upper.indices {
            decoders[i].upper[j].rows = []
            decoders[i].upper[j].error = nil
        }
        rebuildPanel()
        // без обязательных каналов sigrok-cli молча вернёт пусто — не запускаем
        guard !capturing, let cap = store, !cap.samples.isEmpty, decoders[i].ready else { return }
        decoders[i].running = true
        let d = decoders[i]
        let stack = d.upper.map { (id: $0.info.id, options: $0.changedOptions) }
        DispatchQueue.global(qos: .userInitiated).async {
            // Упал декодер стека — пропадают и аннотации базового: повторяем без стека,
            // а ошибку показываем у верхнего.
            var stackError: String?
            let r = Result { () -> [[(title: String, anns: [Annotation])]] in
                var anns: [Annotation]
                do {
                    anns = try Sigrok.decode(cap, decoder: d.info.id, channels: d.channels,
                                             options: d.changedOptions, stack: stack)
                } catch where !stack.isEmpty {
                    stackError = error.localizedDescription
                    anns = try Sigrok.decode(cap, decoder: d.info.id, channels: d.channels, options: d.changedOptions)
                }
                return d.layers.map { l in layoutRows(anns.filter { $0.decoder == l.info.id }, l.info) }
            }
            DispatchQueue.main.async {
                guard let i = self.decoders.firstIndex(where: { $0.id == id && $0.gen == d.gen }) else { return }
                self.decoders[i].running = false
                defer { self.rebuildPanel() }
                switch r {
                case .failure(let e): self.decoders[i].error = e.localizedDescription
                case .success(let rows):
                    self.decoders[i].rows = rows[0]
                    for j in self.decoders[i].upper.indices { self.decoders[i].upper[j].rows = rows[j + 1] }
                    if !stack.isEmpty { self.decoders[i].upper[0].error = stackError }
                }
            }
        }
    }
}
