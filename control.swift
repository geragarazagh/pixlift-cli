// Local Unix domain socket and state broadcast so external helpers (e.g. a menu bar control)
// can query and toggle Pixlift's screen recording without duplicating capture streams.
// Socket lives in ~/Library/Application Support/Pixlift/control.sock (dir 0700, sock 0600);
// every connection is checked with getpeereid() against the current UID, so other users cannot reach it
// (a sandboxed app cannot reach the folder at all). A command that starts a recording (start, toggle) is taken
// only from a program signed by the same developer team as this Pixlift: any process of the user could otherwise
// record the screen and microphone under Pixlift's grants, which macOS asks the person for app by app (security
// pass 2026-12-14). state and stop stay open to every process of the user.

import AVFoundation
import CoreGraphics
import Foundation
import Darwin
import Security

/// Whether the process at the other end of a Unix socket is signed by this app's own team (its Developer ID): the
/// peer's audit token, then its code checked against «anchor apple generic and certificate leaf[subject.OU] = TEAM».
/// A build of Pixlift with no team (ad hoc, a local build from source) has no team to match and takes the user's
/// own processes, as before.
func peerSignedByOurTeam(_ fd: Int32) -> Bool {
    guard let team = ownTeam else { return true }
    var token = audit_token_t()
    var len = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) == 0 else { return false }
    let data = withUnsafeBytes(of: &token) { Data($0) }
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess,
          let code else { return false }
    var req: SecRequirement?
    guard SecRequirementCreateWithString("anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"" as CFString,
                                         [], &req) == errSecSuccess, let req else { return false }
    return SecCodeCheckValidity(code, [], req) == errSecSuccess
}

/// The team that signed this running Pixlift, nil when none did.
let ownTeam: String? = {
    var me: SecCode?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
    var st: SecStaticCode?
    guard SecCodeCopyStaticCode(me, [], &st) == errSecSuccess, let st else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(st, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let d = info as? [String: Any] else { return nil }
    return d[kSecCodeInfoTeamIdentifier as String] as? String
}()

enum RecordingIPC {
    static let stateChangedNotification = Notification.Name("com.geragaraza.pixlift.recordingStateChanged")

    static var socketURL: URL {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pixlift", isDirectory: true)
        return base.appendingPathComponent("control.sock")
    }

    /// Whether the running Pixlift records, asked of it; nil when it does not answer.
    static func state() -> Bool? {
        switch ask("state") {
        case "recording": return true
        case "idle": return false
        default: return nil
        }
    }

    /// What macOS lets the running Pixlift do, and whether it is saving a recording: «screen=1 microphone=? saving=0» (?: macOS
    /// has not asked the person yet). A
    /// terminal's own permissions say nothing of it. Empty when it does not answer (an older one: «error»).
    static func access() -> [String: Bool] {
        var out: [String: Bool] = [:]
        for part in (ask("access") ?? "").split(separator: " ") {
            let kv = part.split(separator: "=")
            if kv.count == 2, kv[1] != "?" { out[String(kv[0])] = kv[1] == "1" }
        }
        return out
    }

    private static func ask(_ command: String) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout.size(ofValue: addr.sun_path)
        guard socketURL.path.utf8.count < size else { return nil }
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { $0.withMemoryRebound(to: CChar.self, capacity: size) { strlcpy($0, socketURL.path, size) } }
        let joined = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard joined == 0, write(fd, command, command.utf8.count) == command.utf8.count else { return nil }
        var buf = [UInt8](repeating: 0, count: 128)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func broadcast(recording: Bool) {
        DistributedNotificationCenter.default().postNotificationName(
            stateChangedNotification,
            object: recording ? "recording" : "idle",
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

final class ControlServer: @unchecked Sendable {   // all socket and state fields are accessed exclusively on serial `queue`
    private let queue = DispatchQueue(label: "com.geragaraza.pixlift.control")
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var active = false, saving = false
    private let socketPath: String
    private let onCommand: @Sendable (String) -> Void

    init(
        socketURL: URL = RecordingIPC.socketURL,
        onCommand: @escaping @Sendable (String) -> Void
    ) {
        self.socketPath = socketURL.path
        self.onCommand = onCommand
    }

    func setRecording(_ value: Bool) {
        queue.async { [self] in active = value }
    }
    func setSaving(_ value: Bool) {
        queue.async { [self] in saving = value }
    }

    func start() {
        queue.async { [self] in
            // Now, while the app on disk is the one that runs: asked first after an update had replaced it, the signature
            // could not be read, which counts as a build with no team, and that takes a start from anybody.
            _ = ownTeam
            let dir = (socketPath as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(dir, 0o700)
            _ = unlink(socketPath)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count < maxLen else { close(fd); return }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                    for (i, b) in pathBytes.enumerated() { dst[i] = CChar(bitPattern: b) }
                    dst[pathBytes.count] = 0
                }
            }

            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, addrLen)
                }
            }
            guard bound == 0 else { close(fd); return }
            _ = chmod(socketPath, 0o600)
            guard listen(fd, 8) == 0 else { close(fd); _ = unlink(socketPath); return }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)

            listenFD = fd
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.acceptClients() }
            src.setCancelHandler {
                close(fd)
            }
            source = src
            src.resume()
        }
    }

    func stop() {
        queue.sync {
            source?.cancel()
            source = nil
            listenFD = -1
            _ = unlink(socketPath)
        }
    }

    private func acceptClients() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { break }
            handleClient(client)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { return }
        // accept() hands on the listening socket's O_NONBLOCK on Darwin: a command that had not yet arrived read as
        // EAGAIN and was dropped with no reply. Blocking, with the 1 s limits below.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)

        // A client that hangs up before the reply must not take Pixlift down: without this the write raises SIGPIPE,
        // which kills the process (measured 2026-12-09: a test client that closed at once killed Pixlift mid-start).
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 64)
        let n = read(fd, &buf, buf.count)
        guard n > 0 else { return }
        let cmd = String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        let reply: String
        switch cmd {
        case "state":
            reply = active ? "recording\n" : "idle\n"
        case "access":
            let mic = AVCaptureDevice.authorizationStatus(for: .audio), asked = UserDefaults.standard.bool(forKey: "askedScreen")
            reply = "screen=\(CGPreflightScreenCaptureAccess() ? "1" : asked ? "0" : "?") microphone=\(mic == .authorized ? "1" : mic == .notDetermined ? "?" : "0") saving=\(saving ? 1 : 0)\n"
        case "toggle", "start":
            if peerSignedByOurTeam(fd) { onCommand(cmd); reply = "ok\n" } else { reply = "denied\n" }
        case "stop":
            onCommand(cmd)
            reply = "ok\n"
        default:
            reply = "error\n"
        }
        _ = reply.withCString { ptr in write(fd, ptr, strlen(ptr)) }
    }
}
