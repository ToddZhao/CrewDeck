import AppKit
import SwiftUI

/// A mandatory, modal activation gate shown at launch when the app is not yet
/// activated (unactivated or expired). The user must enter a valid activation
/// code before the main panel is revealed. The window intentionally has no
/// close button and ignores Escape so it cannot be dismissed without activating.
@MainActor
final class ActivationGateWindow: NSObject {
    static let shared = ActivationGateWindow()

    private var window: NSWindow?
    private var statusObserver: NSObjectProtocol?

    /// Called once when the user successfully activates, so the AppDelegate can
    /// reveal the main panel and tear down the gate.
    var onActivated: (() -> Void)?

    private override init() { super.init() }

    var isPresented: Bool { window != nil }

    func present() {
        guard window == nil else {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // Regular activation policy so the gate can take focus and show above
        // everything. We keep the accessory fallback for the main panel intact.
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = SettingsWindowController.bundleAppIcon()

        let root = ActivationGateView()
        let hostingView = NSHostingView(rootView: root)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenW = screen?.frame.width ?? 1440
        let screenH = screen?.frame.height ?? 900
        let winW = min(460, screenW * 0.5)
        let winH = min(440, screenH * 0.6)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: winW, height: winH),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = hostingView
        window.contentMinSize = NSSize(width: 380, height: 360)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Hide the close (and minimize) buttons so the gate cannot be dismissed
        // without activating.
        for button in [NSWindow.ButtonType.closeButton, NSWindow.ButtonType.miniaturizeButton, NSWindow.ButtonType.zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }

        // Status-driven dismissal: when the subscription becomes active (via the
        // card's onActivated callback, or as a fallback poll), close the gate and
        // reveal the main panel.
        observeStatus(for: window)

        self.window = window
    }

    /// Called by the activation card when the user successfully activates.
    func notifyActivated() {
        dismissAndActivate()
    }

    private func observeStatus(for window: NSWindow) {
        // The gate has no close button and ignores Escape, so it cannot be
        // dismissed by the user; we don't need a willClose cleanup observer.
        // Dismissal is primarily event-driven (card.onActivated), with this poll
        // as a fallback in case the callback is missed.
        clearStatusObserver()

        Task { @MainActor [weak self] in
            guard let self else { return }
            while self.window != nil {
                if SubscriptionManager.shared.status.isActive {
                    self.dismissAndActivate()
                    return
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func clearStatusObserver() {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
            self.statusObserver = nil
        }
    }

    private func dismissAndActivate() {
        guard let window else { return }
        window.orderOut(nil)
        self.window = nil
        clearStatusObserver()
        onActivated?()
        onActivated = nil
        // Restore accessory policy so the main panel behaves as a menu-bar app.
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Force-close (e.g. if activation state is reset); does not trigger reveal.
    func forceClose() {
        window?.orderOut(nil)
        window = nil
        clearStatusObserver()
    }
}

/// The SwiftUI content of the activation gate: brand header plus the shared
/// activation card. No navigation chrome, no way to skip.
private struct ActivationGateView: View {
    @AppStorage(SettingsKey.subscriptionVerifyBaseURL) private var verifyBaseURL = ""
    @State private var showAdvanced = false

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                Image(nsImage: SettingsWindowController.bundleAppIcon())
                    .resizable()
                    .frame(width: 64, height: 64)
                    .cornerRadius(14)
                Text(L10n.shared["app_name"])
                    .font(.system(size: 22, weight: .semibold))
                Text(L10n.shared["activation_gate_subtitle"])
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }

            ActivationCardView(onActivated: { ActivationGateWindow.shared.notifyActivated() })
                .frame(maxWidth: 360)

            DisclosureGroup(L10n.shared["subscription_advanced"], isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(L10n.shared["subscription_verify_url"], text: $verifyBaseURL)
                        .textFieldStyle(.roundedBorder)
                    Text(L10n.shared["subscription_verify_hint"])
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        Button(L10n.shared["subscription_recheck"]) {
                            Task { await SubscriptionManager.shared.verifyNow() }
                        }
                        .controlSize(.small)
                        Button(L10n.shared["subscription_view_log"]) { openLog() }
                            .controlSize(.small)
                    }
                }
                .padding(.top, 8)
            }
            .frame(maxWidth: 360)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func openLog() {
        guard let url = SubLogger.shared.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
