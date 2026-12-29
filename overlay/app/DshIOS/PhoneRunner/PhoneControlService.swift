import Foundation
import SwiftUI
import UIKit
import Observation

/// Fish Pocket's own phone-control control plane ("Runner").
///
/// It replaces the old iCTRL glue: no third-party app knowledge is required by the
/// UI, every phase has a concrete next action, and every failed probe is described
/// in a way a person can act on and copy to diagnostics.
@MainActor
@Observable
final class PhoneControlService {
    static let shared = PhoneControlService()

    /// Kept as the compact status consumed by the Explore row and the drawer.
    enum State: Equatable {
        case checking
        case notInstalled
        case stopped
        case running
    }

    enum Phase: Equatable {
        case checking
        case runnerMissing
        case needsSetup(step: Int)
        case needsPairing
        case needsDDI
        case disconnected
        case connected
        case failed(String)
    }

    struct SetupStep: Identifiable, Equatable {
        let id: Int
        let title: String
        let subtitle: String
        let symbol: String
        var done: Bool
        var detail: String
    }

    struct LogEntry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let text: String
        var timeLabel: String {
            Self.formatter.string(from: date)
        }
        private static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            return f
        }()
    }

    var state: State = .checking
    var phase: Phase = .checking
    var status: PhoneRunnerStatus?
    var latency: TimeInterval?
    var steps: [SetupStep] = PhoneControlService.makeSteps()
    var currentStepIndex: Int = 0
    var logs: [LogEntry] = []
    var testResult: String?
    var lastCheckedAt: Date?
    var isBusy = false

    // Capability switches (mirrored into the Runner on connect).
    var allowTap = true
    var allowSwipe = true
    var allowInput = true
    var allowAppLaunch = true
    var allowScreenshot = true

    // Settings → Runner
    var allowRemoteAccess: Bool = UserDefaults.standard.bool(forKey: "phoneRunner.allowRemoteAccess") {
        didSet {
            UserDefaults.standard.set(allowRemoteAccess, forKey: "phoneRunner.allowRemoteAccess")
            if allowRemoteAccess {
                log("远程访问开关已打开：Runner 仍只监听 127.0.0.1，需在 Runner 设置中显式开启局域网")
            }
        }
    }

    var runnerVersion: String { status?.version ?? "—" }
    var deviceLabel: String {
        guard let status else { return UIDevice.current.name }
        let ios = status.iosVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        return "\(UIDevice.current.name) · iOS \(ios) · \(status.architecture ?? "arm64")"
    }

    var isWaitingForUserAction: Bool {
        switch phase {
        case .needsSetup, .needsPairing, .needsDDI, .runnerMissing: true
        default: false
        }
    }

    var progressText: String {
        let done = steps.filter(\.done).count
        return "\(done)/\(steps.count) 步完成"
    }

    var pairingFileURL: URL {
        Self.baseDirectory.appendingPathComponent("pairing.json")
    }

    var diagnosticsFileURL: URL {
        Self.baseDirectory.appendingPathComponent("diagnostics.log")
    }

    private let client = PhoneRunnerClient()
    /// On-device launcher (#18): pairing -> DDI -> testmanagerd Runner launch.
    let launcher = PhoneLauncher.shared
    private static var baseDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FishPocketRunner", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        launcher.onEvent = { [weak self] text in
            Task { @MainActor in self?.syncLauncherState(text) }
        }
        if let saved = UserDefaults.standard.dictionary(forKey: "phoneRunner.capabilities") as? [String: Bool] {
            allowTap = saved["tap"] ?? true
            allowSwipe = saved["swipe"] ?? true
            allowInput = saved["input"] ?? true
            allowAppLaunch = saved["appLaunch"] ?? true
            allowScreenshot = saved["screenshot"] ?? true
        }
    }

    private static func makeSteps() -> [SetupStep] {
        [
            .init(id: 0, title: "设备与系统检测", subtitle: "确认 iPhone 与系统版本支持 Runner", symbol: "iphone.gen3", done: false, detail: "等待检测"),
            .init(id: 1, title: "开发者模式与 UI 自动化", subtitle: "打开开发者模式，允许 Runner 执行 UI 自动化", symbol: "gearshape.2", done: false, detail: "等待确认"),
            .init(id: 2, title: "配对、挂 DDI、拉起 Runner", subtitle: "launcher 本机完成：RemotePairing → DDI → testmanagerd", symbol: "link.badge.plus", done: false, detail: "等待启动 launcher"),
            .init(id: 3, title: "本机回环自检", subtitle: "确认 127.0.0.1:8200 的 Runner 在线", symbol: "waveform.path.ecg", done: false, detail: "等待自检"),
            .init(id: 4, title: "发送一个测试任务", subtitle: "读取当前屏幕并做一次 OCR 识别", symbol: "checkmark.seal", done: false, detail: "等待测试"),
        ]
    }

    // MARK: - Probing

    func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        state = .checking
        phase = .checking
        log("开始检测本机 Runner（127.0.0.1:8200）")
        do {
            let (probe, roundTrip) = try await client.status()
            status = probe
            latency = roundTrip
            lastCheckedAt = Date()
            switchToProbe(probe)
            log("Runner v\(probe.version) 在线，往返 \(Int(roundTrip * 1000)) ms")
        } catch {
            status = nil
            latency = nil
            lastCheckedAt = Date()
            state = hasRunnerEverBeenPaired ? .stopped : .notInstalled
            let pairing = FileManager.default.fileExists(atPath: pairingFileURL.path)
            phase = pairing ? .disconnected : .runnerMissing
            steps[0].done = true
            steps[0].detail = "\(UIDevice.current.name) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
            steps[2].done = pairing
            steps[2].detail = pairing ? "已找到配对文件，等待 Runner 回连" : "尚未导入 pairing.json"
            steps[3].done = false
            steps[3].detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log("Runner 不可达：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }
        persistDiagnostics()
    }

    private func switchToProbe(_ probe: PhoneRunnerStatus) {
        steps[0].done = true
        steps[0].detail = "\(UIDevice.current.name) · iOS \(probe.iosVersion ?? "未知") · \(probe.architecture ?? "arm64")"
        let developer = probe.developerMode ?? false
        steps[1].done = developer
        steps[1].detail = developer ? "开发者模式已开启" : "需要打开开发者模式（系统设置 → 隐私与安全性）"
        let paired = (probe.paired ?? false) || FileManager.default.fileExists(atPath: pairingFileURL.path)
        let ddi = probe.ddiMounted ?? false
        steps[2].done = paired && ddi
        steps[2].detail = ddi ? "DDI 已挂载 · 配对有效" : (paired ? "配对文件已写入，DDI 尚未挂载" : "尚未配对")
        steps[3].done = true
        steps[3].detail = "127.0.0.1:8200 已响应（\(latency.map { "\(Int($0 * 1000)) ms" } ?? "—")）"
        let firstPending = steps.firstIndex(where: { !$0.done })
        currentStepIndex = firstPending ?? steps.count
        if !ddi {
            state = .stopped
            phase = .needsDDI
        } else if let firstPending {
            state = .stopped
            phase = .needsSetup(step: firstPending)
        } else if testResult == nil {
            state = .stopped
            phase = .needsSetup(step: 4)
        } else {
            state = .running
            phase = .connected
        }
    }

    private var hasRunnerEverBeenPaired: Bool {
        FileManager.default.fileExists(atPath: pairingFileURL.path)
            || UserDefaults.standard.bool(forKey: "phoneRunner.installedOnce")
    }

    // MARK: - Setup actions

    func beginSetup() {
        if state == .running { return }
        Task { await refresh() }
    }

    func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
            log("已打开 Fish Pocket 系统设置页")
        }
    }

    func openDeveloperModeInstructions() {
        if let url = URL(string: "App-Prefs:root=Privacy&path=DEVELOPER") ?? URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url) { [weak self] ok in
                Task { @MainActor in
                    if !ok, let fallback = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(fallback)
                    }
                    self?.log("请求打开开发者模式设置（系统可能跳回设置首页）")
                }
            }
        }
    }

    func confirmDeveloperModeFromStatus() {
        let enabled = status?.developerMode ?? false
        steps[1].done = enabled
        steps[1].detail = enabled ? "已检测到开发者模式开启" : "仍未检测到开发者模式；请重启手机后保持解锁并重新检测"
        if enabled, currentStepIndex == 1 { currentStepIndex = 2 }
    }

    func importPairingFile(_ url: URL) {
        do {
            try launcher.importPairingFile(url)
            steps[2].detail = "配对文件已导入，点「启动 launcher」完成配对/DDI/拉起"
            UserDefaults.standard.set(true, forKey: "phoneRunner.installedOnce")
        } catch {
            steps[2].detail = "导入失败：\(error.localizedDescription)"
            log("导入配对文件失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Launcher (#18)

    func startLauncher() {
        log("启动 launcher：配对 → 挂 DDI → 拉起 Runner（需回环 VPN + Wi-Fi）")
        launcher.start()
    }

    func stopLauncher() {
        launcher.stop()
        log("launcher 已停止")
    }

    func downloadDDI() {
        Task { await launcher.downloadDDI() }
    }

    private func syncLauncherState(_ text: String) {
        log("launcher: \(text)")
        steps[2].done = launcher.paired && launcher.ddiMounted
        steps[2].detail = "\(launcher.stage.title) · \(launcher.detail)"
        if launcher.runnerReady {
            steps[3].done = true
            steps[3].detail = "Runner 已拉起，127.0.0.1:8100/8200 已转发"
            state = .running
            phase = .connected
            if currentStepIndex == 2 { currentStepIndex = 3 }
        } else if launcher.stage == .failed {
            phase = .failed(launcher.detail)
        }
        persistDiagnostics()
    }

    func runLoopbackSelfTest() async -> Bool {
        isBusy = true
        defer { isBusy = false }
        log("执行本机回环自检")
        do {
            let (probe, latency) = try await client.status()
            let whoami = try? await client.whoami()
            status = probe
            self.latency = latency
            steps[3].done = true
            let device = (whoami?["device_id"] as? String) ?? probe.deviceID
            steps[3].detail = "回环正常 · \(Int(latency * 1000)) ms · \(device.isEmpty ? "未知设备" : String(device.prefix(8)))…"
            log("回环自检通过：runner=\(probe.version), \(Int(latency * 1000)) ms")
            return true
        } catch {
            steps[3].done = false
            steps[3].detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log("回环自检失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return false
        }
    }

    func sendTestTask() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        log("发送测试任务：读取当前屏幕并识别文字")
        do {
            let shot = try await client.screenshot()
            let text = try await PhoneOCR.recognize(in: shot)
            let size = UIImage(data: shot).map { "\(Int($0.size.width))×\(Int($0.size.height))" } ?? "未知尺寸"
            let firstLine = text.split(separator: "\n").first.map(String.init) ?? "（未识别到文字）"
            testResult = "截图 \(size) · OCR：\(firstLine.prefix(40))"
            steps[4].done = true
            steps[4].detail = testResult ?? ""
            state = .running
            phase = .connected
            log("测试任务成功：\(testResult ?? "")")
        } catch {
            steps[4].done = false
            steps[4].detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log("测试任务失败：\(steps[4].detail)")
        }
    }

    /// Verified action helper used by the onboarding test and diagnostics. It never
    /// treats a successful HTTP call as success until the screen actually changes.
    func performVerifiedTap(x: Double, y: Double) async -> String {
        await launcher.waitForColdStartIfNeeded()
        do {
            _ = try await client.performVerified("tap", params: ["x": x, "y": y])
            log("验证点击成功：screen_changed=true")
            return "点击完成，画面已变化"
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log("验证点击失败：\(message)")
            return message
        }
    }

    func retryCurrentStep() async {
        switch currentStepIndex {
        case 0: await refresh()
        case 1: confirmDeveloperModeFromStatus()
        case 2: await refresh()
        case 3: _ = await runLoopbackSelfTest()
        case 4: await sendTestTask()
        default: await refresh()
        }
    }

    func resetRunnerPairing() {
        launcher.stop()
        launcher.resetPairing()
        try? FileManager.default.removeItem(at: pairingFileURL)
        UserDefaults.standard.removeObject(forKey: "phoneRunner.installedOnce")
        testResult = nil
        steps = Self.makeSteps()
        currentStepIndex = 0
        status = nil
        state = .notInstalled
        phase = .runnerMissing
        log("已移除本机配对文件，Runner 保持已安装状态")
    }

    func capabilityPayload() -> [String: Bool] {
        [
            "tap": allowTap, "swipe": allowSwipe, "input": allowInput,
            "app_launch": allowAppLaunch, "screenshot": allowScreenshot,
        ]
    }

    func persistCapabilities() {
        UserDefaults.standard.set(capabilityPayload(), forKey: "phoneRunner.capabilities")
    }

    // MARK: - Diagnostics

    func log(_ text: String) {
        logs.append(LogEntry(date: Date(), text: text))
        if logs.count > 160 { logs.removeFirst(logs.count - 160) }
    }

    var diagnosticsText: String {
        var lines: [String] = []
        lines.append("Fish Pocket Phone Runner diagnostics")
        lines.append("date: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("app: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
        lines.append("device: \(deviceLabel)")
        lines.append("runner: \(status?.version ?? "not reachable")")
        lines.append("state: \(String(describing: state)) phase: \(String(describing: phase))")
        lines.append("pairing: \(launcher.hasPairingRecord ? "present" : "missing") ddi_files: \(launcher.hasDDIFiles ? "cached" : "missing")")
        lines.append("launcher: stage=\(launcher.stage.rawValue) paired=\(launcher.paired) ddi=\(launcher.ddiMounted) ready=\(launcher.runnerReady) detail=\(launcher.detail)")
        lines.append("remote_access: \(allowRemoteAccess ? "on" : "off") (default loopback only)")
        lines.append("capabilities: \(capabilityPayload())")
        lines.append("steps:")
        for step in steps {
            lines.append("  [\(step.done ? "x" : " ")] \(step.id + 1). \(step.title) — \(step.detail)")
        }
        lines.append("log:")
        lines.append(contentsOf: logs.suffix(80).map { "  \($0.timeLabel) \($0.text)" })
        return lines.joined(separator: "\n")
    }

    func persistDiagnostics() {
        try? diagnosticsText.write(to: diagnosticsFileURL, atomically: true, encoding: .utf8)
    }
}

extension PhoneControlService {
    var stateLabel: String {
        switch state {
        case .checking: return phase.title
        case .notInstalled: return "未安装 Runner"
        case .stopped: return phase.title
        case .running: return phase.title
        }
    }
}
