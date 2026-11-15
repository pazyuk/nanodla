// Работа с расшифровкой: боковая панель (таблица аннотаций, терминал UART), поиск, экспорт
// и навигация с клавиатуры. Состояние панели хранится в AppModel, логика — здесь.
import AppKit
import SwiftUI
import UniformTypeIdentifiers
#if canImport(NanoDLAKit)
import NanoDLAKit
#endif

/// Аннотация как значение: по нему строка таблицы и прямоугольник на осциллограмме узнают друг друга.
struct AnnKey: Hashable {
    let start: Int, end: Int, cls: String, decoder: String
    init(_ a: Annotation) { start = a.start; end = a.end; cls = a.cls; decoder = a.decoder }
}

struct TableRow: Identifiable {
    let id: Int          // номер в показанном списке
    let a: Annotation
    let layer: String    // имя декодера
}

/// Строка терминала на экране: длинные строки UART режутся на куски по `termColumns` символов,
/// у продолжений time == nil.
struct TermRow: Identifiable {
    let id: Int
    let time: Int?
    let text: String
    let samples: [Int]
    let tx: Bool
}

let termColumns = 48
let termFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
let termCharWidth = ("M" as NSString).size(withAttributes: [.font: termFont]).width

/// По умолчанию в таблице только содержательное: биты, старт/стоп и чётность скрыты (включаются
/// галочками). «parity» — ещё и потому, что sigrok-cli 0.7.2 отдаёт стоп-бит UART классом rx-parity-ok.
func defaultClassOn(_ cls: String) -> Bool { !["bit", "start", "stop", "parity"].contains { cls.contains($0) } }

/// Поиск по посимвольной дорожке (UART ascii): склеиваем тексты и ищем подстроку без учёта регистра;
/// каждое вхождение — одна аннотация от начала первого символа до конца последнего.
func findSequences(_ anns: [Annotation], _ query: String) -> [Annotation] {
    let q = Array(query.lowercased())
    var chars = [Character](), owner = [Int]()
    for (i, a) in anns.enumerated() {
        for c in a.text.lowercased() {
            chars.append(c)
            owner.append(i)
        }
    }
    var found = [Annotation](), p = 0
    while !q.isEmpty && p + q.count <= chars.count {
        if chars[p] == q[0] && chars[p..<p + q.count].elementsEqual(q) {
            let first = owner[p], last = owner[p + q.count - 1]
            found.append(Annotation(start: anns[first].start, end: anns[last].end, cls: anns[first].cls,
                                    text: anns[first...last].map(\.text).joined(), decoder: anns[first].decoder))
            p += q.count
        } else {
            p += 1
        }
    }
    return found
}

/// Строки таблицы и список классов для фильтра. layer — показывать только этот уровень стека.
func buildTable(_ layers: [DecoderTrack], query: String, layer: UUID?, classOn: [String: Bool])
    -> (rows: [TableRow], classes: [(key: String, name: String, on: Bool)]) {
    var classes = [(key: String, name: String, on: Bool)]()
    var out = [(a: Annotation, layer: String)]()
    for l in layers where layer == nil || l.id == layer {
        var order = [String](), byClass = [String: [Annotation]]()
        for a in l.rows.flatMap(\.anns) {
            if byClass[a.cls] == nil { order.append(a.cls) }
            byClass[a.cls, default: []].append(a)
        }
        for cls in order {
            let key = "\(l.info.id):\(cls)", on = classOn[key] ?? defaultClassOn(cls)
            classes.append((key, "\(l.info.name) · \(cls)", on))
            guard on, let anns = byClass[cls] else { continue }
            let found = query.isEmpty ? anns
                : isPerChar(anns.map(\.text)) ? findSequences(anns, query)
                : anns.filter { $0.text.localizedCaseInsensitiveContains(query) }
            out += found.map { ($0, l.info.name) }
        }
    }
    out.sort { ($0.a.start, $0.a.end) < ($1.a.start, $1.a.end) }
    return (out.enumerated().map { TableRow(id: $0, a: $1.a, layer: $1.layer) }, classes)
}

/// Вид после перехода к отрезку a…b (секунды): масштаб меняется, только если отрезок уже 8 точек
/// или шире 80 % окна (тогда он займёт пятую часть ширины); если после этого он целиком виден —
/// вид не двигается, иначе отрезок встаёт по центру.
func revealedView(t0: Double, scale: Double, width: Double, a: Double, b: Double) -> (t0: Double, scale: Double) {
    let px = (b - a) / scale
    let s = px < 8 || px > width * 0.8 ? (b - a) / (width * 0.2) : scale
    if s == scale && a >= t0 && b <= t0 + width * s { return (t0, scale) }
    return ((a + b) / 2 - width * s / 2, s)
}

