import Foundation
import Observation
import UIKit

/// Manages the optional iSH-ARM64 (Alpine 3.21 aarch64) Linux sandbox.
/// Native tools remain the fast path; the Linux environment is opt-in and
/// exposed to the engine over a loopback-only HTTP control endpoint.
@MainActor
@Observable
final class LinuxSandboxStore {
    static let shared = LinuxSandboxStore()
    static let controlPort: UInt16 = 8135
    static let changeNotification = Notification.Name("dsh.linuxSandbox.changed")

    enum Phase: Equatable {
        case disabled
        case preparing(progress: Double, message: String)
        case ready
        case needsRepair(String)
        case unavailable(String)

        var isReady: Bool { if case .ready = self { return true }; return false }
    }

    enum Preference: String, CaseIterable, Identifiable {
        case auto, native, linux
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "智能路由"
            case .native: "原生"
            case .linux: "Linux"
            }
        }
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
        var line: String { "\(date.formatted(date: .omitted, time: .standard))  \(message)" }
    }

    struct ExecResult {
        let stdout: String
        let stderr: String
        let exitCode: Int32
    }

    private(set) var phase: Phase = .disabled
    private(set) var preference: Preference
    private(set) var logs: [LogEntry] = []
    private(set) var rootfsVersion = "Alpine 3.21 · aarch64 · iSH-ARM64 2.0"
    private(set) var diskUsage: Int64 = 0
    private(set) var isServerRunning = false
    private(set) var lastError: String?

    private let defaults = UserDefaults.standard
    private let preferenceKey = "linuxSandbox.preference"
    private let enabledKey = "linuxSandbox.enabled"
    private var server: LinuxSandboxControlServer?
    private var didRestore = false

    private init() {
        preference = Preference(rawValue: UserDefaults.standard.string(forKey: "linuxSandbox.preference") ?? "") ?? .auto
        Task { await restoreIfNeeded() }
    }

    var rootfsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LinuxSandbox/rootfs", isDirectory: true)
    }

    var backupDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LinuxSandbox/backups", isDirectory: true)
    }

    var stateLabel: String {
        switch phase {
        case .disabled: "未启用"
        case .preparing(let progress, _): "准备中 \(Int(progress * 100))%"
        case .ready: "已就绪"
        case .needsRepair: "需修复"
        case .unavailable: "不可用"
        }
    }

    var preferenceLabel: String { preference.title }

    func log(_ message: String) {
        logs.append(LogEntry(message: message))
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }

    func setPreference(_ newValue: Preference) {
        preference = newValue
        defaults.set(newValue.rawValue, forKey: preferenceKey)
        log("环境偏好切换为 \(newValue.title)")
        NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    }

    private func restoreIfNeeded() async {
        guard !didRestore else { return }
        didRestore = true
        refreshDiskUsage()
        guard defaults.bool(forKey: enabledKey) else { return }
        await enableSandbox()
    }

    func refresh() async {
        refreshDiskUsage()
        if phase.isReady { return }
        if case .preparing = phase { return }
        if FileManager.default.fileExists(atPath: rootfsDirectory.appendingPathComponent("meta.db").path) {
            guard FPLinuxISHIsAvailable() != 0 else {
                phase = .unavailable("当前构建未链接 iSH-ARM64 运行时")
                return
            }
            phase = .needsRepair("沙箱尚未启动")
        } else {
            phase = .disabled
        }
    }

    private func refreshDiskUsage() {
        diskUsage = Self.directorySize(rootfsDirectory)
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileAllocatedSizeKey, .fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }

    func formattedDiskUsage() -> String {
        ByteCountFormatter.string(fromByteCount: diskUsage, countStyle: .file)
    }
}

extension LinuxSandboxStore {
    func enableSandbox() async {
        guard !phase.isReady else { return }
        defaults.set(true, forKey: enabledKey)
        phase = .preparing(progress: 0.05, message: "检查运行时")
        log("开始启用 Linux 沙箱")
        guard FPLinuxISHIsAvailable() != 0 else {
            let reason = "当前构建未链接 iSH-ARM64 运行时"
            lastError = reason
            phase = .unavailable(reason)
            log("启用失败：\(reason)")
            return
        }
        phase = .preparing(progress: 0.15, message: "准备 rootfs")
        do {
            try await ensureRootfs()
        } catch {
            lastError = error.localizedDescription
            phase = .needsRepair(error.localizedDescription)
            log("rootfs 准备失败：\(error.localizedDescription)")
            return
        }
        phase = .preparing(progress: 0.7, message: "启动 iSH 内核")
        let rootfs = rootfsDirectory
        let bootResult: NSError? = await Task.detached {
            var error: NSError?
            let code = FPLinuxISHBoot(rootfs.appendingPathComponent("data").path, &error)
            return code == 0 ? nil : (error ?? NSError(domain: "LinuxSandbox", code: 1))
        }.value
        if let bootResult {
            lastError = bootResult.localizedDescription
            phase = .needsRepair(bootResult.localizedDescription)
            log("iSH 启动失败：\(bootResult.localizedDescription)")
            return
        }
        bindMountWorkspace()
        refreshDiskUsage()
        phase = .ready
        lastError = nil
        log("Linux 沙箱已就绪（\(rootfsVersion)）")
        startControlServer()
        await postPreference()
    }


