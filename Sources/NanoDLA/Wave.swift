// Осциллограмма: шкала, дорожки каналов и декодеров, полоса-обзор, мышь.
import AppKit
import SwiftUI
#if canImport(NanoDLAKit)
import NanoDLAKit
#endif

/// Перевод сэмпл ↔ x на экране. origin — время триггера: от него отсчитывается шкала.
struct Viewport {
    let t0: Double, scale: Double, rate: Double, origin: Double
    func x(_ sample: Int) -> CGFloat { x(t: Double(sample) / rate) }
    func x(t: Double) -> CGFloat { CGFloat((t - t0) / scale) }
    func sample(_ x: CGFloat) -> Int { Int(((t0 + Double(x) * scale) * rate).rounded(.down)) }
}

/// Шаг делений шкалы из ряда 1-2-5, около 90 точек между делениями.
func tickStep(_ scale: Double) -> Double {
    let raw = scale * 90, p = pow(10, floor(log10(raw))), k = raw / p
    return (k <= 1 ? 1 : k <= 2 ? 2 : k <= 5 ? 5 : 10) * p
}

func fmtTick(_ t: Double, _ step: Double) -> String {
    let units: [(Double, String)] = [(1, "с"), (1e-3, "мс"), (1e-6, "мкс"), (1e-9, "нс")]
    let u = units.first { $0.0 <= step * 10.001 } ?? units[3]
    return String(format: step < u.0 * 0.999 ? "%.1f %@" : "%.0f %@", t / u.0, L(u.1))
}

/// Колесо и pinch SwiftUI на macOS не отдаёт — ловим локальным монитором событий.
struct ScrollCatcher: NSViewRepresentable {
    var mask: NSEvent.EventTypeMask = [.scrollWheel, .magnify]
    let handler: (NSEvent, CGPoint) -> Bool   // true — событие съедено

    func makeNSView(context: Context) -> V {
        let v = V()
        v.mask = mask
        v.handler = handler
        return v
    }

    func updateNSView(_ v: V, context: Context) { v.handler = handler }

    final class V: NSView {
        var mask: NSEvent.EventTypeMask = []
        var handler: ((NSEvent, CGPoint) -> Bool)?
        private var monitor: Any?
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] e in
                guard let self, e.window == self.window else { return e }
                // у клавиш координаты нет; мышь считаем своей только над видимой частью
                let p = e.type == .keyDown ? .zero : self.convert(e.locationInWindow, from: nil)
                return (e.type == .keyDown || self.visibleRect.contains(p)) && self.handler?(e, p) == true ? nil : e
            }
        }
    }
}

/// Что под курсором на дорожках: канал (row — номер дорожки на экране) или аннотация декодера.
enum Target {
    case none
    case channel(row: Int, ch: Int)
    case annotation(anns: [Annotation], index: Int, title: String, y: CGFloat)
}

/// Пункт меню с замыканием.
final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { run() }
}

extension AppModel {
    var viewport: Viewport {
        Viewport(t0: t0, scale: scale, rate: rate, origin: Double(originSample) / rate)
    }

    /// Дорожка канала или аннотация под точкой области дорожек (аннотация ищется бинарным поиском, как при рисовании).
    func target(at p: CGPoint) -> Target {
        let vis = visible, vp = viewport
        guard p.y >= 0, capture != nil else { return .none }
        if p.y < chH * CGFloat(vis.count) {
            let row = Int(p.y / chH)
            return .channel(row: row, ch: vis[row])
        }
        var y = chH * CGFloat(vis.count)
        for l in allLayers {
            y += decH   // заголовок уровня
            for row in l.rows {
                if p.y >= y && p.y < y + decH {
                    let s = vp.sample(p.x), next = vp.sample(p.x + 1)   // при отдалении аннотация уже точки
                    let i = partition(row.anns.count) { row.anns[$0].end >= s }
                    guard i < row.anns.count, row.anns[i].start <= next else { return .none }
                    return .annotation(anns: row.anns, index: i, title: row.title, y: y)
                }
                y += decH
            }
        }
        return .none
    }