extension AppModel {
    var rate: Double { Double(capture?.samplerate ?? samplerate) }
    var originSample: Int { capture?.trigger ?? 0 }
    var allLayers: [DecoderTrack] { decoders.flatMap(\.layers) }

    // ---- панель ----------------------------------------------------------

    /// Пересобирает таблицу и терминал в фоне (аннотаций бывают сотни тысяч). Зовётся при любом
    /// изменении результатов декодеров, фильтров и поиска; при закрытой панели ничего не делает.
    func rebuildPanel() {
        panelGen += 1
        guard panelOpen else { return }
        let gen = panelGen, layers = allLayers, query = query, layer = tableLayer, classOn = classOn
        let uart = layers.first { $0.id == termLayer } ?? layers.first { $0.info.id == "uart" }
        DispatchQueue.global(qos: .userInitiated).async {
            let t = buildTable(layers, query: query, layer: layer, classOn: classOn)
            var term = [TermRow](), hint: String?
            if let uart {
                let format = uart.options["format"] ?? ""
                if ["hex", "ascii"].contains(format) {
                    let anns = uart.rows.flatMap(\.anns)
                    let lines = (uartTerminal(anns, cls: "rx-data").map { ($0, false) }
                                 + uartTerminal(anns, cls: "tx-data").map { ($0, true) })
                        .sorted { $0.0.start < $1.0.start }
                    for (line, tx) in lines {
                        let chars = Array(line.text)
                        for from in stride(from: 0, to: max(chars.count, 1), by: termColumns) {
                            let to = min(from + termColumns, chars.count)
                            term.append(TermRow(id: term.count, time: from == 0 ? line.start : nil,
                                                text: String(chars[from..<to]), samples: Array(line.samples[from..<to]), tx: tx))
                        }
                    }
                } else {
                    hint = L("Терминал понимает только форматы hex и ascii, а у декодера выбран «%@». Смените format в настройках декодера UART.", format)
                }
            }
            DispatchQueue.main.async {
                guard gen == self.panelGen else { return }
                self.table = t.rows
                self.classes = t.classes
                self.term = term
                self.termHint = hint
            }
        }
    }

    /// Выбрать аннотацию: reveal — показать её на осциллограмме, scroll — прокрутить к ней таблицу.
    func pick(_ a: Annotation, reveal: Bool, scroll: Bool) {
        selected = AnnKey(a)
        if reveal, capture != nil {
            following = false
            (t0, scale) = revealedView(t0: t0, scale: scale, width: Double(width),
                                       a: Double(a.start) / rate, b: Double(a.end) / rate)
            clampView()
        }
        if scroll, panelOpen {
            var i = partition(table.count) { self.table[$0].a.start >= a.start }
            while i < table.count, table[i].a.start == a.start, AnnKey(table[i].a) != AnnKey(a) { i += 1 }
            if i < table.count, AnnKey(table[i].a) == AnnKey(a) {
                scrollRow = i
                scrollTick += 1
            }
        }
    }

    func terminalText() -> String {
        term.enumerated().map { ($0 > 0 && $1.time != nil ? "\n" : "") + $1.text }.joined()
    }

    func exportPanel() {
        guard let cap = capture else { return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.commaSeparatedText]
        p.nameFieldStringValue = (fileURL?.deletingPathExtension().lastPathComponent ?? "nanodla") + ".csv"
        if p.runModal() == .OK, let url = p.url { exportCSV(to: url, samplerate: cap.samplerate, trigger: cap.trigger) }
    }

    /// Пишет то, что показано в таблице (с фильтрами и поиском); при закрытой панели — то же, что она показала бы.
    func exportCSV(to url: URL, samplerate: Int, trigger: Int?) {
        let shown = panelOpen ? table : nil
        let layers = allLayers, query = query, layer = tableLayer, classOn = classOn
        DispatchQueue.global(qos: .userInitiated).async {
            let rows = shown ?? buildTable(layers, query: query, layer: layer, classOn: classOn).rows
            let r = Result {
                try annotationsCSV(rows.map(\.a), samplerate: samplerate, trigger: trigger)
                    .write(to: url, atomically: true, encoding: .utf8)
            }
            DispatchQueue.main.async { if case .failure(let e) = r { self.error = e.localizedDescription } }
        }
    }

    // ---- навигация с клавиатуры --------------------------------------------

