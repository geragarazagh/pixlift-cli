// Recording the whole screen: video, the Mac's sound and the microphone, into one MP4 (written as a fragmented
// QuickTime movie first, so a crash loses seconds: MovieFile).
//
// Why it is built this way (macOS 27.2.1, measured 2026-11-14):
// - Reference: macOS's own recording (screencapture -v, the same as ScreenCaptureKit's SCRecordingOutput on
//   27) is H.264 Main, native pixels (3456 x 2234 here), variable frame rate up to the display's 120 Hz,
//   bt709, one AAC stereo 48 kHz track with the Mac's sound and the microphone mixed, 5-10 Mbit/s.
// - SCRecordingOutput itself needs macOS 15 and mixes the microphone into one track only from 27
//   (mixesAudioWithMicrophone). Players and Telegram play only the first audio track, so the mix is done
//   here: SCStream frames and sound (macOS 13+) and the microphone through AVCaptureSession (every
//   version) go into one AVAssetWriter. One path from macOS 13 to 27, and the bit rate is ours to set.
// - On a screen larger than 4096 x 2304 macOS's own recording stays H.264 and is scaled down to that size (a 5K screen,
//   27.2, measured 2026-12-23), and so is this one: past it the H.264 encoder gave about 37 frames a second of 60.
// - H.264, not HEVC: what macOS itself writes, and every phone, browser and messenger plays it. High
//   profile at about twice macOS's bit rate: same frames, fewer blocks in fast scrolling of small text.
// - Frames come only when the screen changes (ScreenCaptureKit's idle frames are skipped), so a still
//   screen costs little and the file has a variable frame rate, like macOS's own.
// - A still screen gives no frames at all, and the writer closes a fragment only up to its last ones: of a minute of one slide
//   with a voice over it a crash left nothing that plays (measured 2026-12-24). So a screen that stands still for five seconds
//   has its last frame written again (Core.keepFragments): of 60 seconds 50 were there then, for some 20 MB a minute of a page
//   full of text at 3456 x 2234 (every second: 120 MB, no safer).
// - All three sources run on the host clock, so their timestamps place them on one time line.
// - A microphone that is unplugged mid-recording (a headset switched off, a monitor's cable) is replaced by the one macOS
//   uses from then on: the mixer takes any format, and the gap is silence. With none left the rest has the Mac's sound
//   only, and the person is told at the end (App.finishRecording).

import AVFoundation
@preconcurrency import ScreenCaptureKit

/// The recording's file: written as a fragmented QuickTime movie (Recorder.Core), delivered as MP4.
enum MovieFile {
    static let prefix = "pixlift-"

    /// The picture's size: the screen's own pixels, or as many as the encoder takes at the display's full rate, 4096 x 2304
    /// (a tall screen: 2304 x 4096). Even numbers then, as H.264 wants.
    static func size(_ width: Int, _ height: Int) -> (Int, Int) {
        let w = Double(width), h = Double(height)
        let scale = min(1, 4096 / max(w, h), (4096 * 2304 / (w * h)).squareRoot())
        return scale == 1 ? (width, height) : (Int(w * scale / 2) * 2, Int(h * scale / 2) * 2)
    }

    /// Where a recording is written until it is delivered, and kept when no place takes it: beside control.sock. Not the
    /// temporary folder (until 2026-12-22): macOS empties that when it starts, so a power cut or a restart took the whole
    /// recording, not its last ten seconds. Left out of Time Machine: a movie being written is worth nothing there.
    static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pixlift/Recordings", isDirectory: true)

