import Foundation
import IOKit
import IOUSBHost

/// 0925:3881 — nanoDLA/Saleae-клон (с прошивкой fx2lafw-saleae-logic и без неё);
/// 1d50:608c — тот же fx2lafw в варианте «sigrok FX2 8ch» (так представляется прибор,
/// у которого прошивка уже лежит в EEPROM).
private let usbIDs = [(0x0925, 0x3881), (0x1d50, 0x608c)]

/// CMD_START: [flags, delay_h, delay_l]. Повторяет command_start_acquisition из libsigrok
/// (8-битные сэмплы, без аналога). nil — частоту нельзя получить делением 48 или 30 МГц.
func startCommand(samplerate: Int) -> [UInt8]? {
    guard samplerate > 0 else { return nil }
    let maxDelay = 6 * 256
    var flags: UInt8 = 0, delay = 0
    if 48_000_000 % samplerate == 0 {
        flags = 1 << 6  // CLK_48MHZ
        delay = 48_000_000 / samplerate - 1
        if delay > maxDelay { delay = 0 }
    }
    if delay == 0 && 30_000_000 % samplerate == 0 {
        flags = 0  // CLK_30MHZ
        delay = 30_000_000 / samplerate - 1
    }
    guard delay >= 0 && delay <= maxDelay else { return nil }
    return [flags, UInt8(delay >> 8 & 0xff), UInt8(delay & 0xff)]
}

public final class FX2Device: Source {
    private let firmware: Data
    private let cond = NSCondition()
    private var cancelled = false

    public init(firmware: Data) { self.firmware = firmware }

    public static var isConnected: Bool {
        let s = findService("IOUSBHostDevice")
        IOObjectRelease(s)
        return s != 0
    }

    public func cancel() {
        cond.lock(); cancelled = true; cond.signal(); cond.unlock()
    }

