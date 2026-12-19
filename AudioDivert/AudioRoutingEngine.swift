import Darwin
@preconcurrency import CoreAudio
import Foundation
import os

@MainActor
final class AudioRoutingEngine: NSObject {
    static let shared = AudioRoutingEngine()

    private var activeTaps: [pid_t: ProcessTapSession] = [:]
    private var routeGenerations: [pid_t: Int] = [:]
    private var pendingRoutes: [pid_t: (app: RunningApp, devices: [AudioDevice])] = [:]
    private var globalAllSpeakersTap: ProcessTapSession?
    private var allSpeakersGeneration: Int = 0
    private var processListenerBlock: AudioObjectPropertyListenerBlock?
    private let tapQueue = DispatchQueue(label: "com.gauravvyadav.audiodivert.tapQueue", qos: .userInitiated)

    // MARK: - App Lifecycle

    func start() async {
        AppLog.routing.info("AudioRoutingEngine ready")
        addProcessObjectListListener()
        if AudioManager.shared.allSpeakersMode {
            await setAllSpeakersMode(true)
        }
    }

    func stop() async {
        pendingRoutes.removeAll()
        routeGenerations.removeAll()
        let tapsToStop = Array(activeTaps.values)
        activeTaps.removeAll()
        let globalTap = globalAllSpeakersTap
        globalAllSpeakersTap = nil

        await withCheckedContinuation { continuation in
            tapQueue.async {
                tapsToStop.forEach { $0.stop() }
                globalTap?.stop()
                continuation.resume()
            }
        }
    }

    func stopSync() {
        pendingRoutes.removeAll()
        routeGenerations.removeAll()
        let tapsToStop = Array(activeTaps.values)
        activeTaps.removeAll()
        let globalTap = globalAllSpeakersTap
        globalAllSpeakersTap = nil

        tapQueue.async {
            tapsToStop.forEach { $0.stop() }
            globalTap?.stop()
        }
    }

    // MARK: - Global All Speakers Mode

    func setAllSpeakersMode(_ enabled: Bool) async {
        allSpeakersGeneration += 1
        let gen = allSpeakersGeneration

        let oldGlobal = globalAllSpeakersTap
        globalAllSpeakersTap = nil

        if let oldGlobal {
            await stopSessionOffMain(oldGlobal)
        }

        guard enabled, gen == allSpeakersGeneration else {
            AppLog.routing.info("All Speakers mode: OFF")
            return
        }

        // Suspend any active per-app single-speaker taps so Multi-Speaker routes ALL apps
        // (including apps with a saved per-app speaker) without double playback or exclusions.
        let suspendedTaps = Array(activeTaps.values)
        activeTaps.removeAll()
        pendingRoutes.removeAll()
        routeGenerations.removeAll()
        if !suspendedTaps.isEmpty {
            await withCheckedContinuation { continuation in
                tapQueue.async {
                    suspendedTaps.forEach { $0.stop() }
                    continuation.resume()
                }
            }
            AppLog.routing.info("Suspended \(suspendedTaps.count) per-app tap(s) for Multi-Speaker mode")
        }

        let targetDevices = AudioManager.shared.selectedOutputDevices
        let targetIDs = targetDevices.map(\.id)
        let gains = targetIDs.map { AudioManager.shared.effectiveGain(for: $0) }
        guard !targetIDs.isEmpty else {
            AppLog.routing.warning("Multi-Speaker skipped: no speakers selected")
            return
        }

        // Only exclude our own process to prevent feedback; all other apps play on all selected speakers.
        let excludedObjects = processObjectIDs(forPID: ProcessInfo.processInfo.processIdentifier, bundleID: nil)

        if #available(macOS 14.2, *) {
            let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedObjects)
            tapDesc.uuid = UUID()
            tapDesc.name = "AudioDivert-AllSpeakers"
            tapDesc.muteBehavior = .mutedWhenTapped
            tapDesc.isPrivate = true

