import Foundation
import IOKit

/// 온도·팬·소비 전력. 애플이 공개한 방법이 없어 AppleSMC 를 읽기만 한다(관리자 권한 필요 없음, 값을 쓰지 않음).
/// 한 큐(AppDelegate.queue)에서만 쓰므로 스레드 문제가 없다.
final class Sensors: @unchecked Sendable {
    struct Reading {
        var cpu: Double? // 코어 평균
        var cpuMax: Double? // 가장 뜨거운 코어
        var gpu: Double?
        var ssd: Double?
        var fans: [Double] // rpm. 팬 없는 맥은 빈 목록
        var watts: Double?
    }

    private let smc = SMC()

    // 센서 이름은 칩마다 다르다. M4 는 코어별 센서를 알고 있고(공개 앱 Stats 의 목록과 같음),
    // 모르는 칩은 칩 전체에 흩어진 센서(PMU tdie)로 대신한다.
    private static let m4CPU = ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e", "Te05", "Te09", "Te0H", "Te0S"]
    private static let m4GPU = ["Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]
    private let isM4 = System.chipName().contains("M4")

    func read() -> Reading {
        let cpu = isM4 ? temperatures(Self.m4CPU) : DieSensors.temperatures()
        let gpu = isM4 ? temperatures(Self.m4GPU) : []
        let fanCount = Int(smc?.value("FNum") ?? 0)
        return Reading(
            cpu: average(cpu), cpuMax: cpu.max(), gpu: average(gpu),
            ssd: temperatures(["TH0x"]).first,
            fans: (0..<fanCount).compactMap { smc?.value("F\($0)Ac") },
            watts: smc?.value("PSTR"))
    }

    private func temperatures(_ keys: [String]) -> [Double] {
        keys.compactMap { smc?.value($0) }.filter(isPlausible)
    }

    private func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

/// 꺼져 있는 센서는 0 이나 -9199 같은 값을 준다.
private func isPlausible(_ celsius: Double) -> Bool { celsius > 1 && celsius < 130 }

// MARK: AppleSMC

/// 커널 드라이버와 주고받는 구조체(80바이트). 필드 순서와 크기를 바꾸면 안 된다.
private struct SMCMessage {
    var key: UInt32 = 0
    var version: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
    var limits: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
    var size: UInt32 = 0
    var type: UInt32 = 0
    var attributes: UInt8 = 0
    var padding: (UInt8, UInt8, UInt8) = (0, 0, 0)
    var result: UInt8 = 0
    var status: UInt8 = 0
    var command: UInt8 = 0
    var index: UInt32 = 0
    var bytes: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0, 0, 0, 0)
}

private final class SMC {
    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard MemoryLayout<SMCMessage>.stride == 80,
              IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    /// 이 맥에 없는 키나 모르는 형식이면 nil.
    func value(_ key: String) -> Double? {
        var request = SMCMessage()
        request.key = code(key)
        request.command = 9 // 키 정보
        guard let info = call(request) else { return nil }
        request.size = info.size
        request.command = 5 // 값 읽기
        guard let reply = call(request) else { return nil }
        return withUnsafeBytes(of: reply.bytes) { raw in
            switch info.type {
            case code("flt "): return Double(raw.loadUnaligned(as: Float.self))
            case code("ui8 "): return Double(raw[0])
            default: return nil
            }
        }
    }

    private func call(_ request: SMCMessage) -> SMCMessage? {
        var input = request
        var output = SMCMessage()
        var size = MemoryLayout<SMCMessage>.stride
        let result = IOConnectCallStructMethod(connection, 2, &input, size, &output, &size)
        return result == KERN_SUCCESS && output.result == 0 ? output : nil
    }

    private func code(_ key: String) -> UInt32 {
        key.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

// MARK: 칩 센서(모르는 칩용)

@_silgen_name("IOHIDEventSystemClientCreate")
private func HIDClientCreate(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func HIDClientSetMatching(_ client: AnyObject, _ matching: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func HIDClientCopyServices(_ client: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty")
private func HIDServiceCopyProperty(_ service: AnyObject, _ key: CFString) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func HIDServiceCopyEvent(_ service: AnyObject, _ type: Int64, _ options: Int32, _ timestamp: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue")
private func HIDEventGetFloatValue(_ event: AnyObject, _ field: Int32) -> Double

private enum DieSensors {
    static func temperatures() -> [Double] {
        guard let client = HIDClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return [] }
        _ = HIDClientSetMatching(client, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = HIDClientCopyServices(client)?.takeRetainedValue() as? [AnyObject] else { return [] }
        let temperatureEvent: Int64 = 15
        return services.compactMap { service in
            let name = HIDServiceCopyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String
            guard name?.hasPrefix("PMU tdie") == true,
                  let event = HIDServiceCopyEvent(service, temperatureEvent, 0, 0)?.takeRetainedValue() else { return nil }
            return HIDEventGetFloatValue(event, Int32(temperatureEvent << 16))
        }.filter(isPlausible)
    }
}
