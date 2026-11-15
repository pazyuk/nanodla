import Foundation

/// Блокирует (звать не из главного потока). Читает `source.stream`; без триггера отдаёт в `emit`
/// первые `count` сэмплов. С триггером: ждёт условие сколько угодно (до `cancel()` источника),
/// помня последние `pre` сэмплов; после срабатывания отдаёт предысторию (≤ pre) и сэмплы от
/// триггера, всего не больше `count` (pre обрезается до count − 1: сэмпл триггера отдаётся всегда).
/// rising/falling — переход между соседними сэмплами (в т.ч. на стыке порций), high/low — первый
/// сэмпл с таким уровнем.
/// `emit` вызывается порциями по порядку из потока источника (у FX2Device и DemoSource это поток,
/// вызвавший acquire); буфер жив только внутри вызова. `waiting(true)` — начали ждать триггер,
/// `waiting(false)` — дождались или прекратили (только при заданном триггере, оттуда же).
/// Возвращает номер сэмпла триггера в отданном потоке (nil — без триггера или не дождались).
/// `cancel()` источника в любой момент → нормальный возврат с тем, что уже отдано.
public func acquire(from source: Source, samplerate: Int, count: Int, trigger: Trigger?, pre: Int,
                    waiting: (Bool) -> Void = { _ in },
                    emit: (UnsafeBufferPointer<UInt8>) -> Void) throws -> Int? {
    guard count > 0 else { return nil }
    let pre = trigger == nil ? 0 : max(0, min(pre, count - 1))
    // Кольцо предыстории: при filled < pre данные лежат с начала, иначе самый старый — в ring[at].
    var ring = [UInt8](repeating: 0, count: pre), filled = 0, at = 0
    var prev: UInt8?          // последний сэмпл предыдущей порции
    var armed = trigger != nil
    var sent = 0, fired: Int?
    if armed { waiting(true) }
    defer { if armed { waiting(false) } }

    try source.stream(samplerate: samplerate) { chunk in
        var p = chunk
        if armed, let trigger {
            guard let i = find(trigger, in: p, prev: prev) else {
                prev = p.last ?? prev
                guard pre > 0, let src = p.baseAddress else { return true }
                ring.withUnsafeMutableBufferPointer { r in
                    let dst = r.baseAddress!
                    if p.count >= pre {
                        dst.update(from: src + (p.count - pre), count: pre)
                        at = 0
                    } else {
                        let head = min(p.count, pre - at)
                        (dst + at).update(from: src, count: head)
                        dst.update(from: src + head, count: p.count - head)
                        at = (at + p.count) % pre
                    }
                }
                filled = min(pre, filled + p.count)
                return true
            }
            armed = false
            waiting(false)
            let fromChunk = min(i, pre), fromRing = min(filled, pre - fromChunk)
            ring.withUnsafeBufferPointer { r in
                guard fromRing > 0 else { return }
                let start = ((filled < pre ? 0 : at) + filled - fromRing) % pre
                let head = min(fromRing, pre - start)
                emit(UnsafeBufferPointer(rebasing: r[start..<start + head]))
                if head < fromRing { emit(UnsafeBufferPointer(rebasing: r[..<(fromRing - head)])) }
            }
            sent = fromRing
            fired = fromRing + fromChunk
            p = UnsafeBufferPointer(rebasing: p[(i - fromChunk)...])
        }
        let k = min(p.count, count - sent)
        if k > 0 { emit(UnsafeBufferPointer(rebasing: p[..<k])) }
        sent += k
        return sent < count
    }
    return fired
}

/// Номер первого сэмпла порции, на котором выполняется условие триггера.
private func find(_ t: Trigger, in p: UnsafeBufferPointer<UInt8>, prev: UInt8?) -> Int? {
    let mask: UInt8 = 1 << t.channel
    let want: UInt8 = t.kind == .rising || t.kind == .high ? mask : 0
    let edge = t.kind == .rising || t.kind == .falling
    // Уровень перед текущим сэмплом. Для high/low он «всегда не тот» — сработает первый подходящий;
    // для фронта перед самым первым сэмплом считаем уровень уже нужным — фронта там нет.
    var last = edge ? (prev ?? want) & mask : want ^ mask
    var i = 0
    while i < p.count {
        let v = p[i] & mask
        if v == want && last != want { return i }
        if edge { last = v }
        i += 1
    }
    return nil
}