            let initialGlobalMute = AudioManager.shared.isAllMuted
            do {
                let session = try await createSessionOffMain(
                    tapDescription: tapDesc,
                    targetDeviceIDs: targetIDs,
                    initialGains: gains,
                    initialAppGain: 1.0,
                    initialGlobalMute: initialGlobalMute,
                    label: "All Speakers"
                )
                if gen == allSpeakersGeneration && AudioManager.shared.allSpeakersMode {
                    globalAllSpeakersTap = session
                    AppLog.routing.info("All Speakers tap started → \(targetIDs.count) speaker(s)")
                } else {
                    tapQueue.async { session.stop() }
                }
            } catch {
                AppLog.routing.error("Failed to start All Speakers tap: \(error.localizedDescription, privacy: .public)")
                AudioManager.shared.reportError("Couldn't start Multi-Speaker routing: \(error.localizedDescription)")
            }
        }
    }

    func updateGain(for deviceID: AudioDeviceID, gain: Float) {
        globalAllSpeakersTap?.setGain(gain, for: deviceID)
        for session in activeTaps.values {
            session.setGain(gain, for: deviceID)
        }
    }

    func updateAppGain(for pid: pid_t, gain: Float) {
        activeTaps[pid]?.setAppGain(gain)
    }

    func setGlobalMute(_ muted: Bool) {
        globalAllSpeakersTap?.setGlobalMute(muted)
        for session in activeTaps.values {
            session.setGlobalMute(muted)
        }
    }

    func restartAllSpeakersIfNeeded() async {
        if AudioManager.shared.allSpeakersMode {
            await setAllSpeakersMode(true)
        }
    }

    func isActivelyRouted(pid: pid_t) -> Bool {
        activeTaps[pid] != nil || pendingRoutes[pid] != nil
    }

    // MARK: - Per-App Routing

    func startRouting(app: RunningApp, to device: AudioDevice) async throws {
        try await startRouting(app: app, toDevices: [device])
    }

    func startRouting(app: RunningApp, toDevices devices: [AudioDevice]) async throws {
        // When Multi-Speaker mode is active, all audio is routed globally to all selected speakers.
        // Keep the user's per-app route saved so it automatically resumes when Multi-Speaker turns off.
        if AudioManager.shared.allSpeakersMode {
            AppLog.routing.info("Multi-Speaker active — deferring per-app tap for \(app.name, privacy: .public)")
            return
        }

        let nextGen = (routeGenerations[app.id] ?? 0) + 1
        routeGenerations[app.id] = nextGen

        await stopRouting(for: app, refreshAllSpeakers: false)

        // Check if superseded while stopping the previous session
        guard routeGenerations[app.id] == nextGen else { return }

        let targetIDs = devices.map(\.id)
        guard !targetIDs.isEmpty else {
            AppLog.routing.warning("No target output devices for \(app.name, privacy: .public)")
            return
        }

        let procObjects = processObjectIDs(forPID: app.id, bundleID: app.bundleIdentifier)
        guard !procObjects.isEmpty else {
            AppLog.routing.info("\(app.name, privacy: .public) (PID \(app.id)) has no active audio stream yet — waiting")
            pendingRoutes[app.id] = (app: app, devices: devices)
            return
        }
        pendingRoutes.removeValue(forKey: app.id)

        if #available(macOS 14.2, *) {
            let tapDesc = CATapDescription(stereoMixdownOfProcesses: procObjects)
            tapDesc.uuid = UUID()
            tapDesc.name = "AudioDivert-\(app.name)"
            tapDesc.muteBehavior = .mutedWhenTapped
            tapDesc.isPrivate = true

            let gains = targetIDs.map { AudioManager.shared.effectiveGain(for: $0) }
            let appGain = AudioManager.shared.appGain(for: app.bundleIdentifier)
            let initialGlobalMute = AudioManager.shared.isAllMuted
            let session = try await createSessionOffMain(
                tapDescription: tapDesc,
                targetDeviceIDs: targetIDs,
                initialGains: gains,
                initialAppGain: appGain,
                initialGlobalMute: initialGlobalMute,
                label: app.name
            )

            // Guard against a newer route/stop request arriving while creating the tap
            guard routeGenerations[app.id] == nextGen else {
                tapQueue.async { session.stop() }
                return
            }

            activeTaps[app.id] = session
            let names = devices.map(\.name).joined(separator: ", ")
            AppLog.routing.info("Process Tap routing \(app.name, privacy: .public) (\(procObjects.count) procs) → \(names, privacy: .public)")

            if AudioManager.shared.allSpeakersMode {
                await setAllSpeakersMode(true)
            }
        }
    }

    func stopRouting(for app: RunningApp, refreshAllSpeakers: Bool = true) async {
        pendingRoutes.removeValue(forKey: app.id)
        if refreshAllSpeakers {
            routeGenerations[app.id] = (routeGenerations[app.id] ?? 0) + 1
        }
        if let session = activeTaps.removeValue(forKey: app.id) {
            await stopSessionOffMain(session)
            AppLog.routing.info("Stopped routing \(app.name, privacy: .public)")
            if refreshAllSpeakers && AudioManager.shared.allSpeakersMode {
                await setAllSpeakersMode(true)
            }
        }
    }

    func removePendingRoute(for pid: pid_t) {
        pendingRoutes.removeValue(forKey: pid)
    }

    private func stopSessionOffMain(_ session: ProcessTapSession) async {
        await withCheckedContinuation { continuation in
            tapQueue.async {
                session.stop()
                continuation.resume()
            }
        }
    }

    @available(macOS 14.2, *)
    private func createSessionOffMain(
        tapDescription: CATapDescription,
        targetDeviceIDs: [AudioDeviceID],
        initialGains: [Float],
        initialAppGain: Float = 1.0,
        initialGlobalMute: Bool = false,
        label: String
    ) async throws -> ProcessTapSession {
        try await withCheckedThrowingContinuation { continuation in
            tapQueue.async {
                do {
                    let session = try ProcessTapSession(
                        tapDescription: tapDescription,
                        targetDeviceIDs: targetDeviceIDs,
                        initialGains: initialGains,
                        initialAppGain: initialAppGain,
                        initialGlobalMute: initialGlobalMute,
                        label: label
                    )
                    continuation.resume(returning: session)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - CoreAudio Helpers

    nonisolated func getSystemOutputDevice() -> AudioDeviceID {
        AudioObjectID.systemObject.getUInt32Property(kAudioHardwarePropertyDefaultOutputDevice) ?? 0
    }

    private func processObjectIDs(forPID pid: pid_t, bundleID: String?) -> [AudioObjectID] {
        let processIDs = AudioObjectID.allProcessObjectIDs()
        guard !processIDs.isEmpty else { return [] }

        let descendantPIDs = allDescendantPIDs(of: pid)
        let hostBrowserID = bundleID?.components(separatedBy: ".app.").first
        var matched: [AudioObjectID] = []

        for objID in processIDs {
            if let procPID = objID.processPID(),
               procPID == pid || descendantPIDs.contains(procPID) {
                matched.append(objID)
                continue
            }

            if let bundleID, !bundleID.isEmpty, let procBundleID = objID.processBundleID() {
                if procBundleID == bundleID || procBundleID.hasPrefix(bundleID + ".") {
                    matched.append(objID)
                } else if let hostBrowserID, hostBrowserID != bundleID,
                          (procBundleID == hostBrowserID || procBundleID.hasPrefix(hostBrowserID + ".")) {
                    matched.append(objID)
                } else if bundleID == "com.apple.Safari" &&
                            (procBundleID == "com.apple.WebKit.GPU" || procBundleID == "com.apple.WebKit.WebContent") {
                    matched.append(objID)
                }
            }
        }
        return matched
    }

    private func allDescendantPIDs(of rootPID: pid_t) -> Set<pid_t> {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
            return []
        }

        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else {
            return []
        }

        let actualCount = size / MemoryLayout<kinfo_proc>.stride
        var childrenByParent: [pid_t: [pid_t]] = [:]
        for i in 0..<actualCount {
            let p = procs[i].kp_proc.p_pid
            let pp = procs[i].kp_eproc.e_ppid
            childrenByParent[pp, default: []].append(p)
        }

        var result: Set<pid_t> = []
        var queue: [pid_t] = [rootPID]
        while let current = queue.popLast() {
            for child in childrenByParent[current] ?? [] where !result.contains(child) {
                result.insert(child)
                queue.append(child)
            }
        }
        return result
    }

    private func addProcessObjectListListener() {
        guard processListenerBlock == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                await self?.retryPendingRoutes()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID.systemObject,
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            processListenerBlock = block
        } else {
            AppLog.routing.error("Failed to register process object list listener: \(status)")
        }
    }

    private func retryPendingRoutes() async {
        guard !pendingRoutes.isEmpty else { return }
        for (pid, entry) in pendingRoutes {
            let objs = processObjectIDs(forPID: pid, bundleID: entry.app.bundleIdentifier)
            if !objs.isEmpty {
                do {
                    try await startRouting(app: entry.app, toDevices: entry.devices)
                } catch {
                    AppLog.routing.error("Retry route failed for \(entry.app.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}

// MARK: - Real-Time Safe CoreAudio Process Tap Session

@available(macOS 14.2, *)
final class ProcessTapSession: @unchecked Sendable {
    enum TapError: LocalizedError {
        case noValidSubDevices
        case createTapFailed(OSStatus)
        case createAggregateFailed(OSStatus)
        case createIOProcFailed(OSStatus)
        case startFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .noValidSubDevices:
                return "No valid output speakers were found."
            case .createTapFailed(let status):
                return "Failed to create audio process tap (error \(status)). Check System Audio Recording permission in System Settings."
            case .createAggregateFailed(let status):
                return "Failed to create aggregate audio device (error \(status))."
            case .createIOProcFailed(let status):
                return "Failed to attach audio IO callback (error \(status))."
            case .startFailed(let status):
                return "Failed to start audio routing stream (error \(status))."
            }
        }
    }

    private struct RealtimeState {
        var appGain: Float
        var globalMuted: Bool
        var isStopped: Bool
    }

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let targetDeviceIDs: [AudioDeviceID]
    private let gainBuffer: UnsafeMutableBufferPointer<Float>
    private let stateLock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
    private var state: RealtimeState
    private let label: String

    init(
        tapDescription: CATapDescription,
        targetDeviceIDs: [AudioDeviceID],
        initialGains: [Float],
        initialAppGain: Float = 1.0,
        initialGlobalMute: Bool = false,
        label: String
    ) throws {
        self.targetDeviceIDs = targetDeviceIDs
        self.label = label
        self.state = RealtimeState(appGain: initialAppGain, globalMuted: initialGlobalMute, isStopped: false)
        self.stateLock.initialize(to: os_unfair_lock_s())

        // Pre-allocate gain buffer so the real-time IOProc never allocates or touches Swift Arrays.
        let count = max(1, targetDeviceIDs.count)
        let buffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: count)
        for i in 0..<count {
            buffer[i] = i < initialGains.count ? initialGains[i] : 1.0
        }
        self.gainBuffer = buffer

        // 1. Resolve target speaker UIDs for the Aggregate Device
        let subDeviceUIDs = targetDeviceIDs.compactMap { $0.deviceUID() }
        guard let masterUID = subDeviceUIDs.first else {
            cleanupAllocations()
            throw TapError.noValidSubDevices
        }

        // 2. Create the Process Tap
        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        AppLog.routing.debug("[\(label, privacy: .public)] CreateProcessTap status=\(tapStatus) tapID=\(newTapID)")
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            cleanupAllocations()
            throw TapError.createTapFailed(tapStatus)
        }
        self.tapID = newTapID

        // 3. Build sub-device list (first speaker = clock master, others = drift compensated)
        let subDevices: [[String: Any]] = subDeviceUIDs.enumerated().map { idx, uid in
            [
                kAudioSubDeviceUIDKey: uid,
                kAudioSubDeviceDriftCompensationKey: idx > 0
            ]
        }

        // 4. Create a private Aggregate Device combining the output speaker(s) + the tap
        //    isStacked = false feeds the same stereo output stream to all sub-devices
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioDivert-\(label)",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: masterUID,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var newAggID = AudioDeviceID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        AppLog.routing.debug("[\(label, privacy: .public)] CreateAggregateDevice status=\(aggStatus) aggID=\(newAggID)")
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            self.tapID = AudioObjectID(kAudioObjectUnknown)
            cleanupAllocations()
            throw TapError.createAggregateFailed(aggStatus)
        }
        self.aggregateDeviceID = newAggID

        // 5. Direct CoreAudio IOProc: zero-allocation copy with real-time gain scaling
        let lockPtr = self.stateLock
        let gainsPtr = self.gainBuffer
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, newAggID, nil) { [weak self] _, inInputData, _, outOutputData, _ in
            guard let self = self else { return }

            os_unfair_lock_lock(lockPtr)
            let stopped = self.state.isStopped
            let effectiveAppGain = self.state.globalMuted ? 0.0 : self.state.appGain
            os_unfair_lock_unlock(lockPtr)

            guard !stopped else { return }

            let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
            guard !inABL.isEmpty, !outABL.isEmpty else { return }

            let oneToOne = inABL.count == outABL.count
            let broadcastSingle = inABL.count == 1
            guard oneToOne || broadcastSingle else { return }

            for i in 0..<outABL.count {
                let srcBuffer = oneToOne ? inABL[i] : inABL[0]
                guard let src = srcBuffer.mData?.assumingMemoryBound(to: Float.self),
                      let dst = outABL[i].mData?.assumingMemoryBound(to: Float.self) else { continue }

                let bytes = min(Int(srcBuffer.mDataByteSize), Int(outABL[i].mDataByteSize))
                guard bytes > 0 else { continue }

                os_unfair_lock_lock(lockPtr)
                let deviceGain = i < gainsPtr.count ? gainsPtr[i] : 1.0
                os_unfair_lock_unlock(lockPtr)

                let gain = deviceGain * effectiveAppGain
                Self.copySamples(from: src, to: dst, bytes: bytes, gain: gain)
            }
        }

        guard ioStatus == noErr, let validIOProc = newIOProcID else {
            stop()
            cleanupAllocations()
            throw TapError.createIOProcFailed(ioStatus)
        }
        self.ioProcID = validIOProc

        let startStatus = AudioDeviceStart(newAggID, validIOProc)
        guard startStatus == noErr else {
            stop()
            cleanupAllocations()
            throw TapError.startFailed(startStatus)
        }
    }

    @inline(__always)
    private static func copySamples(
        from src: UnsafePointer<Float>,
        to dst: UnsafeMutablePointer<Float>,
        bytes: Int,
        gain: Float
    ) {
        if gain <= 0.0001 {
            memset(dst, 0, bytes)
        } else if abs(gain - 1.0) <= 0.0001 {
            memcpy(dst, src, bytes)
        } else {
            let sampleCount = bytes / MemoryLayout<Float>.size
            for s in 0..<sampleCount {
                dst[s] = src[s] * gain
            }
        }
    }

    func setGain(_ gain: Float, for deviceID: AudioDeviceID) {
        os_unfair_lock_lock(stateLock)
        for (idx, id) in targetDeviceIDs.enumerated() where id == deviceID && idx < gainBuffer.count {
            gainBuffer[idx] = gain
        }
        os_unfair_lock_unlock(stateLock)
    }

    func setAppGain(_ gain: Float) {
        os_unfair_lock_lock(stateLock)
        state.appGain = gain
        os_unfair_lock_unlock(stateLock)
    }

    func setGlobalMute(_ muted: Bool) {
        os_unfair_lock_lock(stateLock)
        state.globalMuted = muted
        os_unfair_lock_unlock(stateLock)
    }

    func stop() {
        os_unfair_lock_lock(stateLock)
        guard !state.isStopped else {
            os_unfair_lock_unlock(stateLock)
            return
        }
        state.isStopped = true
        os_unfair_lock_unlock(stateLock)

        if aggregateDeviceID != AudioDeviceID(kAudioObjectUnknown) {
            if let proc = ioProcID {
                AudioDeviceStop(aggregateDeviceID, proc)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
                ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioDeviceID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private var allocationsCleaned = false

    private func cleanupAllocations() {
        guard !allocationsCleaned else { return }
        allocationsCleaned = true
        gainBuffer.deallocate()
        stateLock.deinitialize(count: 1)
        stateLock.deallocate()
    }

    deinit {
        if !allocationsCleaned {
            stop()
            cleanupAllocations()
        }
    }
}
