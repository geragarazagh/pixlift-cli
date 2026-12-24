// Updates through Sparkle (sparkle-project.org), silent: the CLI edition has no window to ask in, so a found update is
// downloaded and installed by itself and Pixlift restarts from the new bundle. Nothing is ever shown.
//
// - Once a day the app reads the feed named in Info.plist (SUFeedURL): appcast.xml attached to the newest GitHub
//   release of pixlift-cli. Nothing about the Mac is sent. SUAutomaticallyUpdate and SUAllowsAutomaticUpdates are on in
//   Info.plist (never written to the settings, which the windowed Pixlift shares through the same bundle id), so Sparkle
//   downloads a found update in the background and offers it through updater(_:willInstallUpdateOnQuit:...), where it
//   is installed at once rather than at a quit that a background app never sees (once Pixlift is idle).
// - An install quits the app, which ends a running recording, so every install waits for the recording to stop: the daily
//   one (willInstallUpdateOnQuit) and the one `pixlift-cli update` asks for (showReadyToInstallAndRelaunch), whose command
//   is told so and returns at once rather than waiting out a recording of an hour.
// - The user driver is Sparkle's interface, implemented here as no interface: every question is answered «install»,
//   every notice is dropped, except that a check asked by `pixlift-cli update` sends its steps back to the command.
// - The feed and the disk image are signed with an EdDSA key (SUPublicEDKey) and refused when a signature does not
//   fit. The Developer ID is compared only when a new version carries another key (SUUpdateValidator, 2.10.1), so a stolen
//   key is enough for a false update: it is guarded as such.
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
    private var off: String?   // why Sparkle did not start
    private var asked = false   // the running check was asked by pixlift-cli update, which waits for its replies
    private var found: String?  // the version that check found

    func start() {
        let c: AnyClass = URLSessionConfiguration.self
        if let a = class_getClassMethod(c, NSSelectorFromString("defaultSessionConfiguration")),
           let b = class_getClassMethod(c, #selector(URLSessionConfiguration.memoryOnly)) { method_exchangeImplementations(a, b) }
        Self.removeEmptyLeftovers()
        // «Skip This Version» pressed in the windowed edition, whose settings this one shares: its version numbers are
        // others, and a skipped 0.7 there kept every update here silent up to 0.7.
        for k in ["SUSkippedVersion", "SUSkippedMajorVersion", "SUSkippedMajorSubreleaseVersion"] { UserDefaults.standard.removeObject(forKey: k) }
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do { try updater.start() } catch { off = error.localizedDescription; FileHandle.standardError.write(Data("Pixlift: updates off: \(error)\n".utf8)) }
        DistributedNotificationCenter.default().addObserver(forName: pixUpdateRequest, object: nil, queue: .main) { [weak self] n in
            guard let id = n.userInfo?["id"] as? String, !id.isEmpty else { return }   // an anonymous request is not answered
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

    // pixlift-cli repeats its request until it hears a reply; the repeats carry the same id and are one request. Every
    // reply carries the id of the request it answers, so a command hears only its own (two at once, or a stray poster).
    private var seen: Set<String> = []       // requests taken
    private var askedIDs: Set<String> = []   // commands that wait for this check: two at once both hear its end

    private func checkAsked(_ id: String) {
        guard seen.insert(id).inserted else { return }
        let running = asked
        asked = true
        askedIDs.insert(id)
        if running && waitingInstall == nil && waitingReady == nil { return reply("Checking for updates…", "progress") }
        if let off { return reply("Updates are off (Sparkle did not start: \(off))", "error") }
        if waitingInstall != nil || waitingReady != nil {
            return reply("Pixlift \(found ?? "update") is downloaded; it installs once Pixlift has finished what it is doing.", "waiting", version: found)
        }
        guard updater.canCheckForUpdates else { return reply("An update is already being checked or installed; try again in a minute.", "error") }
        updater.checkForUpdates()
    }

    // state: progress (more follows), current, waiting (installs once Pixlift is idle), installing, error.
    private func reply(_ message: String, _ state: String, version: String? = nil) {
        guard asked else { return }
        let ids = askedIDs
        if state != "progress" && state != "installing" { asked = false; askedIDs = [] }
        for id in ids {
            var info: [String: String] = ["message": message, "state": state, "id": id]
            if let version { info["version"] = version }
            DistributedNotificationCenter.default().postNotificationName(pixUpdateReply, object: nil, userInfo: info, deliverImmediately: true)
        }
    }

    // MARK: SPUUpdaterDelegate

    // A silently downloaded update would wait for the app to quit; a background app never quits, so it goes in now,
    // unless a recording runs: the install quits the app, and a daily check must not end someone's recording. Then it
    // waits for the recording to stop (recordingStopped, called by App).
    var recording: () -> Bool = { false }
    private var waitingInstall: (() -> Void)?                          // the daily check's install
    private var waitingReady: CheckedContinuation<Void, Never>?        // the install pixlift-cli update asked for

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            found = item.displayVersionString
            if recording() { waitingInstall = immediateInstallHandler } else { immediateInstallHandler() }
        }
        return true
    }

    /// Asked again: a recording ends while a crosshair is up, a crosshair closes while a recording runs.
    func recordingStopped() {
        guard !recording() else { return }
        if let ready = waitingReady { waitingReady = nil; ready.resume() }
        if let install = waitingInstall { waitingInstall = nil; install() }
    }

    // A user-initiated install (pixlift-cli update) comes here, not to willInstallUpdateOnQuit, and Sparkle installs
    // the moment this returns: so while a recording runs it returns only when the recording stops.
    private func readyToInstall() async {
        let version = found ?? "update"
        guard recording() else {
            return reply("Installing Pixlift \(version); it restarts by itself.", "installing", version: found ?? "new")
        }
        reply("Pixlift \(version) is downloaded; it installs once Pixlift has finished what it is doing.", "waiting", version: found)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in waitingReady = c }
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
        // Sparkle also comes here when there is a newer one this Mac cannot run; its raw value: systemIsTooOld is 3.
        let tooOld = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.intValue == 3
        await MainActor.run { reply(tooOld ? "A newer Pixlift needs a newer macOS; Pixlift \(current) is the last for this one." : "Pixlift \(current) is the newest version.", "current") }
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
        await readyToInstall()
        return .install
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}
    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool) async {}
    nonisolated func showUpdateInFocus() {}
    // Also after every answer above, which has ended the request already; alone it means that the person said no. Left asked,
    // every later command joined a check that was over.
    nonisolated func dismissUpdateInstallation() { MainActor.assumeIsolated { reply("The update was cancelled.", "error") } }
}