    /// Показать момент времени: вид сдвигается, только если точка ушла за край.
    func show(_ t: Double) {
        guard t < t0 || t > t0 + span else { return }
        pan(to: t - span / 2)
    }

    /// К соседнему фронту активного канала от маркера A (или B); маркер переезжает на фронт.
    func stepEdge(_ dir: Int, markerB b: Bool) {
        guard let cap = capture, let ch = activeCh ?? visible.first else { return }
        activeCh = ch
        let from = Int((((b ? markerB : markerA) ?? t0 + span / 2) * rate).rounded())
        guard let e = dir > 0 ? cap.edge(ch, after: from) : cap.edge(ch, before: from) else { return NSSound.beep() }
        let t = Double(e) / rate
        if b { markerB = t } else { markerA = t }
        show(t)
    }

    func stepChannel(_ dir: Int) {
        let vis = visible
        guard !vis.isEmpty else { return }
        let i = activeCh.flatMap(vis.firstIndex).map { max(0, min(vis.count - 1, $0 + dir)) } ?? 0
        activeCh = vis[i]
    }

    /// К соседней аннотации: в открытой таблице — по её строкам (так работает «найти далее»),
    /// иначе по дорожке, на которой последний раз кликнули аннотацию (по умолчанию — первая содержательная).
    func stepAnnotation(_ dir: Int) {
        var list = panelOpen && panelTab == 0 ? table.map(\.a) : activeAnns
        if list.isEmpty {
            list = allLayers.flatMap(\.rows).map { $0.anns.filter { defaultClassOn($0.cls) } }.first { !$0.isEmpty } ?? []
        }
        let cur = selected?.start ?? Int(t0 * rate)
        let i = dir > 0 ? partition(list.count) { list[$0].start > cur }
            : partition(list.count) { list[$0].start >= cur } - 1
        guard list.indices.contains(i) else { return NSSound.beep() }
        pick(list[i], reveal: true, scroll: true)
    }

    func goStart() { pan(to: 0) }
    func goEnd() { pan(to: .greatestFiniteMagnitude) }
    func goTrigger() {
        guard let t = capture?.trigger else { return NSSound.beep() }
        pan(to: Double(t) / rate - span / 2)
    }

    /// Клавиши навигации (те же, что в меню «Навигация»). false — не наша клавиша или идёт ввод текста.
    func handleKey(_ e: NSEvent) -> Bool {
        if e.window?.firstResponder is NSText { return false }
        let mods = e.modifierFlags.intersection([.command, .option, .shift, .control])
        switch (e.keyCode, mods) {
        case (123, []): stepEdge(-1, markerB: false)          // ←
        case (124, []): stepEdge(1, markerB: false)           // →
        case (123, .shift): stepEdge(-1, markerB: true)
        case (124, .shift): stepEdge(1, markerB: true)
        case (126, []): stepChannel(-1)                       // ↑
        case (125, []): stepChannel(1)                        // ↓
        case (123, .option): stepAnnotation(-1)
        case (124, .option): stepAnnotation(1)
        case (115, []), (123, .command): goStart()            // Home
        case (119, []), (124, .command): goEnd()              // End
        case (17, []): goTrigger()                            // T (по положению клавиши, раскладка не важна)
        default: return false
        }
        return true
    }
}

// ---- автоопределение протоколов ----------------------------------------------

/// Как предложение соотносится с уже добавленными декодерами.
enum GuessState {
    case info                 // меандр/ШИМ — декодер не нужен
    case added                // такой декодер на этих каналах уже есть
    case update(UUID)         // есть на этих каналах, но с другими настройками
    case new
}

extension AppModel {
    /// Считает предложения в фоне и открывает лист. Ничего не применяет само.
    func detect() {
        guard let cap = capture, !capturing, !detecting else { return }
        detecting = true
        hintDetect = false
        DispatchQueue.global(qos: .userInitiated).async {
            let found = detectProtocols(cap).sorted { $0.confidence > $1.confidence }
            DispatchQueue.main.async {
                self.detecting = false
                self.guessOn = Set(found.filter {
                    if case .info = self.state(of: $0) { return false }
                    if case .added = self.state(of: $0) { return false }
                    return $0.confidence >= Guess.autoApply
                }.map(\.id))
                self.guesses = found
            }
        }
    }

    func state(of g: Guess) -> GuessState {
        guard let id = g.decoder else { return .info }
        guard let d = decoders.first(where: { $0.info.id == id && $0.channels == g.channels }) else { return .new }
        // format у uart — наше умолчание для показа, на «тот же ли это декодер» не влияет
        let mine = d.changedOptions.filter { $0.key != "format" }
        return mine == g.options.filter { $0.key != "format" } ? .added : .update(d.id)
    }

