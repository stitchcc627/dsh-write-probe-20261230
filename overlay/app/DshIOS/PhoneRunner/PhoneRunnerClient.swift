import Foundation
import UIKit
import Vision
import CoreGraphics

/// Result of a self-hosted Fish Pocket Runner probe on the loopback interface.
/// The Runner speaks a small JSON protocol on 127.0.0.1:8200 (never on the LAN by default).
struct PhoneRunnerStatus: Codable, Equatable, Sendable {
    var runnerRunning: Bool
    var version: String
    var deviceID: String
    var iosVersion: String?
    var architecture: String?
    var developerMode: Bool?
    var uiAutomation: Bool?
    var ddiMounted: Bool?
    var paired: Bool?
    var screenLocked: Bool?
    var screenWidth: Int?
    var screenHeight: Int?
    var capabilities: [String]?

    enum CodingKeys: String, CodingKey {
        case runnerRunning = "runner_running"
        case version
        case deviceID = "device_id"
        case iosVersion = "ios_version"
        case architecture
        case developerMode = "developer_mode"
        case uiAutomation = "ui_automation"
        case ddiMounted = "ddi_mounted"
        case paired
        case screenLocked = "screen_locked"
        case screenWidth = "screen_width"
        case screenHeight = "screen_height"
        case capabilities
    }
}

struct PhoneRunnerRawResponse: Sendable {
    var statusCode: Int
    var data: Data
    var latency: TimeInterval
}

enum PhoneRunnerError: LocalizedError {
    case notReachable(String)
    case rejected(String)
    case noScreenChange(attempts: Int)
    case badPayload(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .notReachable(let detail): "本机 Runner 无响应：\(detail)"
        case .rejected(let detail): "Runner 拒绝了操作：\(detail)"
        case .noScreenChange(let attempts): "操作后画面没有变化（已重试 \(attempts) 次）"
        case .badPayload(let detail): "Runner 返回了无法解析的内容：\(detail)"
        case .timedOut: "等待 Runner 超时"
        }
    }
}

/// Thin client for the Fish Pocket Runner. It deliberately contains no third-party
/// dependency: the Runner is installed from the paired `FishPocketRunner` IPA and
/// exposes the same API on both device and simulator.
struct PhoneRunnerClient: Sendable {
    var baseURL: URL = URL(string: "http://127.0.0.1:8200")!
    var timeout: TimeInterval = 20

    private var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    func status() async throws -> (PhoneRunnerStatus, TimeInterval) {
        let started = Date()
        var lastError: Error?
        for path in ["/status", "/whoami"] {
            do {
                let raw = try await request(path: path, method: "GET", timeout: 2.5)
                let status = try decodeStatus(raw.data)
                return (status, Date().timeIntervalSince(started))
            } catch {
                lastError = error
            }
        }
        // No custom Runner on 8200: probe a WebDriverAgent runner on 8100.
        if let wda = try? await wdaStatus() { return wda }
        throw lastError ?? PhoneRunnerError.notReachable("status")
    }

    /// WebDriverAgent (the Runner backend) status on 127.0.0.1:8100.
    private func wdaStatus() async throws -> (PhoneRunnerStatus, TimeInterval) {
        let started = Date()
        let raw = try await request(path: "/status", method: "GET",
                                    base: URL(string: "http://127.0.0.1:8100")!, timeout: 2.5)
        guard let object = try JSONSerialization.jsonObject(with: raw.data) as? [String: Any] else {
            throw PhoneRunnerError.badPayload("WDA status 不是 JSON")
        }
        let value = object["value"] as? [String: Any] ?? object
        let os = value["os"] as? [String: Any]
        let status = PhoneRunnerStatus(
            runnerRunning: value["ready"] as? Bool ?? true,
            version: "WDA " + ((value["build"] as? [String: Any])?["version"] as? String ?? ""),
            deviceID: value["udid"] as? String ?? "",
            iosVersion: os?["version"] as? String,
            architecture: nil, developerMode: nil, uiAutomation: true,
            ddiMounted: nil, paired: nil, screenLocked: nil,
            screenWidth: nil, screenHeight: nil,
            capabilities: ["tap", "type", "swipe", "screenshot", "page_source", "launch_app", "press_home"])
        return (status, Date().timeIntervalSince(started))
    }

    func whoami() async throws -> [String: Any] {
        let raw = try await request(path: "/whoami", method: "GET")
        guard let object = try JSONSerialization.jsonObject(with: raw.data) as? [String: Any] else {
            throw PhoneRunnerError.badPayload("whoami 不是 JSON 对象")
        }
        return object
    }