    public func stream(samplerate: Int, chunk: (UnsafeBufferPointer<UInt8>) -> Bool) throws {
        guard let cmd = startCommand(samplerate: samplerate) else {
            throw DLAError(L("Частота %d Гц не поддерживается", samplerate))
        }
        cond.lock(); cancelled = false; cond.unlock()

        var service = findService("IOUSBHostDevice")
        guard service != 0 else { throw DLAError(L("nanoDLA не подключён")) }
        defer { IOObjectRelease(service) }

        if stringProperty(service, "USB Vendor Name") != "sigrok" || stringProperty(service, "USB Product Name") != "fx2lafw" {
            let dev = try openDevice(service)
            defer { dev.destroy() }
            // Строк нет — но, возможно, прошивка всё же есть: голый FX2 на 0xb0 ответит STALL
            if (try? control(dev, 0xc0, 0xb0, data: NSMutableData(length: 2)!)) == nil {
                try io(L("Не удалось загрузить прошивку")) { try upload(to: dev) }
                dev.destroy()
                service = try waitRenumeration(old: service)
            }
        }

        // bDeviceClass 0xFF: macOS конфигурацию не выставляет и интерфейсов в реестре нет
        // (проверено на fx2lafw 1d50:608c) — выставляем сами.
        let ifMatch = ["bConfigurationValue": 1, "bInterfaceNumber": 0]
        var ifService = findService("IOUSBHostInterface", ifMatch)
        var dev: IOUSBHostDevice?
        defer { dev?.destroy() }
        if ifService == 0 {
            dev = try openDevice(service)
            try io(L("Не удалось выбрать конфигурацию USB")) { try dev!.__configure(withValue: 1, matchInterfaces: true) }
            let deadline = Date() + 1  // интерфейс появляется в реестре не мгновенно
            repeat {
                usleep(20_000)
                ifService = findService("IOUSBHostInterface", ifMatch)
            } while ifService == 0 && Date() < deadline
        }
        guard ifService != 0 else { throw DLAError(L("Интерфейс USB не появился после выбора конфигурации")) }
        defer { IOObjectRelease(ifService) }

        let iface = try io(L("Не удалось открыть интерфейс USB")) {
            try IOUSBHostInterface(__ioService: ifService, options: [], queue: nil, interestHandler: nil)
        }
        defer { iface.destroy() }
        let pipe = try io(L("Не найдена конечная точка данных (bulk IN 0x82)")) { try iface.copyPipe(withAddress: 0x82) }

        let version = NSMutableData(length: 2)!
        try io(L("Прошивка не отвечает на запрос версии")) { try control(iface, 0xc0, 0xb0, data: version) }
        let major = version.bytes.load(as: UInt8.self)
        guard major == 1 else { throw DLAError(L("Нужна прошивка fx2lafw 1.x, в приборе %d.x", Int(major))) }

        // Размеры как в libsigrok: буфер на 10 мс (кратно 512), до 32 запросов в очереди сразу.
        // Синхронное чтение в один поток не годится: у FX2 всего ~2 КБ FIFO (85 мкс на 24 МГц),
        // любая пауза между запросами — переполнение. Завершения приходят на одну serial-очередь
        // в порядке постановки, поэтому порядок данных сохраняется (и проверяется через next).
        let size = (samplerate / 1000 * 10 + 511) & ~511
        let n = min(32, max(1, 500 * (samplerate / 1000) / size))
        let buffers: [NSMutableData] = (0..<n).map { _ in
            // Память от контроллера (без bounce-копий в ядре); если не дали — обычная
            if let d = try? iface.ioData(withCapacity: size), d.length == size { return d }
            return NSMutableData(length: size)!
        }

        let run = Run(n)  // меняется только под cond
        // Завершения только отмечают готовый буфер; chunk зовём из этого потока, прямо на буфере
        // трансфера (без копий), и лишь потом ставим буфер в очередь снова.
        func submit(_ i: Int) {  // под cond
            do {
                try pipe.enqueueIORequest(with: buffers[i], completionTimeout: 0) { status, length in
                    self.cond.lock()
                    defer { self.cond.signal(); self.cond.unlock() }
                    guard !run.stop else { return }
                    guard status == kIOReturnSuccess, i == run.next else {
                        run.failure = status == kIOReturnSuccess
                            ? L("Нарушен порядок USB-трансферов")
                            : L("%@: IOReturn 0x%x", L("Ошибка чтения USB"), UInt32(bitPattern: status))
                        run.stop = true
                        return
                    }
                    run.lengths[i] = length
                    run.ready += 1; run.next = (i + 1) % n; run.last = Date()
                }
            } catch {
                run.failure = usbError(L("Не удалось поставить чтение USB в очередь"), error).message
                run.stop = true
            }
        }

        // Сначала CMD_START, потом чтения — НЕ как в libsigrok. Прошивка запускает GPIF по
        // первому IN-NAK после команды, так что FIFO до начала чтения не переполнится. А в
        // обратном порядке на железе (macOS, fx2lafw 1d50:608c) каждый захват шёл с частотой
        // ПРЕДЫДУЩЕГО: прибор стартовал со старой настройкой, новая применялась после остановки.
        try io(L("Не удалось запустить захват")) {
            try control(iface, 0x40, 0xb1, data: NSMutableData(bytes: cmd, length: cmd.count))
        }
        cond.lock()
        (0..<n).forEach(submit)
        run.last = Date()
        var head = 0, got = 0  // head — следующий буфер для chunk
        while !run.stop && !cancelled {
            if run.ready > 0 {
                let length = run.lengths[head]
                cond.unlock()
                let more = chunk(UnsafeBufferPointer(start: buffers[head].bytes.assumingMemoryBound(to: UInt8.self), count: length))
                cond.lock()
                run.ready -= 1; got += length
                if !more { break }
                submit(head)
                head = (head + 1) % n
            } else if Date().timeIntervalSince(run.last) > 1 {
                run.failure = L("Прибор перестал отдавать данные (получено %ld) — вероятно, переполнение FIFO, попробуйте частоту ниже", got)
                break
            } else {
                cond.wait(until: Date() + 0.05)
            }
        }
        run.stop = true
        cond.unlock()
        // Команды stop у fx2lafw нет: libsigrok просто отменяет трансферы, FIFO переполняется,
        // GPIF встаёт, прошивка сама сбрасывает FIFO и ждёт следующего CMD_START.
        try? pipe.__abort(with: .synchronous)
        // Пока FIFO (4×512 байт) не переполнится, старый захват ещё идёт, и CMD_START следующего
        // прошивка применяет неверно: он пойдёт на старой частоте (поймано на железе: 1 МГц
        // сразу после 20 кГц занял 25 с). Ждём переполнения с двойным запасом.
        Thread.sleep(forTimeInterval: 4096 / Double(samplerate) + 0.02)
        if let failure = run.failure { throw DLAError(failure) }
    }

