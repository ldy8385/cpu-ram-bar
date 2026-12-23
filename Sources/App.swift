import AppKit

@main
enum Entry {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // Dock 아이콘 없이 상단바에만
        app.run()
    }
}

/// 상단바 글자. 노치 있는 화면은 상단바 자리가 좁아 한 줄로 쓰면 옆 앱 글자가 밀려나 숨으므로 두 줄로 쌓는다.
/// 폭은 "100%" 기준으로 고정해 값이 바뀌어도 옆 아이콘이 흔들리지 않는다.
/// 색은 직접 칠한다: 시스템에 맡기면(template) 비활성 디스플레이에서 시계·배터리보다 푸르스름하고 어둡게 나온다.
private enum MenuBarText {
    static func image(cpu: String, memory: String, dark: Bool) -> NSImage {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: dark ? NSColor.white : NSColor.black,
        ]
        func width(_ text: String) -> CGFloat { text.size(withAttributes: attributes).width }
        let lineHeight: CGFloat = 11
        let labelWidth = max(width("CPU"), width("RAM"))
        let size = NSSize(width: ceil(labelWidth + 4 + width("100%")), height: lineHeight * 2)

        let image = NSImage(size: size, flipped: true) { _ in
            for (index, line) in [("CPU", cpu), ("RAM", memory)].enumerated() {
                let y = CGFloat(index) * lineHeight - 1
                line.0.draw(at: NSPoint(x: 0, y: y), withAttributes: attributes)
                line.1.draw(at: NSPoint(x: size.width - width(line.1), y: y), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "CPU \(cpu), RAM \(memory)"
        return image
    }
}

/// 메뉴가 열려 있는 동안에도 바로 실행된다. DispatchQueue.main 은 메뉴를 연 동작이 그 큐에서 돌고 있으면
/// 메뉴가 닫힐 때까지 막힌다.
private func onMain(_ work: @escaping @MainActor () -> Void) {
    RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated(work) }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

private struct Row {
    var title: String
    var value: String
    var isHeader = false
}

/// 메뉴의 정보 줄: 왼쪽 이름, 오른쪽 값. 일반 메뉴 항목은 누를 수 있으면 파랗게 선택되고,
/// 누를 수 없으면 글자가 흐려져서 뷰로 만든다.
private final class RowView: NSView {
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        autoresizingMask = .width
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for label in [title, value] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            label.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            value.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            value.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: Row) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: row.isHeader ? .semibold : .regular)
        title.font = font
        value.font = font
        title.textColor = row.isHeader ? .labelColor : .secondaryLabelColor
        title.stringValue = row.title
        value.stringValue = row.value
    }
}

/// 메뉴를 열었을 때만 읽는 값.
private struct Details {
    var swap: UInt64?
    var pressure: String?
    var sensors: Sensors.Reading
    var gpu: Double?
    var battery: System.Battery?
    var disk: (available: Int64, total: Int64)?
    var uptime: TimeInterval?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let interval: TimeInterval = 2
    private static let appRows = 3

    private var statusItem: NSStatusItem!
    private var shown: Shown?
    private var appearanceObservation: NSKeyValueObservation?
    private var timer: Timer?

    // 항상 재는 값
    private var ticks: CPUTicks?
    private var network: [UInt16: NetworkCounter] = [:]
    private var measuredAt = Date.distantPast
    private var cpu: CPUUsage?
    private var memory: MemoryUsage?
    private var rate: NetworkRate?

    // 메뉴가 열려 있는 동안만 재는 값
    private let queue = DispatchQueue(label: "local.cpurambar.details", qos: .userInitiated)
    private let sensors = Sensors()
    private var details: Details?
    private var apps: [AppUsage] = []
    private var menuOpen = false
    private var readingApps = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "CpuRamBar"
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        measure()
        readDetails()
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { _, _ in
            Task { @MainActor [weak self] in self?.render() }
        }
        // 메뉴가 열려 있는 동안에도 돌도록 common 모드에 넣는다.
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in self?.tick() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: 측정

    private func tick() {
        measure()
        guard menuOpen else { return }
        readDetails()
        readApps()
        updateRows()
    }

    private func measure() {
        let now = Date()
        if let new = System.cpuTicks() {
            if let old = ticks { cpu = cpuUsage(from: old, to: new) ?? cpu }
            ticks = new
        }
        memory = System.memory() ?? memory
        let counters = System.network()
        rate = networkRate(from: network, to: counters, seconds: now.timeIntervalSince(measuredAt))
        network = counters
        measuredAt = now

        render()
    }

    // MARK: 상단바 글자

    /// 상단바에 보이는 모습을 정하는 값 전부.
    private struct Shown: Equatable {
        let cpu: String
        let memory: String
        let dark: Bool // 상단바가 어두워 흰 글자를 쓰는지(배경 화면에 따라 바뀜)
    }

