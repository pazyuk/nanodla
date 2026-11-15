import Foundation

/// Импульс — участок постоянного уровня между двумя соседними фронтами канала.
/// Фронт `e` — первый сэмпл нового уровня, поэтому сэмпл ровно на фронте относится
/// к импульсу, который с него начинается: импульс занимает сэмплы start..<end.
public struct Pulse: Sendable, Equatable {
    public let level: Bool
    /// Фронт слева; nil — сэмпл до первого фронта канала.
    public let start: Int?
    /// Фронт справа (первый сэмпл следующего импульса); nil — после последнего фронта.
    public let end: Int?
    /// Ширина в сэмплах; nil, если нет одной из границ.
    public let width: Int?
    /// Этот импульс + следующий (противоположного уровня), в сэмплах; nil, если следующий не закончился.
    public let period: Int?
    /// Гц; nil вместе с `period`.
    public let frequency: Double?
    /// Доля высокого уровня в периоде, 0…1; nil вместе с `period`.
    public let duty: Double?
}

/// Статистика канала на участке между двумя сэмплами.
public struct SpanStats: Sendable, Equatable {
    /// Число фронтов ↑ и ↓ на участке.
    public let rising: Int, falling: Int
    /// Средняя частота, Гц: целые периоды между первым и последним фронтом одной полярности;
    /// nil, если на участке меньше трёх фронтов.
    public let frequency: Double?
    /// Самый короткий и самый длинный импульс, целиком лежащий на участке, в сэмплах;
    /// nil, если на участке меньше двух фронтов.
    public let minWidth: Int?, maxWidth: Int?
}

/// Сколько элементов отсортированного `a` не больше `x`.
private func countUpTo(_ a: [Int], _ x: Int) -> Int {
    var lo = 0, hi = a.count
    while lo < hi {
        let mid = (lo + hi) / 2
        if a[mid] <= x { lo = mid + 1 } else { hi = mid }
    }
    return lo
}

extension Capture {
    /// Импульс канала под сэмплом; nil, если нет такого канала или сэмпл вне захвата.
    public func pulse(_ ch: Int, at sample: Int) -> Pulse? {
        guard edges.indices.contains(ch), samples.indices.contains(sample) else { return nil }
        let e = edges[ch], i = countUpTo(e, sample)
        let level = level(ch, at: sample)
        let start = i > 0 ? e[i - 1] : nil
        let end = i < e.count ? e[i] : nil
        var width: Int?, period: Int?
        if let start, let end {
            width = end - start
            if i + 1 < e.count { period = e[i + 1] - start }
        }
        var frequency: Double?, duty: Double?
        if let width, let period {
            frequency = Double(samplerate) / Double(period)
            duty = Double(level ? width : period - width) / Double(period)
        }
        return Pulse(level: level, start: start, end: end, width: width,
                     period: period, frequency: frequency, duty: duty)
    }

    /// Ближайший фронт канала строго после сэмпла.
    public func edge(_ ch: Int, after sample: Int) -> Int? {
        guard edges.indices.contains(ch) else { return nil }
        let e = edges[ch], i = countUpTo(e, sample)
        return i < e.count ? e[i] : nil
    }

    /// Ближайший фронт канала строго до сэмпла.
    public func edge(_ ch: Int, before sample: Int) -> Int? {
        guard edges.indices.contains(ch) else { return nil }
        let e = edges[ch], i = countUpTo(e, sample - 1)
        return i > 0 ? e[i - 1] : nil
    }

    /// Статистика канала на сэмплах a…b (порядок a и b любой). Фронт — переход между сэмплами
    /// e−1 и e, поэтому на участке считаются фронты min(a,b) < e ≤ max(a,b).
    public func stats(_ ch: Int, from a: Int, to b: Int) -> SpanStats {
        guard edges.indices.contains(ch) else {
            return SpanStats(rising: 0, falling: 0, frequency: nil, minWidth: nil, maxWidth: nil)
        }
        let e = edges[ch]
        let first = countUpTo(e, min(a, b)), n = countUpTo(e, max(a, b)) - first
        // Фронты чередуются, полярность первого — уровень сразу после него.
        let odd = (n + 1) / 2, even = n / 2
        let firstRising = n > 0 && level(ch, at: e[first])
        var frequency: Double?
        if n >= 3 {
            let periods = (n - 1) / 2
            frequency = Double(periods) * Double(samplerate) / Double(e[first + 2 * periods] - e[first])
        }
        var minWidth: Int?, maxWidth: Int?
        if n >= 2 {
            for i in first + 1..<first + n {
                let w = e[i] - e[i - 1]
                minWidth = min(minWidth ?? w, w)
                maxWidth = max(maxWidth ?? w, w)
            }
        }
        return SpanStats(rising: firstRising ? odd : even, falling: firstRising ? even : odd,
                         frequency: frequency, minWidth: minWidth, maxWidth: maxWidth)
    }
}
