import CoreAudio
import Foundation
import Combine
import Cocoa
import ServiceManagement
import os

struct AudioDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let isOutput: Bool
    let isInput: Bool
    let transportType: String // USB, Bluetooth, Built-in, etc.
}

struct AppAudioRoute: Identifiable {
    let id: pid_t  // use app pid instead of UUID
    var app: RunningApp
    var outputDevices: [AudioDevice] = []
    var routeToAllSpeakers: Bool = false
    var volume: Float = 1.0
    var isMuted: Bool = false

    var isRouted: Bool {
        routeToAllSpeakers || !outputDevices.isEmpty
    }

    var routeSummary: String {
        if routeToAllSpeakers {
            return "All Selected"
        }
        switch outputDevices.count {
        case 0: return "Default"
        case 1: return outputDevices[0].name
        default: return "\(outputDevices.count) speakers"
        }
    }
}

struct RunningApp: Identifiable {
    let id: pid_t
    let name: String
    let bundleIdentifier: String
    let icon: NSImage
}

@MainActor
final class AudioManager: NSObject, ObservableObject {
    @Published var outputDevices: [AudioDevice] = []
    @Published var selectedSpeakerIDs: Set<AudioDeviceID> = []
    @Published var routes: [AppAudioRoute] = []
    @Published var playingBundleIDs: Set<String> = []
    @Published var isAllMuted: Bool = false
    @Published var lastError: String?
    @Published private(set) var volumeRevision: Int = 0

    static let shared = AudioManager()

    private var playingPollTimer: Timer?
    private let volumeListenerQueue = DispatchQueue.global(qos: .userInteractive)
    private var softwareVolumes: [AudioDeviceID: Float] = [:]
    private var softwareMutes: [AudioDeviceID: Bool] = [:]
    private var volumeListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private var volumeCallbacks: [AudioDeviceID: () -> Void] = [:]

    private let routesKey = "savedRoutes"
    private let selectedSpeakerUIDsKey = "selectedSpeakerUIDs"
    private let selectedSpeakerNamesKey = "selectedSpeakerNames"

    private static let fallbackAppIcon: NSImage = {
        NSImage(systemSymbolName: "app.dashed", accessibilityDescription: "Application") ?? NSImage()
    }()

    override init() {
        super.init()
        fetchDevices()
        fetchRunningApps()
        startPlayingAudioMonitor()
    }

    // MARK: - Error Reporting

    func reportError(_ message: String) {
        lastError = message
    }

    func clearError() {
        lastError = nil
    }

    // MARK: - Live Playing Detection