    /// Пункты контекстного меню для точки области дорожек: канал — про импульс под ней, аннотация — копирование.
    func menuItems(at p: CGPoint) -> [(String, () -> Void)] {
        let rate = rate
        func copy(_ text: String) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        switch target(at: p) {
        case .none: return []
        case .channel(_, let ch):
            var items = [(String, () -> Void)]()
            if let pulse = capture?.pulse(ch, at: viewport.sample(p.x)), let s = pulse.start, let e = pulse.end {
                items.append((L("Маркеры по краям импульса"), { self.markerA = Double(s) / rate; self.markerB = Double(e) / rate }))
            }
            return items + [(L("Скрыть канал"), { self.hidden.insert(ch) })]
        case .annotation(let anns, let i, _, _):
            let a = anns[i]
            return [
                (L("Скопировать текст"), { copy(a.text) }),
                // вся дорожка, но только аннотации того же класса: у UART это данные без старт- и стоп-битов
                (L("Скопировать строку целиком"), { copy(joinedText(anns.filter { $0.cls == a.cls }.map(\.text))) }),
                (L("Поставить маркеры по краям"), { self.markerA = Double(a.start) / rate; self.markerB = Double(a.end) / rate }),
            ]
        }
    }
}

struct WaveView: View {
    @Bindable var m: AppModel
    @State private var hover: CGPoint?
    @State private var dragT0: Double?

