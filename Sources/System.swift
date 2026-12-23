import Foundation
import IOKit

/// 관리자 권한 없이 읽는 시스템 값(온도·팬·전력은 Sensors.swift).
enum System {
    // MARK: 상단바와 함께 계속 재는 값

    static func cpuTicks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks // user, system, idle, nice 순서
        return CPUTicks(user: t.0, system: t.1, idle: t.2, nice: t.3)
    }

    static func memory() -> MemoryUsage? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_kernel_page_size)
        let app = UInt64(info.internal_page_count) - min(UInt64(info.purgeable_count), UInt64(info.internal_page_count))
        return MemoryUsage(
            app: app * page,
            wired: UInt64(info.wire_count) * page,
            compressed: UInt64(info.compressor_page_count) * page,
            total: ProcessInfo.processInfo.physicalMemory)
    }

    /// 실제 네트워크 장치(en*)별 누적 바이트. VPN 같은 가상 장치는 두 번 세게 되므로 뺀다.
    static func network() -> [UInt16: NetworkCounter] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0 else { return [:] }
        size += 4096 // 두 호출 사이에 장치가 늘어나는 경우
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &buffer, &size, nil, 0) == 0 else { return [:] }

        var counters: [UInt16: NetworkCounter] = [:]
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                guard header.ifm_msglen > 0 else { return }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                    let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(message.ifm_index), &name) != nil, String(cString: name).hasPrefix("en") {
                        counters[message.ifm_index] = NetworkCounter(
                            received: UInt32(truncatingIfNeeded: message.ifm_data.ifi_ibytes),
                            sent: UInt32(truncatingIfNeeded: message.ifm_data.ifi_obytes))
                    }
                }
                offset += Int(header.ifm_msglen)
            }
        }
        return counters
    }

    // MARK: 메뉴를 열었을 때만 읽는 값

    static func swapUsed() -> UInt64? {
        sysctlValue("vm.swapusage", xsw_usage()).map(\.xsu_used)
    }

    static func memoryPressure() -> String? {
        switch sysctlValue("kern.memorystatus_vm_pressure_level", Int32(0)) {
        case 1: return "정상"
        case 2: return "주의"
        case 4: return "위험"
        default: return nil
        }
    }

    static func uptime() -> TimeInterval? {
        sysctlValue("kern.boottime", timeval()).map { Date().timeIntervalSince1970 - Double($0.tv_sec) }
    }

    static func chipName() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var text = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &text, &size, nil, 0)
        return String(cString: text)
    }

    static func disk() -> (available: Int64, total: Int64)? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        guard let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let available = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else { return nil }
        return (available, Int64(total))
    }

    /// GPU 사용률(0...1).
    static func gpuUsage() -> Double? {
        let stats = registryProperty(service: "IOAccelerator", key: "PerformanceStatistics") as? [String: Any]
        return (stats?["Device Utilization %"] as? NSNumber).map { $0.doubleValue / 100 }
    }

    struct Battery {
        var percent: Int
        var state: String
        var cycles: Int
        var temperature: Double
    }

    /// 배터리가 없는 맥은 nil.
    static func battery() -> Battery? {
        func number(_ key: String) -> NSNumber? {
            registryProperty(service: "AppleSmartBattery", key: key) as? NSNumber
        }
        guard let level = number("CurrentCapacity"), let cycles = number("CycleCount"),
              let temperature = number("Temperature") else { return nil }
        let state: String
        if number("IsCharging")?.boolValue == true {
            state = "충전 중"
        } else if number("ExternalConnected")?.boolValue == true {
            state = "전원 연결됨"
        } else {
            state = "배터리 사용 중"
        }
        return Battery(percent: level.intValue, state: state, cycles: cycles.intValue,
                       temperature: temperature.doubleValue / 100)
    }

    // MARK: 앱별 사용량

    /// top 을 1초 돌려 앱별로 묶는다. 다른 사용자(root) 프로세스까지 보려면 top 이 필요하다.
    static func apps() -> [AppUsage] {
        let top = Process()
        top.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        top.arguments = ["-l", "2", "-s", "1", "-F", "-R", "-stats", "pid,cpu,mem,command"]
        let pipe = Pipe()
        top.standardOutput = pipe
        top.standardError = FileHandle.nullDevice
        guard (try? top.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        top.waitUntilExit()
        let samples = parseTop(String(decoding: data, as: UTF8.self)).filter { $0.pid != top.processIdentifier }
        return groupByApp(samples, cores: ProcessInfo.processInfo.processorCount, name: appName)
    }

    private static func appName(_ sample: ProcessSample) -> String {
        guard let path = executablePath(sample.pid) else { return sample.command }
        if let app = enclosingApp(path) { return app }
        // 시스템 도우미(.xpc)는 그것을 띄운 앱으로 묶는다: Docker 가상 머신 → Docker, 웹 콘텐츠 → Safari.
        if path.contains(".xpc/"), let owner = responsiblePID(sample.pid), owner != sample.pid,
           let ownerPath = executablePath(owner), let app = enclosingApp(ownerPath) {
            return app
        }
        return toolName(path: path, command: sample.command)
    }

    private static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    private static let responsibility: (@convention(c) (Int32) -> Int32)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (Int32) -> Int32).self)
    }()

    private static func responsiblePID(_ pid: Int32) -> Int32? {
        guard let owner = responsibility?(pid), owner > 0 else { return nil }
        return owner
    }

    // MARK: 도우미

    private static let host = mach_host_self()

    private static func sysctlValue<T>(_ name: String, _ initial: T) -> T? {
        var value = initial
        var size = MemoryLayout<T>.size
        let result = withUnsafeMutableBytes(of: &value) { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }
        return result == 0 ? value : nil
    }

    private static func registryProperty(service name: String, key: String) -> Any? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
