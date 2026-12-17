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
// - H.264, not HEVC: what macOS itself writes, and every phone, browser and messenger plays it. High
//   profile at about twice macOS's bit rate: same frames, fewer blocks in fast scrolling of small text.
// - Frames come only when the screen changes (ScreenCaptureKit's idle frames are skipped), so a still
//   screen costs almost nothing and the file has a variable frame rate, like macOS's own.
// - All three sources run on the host clock, so their timestamps place them on one time line.

import AVFoundation
@preconcurrency import ScreenCaptureKit

/// The recording's file: written as a fragmented QuickTime movie (Recorder.Core), delivered as MP4.
enum MovieFile {
    static let prefix = "pixlift-"

    /// A new temporary movie for a recording, named with this process's id so that another Pixlift starting meanwhile
    /// (open -n, a test copy) leaves a live recording alone (security pass 2026-12-14: it converted and deleted it).
    static func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString).mov")
    }

    /// The process a temporary movie belongs to is still running: its recording is not a leftover. Names without an
    /// id (before 2026-12-14) count as left over.
    static func ownerAlive(_ url: URL) -> Bool {
        let rest = url.lastPathComponent.dropFirst(prefix.count)
        guard let dash = rest.firstIndex(of: "-"), let pid = Int32(rest[..<dash]), pid > 1, pid != getpid() else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Copies the movie's samples unchanged into an MP4 beside it (no re-encoding: a disk copy's time) with the index at
    /// the front, so Telegram and browsers start playing before the end has loaded, and deletes the movie. A movie
    /// that cannot be read (killed before its first fragment) throws.
    static func mp4(from mov: URL) async throws -> URL {
        let out = mov.deletingPathExtension().appendingPathExtension("mp4")
        try? FileManager.default.removeItem(at: out)
        let asset = AVURLAsset(url: mov)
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
        try? FileManager.default.removeItem(at: mov)
        return out
    }

    /// Something plays in the file: a movie cut short (a failed writer, a crash) does up to its last fragment.
    static func readable(_ url: URL) async -> Bool {
        ((try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0) > 0
    }

    /// A recording bound for another disk is copied there off the main thread, under a hidden name in the folder it goes
    /// to, so that the move by its own name is instant: the move itself copied on the main thread, and a long recording
    /// froze the app for minutes. Nil when the folder is on the file's own disk; throws when the disk refuses the copy.
    static func bring(_ file: URL, to folder: URL) async throws -> URL? {
        try await Task.detached(priority: .userInitiated) {
            func disk(_ u: URL) -> NSObject? { (try? u.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
            guard let from = disk(file), let to = disk(folder), !from.isEqual(to) else { return nil }
            let near = folder.appendingPathComponent("." + file.lastPathComponent)
            do { try FileManager.default.copyItem(at: file, to: near) } catch {
                try? FileManager.default.removeItem(at: near)
                throw error
            }
            return near
        }.value
    }

    /// Movies left in the temporary folder by a recording that never finished (Pixlift crashed or was killed) or that no
    /// place took, oldest first; an MP4 beside its movie is half a conversion, not a leftover. Only called at launch, when
    /// no recording of this app runs.
    static func leftovers() -> [URL] {
        let dir = FileManager.default.temporaryDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey])) ?? []
        // Only a plain file of this user: the temporary folder is shared by every program the user runs, and a planted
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

    func add(_ sample: CMSampleBuffer, source: Int) {
        guard let buffer = pcm(sample, source: source), let data = buffer.floatChannelData else { return }
        let n = Int64(buffer.frameLength)
        var at = Int64((CMSampleBufferGetPresentationTimeStamp(sample) - start).seconds * Mixer.rate)
        if let expected = next[source], abs(at - expected) < Int64(Mixer.rate / 20) { at = expected }
        next[source] = at + n
        let end = at + n
        if end > base + Int64(left.count) {
            let grow = Int(end - base) - left.count
            left.append(contentsOf: repeatElement(0, count: grow)); right.append(contentsOf: repeatElement(0, count: grow))
        }
        let from = max(at, base)
        guard from < end else { return }
        let skip = Int(from - at), into = Int(from - base)
        for i in 0..<Int(end - from) {
            left[into + i] += data[0][skip + i]
            right[into + i] += data[1][skip + i]
        }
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

/// Off-main-thread handle to one screen recording. All AVFoundation / CoreMediaIO / AVAssetWriter
/// creation, sample handling, stop, and deallocation happen on `queue` so the main thread never
/// blocks on AudioComponentRegistrar, AVAssetWriter teardown, or AVCaptureSession.
final class Recorder: @unchecked Sendable {   // all mutable state (core, lastStats) is accessed exclusively on serial `queue`
    let file: URL
    private let queue = DispatchQueue(label: "com.geragaraza.pixlift.recorder")
    private let onSystemStop: (@Sendable () -> Void)?
    // Accessed exclusively on `queue`.
    private var core: Core?
    private var lastStats = RecordingStats()

    init(file: URL, stoppedBySystem: (@Sendable () -> Void)? = nil) {
        self.file = file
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

    /// Starts recording a whole display; `microphoneID` nil records the Mac's sound only.
    /// Returns `true` if macOS already stopped the stream while start was finishing.
    @discardableResult
    func start(display id: CGDirectDisplayID, maxFPS: Int = 60, microphoneID: String? = nil) async throws -> Bool {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else {
            throw NSError(domain: "Pixlift", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display to record"])
        }
        // The display's backing pixels in its current mode (3456 x 2234 here): what a screenshot of it has.
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        let width = mode?.pixelWidth ?? display.width * 2
        let height = mode?.pixelHeight ?? display.height * 2
        let hz = max(maxFPS, 30)

        var startError: Error?
        do {
            let stream: SCStream = try await withCheckedThrowingContinuation { c in
                queue.async {
                    do {
                        let core = try Core(
                            file: self.file,
                            display: display,
                            width: width,
                            height: height,
                            hz: hz,
                            microphoneID: microphoneID,
                            queue: self.queue,
                            onSystemStop: self.onSystemStop
                        )
                        self.core = core
                        c.resume(returning: core.stream)
                    } catch {
                        c.resume(throwing: error)
                    }
                }
            }
            try await stream.startCapture()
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
                core.mic?.startRunning()
                c.resume(returning: false)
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
            try? await stream?.stopCapture()
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let core = self.core else {
                    c.resume(throwing: NSError(domain: "Pixlift", code: 3, userInfo: [NSLocalizedDescriptionKey: "No frame was recorded"]))
                    return
                }
                core.mic?.stopRunning()
                core.stopping = true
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
                core.writer.endSession(atSourceTime: end)
                core.video.markAsFinished(); core.audio.markAsFinished()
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
        private let onSystemStop: (@Sendable () -> Void)?
        var stream: SCStream!
        var mic: AVCaptureSession?
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        let audio: AVAssetWriterInput
        var mixer: Mixer?
        var pending: [CMSampleBuffer] = []
        var stopping = false
        var streamEnded = false
        private var writerFailed = false
        var stats = RecordingStats()

        init(
            file: URL,
            display: SCDisplay,
            width: Int,
            height: Int,
            hz: Int,
            microphoneID: String?,
            queue: DispatchQueue,
            onSystemStop: (@Sendable () -> Void)?
        ) throws {
            self.queue = queue
            self.onSystemStop = onSystemStop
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

        func cancelBeforeStart() {
            stopping = true
            writer.cancelWriting()
            mic = nil
            stream = nil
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
            }
            if video.isReadyForMoreMediaData, video.append(sample) { stats.framesWritten += 1 }
        }

        /// A writer that failed writes nothing more: the recording ends then, as when macOS ends it, rather than run on to
        /// the person's stop with nothing behind it.
        private func writerWorks() -> Bool {
            guard writer.status != .writing else { return true }
            if !writerFailed {
                writerFailed = true
                onSystemStop?()
            }
            return false
        }

        private func sound(_ sample: CMSampleBuffer, source: Int) {
            guard let mixer, writerWorks() else { return }   // sound starts with the first frame
            if source == 0 { stats.systemBuffers += 1 } else { stats.micBuffers += 1 }
            mixer.add(sample, source: source)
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
            queue.async {
                self.streamEnded = true
                notify?()
            }
        }
    }
}