    /// 보이는 모습이 그대로면 그림을 바꾸지 않는다: 그림을 바꾸면 밝기가 같아도 effectiveAppearance 알림이 다시 와서
    /// 끝없이 다시 그리게 된다.
    private func render() {
        guard let button = statusItem.button else { return }
        let next = Shown(
            cpu: percentText(cpu?.total), memory: percentText(memory?.fraction),
            dark: button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        guard next != shown else { return }
        shown = next
        button.image = MenuBarText.image(cpu: next.cpu, memory: next.memory, dark: next.dark)
    }

    private func readDetails() {
        let sensors = sensors
        queue.async {
            let details = Details(
                swap: System.swapUsed(), pressure: System.memoryPressure(), sensors: sensors.read(),
                gpu: System.gpuUsage(), battery: System.battery(), disk: System.disk(), uptime: System.uptime())
            onMain { [weak self] in
                self?.details = details
                self?.updateRows()
            }
        }
    }

    private func readApps() {
        guard !readingApps else { return }
        readingApps = true
        DispatchQueue.global(qos: .userInitiated).async {
            let apps = System.apps()
            onMain { [weak self] in
                self?.readingApps = false
                self?.apps = apps
                self?.updateRows()
            }
        }
    }

    // MARK: 메뉴

    private var rowViews: [RowView] = []

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rowViews = []
        for (index, section) in sections().enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for row in section {
                let view = RowView()
                view.show(row)
                rowViews.append(view)
                let item = NSMenuItem()
                item.view = view
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        readDetails()
        readApps()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        apps = [] // 다음에 열 때 옛 목록이 보이지 않게
    }

    /// 열려 있는 메뉴의 글자만 바꾼다. 줄 수가 달라졌으면(센서가 사라짐 등) 다음에 열 때 맞춘다.
    private func updateRows() {
        guard menuOpen else { return }
        let rows = sections().flatMap { $0 }
        guard rows.count == rowViews.count else { return }
        for (view, row) in zip(rowViews, rows) { view.show(row) }
    }

    private func sections() -> [[Row]] {
        let d = details
        let s = d?.sensors
        func value<T>(_ v: T?, _ text: (T) -> String) -> String { v.map(text) ?? "–" }
        func appList(_ order: (AppUsage, AppUsage) -> Bool, _ text: (AppUsage) -> String) -> [Row] {
            let top = apps.sorted(by: order).prefix(Self.appRows).map { Row(title: $0.name, value: text($0)) }
            // 첫 값은 1~2초 걸린다. 메뉴 높이가 바뀌지 않게 줄 수는 미리 잡아 둔다.
            let blank = (top.count..<Self.appRows).map { Row(title: $0 == 0 ? "앱별 측정 중…" : " ", value: "") }
            return top + blank
        }

        var temperature = [
            Row(title: "온도", value: "", isHeader: true),
            Row(title: "CPU", value: value(s?.cpu) { avg in
                temperatureText(avg) + (s?.cpuMax.map { " (최고 \(temperatureText($0)))" } ?? "")
            }),
        ]
        if let gpu = s?.gpu { temperature.append(Row(title: "GPU", value: temperatureText(gpu))) }
        if let ssd = s?.ssd { temperature.append(Row(title: "SSD", value: temperatureText(ssd))) }
        if let battery = d?.battery { temperature.append(Row(title: "배터리", value: temperatureText(battery.temperature))) }
        for (index, rpm) in (s?.fans ?? []).enumerated() {
            temperature.append(Row(title: s!.fans.count > 1 ? "팬 \(index + 1)" : "팬",
                                   value: rpm < 1 ? "멈춤" : "\(Int(rpm).formatted()) rpm"))
        }

        var others = [Row(title: "기타", value: "", isHeader: true)]
        others.append(Row(title: "GPU 사용률", value: value(d?.gpu) { "\(percent($0))%" }))
        if let watts = s?.watts { others.append(Row(title: "소비 전력", value: String(format: "%.1fW", watts))) }
        if let battery = d?.battery {
            others.append(Row(title: "배터리", value: "\(battery.percent)% · \(battery.state)"))
            others.append(Row(title: "배터리 충전 횟수", value: "\(battery.cycles)회"))
        }
        others.append(Row(title: "디스크 남은 공간", value: value(d?.disk) { "\(diskText($0.available)) / \(diskText($0.total))" }))
        others.append(Row(title: "네트워크", value: value(rate) { "↓ \(rateText($0.received))  ↑ \(rateText($0.sent))" }))
        others.append(Row(title: "켜진 시간", value: value(d?.uptime, uptimeText)))

        return [
            [
                Row(title: "CPU", value: value(cpu) { "\(percent($0.total))%" }, isHeader: true),
                Row(title: "사용자 / 시스템", value: value(cpu) { "\(percent($0.user))% / \(percent($0.system))%" }),
            ] + appList({ $0.cpu > $1.cpu }) { String(format: "%.1f%%", $0.cpu * 100) },
            [
                Row(title: "메모리", value: value(memory) { "\(percent($0.fraction))%" }, isHeader: true),
                Row(title: "사용 중", value: value(memory) { "\(memoryText($0.used)) / \(memoryText($0.total))" }),
                Row(title: "압력", value: value(d?.pressure) { $0 }),
                Row(title: "스왑", value: value(d?.swap, memoryText)),
            ] + appList({ $0.memory > $1.memory }) { memoryText($0.memory) },
            temperature,
            others,
        ]
    }
}