    /// Применяет отмеченные предложения: добавляет декодеры (или обновляет настройки уже добавленных),
    /// показывает занятые ими скрытые каналы и, если просили, даёт имена каналам с именем по умолчанию.
    func applyGuesses() {
        for g in guesses ?? [] where guessOn.contains(g.id) {
            guard let id = g.decoder else { continue }
            switch state(of: g) {
            case .new: addDecoder(id, channels: g.channels, options: g.options)
            case .update(let existing):
                guard var d = decoders.first(where: { $0.id == existing }) else { continue }
                for o in d.info.options where o.id != "format" { d.options[o.id] = g.options[o.id] ?? o.defaultValue }
                commit(d)
            case .info, .added: continue
            }
            hidden.subtract(g.channels.values)
            if renameOnApply {
                for (ch, name) in g.names where names.indices.contains(ch) && names[ch] == "D\(ch)" { names[ch] = name }
            }
        }
        guesses = nil
    }
}

struct DetectSheet: View {
    @Bindable var m: AppModel

    var body: some View {
        let guesses = m.guesses ?? []
        VStack(alignment: .leading, spacing: 12) {
            Text("Что это за сигналы").font(.headline)
            if guesses.isEmpty {
                Text("Знакомых протоколов не найдено.")
                Text("Что помогает: захват подлиннее, чтобы в него попало несколько байт или транзакций; частота дискретизации хотя бы в 4 раза выше скорости сигнала.")
                    .foregroundStyle(cDim).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(guesses) { row($0) }
                    }
                }
                .frame(maxHeight: 420)
            }
            if !m.hasSigrok {
                Text("Без sigrok-cli проверка слабее, а декодеры добавить нельзя: brew install sigrok-cli")
                    .foregroundStyle(cDim).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if guesses.contains(where: { !$0.names.isEmpty }) && m.hasSigrok {
                    Toggle("Переименовать каналы", isOn: $m.renameOnApply)
                        .help("Только каналы с именем по умолчанию (D0…D7)")
                }
                Spacer()
                Button("Закрыть") { m.guesses = nil }.keyboardShortcut(.cancelAction)
                if !guesses.isEmpty && m.hasSigrok {
                    Button("Применить") { m.applyGuesses() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(m.guessOn.isEmpty)
                }
            }
        }
        .padding(16)
        .frame(width: 560)
    }

    @ViewBuilder private func row(_ g: Guess) -> some View {
        let level = g.confidence >= Guess.autoApply ? (L("высокая"), cOK)
            : g.confidence >= 0.5 ? (L("средняя"), cA) : (L("низкая"), cDim)
        let on = Binding(get: { m.guessOn.contains(g.id) },
                         set: { if $0 { m.guessOn.insert(g.id) } else { m.guessOn.remove(g.id) } })
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(g.title).fontWeight(.semibold)
                Text(L("уверенность %@, %lld %%", level.0, Int((g.confidence * 100).rounded())))
                    .font(.caption).foregroundStyle(level.1)
                Spacer()
                if m.hasSigrok {
                    switch m.state(of: g) {
                    case .info: EmptyView()
                    case .added: Text("уже добавлен").font(.caption).foregroundStyle(cDim)
                    case .update: Toggle("обновить настройки", isOn: on)
                    case .new: Toggle("добавить декодер", isOn: on)
                    }
                }
            }
            HStack(spacing: 12) {
                ForEach(g.channels.sorted { $0.value < $1.value }, id: \.value) { role, ch in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2).fill(chColors[ch % chColors.count]).frame(width: 4, height: 12)
                        Text(verbatim: g.decoder == nil ? m.name(ch) : "\(m.name(ch)) → \(g.names[ch] ?? role)")
                    }
                }
            }
            .font(.system(size: 12, design: .monospaced))
            Text(g.evidence).font(.caption).foregroundStyle(cDim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}

// ---- вью панели ------------------------------------------------------------

struct SidePanel: View {
    @Bindable var m: AppModel
    @FocusState private var searchFocus: Bool

    var body: some View {
        VStack(spacing: 6) {
            Picker("", selection: $m.panelTab) {
                Text("Таблица").tag(0)
                Text("Терминал").tag(1)
            }
            .pickerStyle(.segmented).labelsHidden().padding([.horizontal, .top], 8)
            if m.panelTab == 0 { table } else { terminal }
        }
        .background(cPanel)
        .onChange(of: m.focusSearch) { searchFocus = true }
    }