    /// A new movie for a recording, named with this process's id so that another Pixlift starting meanwhile
    /// (open -n, a test copy) leaves a live recording alone (security pass 2026-12-14: it converted and deleted it).
    static func temporary() -> URL {
        if !FileManager.default.fileExists(atPath: folder.path) {   // each time: a cleaner may take it while Pixlift runs
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var u = folder, v = URLResourceValues(); v.isExcludedFromBackup = true
            try? u.setResourceValues(v)
        }
        return folder.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString).mov")
    }

    /// The process a movie belongs to is still running: its recording is not a leftover. Names without an id (before
    /// 2026-12-14) count as left over, and so does a movie last written or renamed (claim) before the process that has its
    /// id now began: ids start over when the Mac does.
    static func ownerAlive(_ url: URL, touched: Date? = nil) -> Bool {
        let rest = url.lastPathComponent.dropFirst(prefix.count)
        guard let dash = rest.firstIndex(of: "-"), let pid = Int32(rest[..<dash]), pid > 1, pid != getpid() else { return false }
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return true }
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return true }
        let last = touched?.timeIntervalSince1970 ?? Double(st.st_ctimespec.tv_sec)
        return Double(info.kp_proc.p_starttime.tv_sec) <= last + 2   // two seconds: a clock set right in between
    }

    /// Takes a leftover for this process by giving it its own id: of two copies started at once only one can, the other
    /// goes on to the next. Nil when it is gone. Half a conversion beside it goes.
    static func claim(_ url: URL) -> URL? {
        let own = temporary().deletingPathExtension().appendingPathExtension(url.pathExtension)
        guard (try? FileManager.default.moveItem(at: url, to: own)) != nil else { return nil }
        if url.pathExtension == "mov" { try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("mp4")) }
        return own
    }

    /// The copy `bring` was making when Pixlift was killed or the disk went away: its path is written down before it starts.
    /// The folder is not searched for it: a look into the Desktop at launch would have macOS ask a new person for access.
    static func removeHalfCopy(_ d: UserDefaults = .standard) {
        guard let path = d.string(forKey: "halfCopy") else { return }
        let f = URL(fileURLWithPath: path)
        if f.lastPathComponent.hasPrefix("." + prefix), plainOwnFile(f) { try? FileManager.default.removeItem(at: f) }
        if !FileManager.default.fileExists(atPath: path), isFolder(f.deletingLastPathComponent().path) { d.removeObject(forKey: "halfCopy") }   // else its disk is not here yet
    }

    /// Pictures of the screen that a quit or a crash left in the temporary folder between the capture and its delivery.
    static func removeOldPictures() {
        let dir = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where f.pathExtension == "png" && oursByName(f) && plainOwnFile(f) && Date().timeIntervalSince(created(f)) > 3600 {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// «pixlift-UUID» or «ocr-UUID», as this app names them: the folder is every program's.
    static func oursByName(_ f: URL) -> Bool {
        let n = f.deletingPathExtension().lastPathComponent
        return [prefix, "ocr-"].contains { n.hasPrefix($0) && UUID(uuidString: String(n.dropFirst($0.count))) != nil }
    }

    /// Copies the movie's samples unchanged into an MP4 beside it (no re-encoding: a disk copy's time) with the index at
    /// the front, so Telegram and browsers start playing before the end has loaded, and deletes the movie. A movie
    /// that cannot be read (killed before its first fragment) throws.
    static func mp4(from mov: URL) async throws -> URL {
        let out = mov.deletingPathExtension().appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: out)
        // No references: a leftover may be another program's file, and a movie can point at a second one Pixlift may read.
        let asset = AVURLAsset(url: mov, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "Pixlift", code: 5, userInfo: [NSLocalizedDescriptionKey: "The recording could not be read"])
        }
        session.shouldOptimizeForNetworkUse = true
        do {
            if #available(macOS 15, *) {
                try await session.export(to: out, as: .mp4)
            } else {
                session.outputURL = out
                session.outputFileType = .mp4
                await session.export()
                if let e = session.error { throw e }
                guard session.status == .completed else {
                    throw NSError(domain: "Pixlift", code: 5, userInfo: [NSLocalizedDescriptionKey: "The recording could not be converted"])
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: out)   // the half of it written (a full disk); the movie stays
            throw error
        }
        // The movie goes only for an MP4 that is as long: a copy that ended early without an error would be all there is.
        let long = (try? await AVURLAsset(url: mov).load(.duration))?.seconds ?? 0, copied = (try? await AVURLAsset(url: out).load(.duration))?.seconds ?? 0
        guard copied > 0, copied >= long - 1 else {
            try? FileManager.default.removeItem(at: out)
            throw NSError(domain: "Pixlift", code: 5, userInfo: [NSLocalizedDescriptionKey: "The recording could not be converted whole"])
        }
        try? FileManager.default.removeItem(at: mov)
        return out
    }

    /// A movie in which nothing plays. A small one is a recording killed before its first fragment; a large one may still hold
    /// what somebody can recover, and goes to the Trash: where it is now, to be told.
    static func dropUnreadable(_ url: URL, limit: Int = 1_000_000, trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> String? {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > limit else { try? FileManager.default.removeItem(at: url); return nil }
        do { try trash(url) } catch { return L("Nothing in it can be played:") + " " + url.path }   // no Trash took it: it stays
        return L("Nothing in it can be played; it is in the Trash:") + " " + url.lastPathComponent
    }

    /// Something plays in the file: a movie cut short (a failed writer, a crash) does up to its last fragment.
    static func readable(_ url: URL) async -> Bool {
        ((try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0) > 0
    }

    /// A recording bound for another disk is copied there off the main thread, under a hidden name in the folder it goes
    /// to, so that the move by its own name is instant: the move itself copied on the main thread, and a long recording
    /// froze the app for minutes. Nil when the folder is on the file's own disk; throws when the disk refuses the copy.
    /// `noted`: written down for the next launch (removeHalfCopy): a recording's; one note is kept, and a screenshot is small.
    static func bring(_ file: URL, to folder: URL, noted: Bool = true) async throws -> URL? {
        try await Task.detached(priority: .userInitiated) {
            func disk(_ u: URL) -> NSObject? { (try? u.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
            guard let from = disk(file), let to = disk(folder), !from.isEqual(to) else { return nil }
            let near = folder.appendingPathComponent("." + file.lastPathComponent)
            try? FileManager.default.removeItem(at: near)   // what an earlier try left there: the copy refuses a name that is taken
            if noted { UserDefaults.standard.set(near.path, forKey: "halfCopy") }
            do { try FileManager.default.copyItem(at: file, to: near) } catch {
                try? FileManager.default.removeItem(at: near)
                throw error   // the note stays: with the disk gone the half copy may still be on it
            }
            return near
        }.value
    }

    /// Movies left by a recording that never finished (Pixlift crashed or was killed) or that no place took, oldest first;
    /// an MP4 beside its movie is half a conversion, not a leftover. The temporary folder too, where versions before
    /// 2026-12-22 wrote. Only called at launch, when no recording of this app runs.
    static func leftovers() -> [URL] {
        let files = [folder, FileManager.default.temporaryDirectory].flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.creationDateKey])) ?? []
        }
        // Only a plain file of this user: the folders are open to every program the user runs, and a planted
        // link to a movie elsewhere would have Pixlift, with its folder grants, copy that movie out (security pass
        // 2026-12-14).
        return files.filter { f in
            guard f.lastPathComponent.hasPrefix(prefix), plainOwnFile(f), !ownerAlive(f) else { return false }
            return f.pathExtension == "mov"
                || f.pathExtension == "mp4" && !files.contains { $0.lastPathComponent == f.deletingPathExtension().lastPathComponent + ".mov" }
        }
            .sorted { created($0) < created($1) }
    }

    static func plainOwnFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == getuid()
    }

    static func created(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
    }
}

