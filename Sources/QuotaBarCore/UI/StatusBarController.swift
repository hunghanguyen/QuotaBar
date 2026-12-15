import AppKit
import Combine
import SwiftUI

@MainActor
public final class StatusBarController: NSObject, NSPopoverDelegate {
    private let store: QuotaStore
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var cancellables = Set<AnyCancellable>()
    private var appearanceObservation: NSKeyValueObservation?
    private var lastCloseMouseDownEventNumber: Int?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?

    public init(
        store: QuotaStore,
        onQuit: (() -> Void)? = nil
    ) {
        self.store = store
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        let quitHandler = onQuit ?? {
            MainActor.assumeIsolated {
                NSApplication.shared.terminate(nil)
            }
        }

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(store: store, onQuit: quitHandler)
        )

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseDown])
            button.imagePosition = .imageOnly

            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.renderStatusItem()
                }
            }
        }

        Publishers.CombineLatest3(
            store.$claude,
            store.$antigravity,
            store.$showPercentageInMenuBar
        )
        .debounce(for: .milliseconds(16), scheduler: RunLoop.main)
        .sink { [weak self] _, _, _ in
            Task { @MainActor [weak self] in
                self?.renderStatusItem()
            }
        }
        .store(in: &cancellables)

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.store.handleSystemWake()
            }
        }

        renderStatusItem()
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    public func renderStatusItem() {
        guard let button = statusItem.button else {
            return
        }

        let isDarkAppearance = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let scale = button.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0

        let claudeItem = Self.makeRingItem(letter: "C", state: store.claude)
        let antigravityItem = Self.makeRingItem(letter: "A", state: store.antigravity)

        button.image = MenuBarRingRenderer.render(
            claude: claudeItem,
            antigravity: antigravityItem,
            showPercentage: store.showPercentageInMenuBar,
            isDarkAppearance: isDarkAppearance,
            scale: scale
        )
        button.toolTip = QuotaFormatting.tooltipText(
            claude: store.claude,
            antigravity: store.antigravity
        )
    }

    static func makeRingItem(letter: String, state: ProviderState) -> RingItem {
        guard let quota = state.quota else {
            return RingItem(
                letter: letter,
                remainingPercent: nil,
                severity: nil,
                hasError: state.errorMessage != nil
            )
        }
        return RingItem(
            letter: letter,
            remainingPercent: quota.fiveHour.remainingPercent,
            severity: quota.fiveHour.severity,
            hasError: state.errorMessage != nil
        )
    }

    public func popoverWillShow(_ notification: Notification) {
        Task { [weak self] in
            await self?.store.refresh(manual: true)
        }
    }

    public func popoverWillClose(_ notification: Notification) {
        if let event = NSApp.currentEvent, event.type == .leftMouseDown {
            lastCloseMouseDownEventNumber = event.eventNumber
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if let event = NSApp.currentEvent,
           event.type == .leftMouseDown,
           event.eventNumber == lastCloseMouseDownEventNumber
        {
            lastCloseMouseDownEventNumber = nil
            return
        }

        if popover.isShown {
            popover.performClose(sender)
            return
        }

        guard let button = statusItem.button else {
            return
        }

        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}
