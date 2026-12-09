// Updates through Sparkle (sparkle-project.org), silent: the CLI edition has no window to ask in, so a found update is
// downloaded and installed by itself and Pixlift restarts from the new bundle. Nothing is ever shown.
//
// - Once a day the app reads the feed named in Info.plist (SUFeedURL): appcast.xml attached to the newest GitHub
//   release of pixlift-cli. Nothing about the Mac is sent. SUAutomaticallyUpdate and SUAllowsAutomaticUpdates are on in
//   Info.plist (never written to the settings, which the windowed Pixlift shares through the same bundle id), so Sparkle
//   downloads a found update in the background and offers it through updater(_:willInstallUpdateOnQuit:...), where it
//   is installed at once rather than at a quit that a background app never sees (after the recording, if one runs).
// - The user driver is Sparkle's interface, implemented here as no interface: every question is answered «install»,
//   every notice is dropped, except that a check asked by `pixlift-cli update` sends its steps back to the command.
// - The feed and the disk image are signed with an EdDSA key (SUPublicEDKey), and Sparkle checks that the new app
//   carries the same Developer ID signature, so a changed file on the way is refused.
// - Nothing is left behind: URLSessionConfiguration.default is swapped for the ephemeral one before Sparkle starts
//   (Sparkle's default keeps ~/Library/Caches/<id> and HTTPStorages/<id>), and its emptied working folders go at the
//   next launch (the windowed Pixlift's updates.swift, where this was measured).

import AppKit
import Sparkle

// Distributed notifications between pixlift-cli (cli.swift) and the running app, which answers them here.
let pixUpdateRequest = Notification.Name("com.geragaraza.pixlift.cli.update")
let pixUpdateReply = Notification.Name("com.geragaraza.pixlift.cli.update.reply")

extension URLSessionConfiguration {
    @objc fileprivate class func memoryOnly() -> URLSessionConfiguration { .ephemeral }
}

@MainActor final class Updates: NSObject, SPUUpdaterDelegate, SPUUserDriver {
    static let shared = Updates()
    private var updater: SPUUpdater!
    private var asked = false   // the running check was asked by pixlift-cli update, which waits for its replies
    private var found: String?  // the version that check found

    func start() {
        let c: AnyClass = URLSessionConfiguration.self
        if let a = class_getClassMethod(c, NSSelectorFromString("defaultSessionConfiguration")),
           let b = class_getClassMethod(c, #selector(URLSessionConfiguration.memoryOnly)) { method_exchangeImplementations(a, b) }
        Self.removeEmptyLeftovers()
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do { try updater.start() } catch { FileHandle.standardError.write(Data("Pixlift: updates off: \(error)\n".utf8)) }
        DistributedNotificationCenter.default().addObserver(forName: pixUpdateRequest, object: nil, queue: .main) { [weak self] n in
            let id = n.userInfo?["id"] as? String
            MainActor.assumeIsolated { self?.checkAsked(id) }
        }
    }

    private static func removeEmptyLeftovers() {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first, let id = Bundle.main.bundleIdentifier else { return }
        let mine = caches.appendingPathComponent(id), sparkle = mine.appendingPathComponent("org.sparkle-project.Sparkle")
        let files = (fm.enumerator(at: sparkle, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? [])
            .contains { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        if !files { try? fm.removeItem(at: sparkle) }
        if (try? fm.contentsOfDirectory(atPath: mine.path))?.isEmpty == true { try? fm.removeItem(at: mine) }
    }

    // pixlift-cli repeats its request until it hears a reply; the repeats carry the same id and are one request.
    private var lastRequest: String?

    private func checkAsked(_ id: String?) {
        guard id == nil || id != lastRequest else { return }
        lastRequest = id
        asked = true
        guard updater != nil else { return reply("Updates are off (Sparkle did not start).", "error") }
        guard updater.canCheckForUpdates else { return reply("An update is already being checked or installed; try again in a minute.", "error") }
        updater.checkForUpdates()
    }

    // state: progress (more follows), current, installing, error.
    private func reply(_ message: String, _ state: String, version: String? = nil) {
        guard asked else { return }
        if state != "progress" && state != "installing" { asked = false }
        var info: [String: String] = ["message": message, "state": state]
        if let version { info["version"] = version }
        DistributedNotificationCenter.default().postNotificationName(pixUpdateReply, object: nil, userInfo: info, deliverImmediately: true)
    }

    // MARK: SPUUpdaterDelegate

    // A silently downloaded update would wait for the app to quit; a background app never quits, so it goes in now,
    // unless a recording runs: the install quits the app, and a daily check must not end someone's recording. Then it
    // waits for the recording to stop (recordingStopped, called by App).
    var recording: () -> Bool = { false }
    private var waitingInstall: (() -> Void)?

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            if recording() { waitingInstall = immediateInstallHandler } else { immediateInstallHandler() }
        }
        return true
    }

    func recordingStopped() {
        guard let install = waitingInstall else { return }
        waitingInstall = nil
        install()
    }

    // MARK: SPUUserDriver: no interface

    nonisolated func show(_ request: SPUUpdatePermissionRequest) async -> SUUpdatePermissionResponse {
        SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false)
    }

    nonisolated func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated { reply("Checking for updates…", "progress") }
    }

    nonisolated func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState) async -> SPUUserUpdateChoice {
        if appcastItem.isInformationOnlyUpdate {
            await MainActor.run { reply("Pixlift \(appcastItem.displayVersionString) is only described, not downloadable.", "error") }
            return .dismiss
        }
        await MainActor.run {
            found = appcastItem.displayVersionString
            reply("Found Pixlift \(appcastItem.displayVersionString); downloading…", "progress")
        }
        return .install
    }

    nonisolated func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    nonisolated func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    nonisolated func showUpdateNotFoundWithError(_ error: any Error) async {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        await MainActor.run { reply("Pixlift \(current) is the newest version.", "current") }
    }

    nonisolated func showUpdaterError(_ error: any Error) async {
        await MainActor.run { reply("Update failed: \(error.localizedDescription)", "error") }
    }

    nonisolated func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    nonisolated func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    nonisolated func showDownloadDidReceiveData(ofLength length: UInt64) {}
    nonisolated func showDownloadDidStartExtractingUpdate() {}
    nonisolated func showExtractionReceivedProgress(_ progress: Double) {}

    nonisolated func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        await MainActor.run { reply("Installing Pixlift \(found ?? "update"); it restarts by itself.", "installing", version: found ?? "new") }
        return .install
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    nonisolated func showUpdateInFocus() {}
    nonisolated func dismissUpdateInstallation() {}
}