/// What Record Selected Portion records of a display: whole pixels, so that the picture is copied and never resampled (but for one larger than the recording can be: MovieFile.size),
/// an even number each way, as H.264 needs, and not fewer than 128, since an encoder may refuse a picture of a few
/// pixels. A smaller portion, or an odd one, is widened by what is beside it.
struct Crop: Equatable {
    static let least = 128
    var source: CGRect          // in points from the display's top left corner: SCStreamConfiguration.sourceRect
    var width: Int, height: Int // in pixels

    /// `portion` and `display` (its bounds) in the desktop's coordinates, `scale` pixels to a point.
    init(_ portion: CGRect, on display: CGRect, scale: CGFloat) {
        // From and to along one side, in pixels of the display. A hundredth off: 100.3 points twice over is 200.6.
        func side(_ from: CGFloat, _ to: CGFloat, _ length: CGFloat) -> (at: Int, count: Int) {
            let all = Int((length * scale + 0.01).rounded(.down))
            let lo = min(max(0, Int((from * scale + 0.01).rounded(.down))), all)
            let hi = min(max(0, Int((to * scale - 0.01).rounded(.up))), all)
            var count = max(hi - lo, Crop.least)
            count += count % 2
            count = min(count, all - all % 2)
            return (min(lo, all - count), count)
        }
        let x = side(portion.minX - display.minX, portion.maxX - display.minX, display.width)
        let y = side(portion.minY - display.minY, portion.maxY - display.minY, display.height)
        width = x.count; height = y.count
        source = CGRect(x: CGFloat(x.at) / scale, y: CGFloat(y.at) / scale, width: CGFloat(x.count) / scale, height: CGFloat(y.count) / scale)
    }
}

