import XCTest
@testable import CrewDeck

// MARK: - Network stub

/// A `URLSessionProtocol` that returns a preset JSON + HTTP status code, or
/// throws a simulated network error. Lets activation/verification run without
/// touching a real server.
final class StubURLSession: URLSessionProtocol {
    var responseStatusCode: Int = 200
    var responseJSON: [String: Any] = [:]
    var shouldThrow = false
    var lastRequest: URLRequest?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        if shouldThrow { throw URLError(.cannotConnectToHost) }
        let body = try JSONSerialization.data(withJSONObject: responseJSON)
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: responseStatusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, http)
    }
}

// MARK: - Tests

@MainActor
final class SubscriptionManagerTests: XCTestCase {
    private var manager: SubscriptionManager!
    private var session: StubURLSession!
    private var userDefaultsSuite: UserDefaults!

    override func setUp() {
        super.setUp()
        // Isolate UserDefaults writes for verifyBaseURL.
        userDefaultsSuite = UserDefaults(suiteName: "crewdeck.test.subscription")!
        UserDefaults.standard.removeObject(forKey: SettingsKey.subscriptionVerifyBaseURL)
        session = StubURLSession()
        // Local state is persisted as a plain file, so inject an isolated temp
        // directory instead of touching Application Support or the Keychain.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("crewdeck.sub.test.\(UUID().uuidString)", isDirectory: true)
        manager = SubscriptionManager(urlSession: session, storageDirectory: tmp)
    }

    override func tearDown() {
        // Remove the isolated temp directory used for local state.
        if let dir = manager?.storageDirectoryForTesting {
            try? FileManager.default.removeItem(at: dir)
        }
        manager?.deactivate()
        session = nil
        manager = nil
        UserDefaults.standard.removeObject(forKey: SettingsKey.subscriptionVerifyBaseURL)
        super.tearDown()
    }

    // MARK: - A. verifyBaseURL resolution

    func testVerifyBaseURL_usesFallbackByDefault() {
        XCTAssertEqual(manager.verifyBaseURL, "https://api.crewdeck.app")
    }

    func testVerifyBaseURL_usesOverride() {
        UserDefaults.standard.set("https://self-host.example.com/", forKey: SettingsKey.subscriptionVerifyBaseURL)
        XCTAssertEqual(manager.verifyBaseURL, "https://self-host.example.com/")
    }

    func testVerifyBaseURL_ignoresWhitespaceOnly() {
        UserDefaults.standard.set("   ", forKey: SettingsKey.subscriptionVerifyBaseURL)
        XCTAssertEqual(manager.verifyBaseURL, "https://api.crewdeck.app")
    }

    // MARK: - B. mapError status mapping (covered indirectly via activate/verifyNow failure tests)
    // 401 -> invalidCode, 403 -> activationLimit, 429 -> rateLimited, else -> invalidResponse.

    // MARK: - C. refreshStatusFromLocal state machine

    func testStatus_unactivatedWhenEmpty() async {
        manager.deactivate()
        XCTAssertEqual(manager.status, .unactivated)
    }

