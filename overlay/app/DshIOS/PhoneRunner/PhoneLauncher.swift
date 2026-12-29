import Foundation
import Observation
import UIKit

/// On-device launcher state machine (需求 #18): 配对 → 挂 DDI → 拉起 Runner → 就绪。
///
/// The protocol work (RemotePairing tunnel, RSD, image mounter, testmanagerd)
/// lives in the Rust static lib (`launcher/`, MIT `idevice`); this type owns
/// persistence (pairing records, DDI cache), the wizard-facing state, health
/// checks / keep-alive policy, and the cold-start first-tap wait.
/// 真机链路未验证：iOS 27 + 免费开发签名需实测，失败原因如实上报不假装可用。
@MainActor
@Observable
final class PhoneLauncher {
    static let shared = PhoneLauncher()

    enum Stage: String, Equatable {
        case idle, pairing, tunnel, ddi, launching, ready, reconnecting, failed, stopped
        var title: String {
            switch self {
            case .idle: "未启动"
            case .pairing: "配对中"
            case .tunnel: "建立隧道"
            case .ddi: "挂载 DDI"
            case .launching: "拉起 Runner"
            case .ready: "已就绪"
            case .reconnecting: "保活重连中"
            case .failed: "失败"
            case .stopped: "已停止"
            }
        }
    }

    private(set) var stage: Stage = .idle
    private(set) var detail: String = "尚未启动 launcher"
    private(set) var paired = false
    private(set) var ddiMounted = false
    private(set) var runnerReady = false
    private(set) var readyAt: Date?
    private(set) var ddiDownloadProgress: Double?
    var onEvent: ((String) -> Void)?

    /// Runner bundle id after signing (user-editable in settings; WDA default).
    var runnerBundleId: String {
        get { UserDefaults.standard.string(forKey: "phoneRunner.bundleId") ?? "com.facebook.WebDriverAgentRunner.xctrunner" }
        set { UserDefaults.standard.set(newValue, forKey: "phoneRunner.bundleId") }
    }
    /// Loopback host/port of the remotepairing service (LocalDevVPN route).
    var loopbackHost: String {
        get { UserDefaults.standard.string(forKey: "phoneRunner.loopbackHost") ?? "10.7.0.1" }
        set { UserDefaults.standard.set(newValue, forKey: "phoneRunner.loopbackHost") }
    }
    var pairingPort: Int {
        get { UserDefaults.standard.integer(forKey: "phoneRunner.pairingPort").nonZero ?? 49152 }
        set { UserDefaults.standard.set(newValue, forKey: "phoneRunner.pairingPort") }
    }

