import AppKit
import QuotaBarCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: QuotaStore?
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = QuotaStore(
            claudeService: ClaudeQuotaService(),
            antigravityService: AntigravityQuotaService(),
            launchAtLogin: SystemLaunchAtLoginService()
        )
        self.store = store
        self.statusBarController = StatusBarController(store: store)
        store.startPolling()

        Task {
            await store.refresh(manual: false)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.stopPolling()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
