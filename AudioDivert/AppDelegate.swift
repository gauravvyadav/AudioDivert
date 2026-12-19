import AppKit
import Combine
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    var isPinned: Bool = false {
        didSet {
            popover?.behavior = isPinned ? .applicationDefined : .transient
        }
    }

    private var cancellables = Set<AnyCancellable>()
    private lazy var inactiveMenuBarImage: NSImage = makeAudioDivertMenuBarImage(active: false)
    private lazy var activeMenuBarImage: NSImage = makeAudioDivertMenuBarImage(active: true)

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = iconImage
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.action = #selector(togglePopover)
            button.target = self
        }

        updateMenuBarIcon(activeRoutes: 0, allSpeakers: false, isMuted: false)

        let popover = NSPopover()
        popover.contentSize = NSSize(width: 420, height: 540)
        popover.behavior = isPinned ? .applicationDefined : .transient
        popover.contentViewController = NSHostingController(rootView: ContentView())
        self.popover = popover

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.togglePopover()
        }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        Task {
            await AudioRoutingEngine.shared.start()
            AudioMonitor.shared.startMonitoring()
        }

        Task { @MainActor [weak self] in
            AudioManager.shared.syncLaunchAtLoginState()
            UpdateManager.shared.startPeriodicChecks()
            self?.startObservingRoutes()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cancellables.removeAll()
        MainActor.assumeIsolated {
            UpdateManager.shared.stopPeriodicChecks()
            AudioManager.shared.stopPlayingAudioMonitor()
            AudioMonitor.shared.stopMonitoring()
            AudioRoutingEngine.shared.stopSync()
        }
    }

    // MARK: - Popover

    @objc func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown == true {
            popover?.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover?.contentViewController?.view.window?.makeKey()
        }
    }

    // MARK: - Menu Bar Icon

    @MainActor
    private func startObservingRoutes() {
        let manager = AudioManager.shared
        Publishers.CombineLatest3(
            manager.$routes.map { $0.filter(\.isRouted).count }.removeDuplicates(),
            manager.$allSpeakersMode.removeDuplicates(),
            manager.$isAllMuted.removeDuplicates()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] activeCount, allSpeakers, isMuted in
            self?.updateMenuBarIcon(activeRoutes: activeCount, allSpeakers: allSpeakers, isMuted: isMuted)
        }
        .store(in: &cancellables)
    }

    private func makeAudioDivertMenuBarImage(active: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let lineWidth: CGFloat = active ? 1.85 : 1.55

            // Incoming audio stem (left)
            let stem = NSBezierPath()
            stem.lineWidth = lineWidth
            stem.lineCapStyle = .round
            stem.move(to: NSPoint(x: 2.5, y: 9.0))
            stem.line(to: NSPoint(x: 7.5, y: 9.0))
            stem.stroke()

            // Source dot
            let dot = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 7.5, width: 3.0, height: 3.0))
            dot.fill()

            // Upper diverted branch
            let upper = NSBezierPath()
            upper.lineWidth = lineWidth
            upper.lineCapStyle = .round
            upper.lineJoinStyle = .round
            upper.move(to: NSPoint(x: 7.5, y: 9.0))
            upper.curve(to: NSPoint(x: 14.5, y: 13.8),
                        controlPoint1: NSPoint(x: 10.2, y: 9.0),
                        controlPoint2: NSPoint(x: 11.2, y: 13.8))
            upper.stroke()

            // Lower diverted branch
            let lower = NSBezierPath()
            lower.lineWidth = lineWidth
            lower.lineCapStyle = .round
            lower.lineJoinStyle = .round
            lower.move(to: NSPoint(x: 7.5, y: 9.0))
            lower.curve(to: NSPoint(x: 14.5, y: 4.2),
                        controlPoint1: NSPoint(x: 10.2, y: 9.0),
                        controlPoint2: NSPoint(x: 11.2, y: 4.2))
            lower.stroke()

            // Output speaker/node dots on right
            let topNode = NSBezierPath(ovalIn: NSRect(x: 13.5, y: 12.2, width: 3.2, height: 3.2))
            let botNode = NSBezierPath(ovalIn: NSRect(x: 13.5, y: 2.6, width: 3.2, height: 3.2))
            topNode.fill()
            botNode.fill()

            return true
        }
        image.isTemplate = true
        return image
    }

    func updateMenuBarIcon(activeRoutes: Int, allSpeakers: Bool = false, isMuted: Bool = false) {
        guard let button = statusItem?.button else { return }

        let isActive = (activeRoutes > 0 || allSpeakers) && !isMuted
        button.image = isActive ? activeMenuBarImage : inactiveMenuBarImage
        button.appearsDisabled = isMuted

        if activeRoutes > 0 {
            button.title = " \(activeRoutes)"
            button.imagePosition = .imageLeft
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }

        if isMuted {
            button.toolTip = "Audio Divert — All Muted"
        } else if allSpeakers {
            button.toolTip = "Audio Divert — Multi-Speaker active"
        } else {
            button.toolTip = activeRoutes == 0
                ? "Audio Divert — No active routes"
                : "Audio Divert — \(activeRoutes) active \(activeRoutes == 1 ? "route" : "routes")"
        }
    }
}