    var body: some View {
        // Всё, от чего зависит картинка, читаем здесь (внутри Canvas Observation не отследит),
        // кроме самого захвата: его замыкания берут из модели в момент рисования — см. AppModel.capture.
        let frame = m.frame, decs = m.decoders, vis = m.visible
        let meta = m.capture.map { (rate: Double($0.samplerate), trigger: $0.trigger) }
        let rate = meta?.rate ?? Double(m.samplerate)
        let trigger = meta?.trigger.map { Double($0) / rate }
        let vp = Viewport(t0: m.t0, scale: m.scale, rate: rate, origin: trigger ?? 0)
        let cursor = hover.map { snap($0, vis) }
        let target = hover.map { m.target(at: $0) } ?? .none
        var hoverKey: AnnKey? { if case .annotation(let anns, let i, _, _) = target { return AnnKey(anns[i]) } else { return nil } }
        let selected = m.selected
        let pulse = pulse(target, vp)
        let marks: [(String, Double, Color)] = [("T", trigger, cT), ("A", m.markerA, cA), ("B", m.markerB, cB)]
            .compactMap { n, t, c in t.map { (n, $0, c) } }
        let height = chH * CGFloat(vis.count)
            + decs.flatMap(\.layers).reduce(0) { $0 + decH * CGFloat(1 + $1.rows.count) }

        VStack(spacing: 0) {
            Overview(m: m, marks: marks, visible: vis).frame(height: overviewH).padding(.leading, labelW)
            Canvas { ctx, size in
                guard meta != nil else { return }
                drawRuler(ctx, size, vp, cursor, marks)
            }
            .frame(height: rulerH)
            .padding(.leading, labelW)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        Labels(m: m).frame(width: labelW)
                        Canvas { ctx, size in
                            _ = frame
                            drawTracks(ctx, size, vp, m.capture, decs, vis)
                            if let s = selected {   // выбранная аннотация (или найденное место) — полосой через все дорожки
                                let x0 = max(vp.x(s.start), 0), x1 = min(vp.x(s.end), size.width)
                                if x1 >= x0 {
                                    ctx.fill(Path(CGRect(x: x0, y: 0, width: max(x1 - x0, 1), height: size.height)),
                                             with: .color(Color.accentColor.opacity(0.22)))
                                }
                            }
                            if let pulse { drawPulse(ctx, size.width, vp, row: pulse.row, pulse.p) }
                            if case .annotation(let anns, let i, _, let y) = target {
                                let r = CGRect(x: vp.x(anns[i].start), y: y + 3,
                                               width: max(vp.x(anns[i].end) - vp.x(anns[i].start), 1), height: decH - 6)
                                ctx.stroke(Path(roundedRect: r, cornerRadius: min(4, r.width / 2)), with: .color(.white), lineWidth: 1)
                            }
                            for (name, t, color) in marks { vline(ctx, vp.x(t: t), size, color, dashed: name == "T") }
                            if let cursor { vline(ctx, vp.x(t: cursor), size, .white.opacity(0.5)) }
                        }
                        .frame(height: height)
                        .background(GeometryReader { g in
                            Color.clear
                                .onAppear { m.width = g.size.width }
                                .onChange(of: g.size.width) { m.width = $1 }
                        })
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active(let p) = phase { hover = p } else { hover = nil }
                        }
                        .onTapGesture { p in
                            guard m.capture != nil else { return }
                            let target = m.target(at: p)
                            if case .annotation(let anns, let i, _, _) = target {   // клик по аннотации выбирает её
                                m.activeAnns = anns.filter { $0.cls == anns[i].cls }
                                return m.pick(anns[i], reveal: false, scroll: true)
                            }
                            if case .channel(_, let ch) = target { m.activeCh = ch }
                            let t = snap(p, m.visible)
                            if NSEvent.modifierFlags.contains(.shift) { m.markerB = t } else { m.markerA = t }
                        }
                        .onChange(of: hoverKey) { if m.panelOpen { m.hovered = $1 } }
                        // Контекстное меню — по координате самого правого клика, а не по наведению.
                        .background(ScrollCatcher(mask: .rightMouseDown) { e, p in
                            let items = m.menuItems(at: p)
                            guard !items.isEmpty, let view = e.window?.contentView else { return false }
                            let menu = NSMenu()
                            for (title, action) in items { menu.addItem(ActionItem(title, action)) }
                            NSMenu.popUpContextMenu(menu, with: e, for: view)
                            return true
                        })
                        .gesture(DragGesture(minimumDistance: 3)
                            .onChanged { g in
                                let start = dragT0 ?? m.t0
                                dragT0 = start
                                m.pan(to: start - Double(g.translation.width) * m.scale)
                            }
                            .onEnded { _ in dragT0 = nil })
                    }
                    DecoderAdd(m: m).padding(8)
                }
            }
            Divider()
            statusBar(cursor, vp, target, pulse)
        }
        .background(cPanel)
        .background(ScrollCatcher(mask: [.scrollWheel, .magnify, .keyDown]) { e, p in
            e.type == .keyDown ? m.handleKey(e) : onScroll(e, p)
        })
    }

    private func statusBar(_ cursor: Double?, _ vp: Viewport, _ target: Target,
                           _ pulse: (row: Int, ch: Int, p: Pulse)?) -> some View {
        func time(_ t: Double?) -> String { t.map { fmtTime($0 - vp.origin) } ?? "—" }
        func dur(_ samples: Int) -> String { fmtTime(Double(samples) / vp.rate) }
        // что под курсором: импульс канала или аннотация
        var info: String?
        if let pulse {
            var parts = [String]()
            if let w = pulse.p.width { parts.append(L("ширина %@", dur(w))) }
            if let period = pulse.p.period, let f = pulse.p.frequency, let duty = pulse.p.duty {
                parts += [L("период %@", dur(period)), fmtFreq(f), L("заполнение %.0f %%", duty * 100)]
            }
            info = "\(m.name(pulse.ch)) \(pulse.p.level ? L("высокий") : L("низкий"))"
                + (parts.isEmpty ? "" : ": " + parts.joined(separator: " · "))
        } else if case .annotation(let anns, let i, let title, _) = target {
            let a = anns[i]
            info = L("%@: «%@» · начало %@ · длительность %@", title, a.text,
                     time(Double(a.start) / vp.rate), dur(a.end - a.start))
        }
        // фронты и средняя частота канала под курсором на участке A–B
        var stats: String?
        if let a = m.markerA, let b = m.markerB, a != b, case .channel(_, let ch) = target, let cap = m.capture {
            let lo = Int((min(a, b) * vp.rate).rounded()), hi = Int((max(a, b) * vp.rate).rounded())
            let st = cap.stats(ch, from: lo - 1, to: hi)   // фронты под самими маркерами тоже считаем
            stats = L("фронтов %lld", st.rising + st.falling) + (st.frequency.map { ", " + L("в среднем %@", fmtFreq($0)) } ?? "")
        }
        // Не помещается — сначала убираем сведения о захвате, потом статистику A–B.
        func row(stats: String?, capture: Bool) -> some View {
            HStack(spacing: 16) {
                Text("t = " + time(cursor)).frame(width: 130, alignment: .leading)
                if let info { Text(info).lineLimit(1) }
                Text("A: " + time(m.markerA)).foregroundStyle(cA).lineLimit(1)
                Text("B: " + time(m.markerB)).foregroundStyle(cB).lineLimit(1)
                if let a = m.markerA, let b = m.markerB {
                    Text("Δt = \(fmtTime(b - a))" + (a == b ? "" : "   1/Δt = \(fmtFreq(1 / abs(b - a)))")).lineLimit(1)
                    if let stats { Text(stats).foregroundStyle(cDim).lineLimit(1) }
                    Button { m.markerA = nil; m.markerB = nil } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless).help("Убрать маркеры")
                } else if info == nil {
                    Text("клик — маркер A, ⇧клик — B").foregroundStyle(cDim).lineLimit(1)
                }
                Spacer(minLength: 0)
                if capture, let c = m.capture {
                    Text(L("%@ сэмплов · %@ · %@", fmtCount(c.samples.count), fmtFreq(Double(c.samplerate)), fmtTime(c.duration)))
                        .foregroundStyle(cDim).lineLimit(1)
                }
            }
        }
        return ViewThatFits(in: .horizontal) {
            row(stats: stats, capture: true)
            row(stats: stats, capture: false)
            row(stats: nil, capture: false)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    // ---- мышь ------------------------------------------------------------

    private func onScroll(_ e: NSEvent, _ p: CGPoint) -> Bool {
        let x = p.x - labelW
        guard x >= 0, m.capture != nil else { return false }
        if e.type == .magnify {
            m.zoom(by: 1 / max(0.1, 1 + e.magnification), at: x)
            return true
        }
        let dx = Double(e.scrollingDeltaX), dy = Double(e.scrollingDeltaY)
        if !e.hasPreciseScrollingDeltas {
            // Колесо мыши (дельты в строках): вертикаль — зум, ⇧/горизонталь — панорама,
            // ⌥+колесо оставляем прокрутке дорожек.
            if e.modifierFlags.contains(.option) { return false }
            if abs(dx) > abs(dy) {
                m.pan(to: m.t0 - dx * 10 * m.scale)
            } else {
                m.zoom(by: wheelZoomFactor(dy), at: x)
            }
            return true
        }
        if e.modifierFlags.contains(.command) {
            m.zoom(by: exp(-dy * 0.01), at: x)
            return true
        }
        if abs(dx) > abs(dy) {
            m.pan(to: m.t0 - dx * m.scale)
            return true
        }
        return false   // трекпад: вертикальный жест без ⌘ — прокрутка дорожек
    }

    /// Время под точкой; прилипает к ближайшему фронту канала под курсором (в пределах 6 точек).
    private func snap(_ p: CGPoint, _ vis: [Int]) -> Double {
        guard let cap = m.capture else { return m.t0 + Double(p.x) * m.scale }
        let t = min(max(m.t0 + Double(p.x) * m.scale, 0), cap.duration)
        let row = Int(p.y / chH), rate = Double(cap.samplerate)
        guard p.y >= 0, row < vis.count else { return t }
        let e = cap.edges[vis[row]], i = lowerBound(e, Int(t * rate))
        let near = [i - 1, i].filter(e.indices.contains).map { Double(e[$0]) / rate }
            .min { abs($0 - t) < abs($1 - t) }
        if let near, abs(near - t) <= 6 * m.scale { return near }
        return t
    }

    /// Импульс канала под курсором (расчёт — в Kit).
    private func pulse(_ target: Target, _ vp: Viewport) -> (row: Int, ch: Int, p: Pulse)? {
        guard case .channel(let row, let ch) = target, let h = hover,
              let p = m.capture?.pulse(ch, at: vp.sample(h.x)) else { return nil }
        return (row, ch, p)
    }

    // ---- рисование -------------------------------------------------------

    /// Импульс под курсором: подсветка, скобка сверху и ширина подписью (внутри, если влезает, иначе рядом).
    private func drawPulse(_ ctx: GraphicsContext, _ w: CGFloat, _ vp: Viewport, row: Int, _ p: Pulse) {
        guard let start = p.start, let end = p.end else { return }
        let y = chH * CGFloat(row), x0 = max(vp.x(start), 0), x1 = min(vp.x(end), w)
        guard x1 > x0 else { return }
        ctx.fill(Path(CGRect(x: x0, y: y + 8, width: x1 - x0, height: chH - 16)), with: .color(.white.opacity(0.08)))
        var bracket = Path()
        bracket.move(to: CGPoint(x: x0 + 0.5, y: y + 6.5))
        bracket.addLine(to: CGPoint(x: x0 + 0.5, y: y + 2.5))
        bracket.addLine(to: CGPoint(x: x1 - 0.5, y: y + 2.5))
        bracket.addLine(to: CGPoint(x: x1 - 0.5, y: y + 6.5))
        ctx.stroke(bracket, with: .color(.white.opacity(0.85)), lineWidth: 1)
        let text = ctx.resolve(Text(fmtTime(Double(end - start) / vp.rate)).font(.system(size: 10)).foregroundStyle(.white))
        let size = text.measure(in: CGSize(width: 1000, height: chH))
        var at = CGPoint(x: (x0 + x1) / 2, y: y + chH / 2)
        if size.width + 8 > x1 - x0 {   // не влезает внутрь — справа от импульса, у правого края окна — слева
            at.x = x1 + 6 + size.width / 2
            if at.x + size.width / 2 > w { at.x = x0 - 6 - size.width / 2 }
            let bg = CGRect(x: at.x - size.width / 2 - 3, y: at.y - size.height / 2 - 1, width: size.width + 6, height: size.height + 2)
            ctx.fill(Path(roundedRect: bg, cornerRadius: 3), with: .color(.black.opacity(0.75)))
        }
        ctx.draw(text, at: at)
    }

    private func vline(_ ctx: GraphicsContext, _ x: CGFloat, _ size: CGSize, _ color: Color, dashed: Bool = false) {
        guard x >= 0, x <= size.width else { return }
        var p = Path()
        p.move(to: CGPoint(x: x.rounded() - 0.5, y: 0))
        p.addLine(to: CGPoint(x: x.rounded() - 0.5, y: size.height))
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: dashed ? [5, 3] : []))
    }

    /// Крупные деления в видимой области: время от начала захвата и подпись — время от триггера.
    private func ticks(_ vp: Viewport, _ w: CGFloat, _ step: Double) -> [(t: Double, shown: Double)] {
        let lo = vp.t0 - vp.origin
        let k0 = Int((lo / step).rounded(.up)), k1 = Int(((lo + Double(w) * vp.scale) / step).rounded(.down))
        return k0 <= k1 ? (k0...k1).map { (vp.origin + Double($0) * step, Double($0) * step) } : []
    }

    private func drawRuler(_ ctx: GraphicsContext, _ size: CGSize, _ vp: Viewport,
                           _ cursor: Double?, _ marks: [(String, Double, Color)]) {
        let step = tickStep(vp.scale)
        var minor = Path()
        for tick in ticks(vp, size.width, step / 5) {
            minor.addRect(CGRect(x: vp.x(t: tick.t).rounded() - 0.5, y: size.height - 4, width: 1, height: 4))
        }
        ctx.fill(minor, with: .color(cDim.opacity(0.6)))
        for tick in ticks(vp, size.width, step) {
            let x = vp.x(t: tick.t).rounded()
            ctx.fill(Path(CGRect(x: x - 0.5, y: size.height - 10, width: 1, height: 10)), with: .color(cDim))
            ctx.draw(Text(fmtTick(tick.shown, step)).font(.system(size: 10)).foregroundStyle(cDim),
                     at: CGPoint(x: x + 4, y: 8), anchor: .leading)
        }
        for (name, t, color) in marks {
            let x = vp.x(t: t)
            guard x >= 0, x <= size.width else { continue }
            let flag = CGRect(x: x - 7, y: size.height - 14, width: 14, height: 14)
            ctx.fill(Path(roundedRect: flag, cornerRadius: 3), with: .color(color))
            ctx.draw(Text(name).font(.system(size: 10, weight: .bold)).foregroundStyle(.black),
                     at: CGPoint(x: flag.midX, y: flag.midY))
        }
        if let cursor { vline(ctx, vp.x(t: cursor), size, .white.opacity(0.5)) }
    }

    /// Что написать в строке-заголовке уровня стека: ошибка или состояние.
    private func note(_ l: DecoderTrack, base d: DecoderTrack, hasData: Bool) -> Text {
        if let e = l.error { return Text(e.split(separator: "\n").first.map(String.init) ?? e).foregroundStyle(cBad) }
        let s = d.running ? L("декодирование…")
            : !d.ready ? (l.base == nil ? L("назначьте каналы") : l.info.longName)
            : hasData && d.error == nil && l.rows.isEmpty ? L("нет аннотаций")
            : l.info.longName
        return Text(s).foregroundStyle(cDim)
    }

    private func drawTracks(_ ctx: GraphicsContext, _ size: CGSize, _ vp: Viewport,
                            _ cap: Capture?, _ decs: [DecoderTrack], _ vis: [Int]) {
        let w = size.width
        guard let cap, !cap.samples.isEmpty else {
            ctx.draw(Text(L("Нажмите «Захват» (⌘R)")).foregroundStyle(cDim),
                     at: CGPoint(x: w / 2, y: chH * CGFloat(max(vis.count, 1)) / 2))
            return
        }
        var grid = Path()
        for tick in ticks(vp, w, tickStep(vp.scale)) {
            grid.addRect(CGRect(x: vp.x(t: tick.t).rounded() - 0.5, y: 0, width: 1, height: size.height))
        }
        for row in vis.indices { grid.addRect(CGRect(x: 0, y: chH * CGFloat(row + 1) - 0.5, width: w, height: 1)) }
        ctx.fill(grid, with: .color(cGrid))

        for (row, ch) in vis.enumerated() {
            ctx.stroke(wave(cap, ch, vp, w, y: chH * CGFloat(row)), with: .color(chColors[ch]), lineWidth: 1)
        }

        var y = chH * CGFloat(vis.count), color = 0
        for d in decs {
            for l in d.layers {
                ctx.fill(Path(CGRect(x: 0, y: y, width: w, height: decH)), with: .color(.white.opacity(0.04)))
                ctx.draw(note(l, base: d, hasData: !m.capturing).font(.system(size: 11)),
                         at: CGPoint(x: 6, y: y + decH / 2), anchor: .leading)
                y += decH
                for row in l.rows {
                    color += 1
                    drawAnnotations(ctx, row.anns, vp, w, y: y, chColors[color % chColors.count],
                                    last: cap.samples.count)
                    y += decH
                }
                color += 2
            }
        }
    }

    /// Ломаная одного канала. Фронтов мало — точная; много — по колонкам: в колонке
    /// с ≥2 фронтами вертикаль во всю высоту (соседние сливаются в полосу).
    /// Стоимость O(ширина · log n), от размера захвата не зависит.
    private func wave(_ cap: Capture, _ ch: Int, _ vp: Viewport, _ w: CGFloat, y: CGFloat) -> Path {
        let e = cap.edges[ch], n = cap.samples.count
        let hi = y + 8, lo = y + chH - 8
        let first = cap.level(ch, at: 0)
        func level(_ i: Int) -> CGFloat { first != (i & 1 == 1) ? hi : lo }   // уровень перед фронтом i

        let s0 = max(0, vp.sample(0)), s1 = min(n, vp.sample(w) + 1)
        let x0 = max(0, vp.x(0)), x1 = min(w, vp.x(n))
        var i = lowerBound(e, s0)
        let end = lowerBound(e, s1 + 1, from: i)
        var p = Path()
        p.move(to: CGPoint(x: x0, y: level(i)))
        if end - i <= Int(w) {
            while i < end {
                let x = vp.x(e[i])
                p.addLine(to: CGPoint(x: x, y: level(i)))
                p.addLine(to: CGPoint(x: x, y: level(i + 1)))
                i += 1
            }
        } else {
            for col in Int(x0)..<Int(x1.rounded(.up)) {
                let next = lowerBound(e, vp.sample(CGFloat(col + 1)), from: i)
                guard next > i else { continue }
                let x = CGFloat(col) + 0.5
                p.addLine(to: CGPoint(x: x, y: level(i)))
                if next - i > 1 {
                    p.addLine(to: CGPoint(x: x, y: hi))
                    p.addLine(to: CGPoint(x: x, y: lo))
                }
                p.addLine(to: CGPoint(x: x, y: level(next)))
                i = next
            }
        }
        p.addLine(to: CGPoint(x: x1, y: level(i)))
        return p
    }

    // ponytail: поиск идёт по end в массиве, отсортированном по start, — верно, пока
    // аннотации одной строки не перекрываются (у sigrok так). Иначе — дерево интервалов.
    private func drawAnnotations(_ ctx: GraphicsContext, _ anns: [Annotation], _ vp: Viewport, _ w: CGFloat,
                                 y: CGFloat, _ color: Color, last: Int) {
        let s0 = max(0, vp.sample(0)), s1 = min(last, vp.sample(w) + 1)
        var i = partition(anns.count) { anns[$0].end >= s0 }
        let end = partition(anns.count, from: i) { anns[$0].start > s1 }
        let box = CGRect(x: 0, y: y + 3, width: 0, height: decH - 6)
        if end - i <= Int(w) / 4 {
            for a in anns[i..<end] {
                let x0 = max(vp.x(a.start), -4), x1 = min(vp.x(a.end), w + 4)
                let r = CGRect(x: x0, y: box.minY, width: max(x1 - x0, 1), height: box.height)
                let shape = Path(roundedRect: r, cornerRadius: min(4, r.width / 2))
                ctx.fill(shape, with: .color(color.opacity(0.3)))
                ctx.stroke(shape, with: .color(color), lineWidth: 1)
                guard r.width > 10 else { continue }
                let text = ctx.resolve(Text(a.text).font(.system(size: 10)).foregroundStyle(.white))
                if text.measure(in: CGSize(width: 10_000, height: decH)).width + 6 <= r.width {
                    ctx.draw(text, at: CGPoint(x: r.midX, y: r.midY))
                }
            }
        } else {
            // по колонкам: занята ли колонка хоть одной аннотацией; подряд идущие — одним блоком
            var blocks = Path(), runStart: Int?
            let cols = Int(w.rounded(.up))
            for col in 0...cols {
                var covered = false
                if col < cols {
                    let sa = vp.sample(CGFloat(col)), sb = vp.sample(CGFloat(col + 1))
                    i = partition(anns.count, from: i) { anns[$0].end >= sa }
                    covered = i < anns.count && anns[i].start <= sb
                }
                if covered {
                    if runStart == nil { runStart = col }
                } else if let s = runStart {
                    blocks.addRect(CGRect(x: CGFloat(s), y: box.minY, width: CGFloat(col - s), height: box.height))
                    runStart = nil
                }
            }
            ctx.fill(blocks, with: .color(color.opacity(0.6)))
        }
    }
}