    /// Invoke a Runner RPC method. Supported by the Runner: tap, type, swipe,
    /// open_url, page_source, screenshot, ocr, press_home, launch_app, screen_changed.
    func rpc(_ method: String, params: [String: Any] = [:]) async throws -> Data {
        do {
            let body = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
            let raw = try await request(path: "/rpc", method: "POST", body: body)
            if raw.statusCode == 200 || raw.statusCode == 201 { return raw.data }
            throw PhoneRunnerError.rejected(String(data: raw.data, encoding: .utf8) ?? "HTTP \(raw.statusCode)")
        } catch PhoneRunnerError.notReachable {
            // Custom Runner not up: speak WebDriverAgent to the Runner on 8100.
            return try await wdaRPC(method, params: params)
        }
    }

    private var wdaBase: URL { URL(string: "http://127.0.0.1:8100")! }

    private func wdaSession() async throws -> String {
        if let cached = UserDefaults.standard.string(forKey: "phoneRunner.wdaSession"), !cached.isEmpty {
            return cached
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "capabilities": ["alwaysMatch": ["platformName": "iOS"]],
        ])
        let raw = try await request(path: "/session", method: "POST", body: body, base: wdaBase)
        guard let object = try JSONSerialization.jsonObject(with: raw.data) as? [String: Any],
              let value = object["value"] as? [String: Any],
              let sessionId = value["sessionId"] as? String else {
            throw PhoneRunnerError.badPayload("WDA session 创建失败")
        }
        UserDefaults.standard.set(sessionId, forKey: "phoneRunner.wdaSession")
        // Keep WDA responsive: no animation cool-off, short idle wait, and a
        // hard accessibility deadline so a huge tree cannot wedge the runner.
        if let settings = try? JSONSerialization.data(withJSONObject: ["settings": [
            "animationCoolOffTimeout": 0, "waitForIdleTimeout": 0.5,
            "accessibilityDeadline": 2,
        ]]) {
            _ = try? await request(path: "/session/\(sessionId)/appium/settings",
                                   method: "POST", body: settings, base: wdaBase, timeout: 5)
        }
        return sessionId
    }

    private func wdaRPC(_ method: String, params: [String: Any]) async throws -> Data {
        func number(_ key: String) -> Double { (params[key] as? NSNumber)?.doubleValue ?? 0 }
        switch method {
        case "screenshot":
            let raw = try await request(path: "/screenshot", method: "GET", base: wdaBase)
            guard let object = try JSONSerialization.jsonObject(with: raw.data) as? [String: Any],
                  let base64 = object["value"] as? String,
                  let png = Data(base64Encoded: base64) else {
                throw PhoneRunnerError.badPayload("WDA screenshot 无数据")
            }
            return png
        case "page_source":
            let raw = try await request(path: "/source?format=xml&excluded_attributes=visible,accessible,enabled,index", method: "GET", base: wdaBase)
            if let object = try JSONSerialization.jsonObject(with: raw.data) as? [String: Any],
               let source = object["value"] as? String {
                return try JSONSerialization.data(withJSONObject: ["page_source": source])
            }
            return raw.data
        case "press_home":
            // /wda/homescreen waits for SpringBoard idle; give it room.
            return try await request(path: "/wda/homescreen", method: "POST",
                                     body: Data("{}".utf8), base: wdaBase, timeout: 8).data
        default:
            break
        }
        let session = try await wdaSession()
        let path: String
        let payload: [String: Any]
        switch method {
        case "tap":
            path = "/session/\(session)/wda/tap"
            payload = ["x": number("x"), "y": number("y")]
        case "swipe":
            path = "/session/\(session)/wda/dragfromtoforduration"
            payload = ["fromX": number("from_x"), "fromY": number("from_y"),
                       "toX": number("to_x"), "toY": number("to_y"),
                       "duration": (params["duration"] as? NSNumber)?.doubleValue ?? 0.3]
        case "type":
            path = "/session/\(session)/wda/keys"
            payload = ["value": Array((params["text"] as? String ?? "").map { String($0) })]
        case "launch_app":
            path = "/session/\(session)/wda/apps/launch"
            payload = ["bundleId": params["bundle_id"] as? String ?? ""]
        case "open_url":
            path = "/session/\(session)/url"
            payload = ["url": params["url"] as? String ?? ""]
        default:
            throw PhoneRunnerError.rejected("WDA 后端不支持方法 \(method)")
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        do {
            return try await request(path: path, method: "POST", body: body, base: wdaBase).data
        } catch PhoneRunnerError.rejected {
            // Stale session (Runner restarted): drop it and retry once.
            UserDefaults.standard.removeObject(forKey: "phoneRunner.wdaSession")
            let fresh = try await wdaSession()
            let retryPath = path.replacingOccurrences(of: session, with: fresh)
            return try await request(path: retryPath, method: "POST", body: body, base: wdaBase).data
        }
    }

    func screenshot() async throws -> Data {
        let data = try await rpc("screenshot")
        if data.count > 8, UIImage(data: data) != nil { return data }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let base64 = object["screenshot"] as? String ?? object["data"] as? String,
           let decoded = Data(base64Encoded: base64) {
            return decoded
        }
        throw PhoneRunnerError.badPayload("screenshot 没有返回 PNG/JPEG")
    }

    /// A screen-state hash used to verify that an action actually changed the display.
    func screenFingerprint() async throws -> UInt64 {
        let data = try await screenshot()
        return ScreenFingerprint.hash(of: data)
    }

    /// Perform a UI action and verify the screen changed. The Runner retries on its
    /// own when it can; this second layer guards cold start, touch-loss and the
    /// system overlays that Poki's verification notes call out.
    func performVerified(_ method: String, params: [String: Any] = [:], attempts: Int = 3, settle: Duration = .milliseconds(450)) async throws -> Data {
        guard let before = try? await screenFingerprint() else {
            return try await rpc(method, params: params)
        }
        var lastError: Error = PhoneRunnerError.noScreenChange(attempts: 0)
        for attempt in 1...max(1, attempts) {
            do {
                let result = try await rpc(method, params: params)
                try await Task.sleep(for: settle)
                let after = try await screenFingerprint()
                if ScreenFingerprint.distance(before, after) >= ScreenFingerprint.changedThreshold {
                    return result
                }
                lastError = PhoneRunnerError.noScreenChange(attempts: attempt)
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(350))
            }
        }
        throw lastError
    }

    func pageSourceText() async throws -> String {
        let data = try await rpc("page_source")
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let text = object["text"] as? String { return text }
            if let source = object["page_source"] as? String { return source }
        }
        if let text = String(data: data, encoding: .utf8), text.count > 0, !text.hasPrefix("{") { return text }
        // Runner has no accessibility snapshot yet: fall back to local OCR over the screenshot.
        let shot = try await screenshot()
        return try await PhoneOCR.recognize(in: shot)
    }

    private func request(path: String, method: String, body: Data? = nil, base: URL? = nil, timeout override: TimeInterval? = nil) async throws -> PhoneRunnerRawResponse {
        guard let url = URL(string: path, relativeTo: base ?? baseURL) else {
            throw PhoneRunnerError.badPayload(path)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = override ?? timeout
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !(200...299).contains(code) {
                throw PhoneRunnerError.rejected(String(data: data, encoding: .utf8) ?? "HTTP \(code)")
            }
            return PhoneRunnerRawResponse(statusCode: code, data: data, latency: Date().timeIntervalSince(started))
        } catch let error as PhoneRunnerError {
            throw error
        } catch {
            throw PhoneRunnerError.notReachable(error.localizedDescription)
        }
    }

    private func decodeStatus(_ data: Data) throws -> PhoneRunnerStatus {
        if let decoded = try? JSONDecoder().decode(PhoneRunnerStatus.self, from: data) {
            return decoded
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PhoneRunnerError.badPayload("status 不是 JSON")
        }
        return PhoneRunnerStatus(
            runnerRunning: object["runner_running"] as? Bool ?? true,
            version: object["version"] as? String ?? object["runner_version"] as? String ?? "unknown",
            deviceID: object["device_id"] as? String ?? object["udid"] as? String ?? "",
            iosVersion: object["ios_version"] as? String,
            architecture: object["architecture"] as? String,
            developerMode: object["developer_mode"] as? Bool,
            uiAutomation: object["ui_automation"] as? Bool,
            ddiMounted: object["ddi_mounted"] as? Bool,
            paired: object["paired"] as? Bool,
            screenLocked: object["screen_locked"] as? Bool,
            screenWidth: object["screen_width"] as? Int,
            screenHeight: object["screen_height"] as? Int,
            capabilities: object["capabilities"] as? [String]
        )
    }
}

