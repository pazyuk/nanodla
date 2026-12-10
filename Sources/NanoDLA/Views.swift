import AppKit
import SwiftUI
#if canImport(NanoDLAKit)
import NanoDLAKit
#endif

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

let chColors: [Color] = [0xf5c542, 0x38c6f4, 0xe86bd8, 0x3ecf6e, 0xff8a4c, 0x9b8cff, 0xff5a5a, 0x4cd9c0]
    .map { Color(hex: $0) }
let cOK = Color(hex: 0x3ecf6e)
let cBad = Color(hex: 0xff5a5a)
let cDim = Color(hex: 0x8a8f98)
let cPanel = Color(hex: 0x15171b)
let cGrid = Color.white.opacity(0.07)
let cA = Color(hex: 0xffa53d)     // маркер A
let cB = Color(hex: 0x5ad1ff)     // маркер B
let cT = Color(hex: 0xff3d81)     // триггер

let labelW: CGFloat = 150
let rulerH: CGFloat = 24
let overviewH: CGFloat = 22
let chH: CGFloat = 36
let decH: CGFloat = 22

// ---- приложение ----------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)   // нужно при запуске без бундла (swift run)
        NSApp.activate(ignoringOtherApps: true)
        Updater.shared.check(manual: false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ n: Notification) { AppModel.shared.stop() }
}