    func startPlayingAudioMonitor() {
        refreshPlayingApps()
        playingPollTimer?.invalidate()
        playingPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPlayingApps()
            }
        }
    }

    func stopPlayingAudioMonitor() {
        playingPollTimer?.invalidate()
        playingPollTimer = nil
    }

    func refreshPlayingApps() {
        let processIDs = AudioObjectID.allProcessObjectIDs()
        guard !processIDs.isEmpty else { return }

        var active: Set<String> = []
        for objID in processIDs {
            guard let isRunning = objID.getUInt32Property(kAudioProcessPropertyIsRunningOutput),
                  isRunning != 0 else { continue }

            if let bid = objID.processBundleID() {
                active.insert(bid)
                if bid == "com.apple.WebKit.GPU" || bid == "com.apple.WebKit.WebContent" {
                    active.insert("com.apple.Safari")
                } else if bid.hasPrefix("com.google.Chrome.") {
                    active.insert("com.google.Chrome")
                }
            }
        }
        if playingBundleIDs != active {
            playingBundleIDs = active
        }
    }

    func isPlayingAudio(for app: RunningApp) -> Bool {
        let bid = app.bundleIdentifier
        if playingBundleIDs.contains(bid) { return true }
        if playingBundleIDs.contains(where: { $0.hasPrefix(bid + ".") }) { return true }
        if let host = bid.components(separatedBy: ".app.").first, host != bid,
           playingBundleIDs.contains(host) || playingBundleIDs.contains(where: { $0.hasPrefix(host + ".") }) {
            return true
        }
        return false
    }

    // MARK: - Devices

    func fetchDevices() {
        let deviceIDs = AudioObjectID.allDeviceIDs()
        let hiddenPrefixes = ["BlackHole", "CADefault", "ZoomAudioDevice", "Null Audio"]

        var devices: [AudioDevice] = []
        for id in deviceIDs {
            let name = id.deviceName()
            let isOutput = id.hasChannels(scope: kAudioDevicePropertyScopeOutput)
            let isInput = id.hasChannels(scope: kAudioDevicePropertyScopeInput)
            let transport = id.transportTypeName()
            let uid = id.deviceUID() ?? "\(name)-\(id)"

            let nameLower = name.lowercased()
            let isVirtualOrAggregate = transport == "Virtual" || transport == "Aggregate"
            let isMicOnly = nameLower.contains("microphone") || nameLower.hasSuffix(" mic") || nameLower.contains(" mic ")
            let shouldHide = isVirtualOrAggregate || isMicOnly || hiddenPrefixes.contains(where: { name.contains($0) })

            if isOutput && !shouldHide {
                devices.append(AudioDevice(
                    id: id,
                    uid: uid,
                    name: name,
                    isOutput: isOutput,
                    isInput: isInput,
                    transportType: transport
                ))
            }
        }

        self.outputDevices = devices
        loadSelectedSpeakers()
    }

    var selectedOutputDevices: [AudioDevice] {
        outputDevices.filter { selectedSpeakerIDs.contains($0.id) }
    }

    func toggleSpeakerSelection(_ deviceID: AudioDeviceID) {
        if selectedSpeakerIDs.contains(deviceID) {
            selectedSpeakerIDs.remove(deviceID)
        } else {
            selectedSpeakerIDs.insert(deviceID)
        }
        saveSelectedSpeakers()

        if allSpeakersMode {
            Task {
                await AudioRoutingEngine.shared.restartAllSpeakersIfNeeded()
            }
        }
        for route in routes where route.routeToAllSpeakers {
            applyRoute(route)
        }
    }

    private func saveSelectedSpeakers() {
        let selected = selectedOutputDevices
        UserDefaults.standard.set(selected.map(\.uid), forKey: selectedSpeakerUIDsKey)
        UserDefaults.standard.set(selected.map(\.name), forKey: selectedSpeakerNamesKey)
    }

    private func loadSelectedSpeakers() {
        if let savedUIDs = UserDefaults.standard.array(forKey: selectedSpeakerUIDsKey) as? [String] {
            let matched = outputDevices.filter { savedUIDs.contains($0.uid) }.map(\.id)
            selectedSpeakerIDs = Set(matched)
        } else if let savedNames = UserDefaults.standard.array(forKey: selectedSpeakerNamesKey) as? [String] {
            let matched = outputDevices.filter { savedNames.contains($0.name) }.map(\.id)
            selectedSpeakerIDs = Set(matched)
        } else {
            // Default: select all currently connected speakers on first launch
            selectedSpeakerIDs = Set(outputDevices.map(\.id))
        }
    }

    // MARK: - Running Apps & Routes

    func fetchRunningApps() {
        let workspace = NSWorkspace.shared
        let apps = workspace.runningApplications
            .filter { app in
                app.activationPolicy == .regular &&
                app.localizedName != nil &&
                app.bundleIdentifier != nil
            }
            .map { app in
                RunningApp(
                    id: app.processIdentifier,
                    name: app.localizedName ?? "Unknown",
                    bundleIdentifier: app.bundleIdentifier ?? "",
                    icon: app.icon ?? Self.fallbackAppIcon
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        var newlyAddedPIDs: Set<pid_t> = []
        for app in apps {
            if !self.routes.contains(where: { $0.id == app.id }) {
                self.routes.append(AppAudioRoute(id: app.id, app: app))
                newlyAddedPIDs.insert(app.id)
            }
        }

        let activePIDs = Set(apps.map(\.id))
        self.routes.removeAll { !activePIDs.contains($0.id) }

        if !newlyAddedPIDs.isEmpty {
            restoreRoutes(onlyForPIDs: newlyAddedPIDs)
        }
    }

    func setRouteDefault(for routeID: pid_t) {
        guard let index = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[index].routeToAllSpeakers = false
        routes[index].outputDevices = []
        applyRoute(routes[index])
        saveRoutes()
    }

    func toggleRouteDevice(_ device: AudioDevice, for routeID: pid_t) {
        guard let index = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[index].routeToAllSpeakers = false
        if let existingIdx = routes[index].outputDevices.firstIndex(where: { $0.id == device.id }) {
            routes[index].outputDevices.remove(at: existingIdx)
        } else {
            routes[index].outputDevices.append(device)
        }
        applyRoute(routes[index])
        saveRoutes()
    }

    func setRouteAllSpeakers(for routeID: pid_t) {
        guard let index = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[index].outputDevices = []
        routes[index].routeToAllSpeakers = true
        applyRoute(routes[index])
        saveRoutes()
    }

    func applyRoute(_ route: AppAudioRoute) {
        let targetName: String
        if route.routeToAllSpeakers {
            targetName = "All Speakers"
        } else if !route.outputDevices.isEmpty {
            targetName = route.outputDevices.map(\.name).joined(separator: ", ")
        } else {
            targetName = "default"
        }
        AppLog.routing.info("applyRoute: \(route.app.name, privacy: .public) → \(targetName, privacy: .public)")

        Task {
            do {
                if route.routeToAllSpeakers {
                    try await AudioRoutingEngine.shared.startRouting(app: route.app, toDevices: selectedOutputDevices)
                } else if !route.outputDevices.isEmpty {
                    try await AudioRoutingEngine.shared.startRouting(app: route.app, toDevices: route.outputDevices)
                } else {
                    await AudioRoutingEngine.shared.stopRouting(for: route.app)
                }
            } catch {
                AppLog.routing.error("applyRoute error for \(route.app.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                reportError("Couldn't route \(route.app.name): \(error.localizedDescription)")
                // Revert UI state on failure so the popover reflects actual routing state
                if let idx = routes.firstIndex(where: { $0.id == route.id }) {
                    routes[idx].outputDevices = []
                    routes[idx].routeToAllSpeakers = false
                    saveRoutes()
                }
            }
        }
    }

    // MARK: - All Speakers Mode

    @Published var allSpeakersMode: Bool = UserDefaults.standard.bool(forKey: "allSpeakersMode") {
        didSet {
            UserDefaults.standard.set(allSpeakersMode, forKey: "allSpeakersMode")
            let enabled = allSpeakersMode
            Task {
                await AudioRoutingEngine.shared.setAllSpeakersMode(enabled)
                if !enabled {
                    // Restore each app's saved per-app speaker route once Multi-Speaker turns off.
                    for route in routes where route.isRouted {
                        applyRoute(route)
                    }
                }
            }
        }
    }

    func appGain(for bundleID: String) -> Float {
        if let route = routes.first(where: { $0.app.bundleIdentifier == bundleID }) {
            return route.isMuted ? 0.0 : route.volume
        }
        return 1.0
    }

    func setAppVolume(_ volume: Float, for routeID: pid_t) {
        let clamped = max(0, min(1, volume))
        guard let idx = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[idx].volume = clamped
        if routes[idx].isMuted && clamped > 0 {
            routes[idx].isMuted = false
        }
        let gain = routes[idx].isMuted ? 0.0 : clamped
        AudioRoutingEngine.shared.updateAppGain(for: routeID, gain: gain)
        saveRoutes()
    }

    func toggleAppMute(for routeID: pid_t) {
        guard let idx = routes.firstIndex(where: { $0.id == routeID }) else { return }
        routes[idx].isMuted.toggle()
        let gain = routes[idx].isMuted ? 0.0 : routes[idx].volume
        AudioRoutingEngine.shared.updateAppGain(for: routeID, gain: gain)
        saveRoutes()
    }

    // MARK: - Persistence

    func saveRoutes() {
        let data = routes.compactMap { route -> [String: Any]? in
            if route.routeToAllSpeakers {
                return [
                    "appBundleID": route.app.bundleIdentifier,
                    "appName": route.app.name,
                    "allSpeakers": true,
                    "volume": route.volume,
                    "isMuted": route.isMuted
                ]
            }
            guard !route.outputDevices.isEmpty else { return nil }
            let encodedDevices: [[String: Any]] = route.outputDevices.map { device in
                [
                    "deviceUID": device.uid,
                    "deviceID": device.id,
                    "deviceName": device.name,
                    "transportType": device.transportType
                ]
            }
            return [
                "appBundleID": route.app.bundleIdentifier,
                "appName": route.app.name,
                "devices": encodedDevices,
                "volume": route.volume,
                "isMuted": route.isMuted
            ]
        }
        UserDefaults.standard.set(data, forKey: routesKey)
        AppLog.routing.debug("Saved \(data.count) route(s)")
    }

    private func resolveDevice(from entry: [String: Any]) -> AudioDevice? {
        let savedUID = entry["deviceUID"] as? String
        let savedID = (entry["deviceID"] as? NSNumber)?.uint32Value
        let savedName = entry["deviceName"] as? String

        return savedUID.flatMap { uid in outputDevices.first(where: { $0.uid == uid }) } ??
            savedID.flatMap { id in outputDevices.first(where: { $0.id == id }) } ??
            savedName.flatMap { name in outputDevices.first(where: { $0.name == name }) }
    }

    /// Restores saved routes. When `onlyForPIDs` is provided, only initializes
    /// routes for those PIDs so already-active Process Taps are not interrupted.
    /// When `forceReapply` is true (e.g. after system wake), reapplies all matching routes.
    func restoreRoutes(onlyForPIDs: Set<pid_t>? = nil, forceReapply: Bool = false) {
        guard let saved = UserDefaults.standard.array(forKey: routesKey) as? [[String: Any]] else { return }

        for entry in saved {
            guard let bundleID = entry["appBundleID"] as? String else { continue }
            guard let routeIndex = routes.firstIndex(where: { $0.app.bundleIdentifier == bundleID }) else {
                continue
            }

            let pid = routes[routeIndex].id
            if let onlyForPIDs, !onlyForPIDs.contains(pid) {
                continue
            }

            // Don't tear down an active tap unless explicitly forcing reapply (e.g., wake from sleep)
            if !forceReapply && AudioRoutingEngine.shared.isActivelyRouted(pid: pid) {
                continue
            }

            let savedVol = (entry["volume"] as? NSNumber)?.floatValue ?? 1.0
            let savedMute = entry["isMuted"] as? Bool ?? false
            routes[routeIndex].volume = max(0, min(1, savedVol))
            routes[routeIndex].isMuted = savedMute

            if entry["allSpeakers"] as? Bool == true {
                routes[routeIndex].outputDevices = []
                routes[routeIndex].routeToAllSpeakers = true
                applyRoute(routes[routeIndex])
                continue
            }

            var matchedDevices: [AudioDevice] = []
            if let savedDevices = entry["devices"] as? [[String: Any]] {
                for deviceEntry in savedDevices {
                    if let matched = resolveDevice(from: deviceEntry),
                       !matchedDevices.contains(where: { $0.id == matched.id }) {
                        matchedDevices.append(matched)
                    }
                }
            } else if let matched = resolveDevice(from: entry) {
                // Backwards compatibility with legacy single-device saved route format
                matchedDevices.append(matched)
            }

            guard !matchedDevices.isEmpty else {
                AppLog.routing.info("No saved output devices connected — skipping \(bundleID, privacy: .public)")
                continue
            }

            routes[routeIndex].outputDevices = matchedDevices
            routes[routeIndex].routeToAllSpeakers = false
            applyRoute(routes[routeIndex])
        }
    }

    // MARK: - Volume Control

    func effectiveGain(for deviceID: AudioDeviceID) -> Float {
        if supportsVolumeControl(deviceID) {
            return 1.0
        }
        if softwareMutes[deviceID] == true {
            return 0.0
        }
        return softwareVolumes[deviceID] ?? 0.5
    }

    func getVolume(for deviceID: AudioDeviceID) -> Float? {
        if !supportsVolumeControl(deviceID) {
            return softwareVolumes[deviceID] ?? 0.5
        }
        return deviceID.getFloat32Property(
            kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) ?? deviceID.getFloat32Property(
            kAudioDevicePropertyVolumeScalar,
            scope: kAudioDevicePropertyScopeOutput,
            element: 1
        )
    }

    func setVolume(_ volume: Float, for deviceID: AudioDeviceID) {
        let clamped = max(0, min(1, volume))
        if !supportsVolumeControl(deviceID) {
            softwareVolumes[deviceID] = clamped
            let effective = (softwareMutes[deviceID] == true) ? 0.0 : clamped
            AudioRoutingEngine.shared.updateGain(for: deviceID, gain: effective)
            volumeRevision &+= 1
            return
        }

        var vol = Float32(clamped)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectSetPropertyData(
            deviceID,
            &propertyAddress,
            0, nil,
            UInt32(MemoryLayout<Float32>.size),
            &vol
        )

        if status != noErr {
            propertyAddress.mElement = 1
            AudioObjectSetPropertyData(deviceID, &propertyAddress, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
            propertyAddress.mElement = 2
            AudioObjectSetPropertyData(deviceID, &propertyAddress, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
        }
    }

    func isMuted(_ deviceID: AudioDeviceID) -> Bool {
        if !supportsVolumeControl(deviceID) {
            return softwareMutes[deviceID] ?? false
        }
        return deviceID.getUInt32Property(
            kAudioDevicePropertyMute,
            scope: kAudioDevicePropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ) == 1
    }

    func toggleMuteAll() {
        isAllMuted.toggle()
        AudioRoutingEngine.shared.setGlobalMute(isAllMuted)
        for device in outputDevices {
            setMute(isAllMuted, for: device.id)
        }
        volumeRevision &+= 1
    }

    func setMute(_ muted: Bool, for deviceID: AudioDeviceID) {
        if !supportsVolumeControl(deviceID) {
            softwareMutes[deviceID] = muted
            AudioRoutingEngine.shared.updateGain(for: deviceID, gain: muted ? 0.0 : (softwareVolumes[deviceID] ?? 0.5))
            volumeRevision &+= 1
            return
        }
        var m: UInt32 = muted ? 1 : 0
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectSetPropertyData(
            deviceID,
            &propertyAddress,
            0, nil,
            UInt32(MemoryLayout<UInt32>.size),
            &m
        )
    }

    func toggleMute(for deviceID: AudioDeviceID) {
        if !supportsVolumeControl(deviceID) {
            let nextMute = !(softwareMutes[deviceID] ?? false)
            softwareMutes[deviceID] = nextMute
            AudioRoutingEngine.shared.updateGain(for: deviceID, gain: nextMute ? 0.0 : (softwareVolumes[deviceID] ?? 0.5))
            volumeRevision &+= 1
            return
        }
        setMute(!isMuted(deviceID), for: deviceID)
    }

    func supportsVolumeControl(_ deviceID: AudioDeviceID) -> Bool {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &propertyAddress) { return true }
        propertyAddress.mElement = 1
        return AudioObjectHasProperty(deviceID, &propertyAddress)
    }

    // MARK: - Per-Device Volume Listeners

    func startVolumeListening(for deviceID: AudioDeviceID, onChange: @escaping () -> Void) {
        stopVolumeListening(for: deviceID)
        volumeCallbacks[deviceID] = onChange

        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.volumeCallbacks[deviceID]?()
            }
        }

        AudioObjectAddPropertyListenerBlock(deviceID, &volumeAddress, volumeListenerQueue, listener)
        AudioObjectAddPropertyListenerBlock(deviceID, &muteAddress, volumeListenerQueue, listener)

        volumeListeners[deviceID] = listener
    }

    func stopVolumeListening(for deviceID: AudioDeviceID) {
        guard let listener = volumeListeners.removeValue(forKey: deviceID) else { return }

        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )

        AudioObjectRemovePropertyListenerBlock(deviceID, &volumeAddress, volumeListenerQueue, listener)
        AudioObjectRemovePropertyListenerBlock(deviceID, &muteAddress, volumeListenerQueue, listener)

        volumeCallbacks.removeValue(forKey: deviceID)
    }

    // MARK: - Launch at Login

    private var isSyncingLaunchAtLogin = false

    @Published var launchAtLogin: Bool = UserDefaults.standard.bool(forKey: "launchAtLogin") {
        didSet {
            UserDefaults.standard.set(launchAtLogin, forKey: "launchAtLogin")
            guard !isSyncingLaunchAtLogin else { return }
            setLaunchAtLogin(launchAtLogin)
        }
    }

    private func setLaunchAtLogin(_ enable: Bool) {
        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            do {
                if enable {
                    guard status != .enabled else { return }
                    try SMAppService.mainApp.register()
                    AppLog.app.info("Registered launch at login")
                } else {
                    guard status == .enabled || status == .requiresApproval else { return }
                    try SMAppService.mainApp.unregister()
                    AppLog.app.info("Unregistered launch at login")
                }
            } catch {
                AppLog.app.error("Login item error: \(error.localizedDescription, privacy: .public)")
                isSyncingLaunchAtLogin = true
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
                isSyncingLaunchAtLogin = false

                let inApplications = Bundle.main.bundleURL.path.hasPrefix("/Applications/")
                if !inApplications {
                    reportError("Move AudioDivert.app to /Applications to change Launch at Login.")
                } else {
                    reportError("Couldn't update Launch at Login: \(error.localizedDescription)")
                }
            }
        }
    }

    func syncLaunchAtLoginState() {
        if #available(macOS 13.0, *) {
            let isRegistered = SMAppService.mainApp.status == .enabled
            if launchAtLogin != isRegistered {
                isSyncingLaunchAtLogin = true
                launchAtLogin = isRegistered
                isSyncingLaunchAtLogin = false
            }
        }
    }
}
