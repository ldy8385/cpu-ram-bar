import Foundation

// Sources/Stats.swift 와 함께 컴파일해서 돌리는 간단한 검사. ./build.sh test

var failures = 0
var count = 0
func check<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    count += 1
    if actual != expected {
        failures += 1
        print("✗ \(label): 기대 \(expected), 실제 \(actual)")
    }
}

// CPU
let t0 = CPUTicks(user: 100, system: 50, idle: 1000, nice: 0)
check(cpuUsage(from: t0, to: CPUTicks(user: 110, system: 60, idle: 1070, nice: 10)),
      CPUUsage(user: 0.2, system: 0.1), "nice 는 사용자 몫에 더한다")
check(cpuUsage(from: t0, to: t0), nil, "시간이 안 흘렀으면 값 없음")
check(cpuUsage(from: CPUTicks(user: .max - 4, system: 0, idle: 0, nice: 0),
               to: CPUTicks(user: 5, system: 0, idle: 10, nice: 0)),
      CPUUsage(user: 0.5, system: 0), "32비트 넘침")

// 메모리
let mem = MemoryUsage(app: 6 << 30, wired: 3 << 30, compressed: 3 << 30, total: 24 << 30)
check(mem.used, 12 << 30, "사용 = 앱 + 고정 + 압축됨")
check(percent(mem.fraction), 50, "메모리 사용률")

// 네트워크
check(networkRate(from: [1: NetworkCounter(received: 1000, sent: 0)],
                  to: [1: NetworkCounter(received: 5000, sent: 200)], seconds: 2),
      NetworkRate(received: 2000, sent: 100), "초당 바이트")
check(networkRate(from: [1: NetworkCounter(received: .max - 99, sent: 0)],
                  to: [1: NetworkCounter(received: 100, sent: 0)], seconds: 1),
      NetworkRate(received: 200, sent: 0), "4GB 에서 0 으로 돌아가도 이어서 센다")
check(networkRate(from: [1: NetworkCounter(received: 10, sent: 10)],
                  to: [1: NetworkCounter(received: 10, sent: 10), 2: NetworkCounter(received: 900, sent: 900)], seconds: 1),
      NetworkRate(received: 0, sent: 0), "새로 꽂은 장치는 다음부터")
check(networkRate(from: [:], to: [1: NetworkCounter(received: 10, sent: 10)], seconds: 1), nil, "첫 값 전")

// 상단바 글자
check(percentText(0.234), "23%", "반올림")
check(percentText(0.996), "100%", "올림해서 100")
check(percentText(1.2), "100%", "100 을 넘지 않는다")
check(percentText(nil), "–", "첫 값 전")

// 단위
check(memoryText(512 << 20), "512MB", "메모리 MB")
check(memoryText(1010 << 20), "1.0GB", "1000MB 부터 GB")
check(memoryText(4890 << 20), "4.8GB", "메모리 GB")
check(diskText(494_384_795_648), "494GB", "디스크 GB")
check(diskText(1_995_000_000_000), "2.00TB", "디스크 TB")
check(rateText(0), "0KB/s", "네트워크 0")
check(rateText(12_400), "12KB/s", "네트워크 KB")
check(rateText(3_450_000), "3.5MB/s", "네트워크 MB")
check(uptimeText(59), "0분", "1분 미만")
check(uptimeText(3 * 3600 + 20 * 60), "3시간 20분", "시간")
check(uptimeText(9 * 86400 + 20 * 60), "9일 0시간", "일")
check(temperatureText(82.6), "83°C", "온도 반올림")

// top
let top = """
Processes: 794 total
PID    %CPU MEM    COMMAND
1      99.0 10M    first table
Processes: 794 total
PID    %CPU MEM    COMMAND
405    45.6 1066M- WindowServer
99390  0.0  34M    Code Helper (Plu
84561  6.3  6048K+ top
7      0.0  0B     zero
"""
let samples = parseTop(top)
check(samples.map(\.pid), [405, 99390, 84561, 7], "마지막 표만 읽는다")
check(samples.first, ProcessSample(pid: 405, cpu: 45.6, memory: 1066 << 20, command: "WindowServer"), "첫 줄")
check(samples[1].command, "Code Helper (Plu", "이름 속 공백")
check(samples[2].memory, 6048 << 10, "K 단위")
check(samples[3].memory, 0, "B 단위")
check(parseTop("엉뚱한 출력"), [], "표가 없으면 빈 목록")
check(parseTopSize("2G"), 2 << 30, "G 단위")

check(enclosingApp("/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"),
      "Visual Studio Code", "바깥 앱 이름")
check(enclosingApp("/usr/libexec/trustd"), nil, "앱이 아닌 것")

check(toolName(path: "/Users/me/.local/share/claude/versions/2.1.356", command: "2.1.356"), "claude", "버전 번호 이름")
check(toolName(path: "/usr/libexec/PerfPowerServicesExtended", command: "PerfPowerService"),
      "PerfPowerServicesExtended", "잘린 이름 되살리기")
check(toolName(path: "/bin/zsh", command: "-zsh"), "-zsh", "파일 이름과 다르면 그대로")

let grouped = groupByApp([
    ProcessSample(pid: 1, cpu: 50, memory: 10, command: "a"),
    ProcessSample(pid: 2, cpu: 150, memory: 30, command: "a"),
    ProcessSample(pid: 3, cpu: 10, memory: 5, command: "b"),
], cores: 10, name: \.command).sorted { $0.cpu > $1.cpu }
check(grouped, [AppUsage(name: "a", cpu: 0.2, memory: 40), AppUsage(name: "b", cpu: 0.01, memory: 5)],
      "앱별 합계, 전체 코어 기준")

print(failures == 0 ? "검사 \(count)건 통과" : "\(count)건 중 \(failures)건 실패")
exit(failures == 0 ? 0 : 1)
