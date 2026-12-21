import AppKit

/// Shows RAMnotes in the Dock, the menu bar, or both, as `AppPresence` says.
/// The Dock icon is the activation policy: only a regular app gets a Dock icon and a main menu.
@MainActor
final class AppPresenceController {
    private let makeMenu: () -> NSMenu
    private var statusItem: NSStatusItem?
    private var pendingDockRemoval: NSObjectProtocol?

    init(makeMenu: @escaping () -> NSMenu) { self.makeMenu = makeMenu }

    func apply(_ presence: AppPresence) {
        applyMenuBarIcon(presence.showsMenuBarIcon)
        applyDockIcon(presence.showsDockIcon)
    }

    private func applyMenuBarIcon(_ visible: Bool) {
        if !visible, let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        } else if visible, statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            // MenuBarIcon is a template PDF from the Sketch file's icons page.
            let image = NSImage(named: "MenuBarIcon")
            image?.isTemplate = true
            image?.accessibilityDescription = "RAMnotes"
            item.button?.image = image
            item.button?.setAccessibilityIdentifier("RAMnotes menu bar extra")
            item.menu = makeMenu()
            statusItem = item
        }
    }

    private func applyDockIcon(_ visible: Bool) {
        cancelPendingDockRemoval()
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        guard !visible else {
            let wasActive = NSApp.isActive
            NSApp.setActivationPolicy(.regular)
            // The main menu stays stale until the next activation.
            if wasActive { DispatchQueue.main.async { NSApp.activate() } }
            return
        }
        guard NSApp.isActive else {
            NSApp.setActivationPolicy(.accessory)
            return
        }
        // Leaving the regular policy deactivates the app, and macOS ignores a request to activate
        // again, so the Settings window would lose focus. Remove the Dock icon once the user
        // switches to another app instead.
        pendingDockRemoval = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancelPendingDockRemoval()
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private func cancelPendingDockRemoval() {
        guard let pendingDockRemoval else { return }
        NotificationCenter.default.removeObserver(pendingDockRemoval)
        self.pendingDockRemoval = nil
    }
}
