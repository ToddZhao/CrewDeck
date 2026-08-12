import Foundation
import Security

/// Abstraction over `URLSession` to allow injecting a stub in tests.
protocol URLSessionProtocol {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: URLSessionProtocol {}

/// Subscription state surfaced to the UI.
enum SubscriptionPlan: String, Codable {
    case none
    case monthly
    case yearly
    case lifetime
    case trial
}

enum SubscriptionStatus: Equatable {
    case unactivated
    case active(plan: SubscriptionPlan, expiresAt: Date)
    case expiringSoon(plan: SubscriptionPlan, expiresAt: Date)
    case expired(plan: SubscriptionPlan)
    case offlineGrace(plan: SubscriptionPlan, expiresAt: Date)
    /// Server explicitly rejected the token (revoked, expired, invalid token, or
    /// fingerprint mismatch). The client must immediately stop granting access —
    /// this is distinct from `.offlineGrace`, which tolerates a transient network
    /// outage while the local entitlement has not yet expired.
    case rejected(reason: String)

    var isActive: Bool {
        switch self {
        case .active, .expiringSoon, .offlineGrace: return true
        case .unactivated, .expired, .rejected: return false
        }
    }

    /// True only for the transient "could not reach the server" case, used by the
    /// UI to reassure users that offline use is still allowed.
    var isOfflineGrace: Bool {
        if case .offlineGrace = self { return true }
        return false
    }
}

/// Errors returned from the verify endpoint or local validation.
enum SubscriptionError: LocalizedError, Equatable {
    static func == (lhs: SubscriptionError, rhs: SubscriptionError) -> Bool {
        switch (lhs, rhs) {
        case (.invalidResponse, .invalidResponse): return true
        case (.invalidCode, .invalidCode): return true
        case (.activationLimit, .activationLimit): return true
        case (.rateLimited, .rateLimited): return true
        case (.localStorage, .localStorage): return true
        case (.network(let l), .network(let r)): return (l as NSError).domain == (r as NSError).domain && (l as NSError).code == (r as NSError).code
        case (.serverUnreachable(let l), .serverUnreachable(let r)): return l == r
        default: return false
        }
    }

    case invalidResponse
    case network(Error)
    case serverUnreachable(url: String)
    case invalidCode
    case activationLimit
    case rateLimited
    case localStorage

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "服务器返回格式异常"
        case .network: return "网络错误，请稍后重试"
        case .serverUnreachable(let url): return "验证服务器地址未配置或不可达：\(url)，请在高级设置中填写正确的验证地址后再试"
        case .invalidCode: return "激活码无效或已失效"
        case .activationLimit: return "该激活码已达设备上限"
        case .rateLimited: return "请求过于频繁，请稍后再试"
        case .localStorage: return "本地激活状态保存失败"
        }
    }
}

/// Manages subscription activation, local file-based persistence, and periodic
/// server verification. Designed to fail safe: offline use is allowed until the
/// locally cached expiry passes. Local state is stored as a plain JSON file in
/// the app's Application Support directory — deliberately not in the system
/// Keychain, which would prompt the user for authorization on every read/write.
@MainActor
final class SubscriptionManager: ObservableObject {
    static let shared = SubscriptionManager()

    @Published private(set) var status: SubscriptionStatus = .unactivated
    @Published private(set) var lastError: SubscriptionError?
    @Published private(set) var isChecking = false

    /// Built-in verify base URL. Overridable via Settings for self-hosting/testing.
    private let fallbackVerifyBaseURL = "https://api.crewdeck.app"
    /// Directory where the local entitlement state is persisted as a JSON file.
    /// Defaults to the app's Application Support folder; tests inject a temp dir.
    private let storageDirectory: URL
    private let stateFileURL: URL

    /// Exposed for tests to clean up the injected temp directory.
    var storageDirectoryForTesting: URL { storageDirectory }