@main struct NanoDLAApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window(appName, id: "main") {
            ContentView(m: .shared)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1200, minHeight: 520)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") { Updater.shared.check(manual: true) }
                    .disabled(!Updater.shared.enabled)
            }
            CommandGroup(replacing: .newItem) {
                Button("Открыть…") { AppModel.shared.openPanel() }.keyboardShortcut("o")
            }
            CommandGroup(replacing: .saveItem) {
                Button("Сохранить как…") { AppModel.shared.savePanel() }.keyboardShortcut("s")
                Button("Экспортировать расшифровку…") { AppModel.shared.exportPanel() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(before: .toolbar) {
                let m = AppModel.shared
                Button("Расшифровка") { m.panelOpen.toggle() }.keyboardShortcut("t")
                Button("Определить протоколы") { m.detect() }.keyboardShortcut("d")
                Menu("Каналы") {
                    ForEach(0..<channelCount, id: \.self) { ch in
                        Toggle(m.name(ch), isOn: Binding(
                            get: { !m.hidden.contains(ch) },
                            set: { if $0 { m.hidden.remove(ch) } else { m.hidden.insert(ch) } }))
                    }
                }
                Button("Показать все каналы") { m.hidden = [] }
                Divider()
            }
            // Стрелки и T без ⌘ обрабатывает AppModel.handleKey (и не трогает ввод в текстовых полях);
            // здесь те же действия — чтобы были на виду.
            CommandMenu("Навигация") {
                let m = AppModel.shared
                Button("Следующий фронт (маркер A)") { m.stepEdge(1, markerB: false) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("Предыдущий фронт (маркер A)") { m.stepEdge(-1, markerB: false) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Следующий фронт (маркер B)") { m.stepEdge(1, markerB: true) }.keyboardShortcut(.rightArrow, modifiers: .shift)
                Button("Предыдущий фронт (маркер B)") { m.stepEdge(-1, markerB: true) }.keyboardShortcut(.leftArrow, modifiers: .shift)
                Button("Активный канал выше") { m.stepChannel(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("Активный канал ниже") { m.stepChannel(1) }.keyboardShortcut(.downArrow, modifiers: [])
                Divider()
                Button("Следующая аннотация") { m.stepAnnotation(1) }.keyboardShortcut(.rightArrow, modifiers: .option)
                Button("Предыдущая аннотация") { m.stepAnnotation(-1) }.keyboardShortcut(.leftArrow, modifiers: .option)
                Button("Найти в расшифровке…") {
                    m.panelOpen = true
                    m.panelTab = 0
                    DispatchQueue.main.async { m.focusSearch += 1 }
                }
                .keyboardShortcut("f")
                Button("Найти далее") { m.stepAnnotation(1) }.keyboardShortcut("g")
                Button("Найти ранее") { m.stepAnnotation(-1) }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("В начало захвата") { m.goStart() }.keyboardShortcut(.home, modifiers: [])
                Button("В конец захвата") { m.goEnd() }.keyboardShortcut(.end, modifiers: [])
                Button("К триггеру") { m.goTrigger() }.keyboardShortcut("t", modifiers: [])
            }
        }
    }
}

struct ContentView: View {
    @Bindable var m: AppModel
    @Bindable var updater = Updater.shared

    var body: some View {
        VStack(spacing: 0) {
            ControlBar(m: m).padding(10)
            if let e = m.error {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(e).textSelection(.enabled)
                    Spacer()
                    Button { m.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(cBad.opacity(0.3))
            }
            HStack(spacing: 0) {
                WaveView(m: m)
                if m.panelOpen {
                    Divider()
                    SidePanel(m: m).frame(width: 470)
                }
            }
        }
        .navigationTitle(m.title)
        // иначе при запуске фокус клавиатуры встаёт в поле имени первого канала
        .onAppear { DispatchQueue.main.async { NSApp.windows.first?.makeFirstResponder(nil) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            m.open(url)
            return true
        }
        .sheet(item: $m.editing) { DecoderSheet(m: m, d: $0) }
        .sheet(isPresented: Binding(get: { m.guesses != nil }, set: { if !$0 { m.guesses = nil } })) { DetectSheet(m: m) }
        .sheet(isPresented: Binding(get: { updater.available != nil },
                                    set: { if !$0 { updater.available = nil } })) {
            if let rel = updater.available { UpdateSheet(u: updater, rel: rel) }
        }
    }
}

struct ControlBar: View {
    @Bindable var m: AppModel

    var body: some View {
        HStack {
            Group {
                Picker("Частота:", selection: $m.samplerate) {
                    ForEach(samplerates, id: \.self) { Text(fmtFreq(Double($0))).tag($0) }
                }
                .frame(width: 165)
                Picker("Длительность:", selection: $m.duration) {
                    ForEach(durations, id: \.self) { Text(fmtTime($0)).tag($0) }
                }
                .frame(width: 175)
                // при упоре в предел показываем, сколько это на самом деле
                Text(L("= %@ сэмплов", fmtCount(m.count))
                     + (m.count == maxSamples ? " (\(fmtTime(Double(m.count) / Double(m.samplerate))))" : ""))
                    .foregroundStyle(cDim).lineLimit(1)
                Picker("Триггер:", selection: $m.trigChannel) {
                    Text("нет").tag(-1)
                    ForEach(0..<channelCount, id: \.self) { Text(m.names[$0]).tag($0) }
                }
                .frame(width: 150)
                if m.trigChannel >= 0 {
                    Picker("", selection: $m.trigKind) {
                        ForEach(trigKinds, id: \.kind) { Text(L($0.name)).tag($0.kind) }
                    }
                    .labelsHidden().frame(width: 100)
                    Picker("", selection: $m.trigPre) {
                        ForEach(trigPres, id: \.self) { Text(verbatim: "\(Int(($0 * 100).rounded())) %").tag($0) }
                    }
                    .labelsHidden().frame(width: 70)
                    .help("Предыстория: доля захвата до триггера")
                }
            }
            .disabled(m.capturing)
            Button { m.toggleCapture() } label: {
                Text(m.capturing ? L("■ Стоп") : L("● Захват")).frame(width: 70)
            }
            .keyboardShortcut("r")
            .help("⌘R")
            .disabled(m.busy != nil)
            if m.waitingTrigger {
                Text("жду триггер…").foregroundStyle(cT).lineLimit(1).fixedSize()
            } else if m.capturing {
                ProgressView(value: m.progress).frame(width: 90)
            }
            if let busy = m.busy {
                ProgressView().controlSize(.small)
                Text(busy).lineLimit(1)
            }
            Spacer()
            if m.detecting {
                ProgressView().controlSize(.small)
            } else {
                Button { m.detect() } label: { Image(systemName: "wand.and.stars") }
                    .foregroundStyle(m.hintDetect ? cA : Color.primary)
                    .help("Что это? Определить протоколы по сигналу (⌘D)")
                    .disabled(m.capture == nil || m.capturing)
            }
            Button { m.panelOpen.toggle() } label: { Image(systemName: "sidebar.right") }
                .help("Расшифровка: таблица и терминал (⌘T)")
            Button { m.fit() } label: { Image(systemName: "arrow.left.and.right") }
                .keyboardShortcut("0").help("Весь захват (⌘0)")
            Button { m.zoom(by: 0.5, at: m.width / 2) } label: { Image(systemName: "plus.magnifyingglass") }
                .keyboardShortcut("=").help("Приблизить (⌘+)")
            Button { m.zoom(by: 2, at: m.width / 2) } label: { Image(systemName: "minus.magnifyingglass") }
                .keyboardShortcut("-").help("Отдалить (⌘−)")
            if m.demo {
                Text("● Демо").foregroundStyle(cA)
            } else if m.connected {
                Text("● Подключён").foregroundStyle(cOK)
            } else {
                Text("○ Не подключён").foregroundStyle(cDim)
            }
        }
    }
}

// ---- левая колонка -------------------------------------------------------

struct Labels: View {
    @Bindable var m: AppModel
    @State private var drag: (ch: Int, dy: CGFloat)?   // дорожка, которую тащат за ручку

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(m.visible, id: \.self) { ch in
                HStack(spacing: 0) {
                    // цветная полоска — ручка: за неё дорожку перетаскивают выше/ниже
                    RoundedRectangle(cornerRadius: 2).fill(chColors[ch]).frame(width: 4, height: 18)
                        .padding(.leading, 8).padding(.trailing, 6).frame(height: chH)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2)
                            .onChanged { drag = (ch, $0.translation.height) }
                            .onEnded {
                                m.move(ch, by: Int(($0.translation.height / chH).rounded()))
                                drag = nil
                            })
                        .help("Потяните, чтобы переставить дорожку")
                    TextField("D\(ch)", text: $m.names[ch]).textFieldStyle(.plain)
                }
                .padding(.trailing, 8)
                .frame(height: chH)
                .background(drag?.ch == ch ? Color.white.opacity(0.08) : m.activeCh == ch ? chColors[ch].opacity(0.18) : .clear)
                .offset(y: drag?.ch == ch ? drag!.dy : 0)
                .zIndex(drag?.ch == ch ? 1 : 0)
                .contextMenu {
                    Button("Скрыть канал") { m.hidden.insert(ch) }
                    Button("Выше") { m.move(ch, by: -1) }
                    Button("Ниже") { m.move(ch, by: 1) }
                    if !m.hidden.isEmpty { Button("Показать все каналы") { m.hidden = [] } }
                }
            }
            ForEach(m.decoders) { d in
                ForEach(d.layers) { l in
                    HStack(spacing: 5) {
                        Text(l.info.name).fontWeight(.semibold).lineLimit(1)
                        Spacer(minLength: 0)
                        if let e = l.error {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(cBad).help(e)
                        }
                        if l.base == nil { StackButton(m: m, d: d) }
                        Button { m.editing = l } label: { Image(systemName: "gearshape") }.help("Настроить декодер")
                        Button { m.remove(l.id) } label: { Image(systemName: "xmark") }.help("Удалить декодер")
                    }
                    .buttonStyle(.borderless)
                    .padding(.leading, l.base == nil ? 8 : 16).padding(.trailing, 8)
                    .frame(height: decH)
                    ForEach(l.rows.indices, id: \.self) { i in
                        Text(l.rows[i].title).font(.caption).foregroundStyle(cDim).lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: decH, maxHeight: decH, alignment: .trailing)
                    }
                }
            }
        }
    }
}