    static var baseDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FishPocketRunner", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    var rpPairingURL: URL { Self.baseDirectory.appendingPathComponent("rp-pairing.plist") }
    var lockdownPairingURL: URL { Self.baseDirectory.appendingPathComponent("lockdown-pairing.plist") }
    var ddiDirectory: URL { Self.baseDirectory.appendingPathComponent("DDI", isDirectory: true) }
    var hasPairingRecord: Bool { FileManager.default.fileExists(atPath: rpPairingURL.path) }
    var hasDDIFiles: Bool {
        ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"].allSatisfy {
            FileManager.default.fileExists(atPath: ddiDirectory.appendingPathComponent($0).path)
        }
    }

    private var healthTask: Task<Void, Never>?

    private init() {}

    // MARK: - Pairing persistence

    /// Import a pairing file: RemotePairing (rp-pairing.plist) or lockdown
    /// (.mobiledevicepairing / pairing.plist from SideStore/iLoader).
    func importPairingFile(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let text = String(data: data, encoding: .utf8) ?? ""
        let isLockdown = text.contains("HostPrivateKey") || text.contains("DeviceCertificate")
        let dest = isLockdown ? lockdownPairingURL : rpPairingURL
        try data.write(to: dest, options: .atomic)
        // Pairing records are host credentials: keep out of backups.
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var mutableDest = dest; try? mutableDest.setResourceValues(values)
        onEvent?(isLockdown ? "已导入 lockdown 配对文件" : "已导入 RemotePairing 配对记录")
    }

    func resetPairing() {
        try? FileManager.default.removeItem(at: rpPairingURL)
        try? FileManager.default.removeItem(at: lockdownPairingURL)
        paired = false
        onEvent?("配对记录已重置，下次启动将重新配对（设备上点信任）")
    }

    // MARK: - DDI download / cache

    /// Personalized DDI from the public doronz88/DeveloperDiskImage mirror
    /// (same source StikDebug/iCTRL companion use). Cached; ~100MB once.
    func downloadDDI() async {
        let base = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized"
        let files = ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"]
        try? FileManager.default.createDirectory(at: ddiDirectory, withIntermediateDirectories: true)
        for (index, name) in files.enumerated() {
            let dest = ddiDirectory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: dest.path) { continue }
            guard let url = URL(string: "\(base)/\(name)") else { continue }
            ddiDownloadProgress = Double(index) / Double(files.count)
            onEvent?("下载 DDI \(name)…")
            do {
                let (tmp, response) = try await URLSession.shared.download(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    onEvent?("DDI \(name) 下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)），可稍后重试")
                    ddiDownloadProgress = nil; return
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
            } catch {
                onEvent?("DDI \(name) 下载失败：\(error.localizedDescription)")
                ddiDownloadProgress = nil; return
            }
        }
        ddiDownloadProgress = nil
        onEvent?("DDI 已缓存（iOS 大版本升级后请删除重下；重启后需重新挂载）")
    }

    func clearDDICache() {
        try? FileManager.default.removeItem(at: ddiDirectory)
        ddiMounted = false
    }

    // MARK: - Start / stop / keep-alive

    func start() {
        var config: [String: Any] = [
            "host": loopbackHost,
            "pairing_port": pairingPort,
            "hostname": "PocketFishLab",
            "rp_pairing_path": rpPairingURL.path,
            "runner_bundle_id": runnerBundleId,
            "forward_ports": [8100, 8200],
            "keep_alive": true,
            "unique_chip_id": 0,
        ]
        if FileManager.default.fileExists(atPath: lockdownPairingURL.path) {
            config["lockdown_pairing_path"] = lockdownPairingURL.path
        }
        if hasDDIFiles {
            config["ddi_image_path"] = ddiDirectory.appendingPathComponent("Image.dmg").path
            config["ddi_trustcache_path"] = ddiDirectory.appendingPathComponent("Image.dmg.trustcache").path
            config["ddi_build_manifest_path"] = ddiDirectory.appendingPathComponent("BuildManifest.plist").path
        }
        guard let data = try? JSONSerialization.data(withJSONObject: config),
              let json = String(data: data, encoding: .utf8) else {
            stage = .failed; detail = "launcher 配置生成失败"; return
        }
        stage = .pairing
        detail = "启动 launcher（配对 → DDI → Runner）"
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let rc = pf_launcher_start(json, { cString, ctx in
            guard let cString, let ctx else { return }
            let text = String(cString: cString)
            let launcher = Unmanaged<PhoneLauncher>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in launcher.apply(statusJSON: text) }
        }, ctx)
        if rc != 0 {
            stage = .failed; detail = "launcher 启动被拒绝（配置无效）"; return
        }
        startHealthChecks()
    }

    func stop() {
        pf_launcher_stop()
        healthTask?.cancel(); healthTask = nil
        stage = .stopped; runnerReady = false
    }

    private func apply(statusJSON: String) {
        guard let data = statusJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let raw = obj["stage"] as? String, let parsed = Stage(rawValue: raw) { stage = parsed }
        if let text = obj["detail"] as? String { detail = text; onEvent?(text) }
        paired = obj["paired"] as? Bool ?? paired
        ddiMounted = obj["ddi_mounted"] as? Bool ?? ddiMounted
        let ready = obj["runner_ready"] as? Bool ?? false
        if ready && !runnerReady { readyAt = Date() }
        runnerReady = ready
    }

    /// Health check: poll WDA /status on the forwarded port; the Rust
    /// supervisor already reconnects on session end, this only surfaces state.
    private func startHealthChecks() {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, self.stage == .ready else { continue }
                var req = URLRequest(url: URL(string: "http://127.0.0.1:8100/status")!)
                req.timeoutInterval = 3
                if let (_, response) = try? await URLSession.shared.data(for: req),
                   (response as? HTTPURLResponse)?.statusCode == 200 {
                    self.runnerReady = true
                } else {
                    self.runnerReady = false
                    self.onEvent?("Runner 健康检查失败，等待保活重连")
                }
            }
        }
    }

    /// Cold-start first-tap guard (Poki 实测：冷启动约 2.8 秒内点击可能无效).
    func waitForColdStartIfNeeded() async {
        guard let readyAt else { return }
        let elapsed = Date().timeIntervalSince(readyAt)
        if elapsed < 2.8 {
            try? await Task.sleep(for: .seconds(2.8 - elapsed))
        }
    }
}

private extension Int {
    var nonZero: Int? { self == 0 ? nil : self }
}
