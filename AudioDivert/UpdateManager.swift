import AppKit
import Foundation
import os

@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, downloadURL: URL, releaseURL: URL, notes: String?)
        case downloading(version: String, progress: Double)
        case installing(version: String)
        case failed(String)
    }

    @Published private(set) var state: UpdateState = .idle
    @Published var autoCheckEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "autoCheckForUpdates") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "autoCheckForUpdates")
    }() {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: "autoCheckForUpdates")
        }
    }

    private let owner = "gauravvyadav"
    private let repo = "AudioDivert"
    private let lastCheckKey = "lastUpdateCheckDate"
    private var periodicCheckTimer: Timer?

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlURL: String
        let body: String?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case body
            case assets
        }
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    // MARK: - Scheduling

    func startPeriodicChecks() {
        periodicCheckTimer?.invalidate()
        guard autoCheckEnabled else { return }

        // Check on launch if last check was more than 12 hours ago
        let lastCheck = UserDefaults.standard.object(forKey: lastCheckKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(lastCheck) > 12 * 3600 {
            Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await checkForUpdates(silent: true)
            }
        }

        // Re-check every 24 hours
        periodicCheckTimer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.autoCheckEnabled else { return }
                await self.checkForUpdates(silent: true)
            }
        }
    }

    func stopPeriodicChecks() {
        periodicCheckTimer?.invalidate()
        periodicCheckTimer = nil
    }

    // MARK: - Check

    func checkForUpdates(silent: Bool = false) async {
        guard case .downloading = state else {
            return await performCheck(silent: silent)
        }
    }

    private func performCheck(silent: Bool) async {
        if !silent {
            state = .checking
        }

        guard let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/latest") else {
            if !silent { state = .failed("Invalid update URL.") }
            return
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("AudioDivert/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)

            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    if !silent { state = .upToDate }
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    if !silent { state = .failed("Update check failed (HTTP \(http.statusCode)).") }
                    return
                }
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            let remoteVersion = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))

            guard Self.isNewer(remoteVersion, than: currentVersion) else {
                if !silent {
                    state = .upToDate
                } else {
                    state = .idle
                }
                return
            }

            guard let releaseURL = URL(string: release.htmlURL) else {
                if !silent { state = .failed("Invalid release URL.") }
                return
            }

            let zipAsset = release.assets.first {
                $0.name.lowercased().hasSuffix(".zip") && $0.name.lowercased().contains("audiodivert")
            } ?? release.assets.first {
                $0.name.lowercased().hasSuffix(".zip")
            }

            guard let asset = zipAsset, let downloadURL = URL(string: asset.browserDownloadURL) else {
                if !silent { state = .failed("Release v\(remoteVersion) has no .zip asset.") }
                return
            }

            AppLog.app.info("Update available: v\(remoteVersion, privacy: .public) (current: v\(self.currentVersion, privacy: .public))")
            state = .available(
                version: remoteVersion,
                downloadURL: downloadURL,
                releaseURL: releaseURL,
                notes: release.body
            )
        } catch {
            AppLog.app.error("Update check failed: \(error.localizedDescription, privacy: .public)")
            if !silent {
                state = .failed("Couldn't check for updates: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Download & Self-Install

    func installAvailableUpdate() {
        guard case .available(let version, let downloadURL, _, _) = state else { return }

        Task {
            do {
                state = .downloading(version: version, progress: 0)
                let zipURL = try await downloadFile(from: downloadURL, version: version)

                state = .installing(version: version)
                try await extractAndReplaceApp(zipURL: zipURL)
            } catch {
                AppLog.app.error("Update install failed: \(error.localizedDescription, privacy: .public)")
                state = .failed("Update failed: \(error.localizedDescription)")
            }
        }
    }

    func dismiss() {
        state = .idle
    }

    private func downloadFile(from url: URL, version: String) async throws -> URL {
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(
                domain: "AudioDivert.Update",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."]
            )
        }
        state = .downloading(version: version, progress: 1.0)

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioDivert-update-\(UUID().uuidString).zip")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    private func extractAndReplaceApp(zipURL: URL) async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("AudioDivert-extract-\(UUID().uuidString)")
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Extract with macOS ditto (preserves permissions, symlinks, and code signatures)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipURL.path, workDir.path]
        try ditto.run()
        ditto.waitUntilExit()

        guard ditto.terminationStatus == 0 else {
            try? fm.removeItem(at: workDir)
            try? fm.removeItem(at: zipURL)
            throw NSError(
                domain: "AudioDivert.Update",
                code: Int(ditto.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to unpack the update archive."]
            )
        }

        // Locate AudioDivert.app inside the extracted folder
        guard let extractedApp = findAppBundle(in: workDir) else {
            try? fm.removeItem(at: workDir)
            try? fm.removeItem(at: zipURL)
            throw NSError(
                domain: "AudioDivert.Update",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Update archive did not contain AudioDivert.app."]
            )
        }

        // Basic sanity check: ensure bundle identifier matches Audio Divert
        let newBundleID = Bundle(url: extractedApp)?.bundleIdentifier
        let currentBundleID = Bundle.main.bundleIdentifier ?? "com.gauravvyadav.AudioDivert"
        guard newBundleID == currentBundleID else {
            try? fm.removeItem(at: workDir)
            try? fm.removeItem(at: zipURL)
            throw NSError(
                domain: "AudioDivert.Update",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Update bundle identifier mismatch."]
            )
        }

        let targetApp = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier

        // Detached shell script waits for this process to exit, swaps the bundle, clears quarantine,
        // relaunches the updated app, and cleans up temp files.
        let script = """
        #!/bin/sh
        PID=\(pid)
        SRC="\(extractedApp.path)"
        DST="\(targetApp.path)"
        WORKDIR="\(workDir.path)"
        ZIPFILE="\(zipURL.path)"

        while kill -0 "$PID" 2>/dev/null; do
            sleep 0.2
        done

        BACKUP="${DST}.backup"
        rm -rf "$BACKUP"
        mv "$DST" "$BACKUP" 2>/dev/null || true
        if ditto "$SRC" "$DST"; then
            rm -rf "$BACKUP"
            xattr -cr "$DST" 2>/dev/null || true
            open "$DST"
        else
            rm -rf "$DST"
            mv "$BACKUP" "$DST" 2>/dev/null || true
            open "$DST"
        fi

        rm -rf "$WORKDIR" "$ZIPFILE" "$0"
        """

        let scriptURL = fm.temporaryDirectory.appendingPathComponent("audiodivert-update-\(UUID().uuidString).sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = [scriptURL.path]
        try launcher.run()

        // Gracefully quit so the updater script can replace and relaunch immediately
        AudioRoutingEngine.shared.stopSync()
        NSApplication.shared.terminate(nil)
    }

    private func findAppBundle(in directory: URL) -> URL? {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent("AudioDivert.app")
        if fm.fileExists(atPath: direct.path) {
            return direct
        }
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let url as URL in enumerator where url.pathExtension == "app" {
            return url
        }
        return nil
    }

    // MARK: - Semantic Version Comparison

    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let l = local.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(r.count, l.count)
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}