    private let urlSession: URLSessionProtocol
    private var periodicTask: Task<Void, Never>?
    private let expiringSoonThreshold: TimeInterval = 7 * 24 * 60 * 60
    /// Periodic re-verification cadence. Kept short enough that a server-side
    /// revocation is detected within roughly this window even without a push
    /// mechanism (pure pull model). 2h balances freshness against server load.
    private let periodicInterval: TimeInterval = 2 * 60 * 60
    /// Delay before the first verification after launch, so startup isn't blocked.
    private let initialCheckDelay: TimeInterval = 3

    /// Production entry point. Defaults keep the original behavior (live session,
    /// standard file-based local storage under Application Support). Tests inject
    /// a stub session and an isolated temp directory to avoid touching real state.
    init(urlSession: URLSessionProtocol = URLSession.shared,
         storageDirectory: URL? = nil) {
        let base: URL
        if let storageDirectory = storageDirectory {
            base = storageDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            base = appSupport.appendingPathComponent("CrewDeck", isDirectory: true)
        }
        self.storageDirectory = base
        self.stateFileURL = base.appendingPathComponent("subscription_state.json")
        self.urlSession = urlSession
        loadLocalState()
        startPeriodicCheck()
    }

    deinit {
        periodicTask?.cancel()
    }

    // MARK: - Public API

    var verifyBaseURL: String {
        let override = (UserDefaults.standard.string(forKey: SettingsKey.subscriptionVerifyBaseURL) ?? "")
            .trimmingCharacters(in: .whitespaces)
        if override.isEmpty {
            SubLogger.shared.error("验证地址未配置（使用占位地址 \(fallbackVerifyBaseURL)），/verify 将必然失败。请在高级设置中填写真实验证地址")
            return fallbackVerifyBaseURL
        }
        return override
    }

    /// Activate with a user-entered code. Computes a device fingerprint and
    /// calls /verify with { code, fp }. On success stores the token in Keychain.
    func activate(code: String) async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { lastError = .invalidCode; return }
        isChecking = true
        lastError = nil
        defer { isChecking = false }

