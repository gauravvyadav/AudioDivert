import CoreAudio
import Foundation
import os

enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.gauravvyadav.AudioDivert"

    static let app = Logger(subsystem: subsystem, category: "App")
    static let routing = Logger(subsystem: subsystem, category: "Routing")
    static let devices = Logger(subsystem: subsystem, category: "Devices")
    static let monitor = Logger(subsystem: subsystem, category: "Monitor")
}

extension AudioObjectID {
    /// Reads a CoreAudio property that returns a +1 retained CFString using `Unmanaged`
    /// to avoid ARC over-release or leak bugs.
    nonisolated func copyCFStringProperty(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        guard AudioObjectHasProperty(self, &address) else { return nil }

        var unmanagedValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &unmanagedValue)
        guard status == noErr, let cfString = unmanagedValue?.takeRetainedValue() else {
            return nil
        }
        let result = cfString as String
        return result.isEmpty ? nil : result
    }

    nonisolated func getUInt32Property(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    nonisolated func getFloat32Property(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    nonisolated func getObjectIDListProperty(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, &ids)
        return status == noErr ? ids : []
    }

    nonisolated func hasChannels(scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        let bufferList = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &dataSize, bufferList) == noErr else {
            return false
        }

        return UnsafeMutableAudioBufferListPointer(bufferList).contains { $0.mNumberChannels > 0 }
    }

    nonisolated static var systemObject: AudioObjectID {
        AudioObjectID(kAudioObjectSystemObject)
    }

    nonisolated static func allDeviceIDs() -> [AudioDeviceID] {
        systemObject.getObjectIDListProperty(kAudioHardwarePropertyDevices)
    }

    nonisolated static func allProcessObjectIDs() -> [AudioObjectID] {
        systemObject.getObjectIDListProperty(kAudioHardwarePropertyProcessObjectList)
    }

    nonisolated func deviceUID() -> String? {
        copyCFStringProperty(kAudioDevicePropertyDeviceUID)
    }

    nonisolated func deviceName() -> String {
        copyCFStringProperty(kAudioDevicePropertyDeviceNameCFString) ?? "Unknown Device"
    }

    nonisolated func processBundleID() -> String? {
        copyCFStringProperty(kAudioProcessPropertyBundleID)
    }

    nonisolated func processPID() -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    nonisolated func transportTypeName() -> String {
        guard let transportType = getUInt32Property(kAudioDevicePropertyTransportType) else {
            return "Other"
        }
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        default: return "Other"
        }
    }
}

/// Maps hardware transport types to SF Symbol names consistently across the UI.
func transportSymbol(for transportType: String) -> String {
    switch transportType {
    case "Bluetooth": return "headphones"
    case "Built-in": return "laptopcomputer"
    case "USB": return "cable.connector"
    case "HDMI", "DisplayPort": return "tv"
    case "AirPlay": return "airplayaudio"
    default: return "speaker.wave.2"
    }
}