/// Sums sound from several sources by their timestamps into one 48 kHz stereo stream.
/// A source's buffers follow each other without gaps or overlaps; a timestamp more than 50 ms off the
/// expected place (a dropout) moves the source there. What lies more than half a second behind the
/// newest sound is final and goes to the encoder; a buffer arriving later than that loses its late part.
final class Mixer {
    static let rate = 48000.0
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Mixer.rate, channels: 2, interleaved: false)!
    let start: CMTime
    private var left: [Float] = [], right: [Float] = []
    private var base: Int64 = 0              // time line position of left[0]
    private var next: [Int: Int64] = [:]     // per source: where its next buffer is expected
    private var converters: [Int: AVAudioConverter] = [:]
    private let hold = Int64(Mixer.rate / 2)

    init(start: CMTime) { self.start = start }

    /// A sample's format, or nil when it is not linear PCM the mixer can read (such a buffer is dropped, the
    /// recording goes on). Not AVAudioFormat(cmAudioFormatDescription:): Swift imports it as non-failable, yet it
    /// returns nil for more than two channels without a channel layout, which is what the built-in microphone
    /// delivers while another app runs voice processing (a FaceTime call; 3 channels, measured 2026-12-09), and
    /// that nil crashed AVAudioPCMBuffer. Such channels get a discrete layout here, so they can be read.
    static func format(of desc: CMAudioFormatDescription) -> AVAudioFormat? {
        guard var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0, asbd.mSampleRate > 0 else { return nil }
        var size = 0
        if let layout = CMAudioFormatDescriptionGetChannelLayout(desc, sizeOut: &size), size > 0 {
            return AVAudioFormat(streamDescription: &asbd, channelLayout: AVAudioChannelLayout(layout: layout))
        }
        if asbd.mChannelsPerFrame <= 2 { return AVAudioFormat(streamDescription: &asbd) }
        guard let discrete = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame) else { return nil }
        return AVAudioFormat(streamDescription: &asbd, channelLayout: discrete)
    }

    /// Converts any PCM sample buffer to 48 kHz stereo float. Mono goes to both channels; of more than two, the
    /// first two are taken.
    func pcm(_ sample: CMSampleBuffer, source: Int) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              let inFormat = Mixer.format(of: desc) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return nil }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr else { return nil }
        if inFormat == format { return input }
        if asbd.mChannelsPerFrame == 1, asbd.mSampleRate == Mixer.rate, inFormat.commonFormat == .pcmFormatFloat32,
           let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let mono = input.floatChannelData?[0] {
            out.frameLength = frames
            for c in 0..<2 { out.floatChannelData![c].update(from: mono, count: Int(frames)) }
            return out
        }
        if converters[source]?.inputFormat != inFormat {
            converters[source] = AVAudioConverter(from: inFormat, to: format)
            if asbd.mChannelsPerFrame == 1 { converters[source]?.channelMap = [0, 0] }
            if asbd.mChannelsPerFrame > 2 { converters[source]?.channelMap = [0, 1] }
        }
        guard let converter = converters[source] else { return nil }
        let capacity = AVAudioFrameCount(Double(frames) * Mixer.rate / asbd.mSampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var given = false
        _ = converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return input
        }
        return out
    }

    /// The buffer's loudest sample; nil when it could not be read.
    @discardableResult
    func add(_ sample: CMSampleBuffer, source: Int) -> Float? {
        guard let buffer = pcm(sample, source: source), let data = buffer.floatChannelData else { return nil }
        let n = Int64(buffer.frameLength)
        var peak: Float = 0
        for i in 0..<Int(n) { peak = max(peak, abs(data[0][i]), abs(data[1][i])) }
        var at = Int64((CMSampleBufferGetPresentationTimeStamp(sample) - start).seconds * Mixer.rate)
        if let expected = next[source], abs(at - expected) < Int64(Mixer.rate / 20) { at = expected }
        next[source] = at + n
        let end = at + n
        if end > base + Int64(left.count) {
            let grow = Int(end - base) - left.count
            left.append(contentsOf: repeatElement(0, count: grow)); right.append(contentsOf: repeatElement(0, count: grow))
        }
        let from = max(at, base)
        guard from < end else { return peak }
        let skip = Int(from - at), into = Int(from - base)
        for i in 0..<Int(end - from) {
            left[into + i] += data[0][skip + i]
            right[into + i] += data[1][skip + i]
        }
        return peak
    }

    /// Final sound as interleaved float sample buffers, clipped to full scale. `all` at the end.
    func take(all: Bool = false) -> CMSampleBuffer? {
        let newest = next.values.max() ?? base
        let upTo = all ? base + Int64(left.count) : min(newest - hold, base + Int64(left.count))
        let count = Int(upTo - base)
        guard count > 0 else { return nil }
        var interleaved = [Float](repeating: 0, count: count * 2)
        for i in 0..<count {
            interleaved[2 * i] = max(-1, min(1, left[i]))
            interleaved[2 * i + 1] = max(-1, min(1, right[i]))
        }
        let pts = start + CMTime(value: base, timescale: CMTimeScale(Mixer.rate))
        left.removeFirst(count); right.removeFirst(count)
        base = upTo
        return Mixer.sampleBuffer(interleaved, frames: count, at: pts)
    }

    static func sampleBuffer(_ samples: [Float], frames: Int, at pts: CMTime) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &desc) == noErr, let desc else { return nil }
        let bytes = samples.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        _ = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: desc,
                                                              sampleCount: frames, presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &out)
        return out
    }
}

/// Facts about one recording, for tests and errors.
struct RecordingStats: Sendable {
    var framesIn = 0, framesWritten = 0, systemBuffers = 0, micBuffers = 0
}

/// A call to macOS that may never come back, waited for so long and no longer: a recording that was starting or stopping stood
/// so until Pixlift was killed, deaf to every key. Two minutes at the start, where macOS may be asking the person for the screen. `late` gets a result that comes after the time is up.
func limited<T: Sendable>(_ seconds: Double, _ what: String, _ work: @escaping @Sendable () async throws -> T, late: (@Sendable (T) -> Void)? = nil) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        let once = Once()
        Task.detached {
            let r: Result<T, Error>
            do { r = .success(try await work()) } catch { r = .failure(error) }
            if once.first() { c.resume(with: r) } else if case .success(let v) = r { late?(v) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            if once.first() { c.resume(throwing: NSError(domain: "Pixlift", code: 6, userInfo: [NSLocalizedDescriptionKey: "macOS did not answer: \(what)"])) }
        }
    }
}