/// Local perceptual fingerprint. Works on JPEG/PNG screenshots without any server.
enum ScreenFingerprint {
    /// Number of differing bits in a 64-bit dHash that means "the screen changed".
    static let changedThreshold = 6

    static func hash(of data: Data) -> UInt64 {
        guard let image = UIImage(data: data)?.cgImage else { return 0 }
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: colorSpace, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return 0
        }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var result: UInt64 = 0
        var bit = 0
        for y in 0..<height {
            for x in 0..<(width - 1) {
                let left = pixels[y * width + x]
                let right = pixels[y * width + x + 1]
                if left > right { result |= (1 << UInt64(bit)) }
                bit += 1
            }
        }
        return result
    }

    static func distance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }
}

/// On-device OCR used by the Runner diagnostics and as the fallback page_source.
enum PhoneOCR {
    static func recognize(in data: Data, languages: [String] = ["zh-Hans", "zh-Hant", "en-US"]) async throws -> String {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else {
            throw PhoneRunnerError.badPayload("无法解码截图")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let lines = (request.results as? [VNRecognizedTextObservation] ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if #available(iOS 16.0, *) {
                request.automaticallyDetectsLanguage = true
            }
            request.recognitionLanguages = languages
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

extension PhoneRunnerClient {
    /// Live screen stream served by the local Runner (fragmented MP4, no audio).
    static func streamURL(fps: Int) -> URL {
        URL(string: "http://127.0.0.1:8200/screen/stream?fps=\(max(1, fps))")!
    }
}
