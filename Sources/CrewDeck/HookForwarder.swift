import Foundation

/// Business events that CrewDeck reports to the operator's own webhook
/// endpoint (reusing the existing Settings `webhookEnabled` / `webhookURL`).
/// Distinct from `HookServer.forwardEventToWebhook`, which forwards raw agent
/// hook events — this enum covers subscription lifecycle events used for
/// activation analytics and anti-abuse.
enum HookForwardEvent: String {
    case subscriptionActivated
    case subscriptionDeactivated
    case subscriptionHeartbeat
}

/// Forwards subscription/business events to the configured webhook with
/// exponential backoff (max 3 attempts). Failures are swallowed — a flaky
/// receiver must never block the app.
@MainActor
final class HookForwarder {
    static let shared = HookForwarder()

    private let maxAttempts = 3
    private let baseDelay: UInt64 = 1_000_000_000  // 1s

    private init() {}

    /// Report a business event. No-op when webhook forwarding is disabled.
    func report(_ event: HookForwardEvent, payload: [String: Any]) {
        let enabled = UserDefaults.standard.bool(forKey: SettingsKey.webhookEnabled)
        guard enabled else { return }
        let urlString = (UserDefaults.standard.string(forKey: SettingsKey.webhookURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = URL(string: urlString), !urlString.isEmpty else { return }

        var body: [String: Any] = payload
        body["type"] = event.rawValue
        body["app_version"] = AppVersion.current
        body["ts"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }

        Task {
            await sendWithRetry(endpoint: endpoint, data: data, attempt: 1)
        }
    }

    private func sendWithRetry(endpoint: URL, data: Data, attempt: Int) async {
        do {
            var request = URLRequest(url: endpoint, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("CrewDeck-Webhook/1.0", forHTTPHeaderField: "User-Agent")
            request.httpBody = data
            let (_, _) = try await URLSession.shared.data(for: request)
            // Success.
        } catch {
            if attempt < maxAttempts {
                let delay = baseDelay * UInt64(pow(2.0, Double(attempt - 1)))
                try? await Task.sleep(nanoseconds: delay)
                await sendWithRetry(endpoint: endpoint, data: data, attempt: attempt + 1)
            }
            // Final failure: swallow.
        }
    }
}
