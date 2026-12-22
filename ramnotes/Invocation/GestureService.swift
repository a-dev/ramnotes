import AppKit

struct MenuBarScrollFilter {
    enum Action: Equatable { case toggle, toggleWithList }
    private enum Axis { case vertical, horizontal }
    var horizontalEnabled = false
    private var axis: Axis?
    var threshold = 24.0
    var cooldown = 0.4
    private var toggledInGesture = false
    private var travel: [(point: CGPoint, delta: Double)] = []
    private var lastEvent = -Double.infinity
    private var lastAction = -Double.infinity
    private var distance: Double { travel.reduce(0) { $0 + $1.delta } }

    /// `menuBars` is costly to read, so it is read only when a scroll would otherwise trigger.
    mutating func receive(point: CGPoint, nearTop: Bool = true, menuBars: @autoclosure () -> [CGRect],
                          deltaX: Double, deltaY: Double, inverted: Bool, precise: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase, time: Double) -> Action? {
        // Some precise mice report no phases. For them, a pause starts a new scroll.
        let phaseless = phase.isEmpty && momentum.isEmpty
        let paused = time - lastEvent >= cooldown
        lastEvent = time
        if phase.contains(.began) || !phase.intersection([.ended, .cancelled]).isEmpty || (phaseless && paused) {
            toggledInGesture = false
            travel = []
            axis = nil
        }
        guard nearTop, precise, momentum.isEmpty,
              phaseless || !phase.intersection([.began, .changed, .stationary]).isEmpty else { travel = []; return nil }
        guard !toggledInGesture, time - lastAction >= cooldown else { travel = []; return nil }
        if axis == nil {
            let x = abs(deltaX), y = abs(deltaY)
            if x == 0 && y == 0 { return nil }
            if x >= 1.5 * y { axis = .horizontal }
            else if y >= 1.5 * x { axis = .vertical }
            else { return nil }
        }
        guard let axis, axis != .horizontal || horizontalEnabled else { return nil }
        let delta = axis == .horizontal ? deltaX : deltaY
        let down = inverted ? delta : -delta
        if phase.contains(.began) || down * distance < 0 { travel = [] }
        travel.append((point, down))
        guard abs(distance) >= threshold else { return nil }
        // Only the travel since the pointer was last outside a menu bar counts.
        let bars = menuBars()
        if let outside = travel.lastIndex(where: { step in
            !bars.contains { step.point.x >= $0.minX && step.point.x <= $0.maxX && step.point.y >= $0.minY && step.point.y <= $0.maxY }
        }) {
            travel.removeFirst(outside + 1)
            guard abs(distance) >= threshold else { return nil }
        }
        toggledInGesture = true
        travel = []
        lastAction = time
        return axis == .vertical ? .toggle : .toggleWithList
    }
}

@MainActor
final class GestureService {
    nonisolated(unsafe) private var global: Any?
    nonisolated(unsafe) private var local: Any?
    private var filter = MenuBarScrollFilter()
    private(set) var status = String(localized: "Menu-bar scroll is off.", comment: "Settings status when the menu bar scroll gesture is off")
    var invoke: ((MenuBarScrollFilter.Action) -> Void)?
    deinit {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
    }
    func start(enabled: Bool, horizontal: Bool) {
        stop()
        filter.horizontalEnabled = horizontal
        guard enabled else { return }
        global = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
            return event
        }
        if global == nil || local == nil {
            stop()
            status = String(localized: "Menu-bar scroll monitor is unavailable. Check macOS access restrictions, then turn the gesture off and on. Manual reopen and shortcut remain available.", comment: "Settings status when macOS blocks the scroll gesture monitor")
        } else { status = "" }
    }
    func stop() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        global = nil; local = nil; filter = MenuBarScrollFilter()
        status = String(localized: "Menu-bar scroll is off.", comment: "Settings status when the menu bar scroll gesture is off")
    }
    /// The menu bars on screen, in AppKit coordinates. A full-screen space with a hidden menu bar,
    /// or a display without its own menu bar, has none. Reading window bounds needs no permission.
    static func menuBarFrames(windows: [[String: Any]], primaryHeight: CGFloat) -> [CGRect] {
        windows.compactMap { window in
            guard window[kCGWindowOwnerName as String] as? String == "Window Server",
                  window[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.mainMenuWindow)),
                  window[kCGWindowAlpha as String] as? Double ?? 0 > 0,
                  let value = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: value) else { return nil }
            // Window bounds start at the top of the primary display.
            return CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
        }
    }
    private static func visibleMenuBars() -> [CGRect] {
        guard let primary = NSScreen.screens.first,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return menuBarFrames(windows: windows, primaryHeight: primary.frame.maxY)
    }
    var isListening: Bool { global != nil && local != nil }
    private func receive(_ event: NSEvent) {
        // A global monitor misses this app's own events. The local monitor catches those.
        // Track all gesture phases.
        let pointer = NSEvent.mouseLocation
        func barHeight(_ screen: NSScreen) -> CGFloat { max(NSStatusBar.system.thickness, screen.safeAreaInsets.top) }
        // A cheap check before the window lookup. A menu bar can be some points taller than the status bar.
        let nearTop = NSScreen.screens.contains { pointer.y >= $0.frame.maxY - barHeight($0) - 16 }
        if let action = filter.receive(point: pointer, nearTop: nearTop, menuBars: Self.visibleMenuBars(), deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
            inverted: event.isDirectionInvertedFromDevice, precise: event.hasPreciseScrollingDeltas,
            phase: event.phase, momentum: event.momentumPhase, time: event.timestamp) { invoke?(action) }
    }
}