// ---- декодеры ------------------------------------------------------------

/// Содержимое поповера: список декодеров с поиском.
struct DecoderPicker: View {
    let items: [(id: String, name: String)]
    let empty: String                // что показать, если предложить нечего
    let pick: (String) -> Void
    @State private var query = ""

    var body: some View {
        let found = items.filter {
            query.isEmpty || $0.id.localizedCaseInsensitiveContains(query)
                || $0.name.localizedCaseInsensitiveContains(query)
        }
        VStack {
            TextField("Поиск", text: $query).textFieldStyle(.roundedBorder)
            if items.isEmpty { Text(empty).foregroundStyle(cDim).frame(maxHeight: .infinity) }
            List(found, id: \.id) { d in
                Button { pick(d.id) } label: {
                    HStack {
                        Text(d.name)
                        Spacer()
                        Text(d.id).foregroundStyle(cDim)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 320, height: 380)
    }
}

struct DecoderAdd: View {
    @Bindable var m: AppModel
    @State private var open = false

    var body: some View {
        if !m.hasSigrok {
            Text("Декодеры: brew install sigrok-cli").foregroundStyle(cDim).textSelection(.enabled)
        } else {
            Button("Добавить декодер…", systemImage: "plus") {
                m.loadDecoders()
                open = true
            }
            .popover(isPresented: $open, arrowEdge: .bottom) {
                DecoderPicker(items: m.baseDecoders, empty: L("Загружаю список декодеров…")) {
                    open = false
                    m.addDecoder($0)
                }
            }
        }
    }
}

/// «Добавить поверх…» в заголовке базового декодера: то, что принимает выход верхушки его стека.
struct StackButton: View {
    let m: AppModel
    let d: DecoderTrack
    @State private var open = false

    var body: some View {
        Button { open = true } label: { Image(systemName: "square.stack.3d.up") }
            .help("Добавить поверх…")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                DecoderPicker(items: m.stackable(on: d),
                              empty: m.infos.isEmpty ? L("Загружаю список декодеров…")
                                  : L("Поверх %@ ставить нечего", d.layers[d.layers.count - 1].info.name)) {
                    open = false
                    m.addDecoder($0, on: d.id)
                }
            }
    }
}

struct DecoderSheet: View {
    let m: AppModel
    @State var d: DecoderTrack

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if !d.info.channels.isEmpty {
                    Section(L("Каналы %@ (* — обязательные)", d.info.longName)) {
                        ForEach(d.info.channels) { ch in
                            Picker(ch.name + (ch.required ? " *" : ""), selection: Binding(
                                get: { d.channels[ch.id] ?? -1 },
                                set: { d.channels[ch.id] = $0 < 0 ? nil : $0 })) {
                                Text("—").tag(-1)
                                ForEach(0..<channelCount, id: \.self) { Text(m.names[$0]).tag($0) }
                            }
                            .help(ch.desc)
                        }
                    }
                }
                if !d.info.options.isEmpty {
                    Section(d.info.channels.isEmpty ? L("Параметры %@", d.info.longName) : L("Параметры")) {
                        ForEach(d.info.options) { o in
                            let value = Binding(get: { d.options[o.id] ?? o.defaultValue },
                                                // «:», «=» и «,» ломают командную строку sigrok-cli
                                                set: { d.options[o.id] = $0.filter { !":=,".contains($0) } })
                            if o.values.isEmpty {
                                TextField(o.desc, text: value)
                            } else {
                                // значение по умолчанию может быть записано иначе, чем в списке
                                let cur = value.wrappedValue
                                Picker(o.desc, selection: value) {
                                    ForEach(o.values.contains(cur) ? o.values : [cur] + o.values, id: \.self) {
                                        Text($0).tag($0)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена") { m.editing = nil }.keyboardShortcut(.cancelAction)
                Button("Готово") {
                    m.commit(d)
                    m.editing = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!d.ready)
            }
            .padding(12)
        }
        .frame(width: 460, height: 520)
    }
}
