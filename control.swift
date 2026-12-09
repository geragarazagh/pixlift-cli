// Local Unix domain socket and state broadcast so external helpers (e.g. a menu bar control)
// can query and toggle Pixlift's screen recording without duplicating capture streams.
// Socket lives in ~/Library/Application Support/Pixlift/control.sock (dir 0700, sock 0600);
// every connection is checked with getpeereid() against the current UID so sandboxed apps
// and other users cannot reach or trigger recording.

import Foundation
import Darwin

enum RecordingIPC {
    static let stateChangedNotification = Notification.Name("com.geragaraza.pixlift.recordingStateChanged")

    static var socketURL: URL {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Pixlift", isDirectory: true)
        return base.appendingPathComponent("control.sock")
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
    private var active = false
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

    func start() {
        queue.async { [self] in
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
        case "toggle", "start", "stop":
            onCommand(cmd)
            reply = "ok\n"
        default:
            reply = "error\n"
        }
        _ = reply.withCString { ptr in write(fd, ptr, strlen(ptr)) }
    }
}
