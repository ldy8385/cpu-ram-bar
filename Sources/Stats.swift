import Foundation

// 값 계산과 글자 만들기만 모은 파일(시스템 호출 없음). Tests/main.swift 가 검사한다.

// MARK: CPU

/// 켜진 뒤로 쌓인 CPU 시간. 커널 값이 32비트라 넘치면 0부터 다시 센다.
struct CPUTicks: Equatable {
    var user: UInt32
    var system: UInt32
    var idle: UInt32
    var nice: UInt32
}

/// 전체 코어를 100% 로 본 사용률(0...1).
struct CPUUsage: Equatable {
    var user: Double
    var system: Double
    var total: Double { user + system }
}

func cpuUsage(from old: CPUTicks, to new: CPUTicks) -> CPUUsage? {
    let user = Double(new.user &- old.user) + Double(new.nice &- old.nice)
    let system = Double(new.system &- old.system)
    let all = user + system + Double(new.idle &- old.idle)
    guard all > 0 else { return nil }
    return CPUUsage(user: user / all, system: system / all)
}

// MARK: 메모리

struct MemoryUsage: Equatable {
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64
    var total: UInt64

    /// 활성 상태 보기의 "사용된 메모리"와 같은 계산: 앱 + 고정 + 압축됨. 파일 캐시는 빼고 센다.
    var used: UInt64 { app + wired + compressed }
    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
}

// MARK: 네트워크

/// 장치 하나의 누적 바이트. macOS 는 일반 앱에 아래 32비트만 주므로(4GB 마다 0부터 다시) 32비트로 다룬다.
struct NetworkCounter: Equatable {
    var received: UInt32
    var sent: UInt32
}

struct NetworkRate: Equatable {
    var received: Double // 초당 바이트
    var sent: Double
}

/// 두 번 모두 있던 장치만 센다(중간에 꽂거나 뺀 장치 때문에 값이 튀지 않게).
func networkRate(from old: [UInt16: NetworkCounter], to new: [UInt16: NetworkCounter], seconds: Double) -> NetworkRate? {
    guard seconds > 0, !old.isEmpty else { return nil }
    var rate = NetworkRate(received: 0, sent: 0)
    for (device, now) in new {
        guard let before = old[device] else { continue }
        rate.received += Double(now.received &- before.received) / seconds
        rate.sent += Double(now.sent &- before.sent) / seconds
    }
    return rate
}

// MARK: 글자

func percent(_ fraction: Double) -> Int {
    Int((min(max(fraction, 0), 1) * 100).rounded())
}

func percentText(_ fraction: Double?) -> String {
    fraction.map { "\(percent($0))%" } ?? "–"
}

/// 메모리 크기(1GB = 1024MB).
func memoryText(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    return mb >= 1000 ? String(format: "%.1fGB", mb / 1024) : String(format: "%.0fMB", mb)
}

/// 디스크 크기(1GB = 1000MB, Finder 와 같음).
func diskText(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1e9
    return gb >= 1000 ? String(format: "%.2fTB", gb / 1000) : String(format: "%.0fGB", gb)
}

func rateText(_ bytesPerSecond: Double) -> String {
    let kb = bytesPerSecond / 1000
    return kb >= 1000 ? String(format: "%.1fMB/s", kb / 1000) : String(format: "%.0fKB/s", kb)
}

func uptimeText(_ seconds: TimeInterval) -> String {
    let minutes = Int(seconds) / 60
    let (d, h, m) = (minutes / 1440, minutes / 60 % 24, minutes % 60)
    if d > 0 { return "\(d)일 \(h)시간" }
    if h > 0 { return "\(h)시간 \(m)분" }
    return "\(m)분"
}

func temperatureText(_ celsius: Double) -> String {
    "\(Int(celsius.rounded()))°C"
}

// MARK: 앱별 사용량 (top 출력)

struct ProcessSample: Equatable {
    var pid: Int32
    var cpu: Double // 코어 하나 = 100
    var memory: UInt64
    var command: String
}

/// `top -l 2 -stats pid,cpu,mem,command` 출력에서 마지막 표만 읽는다(첫 표의 CPU 값은 쓸 수 없음).
func parseTop(_ output: String) -> [ProcessSample] {
    let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
    guard let header = lines.lastIndex(where: { $0.hasPrefix("PID") }) else { return [] }
    return lines[(header + 1)...].compactMap { line in
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = Int32(f[0].prefix(while: \.isNumber)), let cpu = Double(f[1]),
              let memory = parseTopSize(f[2]) else { return nil }
        return ProcessSample(pid: pid, cpu: cpu, memory: memory,
                             command: f[3].trimmingCharacters(in: .whitespaces))
    }
}

/// "1066M-", "6048K+", "0B" 같은 top 의 크기 표기.
func parseTopSize(_ text: Substring) -> UInt64? {
    let digits = text.prefix(while: \.isNumber)
    guard let n = UInt64(digits) else { return nil }
    switch text.dropFirst(digits.count).first {
    case "K": return n << 10
    case "M": return n << 20
    case "G": return n << 30
    default: return n
    }
}

/// 실행 파일 경로에서 가장 바깥 앱 이름. 앱 안의 도우미 프로세스를 본 앱으로 묶는 데 쓴다.
func enclosingApp(_ path: String) -> String? {
    path.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
}

/// 앱이 아닌 명령의 이름. top 은 16자에서 자르므로 파일 이름으로 되살리고,
/// 파일 이름이 버전 번호면(…/claude/versions/2.1.356) 그 위 폴더 이름을 쓴다.
func toolName(path: String, command: String) -> String {
    let parts = path.split(separator: "/").map(String.init)
    guard let file = parts.last, file.hasPrefix(command) else { return command }
    guard file.allSatisfy({ $0.isNumber || $0 == "." }) else { return file }
    return parts.dropLast().last { $0 != "versions" } ?? file
}

struct AppUsage: Equatable {
    var name: String
    var cpu: Double // 전체 코어 = 1
    var memory: UInt64
}

func groupByApp(_ samples: [ProcessSample], cores: Int, name: (ProcessSample) -> String) -> [AppUsage] {
    var groups: [String: AppUsage] = [:]
    for s in samples {
        let key = name(s)
        var g = groups[key] ?? AppUsage(name: key, cpu: 0, memory: 0)
        g.cpu += s.cpu / 100 / Double(max(cores, 1))
        g.memory += s.memory
        groups[key] = g
    }
    return Array(groups.values)
}
