import SwiftUI

/// Reusable activation card: code input, activate button, and store link.
/// Shared by the settings page and the mandatory activation gate so the UI
/// and copy never diverge.
struct ActivationCardView: View {
    @StateObject private var sub = SubscriptionManager.shared
    @State private var code = ""

    /// Invoked once activation succeeds. The mandatory gate uses this to close
    /// itself immediately instead of waiting for a status poll.
    var onActivated: (() -> Void)? = nil

    private var buyLink: URL? {
        // Placeholder store URL; replace with the operator's store landing page.
        URL(string: "https://crewdeck.app/subscribe")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.shared["subscription_enter_code"]).font(.system(size: 14, weight: .medium))
            TextField(L10n.shared["subscription_code_placeholder"], text: $code)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
            Button(action: {
                Task {
                    await sub.activate(code: code)
                    if sub.status.isActive { onActivated?() }
                }
            }) {
                if sub.isChecking {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Text(L10n.shared["subscription_activate"])
                }
            }
            .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || sub.isChecking)
            .buttonStyle(.borderedProminent)
            .tint(.blue)

            if let err = sub.lastError {
                Text(err.errorDescription ?? "激活失败，请检查网络或验证服务器地址")
                    .font(.system(size: 12))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let link = buyLink {
                Link(L10n.shared["subscription_buy"], destination: link)
                    .font(.system(size: 13))
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}

/// "Subscription & Activation" settings page. Lets the user enter an activation
/// code, shows current subscription state, and provides a deactivate action.
struct SubscriptionPage: View {
    @StateObject private var sub = SubscriptionManager.shared
    @State private var showCopied = false
    @AppStorage(SettingsKey.subscriptionVerifyBaseURL) private var verifyBaseURL = ""

    private var statusText: String {
        switch sub.status {
        case .unactivated: return "未激活"
        case .active(let plan, let exp): return "已激活 · \(planLabel(plan)) · 到期 \(fmt(exp))"
        case .expiringSoon(let plan, let exp): return "即将到期 · \(planLabel(plan)) · \(fmt(exp))"
        case .expired: return "已过期"
        case .offlineGrace(let plan, let exp): return "离线宽限 · \(planLabel(plan)) · \(fmt(exp))"
        case .rejected(let reason): return "已失效 · \(reason)"
        }
    }

    private var statusColor: Color {
        switch sub.status {
        case .unactivated, .expired, .rejected: return .red
        case .expiringSoon: return .orange
        case .offlineGrace: return .gray
        case .active: return .green
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header

                statusCard

                if case .unactivated = sub.status {
                    ActivationCardView()
                } else {
                    manageCard
                }

                advancedDisclosure
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.shared["subscription_title"])
                .font(.system(size: 20, weight: .semibold))
            Text(L10n.shared["subscription_subtitle"])
                .font(.system(size: 13))
                .foregroundColor(.secondary)
        }
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 22))
                .foregroundColor(statusColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(statusText).font(.system(size: 14, weight: .medium))
                if let err = sub.lastError {
                    Text(err.localizedDescription).font(.system(size: 12)).foregroundColor(.red)
                }
            }
            Spacer()
            if sub.isChecking {
                ProgressView().scaleEffect(0.7)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .quaternaryLabelColor).opacity(0.25)))
    }

    private var manageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(role: .destructive, action: { sub.deactivate() }) {
                Text(L10n.shared["subscription_deactivate"])
            }
            .buttonStyle(.bordered)
            Text(L10n.shared["subscription_deactivate_hint"])
                .font(.system(size: 12)).foregroundColor(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }

    private var advancedDisclosure: some View {
        DisclosureGroup(L10n.shared["subscription_advanced"]) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(L10n.shared["subscription_verify_url"], text: $verifyBaseURL)
                    .textFieldStyle(.roundedBorder)
                Text(L10n.shared["subscription_verify_hint"])
                    .font(.system(size: 12)).foregroundColor(.secondary)

                HStack(spacing: 12) {
                    Button(L10n.shared["subscription_view_log"]) { openLog() }
                        .controlSize(.small)
                    Button(L10n.shared["subscription_export_log"]) { exportLog() }
                        .controlSize(.small)
                }
                .padding(.top, 4)
            }
            .padding(.top, 8)
        }
    }

    private func openLog() {
        guard let url = SubLogger.shared.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func exportLog() {
        guard let url = SubLogger.shared.fileURL else { return }
        let picker = NSSavePanel()
        picker.nameFieldStringValue = "crewdeck-subscription.log"
        picker.begin { response in
            if response == .OK, let dest = picker.url {
                try? FileManager.default.copyItem(at: url, to: dest)
            }
        }
    }

    private func planLabel(_ plan: SubscriptionPlan) -> String {
        switch plan {
        case .none: return "—"
        case .monthly: return "月付"
        case .yearly: return "年付"
        case .lifetime: return "终身"
        case .trial: return L10n.shared["subscription_plan_trial"]
        }
    }

    private func fmt(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }
}