    @ViewBuilder private var table: some View {
        HStack {
            TextField("Поиск", text: $m.query).textFieldStyle(.roundedBorder).focused($searchFocus)
            Text(m.query.isEmpty ? "\(m.table.count)" : L("найдено %lld", m.table.count)).foregroundStyle(cDim)
            Button { m.stepAnnotation(-1) } label: { Image(systemName: "chevron.up") }.help("Предыдущая (⇧⌘G)")
            Button { m.stepAnnotation(1) } label: { Image(systemName: "chevron.down") }.help("Следующая (⌘G)")
        }
        .padding(.horizontal, 8)
        HStack {
            Picker("", selection: $m.tableLayer) {
                Text("Все декодеры").tag(UUID?.none)
                ForEach(m.allLayers) { Text($0.info.name).tag(Optional($0.id)) }
            }
            .labelsHidden().frame(width: 150)
            Menu("Строки") {
                ForEach(m.classes, id: \.key) { c in
                    Toggle(c.name, isOn: Binding(get: { c.on }, set: { m.classOn[c.key] = $0 }))
                }
            }
            .frame(width: 100)
            .help("Какие классы аннотаций показывать; биты, старт/стоп и чётность по умолчанию скрыты")
            Spacer()
            Button("Экспорт CSV…") { m.exportPanel() }.disabled(m.table.isEmpty)
        }
        .padding(.horizontal, 8)
        ScrollViewReader { proxy in
            List(m.table) { AnnRow(m: m, row: $0) }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 18)
                .onChange(of: m.scrollTick) { proxy.scrollTo(m.scrollRow, anchor: .center) }
        }
    }

    @ViewBuilder private var terminal: some View {
        let uarts = m.allLayers.filter { $0.info.id == "uart" }
        if uarts.isEmpty {
            VStack(spacing: 8) {
                Text("Добавьте декодер UART").foregroundStyle(cDim)
                if m.hasSigrok { Button("Добавить UART…") { m.addDecoder("uart") } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack {
                if uarts.count > 1 {
                    Picker("", selection: Binding(get: { m.termLayer ?? uarts[0].id }, set: { m.termLayer = $0 })) {
                        ForEach(Array(uarts.enumerated()), id: \.element.id) { Text(verbatim: "UART \($0 + 1)").tag($1.id) }
                    }
                    .labelsHidden().frame(width: 110)
                }
                Spacer()
                Button("Скопировать всё") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(m.terminalText(), forType: .string)
                }
                .disabled(m.term.isEmpty)
            }
            .padding(.horizontal, 8)
            if let hint = m.termHint {
                Text(hint).foregroundStyle(cDim).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(m.term) { TermLine(m: m, row: $0) }
                    .listStyle(.plain)
                    .environment(\.defaultMinListRowHeight, 18)
            }
        }
    }
}

struct AnnRow: View {
    let m: AppModel
    let row: TableRow

    var body: some View {
        let a = row.a, key = AnnKey(a), rate = m.rate
        HStack(spacing: 6) {
            Text(fmtTime(Double(a.start - m.originSample) / rate)).frame(width: 96, alignment: .trailing)
            Text(fmtTime(Double(a.end - a.start) / rate)).frame(width: 74, alignment: .trailing).foregroundStyle(cDim)
            Text(row.layer).frame(width: 52, alignment: .leading)
            Text(a.cls).frame(width: 84, alignment: .leading).foregroundStyle(cDim)
            Text(a.text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
        .font(.system(size: 11, design: .monospaced))
        .contentShape(Rectangle())
        .onTapGesture { m.pick(a, reveal: true, scroll: false) }
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
        .listRowSeparator(.hidden)
        .listRowBackground(key == m.selected ? Color.accentColor.opacity(0.45)
                           : key == m.hovered ? Color.white.opacity(0.08) : Color.clear)
    }
}

struct TermLine: View {
    let m: AppModel
    let row: TermRow

    var body: some View {
        HStack(spacing: 8) {
            Text(row.time.map { fmtTime(Double($0 - m.originSample) / m.rate) } ?? "")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(cDim)
                .frame(width: 84, alignment: .trailing)
            // шрифт моноширинный — символ под кликом находится делением
            Text(row.text.isEmpty ? " " : row.text)
                .font(Font(termFont)).foregroundStyle(row.tx ? cB : Color.primary)
                .onTapGesture { p in
                    guard !row.samples.isEmpty else { return }
                    let t = Double(row.samples[max(0, min(row.samples.count - 1, Int(p.x / termCharWidth)))]) / m.rate
                    m.markerA = t
                    m.show(t)
                }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
        .listRowSeparator(.hidden)
    }
}