/// Полоса-обзор: весь захват, миниатюра активности каналов и рамка видимой области.
/// Рамку можно тянуть (панорама), её края — масштаб; клик мимо рамки центрирует вид там.
struct Overview: View {
    let m: AppModel
    let marks: [(String, Double, Color)]
    let visible: [Int]               // показываются только видимые каналы, в порядке дорожек
    @State private var drag: (mode: Int, t0: Double, t1: Double)?   // mode: 0 — рамка, −1/+1 — левый/правый край

    var body: some View {
        let frame = m.frame, t0 = m.t0, span = m.span, duration = m.duration0
        GeometryReader { g in
            let w = Double(g.size.width)
            Canvas { ctx, size in
                _ = frame
                guard let cap = m.capture, duration > 0 else { return }
                // мини-дорожки: где на канале есть фронты — O(ширина · log n) на канал
                let rowH = min(4, (size.height - 4) / CGFloat(max(visible.count, 1)))
                let cols = Int(size.width), n = cap.samples.count
                for (row, ch) in visible.enumerated() where cols > 0 {
                    let e = cap.edges[ch]
                    var p = Path(), i = 0, runStart: Int?
                    for col in 0...cols {
                        var active = false
                        if col < cols {
                            let next = lowerBound(e, (col + 1) * n / cols, from: i)
                            active = next > i
                            i = next
                        }
                        if active {
                            if runStart == nil { runStart = col }
                        } else if let s = runStart {
                            p.addRect(CGRect(x: CGFloat(s), y: 2 + rowH * CGFloat(row), width: CGFloat(col - s), height: rowH - 0.5))
                            runStart = nil
                        }
                    }
                    ctx.fill(p, with: .color(chColors[ch].opacity(0.75)))
                }
                for (_, t, color) in marks {
                    ctx.fill(Path(CGRect(x: (t / duration * w).rounded() - 0.5, y: 0, width: 1, height: size.height)),
                             with: .color(color))
                }
                // всё вне рамки приглушаем
                let f = overviewFrame(t0: t0, span: span, duration: duration, width: w)
                var shade = Path()
                shade.addRect(CGRect(x: 0, y: 0, width: f.x0, height: size.height))
                shade.addRect(CGRect(x: f.x1, y: 0, width: w - f.x1, height: size.height))
                ctx.fill(shade, with: .color(.black.opacity(0.45)))
                let box = CGRect(x: f.x0 + 0.5, y: 0.5, width: max(f.x1 - f.x0 - 1, 1), height: size.height - 1)
                ctx.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(.white.opacity(0.08)))
                ctx.stroke(Path(roundedRect: box, cornerRadius: 3), with: .color(.white.opacity(0.8)), lineWidth: 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let duration = m.duration0
                    guard duration > 0, w > 0 else { return }
                    let perPoint = duration / w
                    if drag == nil {
                        let span = m.span, x = Double(v.startLocation.x)
                        let f = overviewFrame(t0: m.t0, span: span, duration: duration, width: w)
                        let grabEdges = span / perPoint >= 14   // у рамки минимальной ширины края не настоящие
                        var mode = 0
                        if grabEdges && abs(x - f.x0) <= 4 {
                            mode = -1
                        } else if grabEdges && abs(x - f.x1) <= 4 {
                            mode = 1
                        } else if x < f.x0 || x > f.x1 {
                            m.pan(to: x * perPoint - span / 2)   // клик мимо рамки — центрируем вид там
                        }
                        drag = (mode, m.t0, m.t0 + m.span)
                    }
                    guard let d = drag else { return }
                    let dt = Double(v.translation.width) * perPoint
                    switch d.mode {
                    case -1: m.setRange(d.t0 + dt, d.t1, keepRight: true)
                    case 1: m.setRange(d.t0, d.t1 + dt, keepRight: false)
                    default: m.pan(to: d.t0 + dt)
                    }
                }
                .onEnded { _ in drag = nil })
        }
        .background(Color.black.opacity(0.25))
        .help("Обзор всего захвата: тяните рамку — панорама, её края — масштаб, клик — перейти")
    }
}
