import CoreAudio
import Foundation
import Combine
import UserNotifications
import AppKit
import os

@MainActor
final class AudioMonitor: NSObject, ObservableObject {
    static let shared = AudioMonitor()

    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    private var wakeTask: Task<Void, Never>?
    private var isMonitoring = false

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true
        addDeviceListListener()
        startAppMonitoring()
        startSleepWakeMonitoring()
        AppLog.monitor.info("Audio monitor started")
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        wakeTask?.cancel()
        wakeTask = nil
        removeDeviceListListener()
        stopSleepWakeMonitoring()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        AppLog.monitor.info("Audio monitor stopped")
    }

    // MARK: - Device List Changes (device plugged/unplugged)

    private func addDeviceListListener() {
        guard deviceListListenerBlock == nil else { return }
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                await self?.handleDeviceListChanged()
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID.systemObject,
            &propertyAddress,
            DispatchQueue.main,
            block
        )

        if status == noErr {
            deviceListListenerBlock = block
            AppLog.monitor.debug("Device list listener added")
        } else {
            AppLog.monitor.error("Failed to add device list listener: \(status)")
        }
    }

    private func removeDeviceListListener() {
        guard let block = deviceListListenerBlock else { return }
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID.systemObject,
            &propertyAddress,
            DispatchQueue.main,
            block
        )
        deviceListListenerBlock = nil
    }

    private func handleDeviceListChanged() async {
        let audioManager = AudioManager.shared
        let previousDeviceIDs = Set(audioManager.outputDevices.map(\.id))
        let currentDeviceIDs = Set(AudioObjectID.allDeviceIDs())

        var didModifyRoute = false
        for route in audioManager.routes where !route.outputDevices.isEmpty {
            let disconnected = route.outputDevices.filter { !currentDeviceIDs.contains($0.id) }
            guard !disconnected.isEmpty else { continue }

            let remaining = route.outputDevices.filter { currentDeviceIDs.contains($0.id) }
            if let index = audioManager.routes.firstIndex(where: { $0.id == route.id }) {
                audioManager.routes[index].outputDevices = remaining
                didModifyRoute = true
            }

            let disconnectedNames = disconnected.map(\.name).joined(separator: ", ")
            if remaining.isEmpty {
                AppLog.monitor.warning("Routed device(s) unplugged: \(disconnectedNames, privacy: .public) for \(route.app.name, privacy: .public)")
                await AudioRoutingEngine.shared.stopRouting(for: route.app)
                showNotification(
                    title: "Device Disconnected",
                    message: "\(disconnectedNames) was unplugged. \(route.app.name) is back on system default."
                )
            } else {
                AppLog.monitor.warning("Routed device unplugged: \(disconnectedNames, privacy: .public) for \(route.app.name, privacy: .public) — keeping \(remaining.count) speaker(s)")
                if let index = audioManager.routes.firstIndex(where: { $0.id == route.id }) {
                    audioManager.applyRoute(audioManager.routes[index])
                }
                showNotification(
                    title: "Device Disconnected",
                    message: "\(disconnectedNames) was unplugged. \(route.app.name) continues on the remaining selected speaker(s)."
                )
            }
        }

        if didModifyRoute {
            audioManager.saveRoutes()
        }

        audioManager.fetchDevices()
        let newDeviceIDs = Set(audioManager.outputDevices.map(\.id))

        // Only restart All Speakers / multi-speaker routes if real output speakers changed
        // (ignores private AudioDivert AggregateDevices created by ProcessTapSession)
        guard newDeviceIDs != previousDeviceIDs else { return }
        AppLog.monitor.info("Real output speaker list changed: \(previousDeviceIDs.count) → \(newDeviceIDs.count)")

        await AudioRoutingEngine.shared.restartAllSpeakersIfNeeded()
        for route in audioManager.routes where route.routeToAllSpeakers {
            audioManager.applyRoute(route)
        }
    }

    // MARK: - App Monitoring (detect when routed app launches/quits)

    private func startAppMonitoring() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        Task { @MainActor in
            AudioManager.shared.fetchRunningApps()
        }
    }

    @objc private func appDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }

        Task { @MainActor in
            let audioManager = AudioManager.shared
            let pid = app.processIdentifier

            AudioRoutingEngine.shared.removePendingRoute(for: pid)

            if let route = audioManager.routes.first(where: { $0.id == pid }),
               route.isRouted {
                AppLog.monitor.info("Routed app quit: \(route.app.name, privacy: .public)")
                await AudioRoutingEngine.shared.stopRouting(for: route.app)
            }

            audioManager.routes.removeAll { $0.id == pid }
            audioManager.saveRoutes()
        }
    }

    // MARK: - Notifications

    private func showNotification(title: String, message: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = message
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Sleep / Wake

    func startSleepWakeMonitoring() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        AppLog.monitor.debug("Sleep/wake monitoring started")
    }

    @objc private func handleSleep() {
        AppLog.monitor.info("Mac going to sleep — stopping taps")
        wakeTask?.cancel()
        wakeTask = nil
        AudioRoutingEngine.shared.stopSync()
    }

    @objc private func handleWake() {
        AppLog.monitor.info("Mac woke up — restoring audio taps")
        wakeTask?.cancel()
        wakeTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await AudioRoutingEngine.shared.start()
            AudioManager.shared.fetchDevices()
            AudioManager.shared.restoreRoutes(forceReapply: true)
        }
    }

    func stopSleepWakeMonitoring() {
        NSWorkspace.shared.notificationCenter.removeObserver(
            self,
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.removeObserver(
            self,
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }
}
