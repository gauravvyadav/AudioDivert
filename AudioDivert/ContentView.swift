import SwiftUI
import AppKit
import CoreAudio

struct ContentView: View {
    @StateObject private var audioManager = AudioManager.shared
    @StateObject private var updateManager = UpdateManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedTab: Tab = .routes
    @State private var isPinned: Bool = false

    private static let appIconImage: NSImage = {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: iconURL) {
            return image
        }
        return NSApp.applicationIconImage
    }()

    enum Tab: String, CaseIterable, Identifiable {
        case routes = "Apps"
        case devices = "Speakers"

        var id: Self { self }

        var symbolName: String {
            switch self {
            case .routes: return "macwindow.on.rectangle"
            case .devices: return "hifispeaker.2"
            }
        }
    }

    private var activeRouteCount: Int {
        audioManager.routes.filter(\.isRouted).count
    }

    private var sortedRoutes: [AppAudioRoute] {
        audioManager.routes.sorted { lhs, rhs in
            let playingL = audioManager.isPlayingAudio(for: lhs.app)
            let playingR = audioManager.isPlayingAudio(for: rhs.app)
            if playingL != playingR { return playingL }
            if lhs.isRouted != rhs.isRouted { return lhs.isRouted }
            return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if let errorMessage = audioManager.lastError {
                errorBanner(errorMessage)
                Divider()
            }

            if let banner = updateBanner {
                banner
                Divider()
            }

            VStack(spacing: 10) {
                multiSpeakerSection
                tabPicker
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            content
            Divider()
            footer
        }
        .frame(width: 420, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
                isPinned = appDelegate.isPinned
            }
        }
    }

    // MARK: - Update Banner

    private var updateBanner: AnyView? {
        switch updateManager.state {
        case .idle:
            return nil
        case .checking:
            return AnyView(
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Checking for updates…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
            )
        case .upToDate:
            return AnyView(
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("You're up to date (v\(updateManager.currentVersion)).")
                        .font(.callout)
                    Spacer()
                    Button {
                        updateManager.dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.green.opacity(0.10))
            )
        case .available(let version, _, let releaseURL, _):
            return AnyView(
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Update v\(version) available")
                            .font(.callout.weight(.medium))
                        Link("Release notes", destination: releaseURL)
                            .font(.caption)
                    }
                    Spacer()
                    Button("Update") {
                        updateManager.installAvailableUpdate()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button {
                        updateManager.dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss update")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.12))
            )
        case .downloading(let version, _):
            return AnyView(
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading v\(version)…")
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.10))
            )
        case .installing(let version):
            return AnyView(
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Installing v\(version) and restarting…")
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.12))
            )
        case .failed(let message):
            return AnyView(
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.callout)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        updateManager.dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            )
        }
    }

    // MARK: - Error Banner

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)

            Text(message)
                .font(.callout)
                .lineLimit(2)

            Spacer(minLength: 4)

            Button {
                audioManager.clearError()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: Self.appIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.20), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Audio Divert")
                        .font(.headline)
                        .lineLimit(1)

                    Circle()
                        .fill(audioManager.isAllMuted ? Color.red : Color.green)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }

                Text(headerSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            Button {
                audioManager.toggleMuteAll()
            } label: {
                Label(
                    audioManager.isAllMuted ? "Muted" : "Mute All",
                    systemImage: audioManager.isAllMuted ? "speaker.slash.fill" : "speaker.wave.2"
                )
                .frame(minWidth: 72)
            }
            .controlSize(.small)
            .tint(audioManager.isAllMuted ? .red : nil)
            .modifier(MuteAllButtonStyle(isMuted: audioManager.isAllMuted))
            .help(audioManager.isAllMuted ? "Unmute all speakers and apps" : "Mute all speakers and apps at once")
            .accessibilityLabel(audioManager.isAllMuted ? "Unmute all" : "Mute all")

            Button {
                isPinned.toggle()
                if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
                    appDelegate.isPinned = isPinned
                }
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
            }
            .controlSize(.small)
            .tint(isPinned ? .accentColor : nil)
            .modifier(PinButtonStyle(isPinned: isPinned))
            .help(isPinned ? "Pinned: stays open when clicking outside" : "Unpinned: closes when clicking outside")
            .accessibilityLabel(isPinned ? "Unpin window" : "Pin window")

            Button {
                audioManager.fetchDevices()
                audioManager.fetchRunningApps()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Refresh speakers and running apps")
            .accessibilityLabel("Refresh")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var headerSubtitle: String {
        if audioManager.isAllMuted { return "All audio muted" }
        if audioManager.allSpeakersMode { return "All Speakers Active" }
        return "CoreAudio Routing"
    }

    // MARK: - Multi-Speaker Toggle

    private var multiSpeakerSection: some View {
        NativeCard {
            HStack(spacing: 10) {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.title3)
                    .foregroundStyle(audioManager.allSpeakersMode ? Color.accentColor : .secondary)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Multi-Speaker")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    let count = audioManager.selectedOutputDevices.count
                    let noun = count == 1 ? "speaker" : "speakers"
                    Text(audioManager.allSpeakersMode
                         ? "Playing on \(count) selected \(noun)"
                         : (count == 0
                            ? "Select speakers in the Speakers tab"
                            : "Play system audio on \(count) selected \(noun)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Toggle("Multi-Speaker", isOn: $audioManager.allSpeakersMode)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Native Full-Width Segmented Control

    private var tabPicker: some View {
        NativeSegmentedControl(
            titles: Tab.allCases.map(\.rawValue),
            selectedIndex: Binding(
                get: { Tab.allCases.firstIndex(of: selectedTab) ?? 0 },
                set: { index in
                    guard Tab.allCases.indices.contains(index) else { return }
                    selectedTab = Tab.allCases[index]
                }
            )
        )
        .frame(maxWidth: .infinity)
        .frame(height: 28)
    }

    // MARK: - Content

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                if selectedTab == .routes {
                    if audioManager.routes.isEmpty {
                        ContentUnavailableView(
                            "No Running Apps",
                            systemImage: "app.dashed",
                            description: Text("Open an app to route its audio to a speaker.")
                        )
                        .padding(.vertical, 40)
                    } else {
                        ForEach(sortedRoutes) { route in
                            AppRouteRow(
                                route: route,
                                devices: audioManager.outputDevices,
                                isPlaying: audioManager.isPlayingAudio(for: route.app),
                                isMultiSpeakerActive: audioManager.allSpeakersMode,
                                multiSpeakerCount: audioManager.selectedOutputDevices.count,
                                onSelectionChanged: { selection in
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        switch selection {
                                        case .systemDefault:
                                            audioManager.setRouteDevice(nil, for: route.id)
                                        case .allSpeakers:
                                            audioManager.setRouteAllSpeakers(for: route.id)
                                        case .device(let deviceID):
                                            let device = audioManager.outputDevices.first(where: { $0.id == deviceID })
                                            audioManager.setRouteDevice(device, for: route.id)
                                        }
                                    }
                                },
                                onVolumeChanged: { vol in
                                    audioManager.setAppVolume(vol, for: route.id)
                                },
                                onMuteToggled: {
                                    audioManager.toggleAppMute(for: route.id)
                                }
                            )
                        }
                    }
                } else {
                    if audioManager.outputDevices.isEmpty {
                        ContentUnavailableView(
                            "No Output Speakers",
                            systemImage: "speaker.slash",
                            description: Text("Connect a speaker, headphones, or display to get started.")
                        )
                        .padding(.vertical, 40)
                    } else {
                        ForEach(audioManager.outputDevices) { device in
                            DeviceRow(device: device, audioManager: audioManager)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Toggle("Launch at Login", isOn: $audioManager.launchAtLogin)
                .toggleStyle(.checkbox)
                .controlSize(.small)

            Spacer()

            Button {
                Task {
                    await updateManager.checkForUpdates(silent: false)
                }
            } label: {
                Text("v\(updateManager.currentVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .buttonStyle(.borderless)
            .help("Check for updates")
            .accessibilityLabel("Version \(updateManager.currentVersion). Check for updates.")

            if activeRouteCount > 0 {
                Text("· \(activeRouteCount) routed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .padding(.trailing, 4)
            }

            Button("Quit") {
                AudioRoutingEngine.shared.stopSync()
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Button Style Helpers

private struct MuteAllButtonStyle: ViewModifier {
    let isMuted: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isMuted {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct PinButtonStyle: ViewModifier {
    let isPinned: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isPinned {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.borderless)
        }
    }
}

// MARK: - Route Selection Model

private enum RouteSelection: Hashable {
    case systemDefault
    case allSpeakers
    case device(AudioDeviceID)
}

// MARK: - App Route Row

private struct AppRouteRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let route: AppAudioRoute
    let devices: [AudioDevice]
    let isPlaying: Bool
    let isMultiSpeakerActive: Bool
    let multiSpeakerCount: Int
    let onSelectionChanged: (RouteSelection) -> Void
    let onVolumeChanged: (Float) -> Void
    let onMuteToggled: () -> Void

    private var isRouted: Bool { route.isRouted }

    private var playingForeground: Color {
        colorScheme == .dark
            ? Color(red: 0.42, green: 0.92, blue: 0.56)
            : Color(red: 0.08, green: 0.48, blue: 0.22)
    }

    private var playingBackground: Color {
        colorScheme == .dark
            ? Color.green.opacity(0.22)
            : Color.green.opacity(0.16)
    }

    private var badgeForeground: Color {
        colorScheme == .dark
            ? Color(red: 0.52, green: 0.78, blue: 1.0)
            : Color(red: 0.05, green: 0.36, blue: 0.80)
    }

    private var badgeBackground: Color {
        colorScheme == .dark
            ? Color.accentColor.opacity(0.22)
            : Color.accentColor.opacity(0.14)
    }

    private var currentSelection: RouteSelection {
        if route.routeToAllSpeakers {
            return .allSpeakers
        } else if let device = route.outputDevice {
            return .device(device.id)
        } else {
            return .systemDefault
        }
    }

    var body: some View {
        NativeCard {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Image(nsImage: route.app.icon)
                        .resizable()
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .opacity((isRouted || isMultiSpeakerActive) ? 1.0 : 0.88)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(route.app.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 5) {
                            if isPlaying {
                                Label("Playing", systemImage: "waveform")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(playingForeground)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(playingBackground, in: .capsule)
                            }

                            subtitleView
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 8)

                    if isMultiSpeakerActive {
                        Label("All (\(multiSpeakerCount))", systemImage: "speaker.wave.3.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(badgeForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(badgeBackground, in: .capsule)
                            .help("Controlled by Multi-Speaker. Turn Multi-Speaker off to route individually.")
                    } else {
                        Picker(
                            "Output for \(route.app.name)",
                            selection: Binding(
                                get: { currentSelection },
                                set: { onSelectionChanged($0) }
                            )
                        ) {
                            Text("Default").tag(RouteSelection.systemDefault)
                            Label("All Selected", systemImage: "speaker.wave.3.fill")
                                .tag(RouteSelection.allSpeakers)
                            Divider()
                            ForEach(devices) { device in
                                Label(device.name, systemImage: transportSymbol(for: device.transportType))
                                    .tag(RouteSelection.device(device.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 152)
                    }
                }

                if isRouted && !isMultiSpeakerActive {
                    Divider()

                    VolumeControlBar(
                        volume: route.volume,
                        isMuted: route.isMuted,
                        accessibilityName: route.app.name,
                        onVolumeChanged: onVolumeChanged,
                        onMuteToggled: onMuteToggled
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    @ViewBuilder
    private var subtitleView: some View {
        if isMultiSpeakerActive {
            if let savedDevice = route.outputDevice {
                Text("Saved: \(savedDevice.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("\(multiSpeakerCount) selected \(multiSpeakerCount == 1 ? "speaker" : "speakers")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else if isRouted {
            Text(route.isMuted ? "Muted" : "\(Int((route.volume * 100).rounded()))%")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(route.isMuted ? Color.red : .secondary)
                .lineLimit(1)
        } else {
            Text(isPlaying ? "Default" : "System Default")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Device Row

private struct DeviceRow: View {
    let device: AudioDevice
    @ObservedObject var audioManager: AudioManager
    @State private var volume: Float = 0.75
    @State private var isMuted = false

    private var isPrimary: Bool {
        audioManager.primaryDeviceID == device.id
    }

    private var isSelected: Bool {
        audioManager.selectedSpeakerIDs.contains(device.id)
    }

    private var usesSoftwareVolume: Bool {
        !audioManager.supportsVolumeControl(device.id)
    }

    var body: some View {
        NativeCard {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Toggle(
                        "Include \(device.name) in Multi-Speaker",
                        isOn: Binding(
                            get: { isSelected },
                            set: { _ in audioManager.toggleSpeakerSelection(device.id) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .help(isSelected ? "Included in Multi-Speaker" : "Include in Multi-Speaker")

                    Image(systemName: transportSymbol(for: device.transportType))
                        .font(.body)
                        .foregroundStyle(isPrimary ? Color.accentColor : .secondary)
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 4) {
                            Text(device.transportType)
                            Text("·")
                            Text(isMuted ? "Muted" : "\(Int((volume * 100).rounded()))%")
                                .monospacedDigit()
                                .foregroundStyle(isMuted ? Color.red : .secondary)

                            if usesSoftwareVolume {
                                Text("· SW")
                                    .foregroundStyle(.secondary)
                                    .help("Software volume control (device has no hardware volume)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        audioManager.setPrimaryDevice(device.id)
                    } label: {
                        Image(systemName: isPrimary ? "star.fill" : "star")
                            .foregroundStyle(isPrimary ? .orange : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(isPrimary ? "Primary speaker" : "Set as primary speaker")
                    .accessibilityLabel(isPrimary ? "Primary speaker" : "Set \(device.name) as primary speaker")
                }

                Divider()

                VolumeControlBar(
                    volume: volume,
                    isMuted: isMuted,
                    accessibilityName: device.name,
                    onVolumeChanged: { newVolume in
                        volume = newVolume
                        audioManager.setVolume(newVolume, for: device.id)
                        if isMuted && newVolume > 0 {
                            audioManager.setMute(false, for: device.id)
                            isMuted = false
                        }
                    },
                    onMuteToggled: {
                        audioManager.toggleMute(for: device.id)
                        syncDeviceState()
                    }
                )
            }
        }
        .onAppear {
            syncDeviceState()
            audioManager.startVolumeListening(for: device.id) {
                syncDeviceState()
            }
        }
        .onDisappear {
            audioManager.stopVolumeListening(for: device.id)
        }
        .onChange(of: audioManager.volumeRevision) { _, _ in
            syncDeviceState()
        }
    }

    private func syncDeviceState() {
        volume = audioManager.getVolume(for: device.id) ?? volume
        isMuted = audioManager.isMuted(device.id)
    }
}

// MARK: - Shared Volume Control Bar

private struct VolumeControlBar: View {
    let volume: Float
    let isMuted: Bool
    let accessibilityName: String
    let onVolumeChanged: (Float) -> Void
    let onMuteToggled: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onMuteToggled) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.fill")
                    .foregroundStyle(isMuted ? .red : .secondary)
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(isMuted ? "Unmute \(accessibilityName)" : "Mute \(accessibilityName)")
            .accessibilityLabel(isMuted ? "Unmute \(accessibilityName)" : "Mute \(accessibilityName)")

            Slider(
                value: Binding(
                    get: { Double(volume) },
                    set: { onVolumeChanged(Float($0)) }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .accessibilityLabel("\(accessibilityName) volume")

            Image(systemName: volumeSymbol(for: volume, isMuted: isMuted))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
        }
    }
}

private func volumeSymbol(for volume: Float, isMuted: Bool) -> String {
    if isMuted || volume <= 0 {
        return "speaker.fill"
    } else if volume > 0.5 {
        return "speaker.wave.3.fill"
    } else {
        return "speaker.wave.1.fill"
    }
}

// MARK: - Native Full-Width NSSegmentedControl

private struct NativeSegmentedControl: NSViewRepresentable {
    let titles: [String]
    @Binding var selectedIndex: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedIndex: $selectedIndex)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: titles,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.valueChanged(_:))
        )
        control.segmentStyle = .rounded
        control.segmentDistribution = .fillEqually
        control.selectedSegment = selectedIndex
        control.controlSize = .regular
        return control
    }

    func updateNSView(_ nsView: NSSegmentedControl, context: Context) {
        if nsView.selectedSegment != selectedIndex {
            nsView.selectedSegment = selectedIndex
        }
    }

    final class Coordinator: NSObject {
        var selectedIndex: Binding<Int>

        init(selectedIndex: Binding<Int>) {
            self.selectedIndex = selectedIndex
        }

        @objc func valueChanged(_ sender: NSSegmentedControl) {
            selectedIndex.wrappedValue = sender.selectedSegment
        }
    }
}

// MARK: - Native High-Contrast Card Container

private struct NativeCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.75)
            )
    }
}