    /// The engine home is the same path on both sides: /home/dsh in the guest
    /// is the engine's home on disk, so agent scripts see one filesystem.
    /// DNS: guest /etc/resolv.conf points at a host file we keep current.
    private func bindMountWorkspace() {
        let fm = FileManager.default
        let home = EnginePaths.real(EnginePaths.home)
        try? fm.createDirectory(at: home, withIntermediateDirectories: true)
        let homeErr = FPLinuxISHBindMount("/home/dsh", home.path, false)
        log(homeErr == 0 ? "已挂载工作区 /home/dsh" : "工作区挂载失败（\(homeErr)），Linux 里将看不到引擎文件")

        let dnsFile = rootfsDirectory.deletingLastPathComponent().appendingPathComponent("resolv.conf")
        let dns = "nameserver 223.5.5.5\nnameserver 8.8.8.8\n"
        try? dns.write(to: dnsFile, atomically: true, encoding: .utf8)
        let dnsErr = FPLinuxISHBindMount("/etc/resolv.conf", dnsFile.path, false)
        if dnsErr != 0 { log("DNS 挂载失败（\(dnsErr)），apk 等联网命令可能无法解析域名") }
    }

    private func ensureRootfs() async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootfsDirectory.appendingPathComponent("meta.db").path),
           fm.fileExists(atPath: rootfsDirectory.appendingPathComponent("data").path) { return }
        guard let bundled = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw NSError(domain: "LinuxSandbox", code: 2, userInfo: [NSLocalizedDescriptionKey: "安装包缺少 alpine-rootfs.zip 资源"])
        }
        phase = .preparing(progress: 0.35, message: "解压 Alpine rootfs")
        let target = rootfsDirectory
        let archive = bundled
        try await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            try? manager.removeItem(at: target)
            try manager.createDirectory(at: target, withIntermediateDirectories: true)
            try SimpleZip.extractStored(archive: archive, to: target)
        }.value
        phase = .preparing(progress: 0.6, message: "校验 rootfs")
        guard fm.fileExists(atPath: rootfsDirectory.appendingPathComponent("meta.db").path) else {
            throw NSError(domain: "LinuxSandbox", code: 3, userInfo: [NSLocalizedDescriptionKey: "rootfs 解压后缺少 meta.db"])
        }
    }

    func resetSandbox() async {
        stopControlServer()
        FPLinuxISHShutdown()
        let fm = FileManager.default
        try? fm.removeItem(at: rootfsDirectory)
        defaults.set(false, forKey: enabledKey)
        phase = .disabled
        diskUsage = 0
        lastError = nil
        log("已重置 Linux 沙箱")
    }

    func repair() async {
        log("开始修复 Linux 沙箱")
        await resetSandbox()
        await enableSandbox()
    }

    @discardableResult
    func backupRootfs() -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootfsDirectory.path) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = backupDirectory.appendingPathComponent("rootfs-\(formatter.string(from: Date()))")
        do {
            try fm.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
            try? fm.removeItem(at: url)
            try fm.copyItem(at: rootfsDirectory, to: url)
            log("已备份 rootfs 到 \(url.lastPathComponent)")
            return url
        } catch {
            log("备份失败：\(error.localizedDescription)")
            return nil
        }
    }

    func exec(command: String, cwd: String, env: [String: String], timeout: TimeInterval) async -> ExecResult {
        guard phase.isReady else {
            return ExecResult(stdout: "", stderr: "Linux sandbox not ready: \(stateLabel)", exitCode: 127)
        }
        let cwdValue = cwd
        let envValue = env
        return await Task.detached {
            let result = FPLinuxISHExec(command, cwdValue, envValue, timeout)
            let stdout = result["stdout"] as? String ?? ""
            let stderr = result["stderr"] as? String ?? ""
            let code = (result["exitCode"] as? NSNumber)?.int32Value ?? 127
            return ExecResult(stdout: stdout, stderr: stderr, exitCode: code)
        }.value
    }

    private func startControlServer() {
        guard server == nil else { isServerRunning = true; return }
        let control = LinuxSandboxControlServer(store: self)
        do {
            try control.start()
            server = control
            isServerRunning = true
            log("本机控制端口 127.0.0.1:\(Self.controlPort) 已启动")
        } catch {
            log("控制端口启动失败：\(error.localizedDescription)")
        }
    }

    private func stopControlServer() {
        server?.stop()
        server = nil
        isServerRunning = false
    }

    func postPreference() async {
        NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    }

    var controlStatusJSON: [String: Any] {
        [
            "phase": stateLabel,
            "ready": phase.isReady,
            "preference": preference.rawValue,
            "version": rootfsVersion,
            "diskUsage": diskUsage,
            "endpoint": "127.0.0.1:\(Self.controlPort)"
        ]
    }
}

extension LinuxSandboxStore.Preference {
    var displayName: String { title }
}

extension LinuxSandboxStore {
    var isBusy: Bool {
        if case .preparing = phase { return true }
        return false
    }

    var shortStateLabel: String {
        switch phase {
        case .disabled: "未启用"
        case .preparing: "准备中"
        case .ready: "已就绪"
        case .needsRepair: "需修复"
        case .unavailable: "不可用"
        }
    }

    var diagnosticsText: String {
        var lines: [String] = []
        lines.append("Fish Pocket Linux Sandbox")
        lines.append("state=\(stateLabel) preference=\(preference.rawValue) running=\(isServerRunning)")
        lines.append("version=\(rootfsVersion) disk=\(formattedDiskUsage()) endpoint=127.0.0.1:\(Self.controlPort)")
        if let lastError { lines.append("lastError=\(lastError)") }
        lines.append("--- logs ---")
        lines.append(contentsOf: logs.suffix(80).map(\.line))
        return lines.joined(separator: "\n")
    }
}