/// Whether a microphone gives sound: buffers come from one switched off, or one in a closed MacBook, too, with nothing in them.
/// Said once: when no buffer has come for ten seconds, or only empty ones for thirty, or, once it has been heard, for three
/// minutes (a noise gate gives perfect silence between two sentences, and before the first one).
struct SilenceWatch {
    private var heard = false, sound: Double?, buffer: Double?, told = false
    private var before = false
    init(after last: SilenceWatch? = nil) { before = last.map { !$0.silent } ?? false }
    /// A buffer that came at `at` (seconds) with this loudest sample; nil asks only for the time gone by. True: say it now.
    mutating func take(_ peak: Float?, at: Double) -> Bool {
        if sound == nil { sound = at; buffer = at }
        if let peak { buffer = at; if peak > 0.00001 { heard = true; sound = at } }   // -100 dB: any live room is louder
        guard !told, let sound, let buffer, at - buffer >= 10 || at - sound >= (heard ? 180 : 30) else { return false }
        told = true
        return true
    }
    /// Not a sound in the whole recording.
    var silent: Bool { !heard && !before }
}

/// Off-main-thread handle to one screen recording. All AVFoundation / CoreMediaIO / AVAssetWriter
/// creation, sample handling, stop, and deallocation happen on `queue` so the main thread never
/// blocks on AudioComponentRegistrar, AVAssetWriter teardown, or AVCaptureSession.
final class Recorder: @unchecked Sendable {   // all mutable state (core, lastStats) is accessed exclusively on serial `queue`
    let file: URL
    private let queue = DispatchQueue(label: "com.geragaraza.pixlift.recorder")
    /// Called when the recording ends by itself; macOS's reason, or nil when there is nothing to tell: the person pressed
    /// macOS's own Stop, or the writer failed, which stop() throws.
    private let onSystemStop: (@Sendable (String?) -> Void)?
    /// The microphone was unplugged and there is no other, or it has given no sound for ten seconds: said while there is still
    /// something to be done about it, not after the recording. True: it is gone.
    private let onMicrophone: (@Sendable (Bool) -> Void)?
    // Accessed exclusively on `queue`.
    private var core: Core?
    private var lastStats = RecordingStats()
    private var lostMicrophone = false
    private var silentMicrophone = false

    init(file: URL, stoppedBySystem: (@Sendable (String?) -> Void)? = nil, microphone: (@Sendable (Bool) -> Void)? = nil) {
        self.file = file
        self.onMicrophone = microphone
        self.onSystemStop = stoppedBySystem
    }

    deinit {
        if let c = core {
            queue.async { _ = c }
        }
    }

    var stats: RecordingStats {
        queue.sync { core?.stats ?? lastStats }
    }

    /// After stop(): the microphone went away during the recording and there was no other.
    var endedWithoutMicrophone: Bool { queue.sync { lostMicrophone } }
    /// After stop(): there was a microphone, and in more than ten seconds (a Bluetooth one takes a few to wake) not a sound
    /// came from it.
    var microphoneSilent: Bool { queue.sync { silentMicrophone } }

    /// Starts recording a whole display, or a `portion` of it (Portion's coordinates); `microphoneID` nil records the Mac's
    /// sound only.
    /// Returns `true` if macOS already stopped the stream while start was finishing.
    @discardableResult
    func start(display id: CGDirectDisplayID, portion: CGRect? = nil, maxFPS: Int = 60, microphoneID: String? = nil) async throws -> Bool {
        nonisolated(unsafe) let content = try await limited(120, "list of displays") { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? (portion == nil ? content.displays.first : nil) else {
            throw NSError(domain: "Pixlift", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display to record"])
        }
        // The display's backing pixels in its current mode (3456 x 2234 here): what a screenshot of it has.
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let crop = portion.map { p in
            Crop(p, on: CGDisplayBounds(display.displayID), scale: mode.map { CGFloat($0.pixelWidth) / CGFloat(max($0.width, 1)) } ?? 2)
        }
        let (width, height) = MovieFile.size(crop?.width ?? mode?.pixelWidth ?? display.width * 2, crop?.height ?? mode?.pixelHeight ?? display.height * 2)
        let hz = max(maxFPS, 30)

        var startError: Error?
        do {
            let stream: SCStream = try await withCheckedThrowingContinuation { c in
                queue.async {
                    do {
                        let core = try Core(
                            file: self.file,
                            display: display,
                            source: crop?.source,
                            width: width,
                            height: height,
                            hz: hz,
                            microphoneID: microphoneID,
                            queue: self.queue,
                            onSystemStop: self.onSystemStop,
                            onMicrophone: self.onMicrophone
                        )
                        self.core = core
                        c.resume(returning: core.stream)
                    } catch {
                        c.resume(throwing: error)
                    }
                }
            }
            nonisolated(unsafe) let s = stream
            try await limited(120, "start of the recording", { try await s.startCapture() }, late: { Task { try? await s.stopCapture() } })
        } catch {
            startError = error
        }

        if let startError {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async {
                    if let core = self.core {
                        core.cancelBeforeStart()
                        self.lastStats = core.stats
                        self.core = nil
                    }
                    c.resume()
                }
            }
            throw startError
        }

        // Start microphone on `queue` unless macOS already stopped the stream while startCapture() was finishing
        // (security pass 2026-11-14: do not leave the microphone running alone).
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            queue.async {
                guard let core = self.core else {
                    c.resume(returning: true)
                    return
                }
                if core.streamEnded || core.stopping {
                    c.resume(returning: true)
                    return
                }
                core.startMicrophone { c.resume(returning: false) }
            }
        }
    }