    /// ezusb.c: CPU в reset (1 → 0xE600), прошивка кусками по 4 КБ с wValue = смещение, CPU из reset.
    private func upload(to dev: IOUSBHostDevice) throws {
        guard !firmware.isEmpty, firmware.count <= 1 << 16 else {
            throw DLAError(L("Файл прошивки пуст или больше 64 КБ"))
        }
        try control(dev, 0x40, 0xa0, value: 0xe600, data: NSMutableData(bytes: [1 as UInt8], length: 1))
        for offset in stride(from: 0, to: firmware.count, by: 4096) {
            let chunk = firmware.subdata(in: offset..<min(offset + 4096, firmware.count))
            try control(dev, 0x40, 0xa0, value: UInt16(offset), data: NSMutableData(data: chunk))
        }
        try control(dev, 0x40, 0xa0, value: 0xe600, data: NSMutableData(bytes: [0 as UInt8], length: 1))
    }
}

private final class Run: @unchecked Sendable {
    var next = 0, ready = 0, stop = false  // next — чьё завершение ждём, ready — буферов ждут chunk
    var lengths: [Int]
    var failure: String?
    var last = Date()
    init(_ n: Int) { lengths = [Int](repeating: 0, count: n) }
}

/// Ждём, пока FX2 отвалится и вернётся уже с прошивкой (до 3 с, как MAX_RENUM_DELAY_MS).
private func waitRenumeration(old: io_service_t) throws -> io_service_t {
    let oldID = entryID(old)
    IOObjectRelease(old)
    usleep(300_000)  // раньше FX2 с шины не уходит
    let deadline = Date() + 3
    repeat {
        let s = findService("IOUSBHostDevice")
        if s != 0 && entryID(s) != oldID { return s }
        IOObjectRelease(s)
        usleep(100_000)
    } while Date() < deadline
    throw DLAError(L("Прибор не вернулся на шину после загрузки прошивки"))
}

private func findService(_ cls: String, _ extra: [String: Int] = [:]) -> io_service_t {
    for (vid, pid) in usbIDs {
        let match = IOServiceMatching(cls) as NSMutableDictionary
        match["idVendor"] = vid
        match["idProduct"] = pid
        extra.forEach { match[$0] = $1 }
        let s = IOServiceGetMatchingService(kIOMainPortDefault, match)
        if s != 0 { return s }
    }
    return 0
}

private func entryID(_ service: io_service_t) -> UInt64 {
    var id: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(service, &id)
    return id
}

private func stringProperty(_ service: io_service_t, _ key: String) -> String? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
}

private func openDevice(_ service: io_service_t) throws -> IOUSBHostDevice {
    try io(L("Не удалось открыть прибор")) {
        try IOUSBHostDevice(__ioService: service, options: [], queue: nil, interestHandler: nil)
    }
}

/// Vendor-запрос к устройству; направление задаёт type (0x40 — OUT, 0xc0 — IN).
private func control(_ target: IOUSBHostObject, _ type: UInt8, _ request: UInt8, value: UInt16 = 0, data: NSMutableData) throws {
    var done = 0
    try target.__send(
        IOUSBDeviceRequest(bmRequestType: type, bRequest: request, wValue: value, wIndex: 0, wLength: UInt16(data.length)),
        data: data, bytesTransferred: &done, completionTimeout: 1)
    guard done == data.length else { throw DLAError(L("Короткий ответ на запрос 0x%x: %d из %d байт", Int(request), done, data.length)) }
}

private func usbError(_ what: String, _ error: Error) -> DLAError {
    if let e = error as? DLAError { return DLAError("\(what): \(e.message)") }
    let code = UInt32(truncatingIfNeeded: (error as NSError).code)
    let text = L("%@: IOReturn 0x%x", what, code)
    // kIOReturnInternalError — так на железе отвечает открытие интерфейса, занятого sigrok-cli;
    // kIOReturnExclusiveAccess — на всякий случай (не наблюдалось)
    return DLAError([0xe000_02c9, 0xe000_02c5].contains(code) ? text + " " + L("(прибор занят другой программой — PulseView, sigrok-cli?)") : text)
}

private func io<T>(_ what: String, _ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw usbError(what, error) }
}