        SubLogger.shared.info("activate(code:) 开始，验证地址=\(verifyBaseURL)")
        do {
            let fp = try deviceFingerprint()
            let body: [String: Any] = ["code": trimmed, "fp": fp]
            let (data, http) = try await post(path: "/verify", body: body)
            let code2 = (http as? HTTPURLResponse)?.statusCode ?? 200
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                SubLogger.shared.error("activate 失败：响应无法解析为 JSON")
                throw SubscriptionError.invalidResponse
            }
            if code2 == 200, let valid = json["valid"] as? Bool, valid,
               let expiresAtMs = json["expiresAt"] as? Int {
                let plan = planFrom(json["plan"])
                let token = (json["token"] as? String) ?? trimmed
                try store(token: token, expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAtMs) / 1000), plan: plan)
                refreshStatusFromLocal()
                SubLogger.shared.info("activate 成功：plan=\(plan.rawValue)")
                // Report activation to webhook receiver if enabled.
                HookForwarder.shared.report(.subscriptionActivated, payload: [
                    "plan": plan.rawValue, "fp": fp, "at": Date().timeIntervalSince1970
                ])
            } else {
                throw mapError(code: code2, json: json)
            }
        } catch let err as SubscriptionError {
            SubLogger.shared.error("activate 失败（业务错误）：\(err.errorDescription ?? "\(err)")")
            lastError = err
        } catch {
            let mapped = mapNetworkError(error)
            SubLogger.shared.error("activate 失败（底层错误）：\(describe(error)) -> \(mapped.errorDescription ?? "\(mapped)")")
            lastError = mapped
        }
    }

    /// Periodic verification using the stored token.
    func verifyNow() async {
        guard let token = readToken() else {
            refreshStatusFromLocal()
            return
        }
        isChecking = true
        defer { isChecking = false }
        SubLogger.shared.info("verifyNow() 开始，验证地址=\(verifyBaseURL)")
        do {
            let fp = try deviceFingerprint()
            let body: [String: Any] = ["token": token, "fp": fp]
            let (data, http) = try await post(path: "/verify", body: body)
            let code = (http as? HTTPURLResponse)?.statusCode ?? 200
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                SubLogger.shared.error("verifyNow 失败：响应无法解析为 JSON")
                throw SubscriptionError.invalidResponse
            }
            if code == 200, let valid = json["valid"] as? Bool, valid,
               let expiresAtMs = json["expiresAt"] as? Int {
                let plan = planFrom(json["plan"])
                try store(token: token, expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAtMs) / 1000), plan: plan)
                refreshStatusFromLocal()
                SubLogger.shared.info("verifyNow 成功：plan=\(plan.rawValue)")
            } else if code == 401 {
                // Server explicitly rejected the token (revoked / expired / invalid
                // token / fp_mismatch). This is NOT a network outage: the entitlement
                // is gone, so we must immediately stop granting access. Marking the
                // token invalid also prevents the next poll from briefly re-entering
                // offline grace with the same revoked token.
                let reason = rejectionReason(from: json) ?? "激活码已被吊销或失效"
                SubLogger.shared.info("verifyNow：服务端明确拒绝 token(401)，立即失效 reason=\(reason)")
                lastError = .invalidCode
                refreshStatusRejected(reason: reason)
            } else if code == 200, let valid = json["valid"] as? Bool, !valid {
                // 200 with valid:false — same semantics as a 401 rejection.
                let reason = rejectionReason(from: json) ?? "激活码已失效"
                SubLogger.shared.info("verifyNow：服务端返回 valid=false，立即失效 reason=\(reason)")
                lastError = .invalidCode
                refreshStatusRejected(reason: reason)
            } else {
                throw mapError(code: code, json: json)
            }
        } catch let err as SubscriptionError {
            // A server-returned business error (e.g. 403/429/500) is ambiguous: it
            // may be transient, so we keep local grace rather than locking the user out.
            SubLogger.shared.error("verifyNow 失败（业务错误）：\(err.errorDescription ?? "\(err)")，保留离线宽限")
            lastError = err
            refreshStatusFromLocal(forcedOffline: true)
        } catch {
            // Network-layer failure (host unreachable, timeout, TLS) — tolerate it
            // via offline grace; the local entitlement stays usable until it expires.
            let mapped = mapNetworkError(error)
            SubLogger.shared.error("verifyNow 失败（底层错误）：\(describe(error)) -> \(mapped.errorDescription ?? "\(mapped)")，保留离线宽限")
            lastError = mapped
            refreshStatusFromLocal(forcedOffline: true)
        }
    }

    /// Remove local activation (does not revoke server side).
    func deactivate() {
        clearLocalState()
        status = .unactivated
        HookForwarder.shared.report(.subscriptionDeactivated, payload: [:])
    }

    // MARK: - Status derivation

    func refreshStatusFromLocal(forcedOffline: Bool = false) {
        guard let expiresAt = readExpiry(), let plan = readPlan(), plan != .none else {
            status = .unactivated
            return
        }
        let now = Date()
        if expiresAt > now {
            if forcedOffline {
                status = .offlineGrace(plan: plan, expiresAt: expiresAt)
            } else if expiresAt.timeIntervalSince(now) < expiringSoonThreshold {
                status = .expiringSoon(plan: plan, expiresAt: expiresAt)
            } else {
                status = .active(plan: plan, expiresAt: expiresAt)
            }
        } else {
            status = .expired(plan: plan)
        }
    }

    /// Marks the subscription as explicitly rejected by the server (revoked,
    /// expired, invalid token, or fingerprint mismatch). Access must stop
    /// immediately. The cached token is also cleared so subsequent periodic
    /// checks no longer poll with a dead token and cannot accidentally re-enter
    /// offline grace while locally still within the old expiry window.
    func refreshStatusRejected(reason: String) {
        clearLocalState()
        status = .rejected(reason: reason)
    }

    /// Extracts a human-readable rejection reason from a verify response. The
    /// server's /verify returns an optional `reason` field alongside a 401 or
    /// `valid:false`; known values include "revoked", "expired", "invalid_token",
    /// and "fp_mismatch".
    private func rejectionReason(from json: [String: Any]) -> String? {
        guard let raw = json["reason"] as? String else { return nil }
        switch raw {
        case "revoked": return "激活码已被吊销"
        case "expired": return "订阅已过期"
        case "invalid_token": return "激活令牌无效"
        case "fp_mismatch": return "设备指纹不匹配（激活码可能已被转移到其他设备）"
        default: return "激活码已失效（\(raw)）"
        }
    }

    // MARK: - Networking

    private func post(path: String, body: [String: Any]) async throws -> (Data, URLResponse) {
        let base = verifyBaseURL.hasSuffix("/") ? String(verifyBaseURL.dropLast()) : verifyBaseURL
        guard let url = URL(string: base + path) else {
            SubLogger.shared.error("post 失败：无法构造 URL，base=\(base) path=\(path)")
            throw SubscriptionError.invalidResponse
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        SubLogger.shared.debug("post 请求开始：url=\(url.absoluteString)")
        let start = Date()
        do {
            let (data, response) = try await urlSession.data(for: req)
            let elapsed = Date().timeIntervalSince(start)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            SubLogger.shared.debug("post 请求完成：url=\(url.absoluteString) status=\(status) 耗时=\(String(format: "%.2f", elapsed))s")
            return (data, response)
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            SubLogger.shared.error("post 请求失败：url=\(url.absoluteString) 耗时=\(String(format: "%.2f", elapsed))s error=\(describe(error))")
            throw error
        }
    }

    /// Maps a low-level network error to a semantically meaningful
    /// `SubscriptionError`. Host-resolution / connection / TLS errors against an
    /// unreachable (or placeholder) server are reported as `.serverUnreachable`
    /// so the UI can tell the user the address is wrong, rather than blaming a
    /// generic network outage. Truly offline situations (`notConnectedToInternet`)
    /// remain `.network`.
    private func mapNetworkError(_ error: Error) -> SubscriptionError {
        guard let ue = error as? URLError else { return .network(error) }
        let unreachableCodes: [URLError.Code] = [
            .cannotFindHost,
            .cannotConnectToHost,
            .timedOut,
            .networkConnectionLost,
            .dnsLookupFailed,
            .secureConnectionFailed,
            .serverCertificateHasBadDate,
            .serverCertificateUntrusted,
            .serverCertificateNotYetValid,
            .clientCertificateRejected
        ]
        if unreachableCodes.contains(ue.code) {
            return .serverUnreachable(url: verifyBaseURL)
        }
        return .network(ue)
    }

    /// Human-readable description of an arbitrary error, including NSError
    /// domain/code for network failures — useful in diagnostics logs.
    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let ue = error as? URLError {
            return "URLError(domain=\(ns.domain), code=\(ns.code), urlError=\(ue.code), desc=\(ue.localizedDescription))"
        }
        return "\(type(of: error))(domain=\(ns.domain), code=\(ns.code), desc=\(ns.localizedDescription))"
    }

    private func mapError(code: Int, json: [String: Any]) -> SubscriptionError {
        if code == 401 { return .invalidCode }
        if code == 403 { return .activationLimit }
        if code == 429 { return .rateLimited }
        return .invalidResponse
    }

    // MARK: - Device fingerprint

    /// Anonymous, stable per-machine fingerprint. Not tied to personal identity.
    func deviceFingerprint() throws -> String {
        let salt = "crewdeck-v1-fingerprint-salt"
        let uuid = machineUUID()
        let input = (uuid + salt).data(using: .utf8) ?? Data()
        let digest = SHA256.digest(of: input)
        return digest.map { String(format: "%02X", $0) }.joined().prefix(32).lowercased()
    }

    private func machineUUID() -> String {
        // IORegistry platform UUID. Falls back to a stored random UUID if unavailable.
        if let uuid = IOKitMachineUUID() { return uuid }
        let key = "com.crewdeck.anonUUID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    private func planFrom(_ value: Any?) -> SubscriptionPlan {
        guard let raw = value as? String else { return .none }
        return SubscriptionPlan(rawValue: raw) ?? .none
    }

    // MARK: - Local state persistence (plain file, no Keychain)

    /// Persists the local entitlement as a JSON file inside the app's own
    /// Application Support directory. Deliberately NOT using the system Keychain:
    /// Keychain prompts the user for authorization on every read/write (and is
    /// tied to a code signature), which is unacceptable for a simple activation
    /// status flag. A plain file in the sandbox container is invisible to the
    /// user and produces zero system dialogs.
    private struct LocalState: Codable {
        let token: String
        let expiresAt: TimeInterval
        let plan: String
    }

    func store(token: String, expiresAt: Date, plan: SubscriptionPlan) throws {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let state = LocalState(token: token,
                               expiresAt: expiresAt.timeIntervalSince1970,
                               plan: plan.rawValue)
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateFileURL, options: [.atomic])
    }

    func readToken() -> String? { readLocalState()?.token }
    func readExpiry() -> Date? {
        guard let s = readLocalState()?.expiresAt else { return nil }
        return Date(timeIntervalSince1970: s)
    }
    func readPlan() -> SubscriptionPlan? {
        guard let s = readLocalState()?.plan else { return .none }
        return SubscriptionPlan(rawValue: s) ?? .none
    }

    private func loadLocalState() {
        refreshStatusFromLocal()
    }

    private func readLocalState() -> LocalState? {
        guard let data = try? Data(contentsOf: stateFileURL) else { return nil }
        return try? JSONDecoder().decode(LocalState.self, from: data)
    }

    /// Clears the local entitlement by removing the state file. No Keychain
    /// delete (which would prompt) — just deleting a file in our own container.
    private func clearLocalState() {
        try? FileManager.default.removeItem(at: stateFileURL)
    }

    // MARK: - Periodic check

    private func startPeriodicCheck() {
        periodicTask?.cancel()
        periodicTask = Task { [weak self] in
            // Initial verification shortly after launch.
            try? await Task.sleep(nanoseconds: UInt64(self?.initialCheckDelay ?? 3) * 1_000_000_000)
            if Task.isCancelled { return }
            await self?.verifyNow()
            // Then on the periodic cadence.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(self?.periodicInterval ?? 7200) * 1_000_000_000)
                if Task.isCancelled { return }
                await self?.verifyNow()
            }
        }
    }

    /// Forces an immediate re-verification. Useful for the activation gate's
    /// "re-check" action and for callers that learn a revocation may have
    /// happened (e.g. after returning to the foreground). Cancels any pending
    /// initial/post-launch delay so the check runs right away.
    func triggerVerifyNow() {
        guard readToken() != nil else {
            refreshStatusFromLocal()
            return
        }
        periodicTask?.cancel()
        periodicTask = Task { [weak self] in
            await self?.verifyNow()
        }
    }
}

/// Minimal SHA256 + IORegistry helpers (kept local to avoid new dependencies).
enum SHA256 {
    static func digest(of data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
}

import CommonCrypto

func IOKitMachineUUID() -> String? {
    let matching = IOServiceMatching("IOPlatformExpertDevice")
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    while case let obj = IOIteratorNext(iterator), obj != 0 {
        defer { IOObjectRelease(obj) }
        if let uuidRef = IORegistryEntryCreateCFProperty(obj, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0) {
            let uuid = (uuidRef.takeRetainedValue() as? String)
            if let uuid { return uuid }
        }
    }
    return nil
}