    /// Stops and finishes the file; it is complete when this returns, and the underlying
    /// AVFoundation objects are released on `queue`.
    func stop() async throws {
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        do {
            let stream: SCStream? = await withCheckedContinuation { c in
                queue.async { c.resume(returning: self.core?.stream) }
            }
            nonisolated(unsafe) let s = stream
            try? await limited(10, "end of the recording") { try await s?.stopCapture() }   // the file is finished all the same
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let core = self.core else {
                    c.resume(throwing: NSError(domain: "Pixlift", code: 3, userInfo: [NSLocalizedDescriptionKey: "No frame was recorded"]))
                    return
                }
                core.stopping = true
                core.stopMicrophone()
                self.lostMicrophone = core.microphoneLost
                self.silentMicrophone = core.mic != nil && core.micSound.silent && core.mixer.map { (end - $0.start).seconds > 10 } ?? false
                guard let mixer = core.mixer else {
                    core.writer.cancelWriting()
                    self.lastStats = core.stats
                    self.core = nil
                    c.resume(throwing: NSError(domain: "Pixlift", code: 3, userInfo: [NSLocalizedDescriptionKey: "No frame was recorded"]))
                    return
                }
                if let rest = mixer.take(all: true) { core.pending.append(rest) }
                // The encoder takes the last half second in a few milliseconds; two seconds is a stall, and the file is finished without it.
                for _ in 0..<1000 where !core.pending.isEmpty {
                    core.drain()
                    if !core.pending.isEmpty { usleep(2000) }
                }
                // A writer that failed while recording (the disk filled up) raises here instead of throwing; what it wrote
                // up to its last fragment stays in the file.
                guard core.writer.status == .writing else {
                    let err = core.writer.error ?? NSError(domain: "Pixlift", code: 4)
                    self.lastStats = core.stats
                    self.core = nil
                    c.resume(throwing: err)
                    return
                }
                core.finishPicture(end)
                // `end` is the moment of the stop; the first frame may still have come after it, and a session that ends
                // before it starts raises.
                core.writer.endSession(atSourceTime: max(end, mixer.start))
                core.video.markAsFinished(); core.audio.markAsFinished()
                // No time limit: a disk that is only slow would lose what is still to be written.
                core.writer.finishWriting {
                    let ok = core.writer.status == .completed
                    let err = core.writer.error ?? NSError(domain: "Pixlift", code: 4)
                    self.queue.async {
                        self.lastStats = core.stats
                        self.core = nil
                        if ok { c.resume() } else { c.resume(throwing: err) }
                    }
                }
            }
        }
    }

    /// Inner recording state. Created, mutated, and deallocated strictly off the main thread on `queue`.
    private final class Core: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {   // created, mutated, and released exclusively on `queue`
        let queue: DispatchQueue
        private let onSystemStop: (@Sendable (String?) -> Void)?
        var stream: SCStream!
        var mic: AVCaptureSession?
        /// Everything done to the microphone's session is done here, never on `queue`: a device that hangs (a Bluetooth one going
        /// away) held the recorder with it, and the movie was not finished. In one place, since a session started or stopped
        /// between another thread's beginConfiguration and commitConfiguration raises.
        private let micQueue = DispatchQueue(label: "com.geragaraza.pixlift.microphone")
        private var micStarted = false            // on `queue`
        nonisolated(unsafe) private var micOff = false   // on `micQueue`
        /// `then` once it runs, or three seconds later when the device does not answer.
        func startMicrophone(then: @escaping @Sendable () -> Void) {
            guard let mic else { return then() }
            micStarted = true
            let once = Once()
            micQueue.async { [weak self] in
                if self?.micOff == false { mic.startRunning() }
                if once.first() { then() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if once.first() { then() } }
        }
        func stopMicrophone() {
            guard let mic else { return }
            micQueue.async { [weak self] in self?.micOff = true; mic.stopRunning() }
        }
        var microphoneLost = false
        private var micWatch: NSObjectProtocol?
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        let audio: AVAssetWriterInput
        var mixer: Mixer?
        var pending: [CMSampleBuffer] = []
        var stopping = false
        var streamEnded = false
        private var writerFailed = false
        private var silenced = false   // ended by itself: no microphone comes back on
        var stats = RecordingStats()
        private let onMicrophone: (@Sendable (Bool) -> Void)?
        var micSound = SilenceWatch()
        private var lastFrame: CMSampleBuffer?, lastPTS = CMTime.negativeInfinity
        private var ticker: DispatchSourceTimer?

        init(
            file: URL,
            display: SCDisplay,
            source: CGRect?,
            width: Int,
            height: Int,
            hz: Int,
            microphoneID: String?,
            queue: DispatchQueue,
            onSystemStop: (@Sendable (String?) -> Void)?,
            onMicrophone: (@Sendable (Bool) -> Void)?
        ) throws {
            self.queue = queue
            self.onSystemStop = onSystemStop
            self.onMicrophone = onMicrophone
            // A QuickTime movie with a fragment every 10 s (movieFragmentInterval), as AVCaptureMovieFileOutput writes by
            // default: a crash leaves a movie playable up to the last fragment instead of one with no moov at all (the
            // 54-minute take lost 2026-12-09). Measured on macOS 27.2 the same day: with .mov the finished file is
            // defragmented into a plain movie and a killed one plays to its last fragment; with .mp4 the writer kept
            // the fragments and lost the tail even of a finished file (4.1 s of 7). So .mov while recording, and
            // MovieFile.mp4 turns the result into the MP4 that is delivered.
            writer = try AVAssetWriter(outputURL: file, fileType: .mov)
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Mixer.rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            audio.expectsMediaDataInRealTime = true

            // About 2x macOS's own (5-10 Mbit/s at 3456 x 2234), scaled by the number of pixels.
            let bitRate = max(4_000_000, Int(Double(width * height) * 2.6))
            video = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate,
                                                  AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                                  AVVideoExpectedSourceFrameRateKey: hz,
                                                  AVVideoMaxKeyFrameIntervalDurationKey: 2]])
            video.expectsMediaDataInRealTime = true
            super.init()

            writer.add(video); writer.add(audio)
            guard writer.startWriting() else { throw writer.error ?? NSError(domain: "Pixlift", code: 2) }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let c = SCStreamConfiguration()
            c.width = width; c.height = height
            if let source { c.sourceRect = source }
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(hz))
            c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // what the encoder takes, no conversion
            c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            c.colorSpaceName = CGColorSpace.sRGB                              // bt709 primaries, as macOS's own recording
            c.showsCursor = true
            c.queueDepth = 8
            c.capturesAudio = true
            c.sampleRate = Int(Mixer.rate); c.channelCount = 2
            c.excludesCurrentProcessAudio = true

            do {
                if let microphoneID, let device = AVCaptureDevice(uniqueID: microphoneID) ?? AVCaptureDevice.default(for: .audio) {
                    let session = AVCaptureSession()
                    let input = try AVCaptureDeviceInput(device: device)
                    let output = AVCaptureAudioDataOutput()
                    // Two channels asked for, not the device's own count: that count changes mid-recording (the
                    // built-in microphone goes 1 -> 3 channels while a FaceTime call runs voice processing, measured
                    // 2026-12-09), and with the key set the output keeps 2 through it (a mono mic on both).
                    output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Mixer.rate, AVLinearPCMBitDepthKey: 32,
                                            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true, AVNumberOfChannelsKey: 2]
                    output.setSampleBufferDelegate(self, queue: queue)
                    if session.canAddInput(input) { session.addInput(input) }
                    if session.canAddOutput(output) { session.addOutput(output) }
                    mic = session
                    micWatch = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] n in
                        guard let gone = (n.object as? AVCaptureDevice)?.uniqueID else { return }
                        queue.async { self?.microphoneGone(gone) }
                    }
                }
                let s = SCStream(filter: filter, configuration: c, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                stream = s
            } catch {
                writer.cancelWriting()
                mic = nil
                throw error
            }
        }

        deinit {
            if let micWatch { NotificationCenter.default.removeObserver(micWatch) }
            ticker?.cancel()
        }

        // MARK: the microphone unplugged

        private func microphoneGone(_ id: String) {   // on `queue`
            guard !stopping, !silenced, let session = mic else { return }
            micQueue.async { [weak self] in
                guard let self, !self.micOff,
                      let old = session.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).first(where: { $0.device.uniqueID == id }) else { return }
                self.queue.async { self.microphoneLost = true }   // before the calls: a device that hangs in them is lost too
                session.beginConfiguration()
                session.removeInput(old)
                session.commitConfiguration()
                self.takeDefaultMicrophone(session, tries: 10)
            }
        }

        /// macOS may need a moment to settle on another default input: asked again every half second, ten times. On `micQueue`.
        private func takeDefaultMicrophone(_ session: AVCaptureSession, tries: Int) {
            guard !micOff, session.inputs.isEmpty else { return }
            if let device = AVCaptureDevice.default(for: .audio), device.isConnected,
               let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.beginConfiguration()
                session.addInput(input)
                session.commitConfiguration()
                if !session.isRunning { session.startRunning() }
                queue.async {
                    self.microphoneLost = false
                    self.micSound = SilenceWatch(after: self.micSound)   // another one: heard or not anew
                }
                return
            }
            guard tries > 1 else { onMicrophone?(true); return }
            micQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.takeDefaultMicrophone(session, tries: tries - 1) }
        }

        func cancelBeforeStart() {
            stopping = true
            writer.cancelWriting()
            mic = nil
            stream = nil
            ticker?.cancel()
        }

        // MARK: samples (on `queue`)

        func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
            guard !stopping, sample.isValid else { return }
            switch type {
            case .screen: frame(sample)
            case .audio: sound(sample, source: 0)
            default: break
            }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard !stopping else { return }
            sound(sample, source: 1)
        }

        private func frame(_ sample: CMSampleBuffer) {
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  CMSampleBufferGetImageBuffer(sample) != nil else { return }
            guard writerWorks() else { return }
            stats.framesIn += 1
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if mixer == nil {
                writer.startSession(atSourceTime: pts)
                mixer = Mixer(start: pts)
                watch()
            }
            lastFrame = sample
            // Late, and older than the frame written again (keepFragments): the writer takes time forwards only, so it goes in a
            // moment after that one. Dropped, it left the slide before it in the recording for as long as the screen stood still.
            guard pts > lastPTS else { append(sample, at: lastPTS + CMTime(value: 1, timescale: 600)); return }
            if video.isReadyForMoreMediaData, video.append(sample) { stats.framesWritten += 1; lastPTS = pts }
        }

        private func append(_ frame: CMSampleBuffer, at time: CMTime) {
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid), again: CMSampleBuffer?
            guard video.isReadyForMoreMediaData, CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: frame, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &again) == noErr,
                  let again, video.append(again) else { return }
            lastPTS = time
        }

        /// Every second, on `queue`: the last frame again when the screen stands still, and the microphone's silence.
        private func watch() {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.tick(CMClockGetTime(CMClockGetHostTimeClock())) }
            t.resume()
            ticker = t
        }

        private func tick(_ now: CMTime) {
            guard !stopping, !silenced, writer.status == .writing else { return }
            keepFragments(now)
            // Buffers may stop coming altogether, also of a session that has ended by itself.
            if micStarted, !microphoneLost, micSound.take(nil, at: now.seconds) { onMicrophone?(false) }
        }

        /// The last frame once more at the stop: the picture ended with it, a second into twelve of a screen that stood still, and
        /// the sound went on alone.
        func finishPicture(_ end: CMTime) {
            let at = end - CMTime(value: 1, timescale: 60)
            guard let last = lastFrame, at > lastPTS else { return }
            for _ in 0..<100 where !video.isReadyForMoreMediaData { usleep(2000) }
            append(last, at: at)
        }

        /// Asked every second. A quarter of a second back: a new frame carries the time it was drawn, and comes a moment later.
        private func keepFragments(_ now: CMTime) {
            guard let last = lastFrame else { return }
            let at = now - CMTime(value: 1, timescale: 4), step = CMTime(value: 1, timescale: 600)
            if #available(macOS 27, *) {
                if (at - lastPTS).seconds >= 4.75 { append(last, at: at) }
                return
            }
            // The encoder of macOS 13 holds some thirty frames before it gives the first one out, so a screen where little moves (a
            // blinking caret, one frame a second) closed no fragment at all: 36 such frames left nothing (2026-12-24, a test
            // machine). Where five seconds brought fewer than 32, the last one is written 32 times more, 3 % of the size.
            looks += 1
            guard looks % 5 == 0 else { return }
            let few = stats.framesWritten - framesSeen < 32
            framesSeen = stats.framesWritten
            guard few else { return }
            var waits = 100   // ms in all
            for i in 0..<32 {
                while !video.isReadyForMoreMediaData, waits > 0 { usleep(1000); waits -= 1 }
                append(last, at: i == 0 ? max(at, lastPTS + step) : lastPTS + step)
            }
        }
        private var looks = 0, framesSeen = 0

        /// A writer that failed writes nothing more: the recording ends then, as when macOS ends it, rather than run on to
        /// the person's stop with nothing behind it.
        private func writerWorks() -> Bool {
            guard writer.status != .writing else { return true }
            if !writerFailed {
                writerFailed = true
                silence()
                DispatchQueue.main.async { NSSound.beep() }   // now: the saving may take minutes, and the person thinks it still records
                onSystemStop?(nil)
            }
            return false
        }

        private func sound(_ sample: CMSampleBuffer, source: Int) {
            guard let mixer, writerWorks() else { return }   // sound starts with the first frame
            let peak = mixer.add(sample, source: source)
            if source == 0 { stats.systemBuffers += 1 } else {
                stats.micBuffers += 1
                if micSound.take(peak, at: CMSampleBufferGetPresentationTimeStamp(sample).seconds) { onMicrophone?(false) }
            }
            if let out = mixer.take() { pending.append(out) }
            drain()
        }

        func drain() {
            while let first = pending.first, audio.isReadyForMoreMediaData {
                audio.append(first)
                pending.removeFirst()
            }
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            let notify = onSystemStop
            let reason = (error as? SCStreamError)?.code == .userStopped ? nil : error.localizedDescription
            queue.async {
                self.streamEnded = true
                self.silence()
                notify?(reason)
            }
        }

        /// The recording ended by itself: the microphone goes off now, not when the app gets to stop(), which waits for the
        /// main thread and so for an open alert.
        private func silence() {
            silenced = true
            stopMicrophone()
        }
    }
}