    func testStatus_activeWhenFarFuture() async {
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "t", expiresAt: exp, plan: .yearly)
        manager.refreshStatusFromLocal()
        guard case .active(let plan, let expiresAt) = manager.status else {
            XCTFail("expected active, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .yearly)
        XCTAssertEqual(expiresAt.timeIntervalSince1970, exp.timeIntervalSince1970, accuracy: 1)
    }

    func testStatus_expiringSoonWithinThreshold() async {
        let exp = Date().addingTimeInterval(3 * 24 * 3600) // < 7 day threshold
        try? manager.store(token: "t", expiresAt: exp, plan: .monthly)
        manager.refreshStatusFromLocal()
        guard case .expiringSoon(let plan, _) = manager.status else {
            XCTFail("expected expiringSoon, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .monthly)
    }

    func testStatus_expiredWhenPast() async {
        let exp = Date().addingTimeInterval(-3600)
        try? manager.store(token: "t", expiresAt: exp, plan: .monthly)
        manager.refreshStatusFromLocal()
        guard case .expired(let plan) = manager.status else {
            XCTFail("expected expired, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .monthly)
    }

    func testStatus_offlineGraceWhenForcedOfflineAndValid() async {
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "t", expiresAt: exp, plan: .yearly)
        manager.refreshStatusFromLocal(forcedOffline: true)
        guard case .offlineGrace(let plan, _) = manager.status else {
            XCTFail("expected offlineGrace, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .yearly)
    }

    // MARK: - D. activate success

    func testActivate_successStoresAndActivates() async {
        let future = Int((Date().addingTimeInterval(30 * 24 * 3600)).timeIntervalSince1970 * 1000)
        session.responseStatusCode = 200
        session.responseJSON = ["valid": true, "expiresAt": future, "plan": "yearly", "token": "server-token"]

        await manager.activate(code: "  abcd-1234  ")

        XCTAssertNil(manager.lastError)
        guard case .active(let plan, _) = manager.status else {
            XCTFail("expected active, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .yearly)
        XCTAssertEqual(manager.readToken(), "server-token")
        XCTAssertFalse(manager.isChecking)
    }

    // MARK: - E. activate empty code

    func testActivate_emptyCodeNoNetwork() async {
        await manager.activate(code: "   ")
        XCTAssertEqual(manager.lastError, .invalidCode)
        XCTAssertNil(session.lastRequest, "no network request should be made for empty code")
        XCTAssertEqual(manager.status, .unactivated)
    }

    // MARK: - F. activate failure paths

    func testActivate_401_mapsToInvalidCode() async {
        session.responseStatusCode = 401
        session.responseJSON = [:]
        await manager.activate(code: "BADCODE")
        XCTAssertEqual(manager.lastError, .invalidCode)
    }

    func testActivate_403_mapsToActivationLimit() async {
        session.responseStatusCode = 403
        session.responseJSON = [:]
        await manager.activate(code: "LIMITED")
        XCTAssertEqual(manager.lastError, .activationLimit)
    }

    func testActivate_429_mapsToRateLimited() async {
        session.responseStatusCode = 429
        session.responseJSON = [:]
        await manager.activate(code: "TOOMANY")
        XCTAssertEqual(manager.lastError, .rateLimited)
    }

    func testActivate_otherStatus_mapsToInvalidResponse() async {
        session.responseStatusCode = 500
        session.responseJSON = [:]
        await manager.activate(code: "SERVERERR")
        XCTAssertEqual(manager.lastError, .invalidResponse)
    }

    func testActivate_networkErrorMapsToServerUnreachable() async {
        // StubURLSession throws URLError(.cannotConnectToHost), which is a
        // "server unreachable" semantic (placeholder/wrong address), NOT a
        // generic network outage.
        session.shouldThrow = true
        await manager.activate(code: "NETERR")
        guard case .serverUnreachable(let url) = manager.lastError else {
            XCTFail("expected serverUnreachable, got \(String(describing: manager.lastError))"); return
        }
        XCTAssertEqual(url, "https://api.crewdeck.app")
    }

    /// When the configured verify URL points at a real host but the host genuinely
    /// rejects the connection with a non-unreachable code, it should still surface
    /// as serverUnreachable when the code is in the unreachable set. This guards
    /// the core fix: placeholder/unreachable addresses must NOT be reported as a
    /// generic "network error".
    func testActivate_placeholderURLIsNotGenericNetworkError() async {
        session.shouldThrow = true
        await manager.activate(code: "PLACEHOLDER")
        XCTAssertFalse(manager.lastError == nil, "should produce some error")
        if case .network = manager.lastError! {
            XCTFail("placeholder/unreachable address must not be reported as generic .network")
        }
    }

    // MARK: - G. verifyNow paths

    func testVerifyNow_noTokenNoNetwork() async {
        manager.deactivate()
        await manager.verifyNow()
        XCTAssertNil(session.lastRequest, "no network request when no token")
        XCTAssertEqual(manager.status, .unactivated)
    }

    func testVerifyNow_200RefreshesExpiry() async {
        // Seed an existing token first.
        let oldExp = Date().addingTimeInterval(3600)
        try? manager.store(token: "existing", expiresAt: oldExp, plan: .monthly)

        let future = Int((Date().addingTimeInterval(30 * 24 * 3600)).timeIntervalSince1970 * 1000)
        session.responseStatusCode = 200
        session.responseJSON = ["valid": true, "expiresAt": future, "plan": "yearly"]

        await manager.verifyNow()

        guard case .active(let plan, let exp) = manager.status else {
            XCTFail("expected active, got \(manager.status)"); return
        }
        XCTAssertEqual(plan, .yearly)
        XCTAssertGreaterThan(exp.timeIntervalSince1970, oldExp.timeIntervalSince1970)
    }

    func testVerifyNow_401RejectsImmediately() async {
        // A server-side 401 means the token was revoked/expired/invalid. The
        // client must immediately stop granting access (isActive == false), NOT
        // fall back to offline grace. This is the core fix for "revoked codes
        // still usable".
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "existing", expiresAt: exp, plan: .yearly)
        session.responseStatusCode = 401
        session.responseJSON = ["reason": "revoked"]

        await manager.verifyNow()

        guard case .rejected(let reason) = manager.status else {
            XCTFail("expected rejected, got \(manager.status)"); return
        }
        XCTAssertEqual(reason, "激活码已被吊销")
        XCTAssertFalse(manager.status.isActive, "rejected status must not be active")
        XCTAssertNil(manager.readToken(), "revoked token must be cleared from Keychain")
    }

    func testVerifyNow_200ValidFalseRejects() async {
        // 200 with valid:false is equivalent to a 401 rejection.
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "existing", expiresAt: exp, plan: .yearly)
        session.responseStatusCode = 200
        session.responseJSON = ["valid": false, "reason": "expired"]

        await manager.verifyNow()

        guard case .rejected(let reason) = manager.status else {
            XCTFail("expected rejected, got \(manager.status)"); return
        }
        XCTAssertEqual(reason, "订阅已过期")
        XCTAssertFalse(manager.status.isActive)
    }

    func testVerifyNow_otherFailureKeepsOfflineGrace() async {
        // A non-401 server error (e.g. 500) is ambiguous/transient — preserve
        // offline grace rather than locking the user out.
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "existing", expiresAt: exp, plan: .yearly)
        session.responseStatusCode = 500
        session.responseJSON = [:]

        await manager.verifyNow()

        guard case .offlineGrace = manager.status else {
            XCTFail("expected offlineGrace downgrade, got \(manager.status)"); return
        }
        XCTAssertEqual(manager.lastError, .invalidResponse)
    }

    func testVerifyNow_networkErrorKeepsOfflineGrace() async {
        // A genuine network failure must NOT reject the user — offline grace keeps
        // locally-valid entitlements usable until they expire.
        let exp = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "existing", expiresAt: exp, plan: .yearly)
        session.shouldThrow = true

        await manager.verifyNow()

        guard case .offlineGrace = manager.status else {
            XCTFail("expected offlineGrace, got \(manager.status)"); return
        }
    }

    // MARK: - H. deactivate

    func testDeactivate_clearsStateAndKeychain() async {
        let future = Date().addingTimeInterval(30 * 24 * 3600)
        try? manager.store(token: "t", expiresAt: future, plan: .yearly)
        manager.refreshStatusFromLocal()

        manager.deactivate()

        XCTAssertEqual(manager.status, .unactivated)
        XCTAssertNil(manager.readToken(), "token should be cleared from Keychain")
        XCTAssertNil(manager.readExpiry(), "expiry should be cleared from Keychain")
        // Note: readPlan() returns .none both for "no entry" and "plan=none", so token/expiry nil is the reliable clear signal.
    }

    // MARK: - I. device fingerprint stability

    func testDeviceFingerprint_isStable32HexLowercase() {
        let fp1 = (try? manager.deviceFingerprint()) ?? ""
        let fp2 = (try? manager.deviceFingerprint()) ?? ""
        XCTAssertFalse(fp1.isEmpty)
        XCTAssertEqual(fp1, fp2, "fingerprint must be stable across calls")
        let regex = try! NSRegularExpression(pattern: "^[0-9a-f]{32}$")
        let range = NSRange(fp1.startIndex..., in: fp1)
        XCTAssertNotNil(regex.firstMatch(in: fp1, range: range), "expected 32-char lowercase hex, got \(fp1)")
    }
}
