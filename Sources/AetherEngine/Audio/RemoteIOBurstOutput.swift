import Foundation
import CoreMedia
import AVFoundation
import AudioToolbox
import os

/// AE#1302: the frames `RemoteIOBurstOutput` plays, kept by their frame on the renderer axis, and the
/// read position that stays contiguous unless the clock moved away from it. Not thread-safe; the output
/// guards it with its lock. Platform independent so the macOS suite tests it.
struct BurstRing: ~Copyable {
    let bytesPerFrame: Int
    let capacityFrames: Int64
    private let storage: UnsafeMutableRawPointer
    private let idle: UnsafeMutableRawPointer
    let idleFrames: Int
    private(set) var validFrom: Int64 = 0
    private(set) var validTo: Int64 = 0
    private(set) var hasData = false
    private(set) var nextFrame: Int64?
    private var idleOffset = 0
    private(set) var resyncs = 0
    private(set) var framesFromRing: Int64 = 0
    private(set) var framesMissing: Int64 = 0
    /// Frames played idle after a resync instead of the rest of the burst the clock landed in.
    private(set) var framesAligned: Int64 = 0
    /// After a resync, the read plays idle up to here: the first burst preamble at or after the frame due.
    private var alignedUntil: Int64?
    /// How far past the frame due a resync looks for the next preamble. Longer than any burst period the
    /// muxer writes (a DTS-HD type IV burst at 192 kHz is 8192 frames).
    static let alignSearchFrames: Int64 = 16_384
    /// Frames the clock may drift from the read position before the read follows it.
    let toleranceFrames: Int64
    /// The longest gap between two writes that is filled with idle frames instead of starting over.
    private var idleFillLimit: Int64 { Int64(idleFrames) }

    init(channels: Int, capacityFrames: Int64, idlePattern: [UInt8], toleranceFrames: Int64) {
        bytesPerFrame = 2 * channels
        self.capacityFrames = capacityFrames
        self.toleranceFrames = toleranceFrames
        storage = UnsafeMutableRawPointer.allocate(byteCount: Int(capacityFrames) * bytesPerFrame, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0, count: Int(capacityFrames) * bytesPerFrame)
        idleFrames = max(1, idlePattern.count / bytesPerFrame)
        idle = UnsafeMutableRawPointer.allocate(byteCount: idleFrames * bytesPerFrame, alignment: 16)
        idle.initializeMemory(as: UInt8.self, repeating: 0, count: idleFrames * bytesPerFrame)
        idlePattern.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { idle.copyMemory(from: base, byteCount: min(bytes.count, idleFrames * bytesPerFrame)) }
        }
    }

    deinit {
        storage.deallocate()
        idle.deallocate()
    }

    /// Contiguous frames append; a gap is filled with idle frames; an overlap overwrites (a queue the
    /// renderer got again after a pause); a jump further than the ring holds starts over.
    mutating func write(_ source: UnsafeRawPointer, at start: Int64, frames: Int64) {
        guard frames > 0 else { return }
        var source = source
        var start = start
        var frames = frames
        let end = start + frames
        // A gap of more than a second starts over rather than filling it, which would hold the render
        // thread out of the lock for the whole copy.
        if !hasData || start > validTo + idleFillLimit || end <= validTo - capacityFrames {
            hasData = true
            validFrom = start
            validTo = start
        } else if start > validTo {
            fillIdle(from: validTo, to: start)
        } else if start < validTo - capacityFrames {
            // Only the part still inside the window lands, or it would overwrite newer frames.
            let skip = validTo - capacityFrames - start
            source += Int(skip) * bytesPerFrame
            start += skip
            frames -= skip
        }
        copy(from: source, at: start, frames: frames)
        validTo = max(validTo, end)
        validFrom = max(min(validFrom, start), validTo - capacityFrames)
    }

    /// Forgets the read position, so the next read follows the clock exactly. For a cycle that played idle
    /// because the clock stopped or the output was silenced: the stream is broken there anyway, and a
    /// read that went on from the old position would stay up to the tolerance off.
    mutating func forgetPosition() {
        nextFrame = nil
        alignedUntil = nil
    }

    mutating func clear() {
        hasData = false
        validFrom = 0
        validTo = 0
        nextFrame = nil
        alignedUntil = nil
    }

    /// `frames` frames for the cycle the clock puts at `due`. Reads on from the last cycle while the clock
    /// agrees within the tolerance, and jumps to `due` otherwise (the start, a seek, a resume).
    mutating func read(due: Int64, frames: Int, into buffer: UnsafeMutableRawPointer) {
        if nextFrame == nil || abs(due - nextFrame!) > toleranceFrames {
            nextFrame = due
            resyncs += 1
            // A read that starts inside a burst hands the receiver half a burst. Idle up to the next
            // preamble instead, on the same timing (mikhoeg-stack measured far fewer broken frames per seek).
            alignedUntil = nextPreamble(from: due)
        }
        var at = nextFrame!
        var written = 0
        while written < frames {
            let destination = buffer + written * bytesPerFrame
            if let until = alignedUntil, at < until {
                let run = Int(min(Int64(frames - written), until - at))
                writeIdle(frames: run, into: destination)
                written += run
                at += Int64(run)
                framesAligned += Int64(run)
            } else if hasData, at >= validFrom, at < validTo {
                let slot = (at % capacityFrames + capacityFrames) % capacityFrames
                let run = Int(min(Int64(frames - written), validTo - at, capacityFrames - slot))
                destination.copyMemory(from: storage + Int(slot) * bytesPerFrame, byteCount: run * bytesPerFrame)
                written += run
                at += Int64(run)
                framesFromRing += Int64(run)
            } else {
                let run = hasData && at < validFrom ? Int(min(Int64(frames - written), validFrom - at)) : frames - written
                writeIdle(frames: run, into: destination)
                written += run
                at += Int64(run)
                framesMissing += Int64(run)
            }
        }
        nextFrame = at
    }

    /// Idle frames, the read position untouched: a stopped clock, a mute.
    mutating func writeIdle(frames: Int, into buffer: UnsafeMutableRawPointer) {
        var written = 0
        while written < frames {
            let run = min(frames - written, idleFrames - idleOffset)
            (buffer + written * bytesPerFrame).copyMemory(from: idle + idleOffset * bytesPerFrame,
                                                          byteCount: run * bytesPerFrame)
            written += run
            idleOffset = (idleOffset + run) % idleFrames
        }
    }

    /// The first frame at or after `from` that opens an IEC 61937 burst (Pa 0xF872, Pb 0x4E1F in the first
    /// two channels), or nil when `from` is not stored or none follows within the search window.
    private func nextPreamble(from: Int64) -> Int64? {
        guard hasData, from >= validFrom, from < validTo else { return nil }
        let end = min(validTo, from + Self.alignSearchFrames)
        var at = from
        while at < end {
            let slot = (at % capacityFrames + capacityFrames) % capacityFrames
            let frame = storage + Int(slot) * bytesPerFrame
            if frame.load(as: UInt16.self) == 0xF872, frame.load(fromByteOffset: 2, as: UInt16.self) == 0x4E1F {
                return at
            }
            at += 1
        }
        return nil
    }

    private func copy(from source: UnsafeRawPointer, at start: Int64, frames: Int64) {
        var done: Int64 = 0
        while done < frames {
            let slot = ((start + done) % capacityFrames + capacityFrames) % capacityFrames
            let run = min(frames - done, capacityFrames - slot)
            (storage + Int(slot) * bytesPerFrame).copyMemory(from: source + Int(done) * bytesPerFrame,
                                                             byteCount: Int(run) * bytesPerFrame)
            done += run
        }
    }

    private func fillIdle(from: Int64, to: Int64) {
        var at = max(from, to - capacityFrames)
        while at < to {
            let run = min(to - at, Int64(idleFrames))
            copy(from: UnsafeRawPointer(idle), at: at, frames: run)
            at += run
        }
    }
}

#if os(iOS) || os(tvOS)

/// AE#1302: IEC 61937 bursts written straight to Remote IO, beside the muted audio renderer.
///
/// `AVSampleBufferAudioRenderer` plays through an audio queue in `mediaplaybackd`, and tvOS runs that
/// queue through a time-stretcher even at speed 1. Two channels survive it bit for bit, eight do not: a
/// Samsung HW-Q990F showed TrueHD in MAT frames as "Multichannel PCM", while a player writing the same
/// bytes through Remote IO got Dolby Atmos. Remote IO has no time-stretcher.
///
/// The renderer stays in the session, muted, and keeps being the master clock: video, seek, pause and the
/// end all still run off its synchronizer. This output keeps a copy of every buffer the renderer gets, by
/// its frame on the renderer axis (`BurstRing`), and at each render cycle plays the frames the
/// synchronizer says are due. Both write to the same HDMI device, so both run on one hardware clock and
/// do not drift apart. It only follows the clock after a jump (a seek, a pause), so the burst stream
/// stays contiguous.
final class RemoteIOBurstOutput: @unchecked Sendable {

    let channels: Int
    let sampleRate: Double
    private let bytesPerFrame: Int
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let timebase: CMTimebase
    private let hostTicksPerSecond: Double
    private let latencySeconds: Double
    private var unit: AudioUnit?
    /// AE#1302: the session mode before Remote IO switched it to `.default`, as Zappy runs. Restored on stop.
    private var restoredMode: AVAudioSession.Mode?
    private var restoredChannels: Int?
    /// The preferred sample rate found before `start()` asked for the bursts' rate, handed back in `stop()`.
    private var restoredRate: Double?
    /// TEST (AE#1302): a CoreMedia audio clock on the current output, with a running timebase on it, for the
    /// whole play. audiomxd moved the HDMI output off the time-sync clock (`ATSAC`) onto the HDMI device's
    /// own clock, the only one on which eight-channel bursts reached a Samsung HW-Q990F intact, only after it
    /// logged "media clock is <HDMI>"; something in Zappy registers that media clock, our engine never has.
    /// Whether an audio clock does is the test.
    private var mediaClock: CMClock?
    private var mediaTimebase: CMTimebase?

    // Guarded by `lock`. The render callback holds it for one cycle; a writer for one copy.
    private var ring: BurstRing
    private var anchorHostSeconds = 0.0
    private var anchorMediaSeconds = 0.0
    private var clockRate = 0.0
    private var clockKnown = false
    private var silenced = false
    private var stats = Stats()

    /// AE#1302 diagnostics: what the render cycles did, for the line the clock timer writes.
    private struct Stats {
        var cycles = 0
        var idleNoClock = 0
        var idleRate = 0
        var idleSilenced = 0
        var idleNoData = 0
        var lastDue: Int64?
    }

    /// Called once, off any lock, when Remote IO stops for good under the session (an interruption, a
    /// media services reset). The owner then hands the bursts back to the renderer.
    func setOnLost(_ handler: @escaping @Sendable () -> Void) {
        os_unfair_lock_lock(lock)
        onLost = handler
        os_unfair_lock_unlock(lock)
    }
    private var onLost: (@Sendable () -> Void)?
    private var observers: [NSObjectProtocol] = []

    // The clock timer's own.
    private var clockTimer: DispatchSourceTimer?
    private var reportedResyncs = 0
    private var ticks = 0

    /// How far the clock may sit from the frame due next before the output follows it. Past a seek or a
    /// pause the gap is the jump itself; while playing it stays near zero, both sides on one clock.
    static let resyncTolerance = 0.04
    /// Seconds kept behind the newest frame written. The demux loop runs up to 8 s ahead of the clock.
    static let bufferSeconds = 10.0

    /// Moves the bursts against the picture, for a lip-sync check on a receiver (AETHER_BITSTREAM_REMOTEIO_OFFSET_MS,
    /// plus plays them later). Subtracted from the output latency: a cycle that reads earlier media plays it later.
    static var extraOffsetSeconds: Double {
        (ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_OFFSET_MS"].flatMap(Double.init) ?? 0) / 1000
    }

    /// Whether bursts in this format go out here instead of through the renderer: the eight-channel
    /// transport (TrueHD in MAT frames), or every transport when AETHER_BITSTREAM_REMOTEIO is set, which
    /// checks this output with a two-channel stream on a setup that has no eight-channel sink.
    static func takes(channels: Int) -> Bool {
        channels == 8 || ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO"] != nil
    }

    /// AE#1302 diagnostic: the renderer gets zeros instead of the bursts (AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER).
    static var rendererGetsSilence: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER"] != nil
    }

    /// Builds and starts Remote IO. Slow (an IPC round trip and a ring of several megabytes), so never
    /// under a lock a transport command waits on. `outputLatency` comes from the caller for the same
    /// reason: the session getter can wait on the audio server.
    init?(channels: Int, sampleRate: Double, timebase: CMTimebase, outputLatency: Double) {
        self.channels = channels
        self.sampleRate = sampleRate
        self.bytesPerFrame = 2 * channels
        self.timebase = timebase
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        hostTicksPerSecond = 1e9 * Double(info.denom) / Double(info.numer)
        // A second of pause bursts for whenever nothing is due (zeros for eight channels, which have none).
        let idleCount = Int(sampleRate)
        let pattern = SoftwareBitstreamPassthrough.pauseBursts(frames: idleCount, channels: channels,
                                                              gapSourceSamples: idleCount)
            ?? [UInt8](repeating: 0, count: idleCount * 2 * channels)
        ring = BurstRing(channels: channels, capacityFrames: Int64(Self.bufferSeconds * sampleRate),
                         idlePattern: pattern, toleranceFrames: Int64(Self.resyncTolerance * sampleRate))
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        latencySeconds = outputLatency - Self.extraOffsetSeconds
        guard start() else { return nil }
        startClockTimer()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(center.addObserver(forName: name, object: session, queue: nil) { [weak self] note in
                if name == AVAudioSession.interruptionNotification,
                   let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                   AVAudioSession.InterruptionType(rawValue: raw) != .began { return }
                self?.lost(reason: name.rawValue)
            })
        }
    }

    private func lost(reason: String) {
        os_unfair_lock_lock(lock)
        let handler = onLost
        onLost = nil
        os_unfair_lock_unlock(lock)
        guard let handler else { return }
        EngineLog.emit("[RemoteIOBurst] lost (\(reason)); the bursts go back to the renderer", category: .swPlayback)
        DispatchQueue.global(qos: .userInitiated).async { handler() }
    }

    deinit {
        stop()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: - Writer side

    /// A buffer the renderer got, on the renderer axis.
    func store(_ buffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return }
        let frames = CMSampleBufferGetNumSamples(buffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let length = CMBlockBufferGetDataLength(block)
        guard frames > 0, pts.isNumeric, length >= frames * bytesPerFrame else { return }
        var source = block
        if !CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: length) {
            var contiguous: CMBlockBuffer?
            guard CMBlockBufferCreateContiguous(allocator: nil, sourceBuffer: block, blockAllocator: nil,
                                                customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                flags: 0, blockBufferOut: &contiguous) == noErr,
                  let contiguous else { return }
            source = contiguous
        }
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(source, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return }
        let start = Int64((pts.seconds * sampleRate).rounded())
        os_unfair_lock_lock(lock)
        ring.write(UnsafeRawPointer(pointer), at: start, frames: Int64(frames))
        os_unfair_lock_unlock(lock)
    }

    /// Drops everything stored: a seek. The next render cycle reads the clock afresh.
    func flush() {
        os_unfair_lock_lock(lock)
        ring.clear()
        os_unfair_lock_unlock(lock)
    }

    /// Plays idle frames instead of what is due: a mute, or a speed other than 1 until the rebuild.
    func setSilenced(_ value: Bool) {
        os_unfair_lock_lock(lock)
        silenced = value
        os_unfair_lock_unlock(lock)
    }

    // MARK: - Clock

    /// The synchronizer's mapping to host time, read off the render thread every 10 ms. The render cycle
    /// extends it to its own host time.
    private func startClockTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.readClock() }
        timer.resume()
        clockTimer = timer
    }

    private func readClock() {
        var rate = 0.0
        var media = CMTime.invalid
        var host = CMTime.invalid
        let status = CMSyncGetRelativeRateAndAnchorTime(timebase, relativeTo: CMClockGetHostTimeClock(),
                                                        relativeRateOut: &rate, anchorTimeOut: &media,
                                                        relativeToAnchorTimeOut: &host)
        os_unfair_lock_lock(lock)
        if status == noErr, media.isNumeric, host.isNumeric {
            anchorMediaSeconds = media.seconds
            anchorHostSeconds = host.seconds
            clockRate = rate
            clockKnown = true
        }
        let snapshot = snapshotLocked()
        os_unfair_lock_unlock(lock)
        ticks += 1
        // Every second for the first 15, every 30 after, and on every resync.
        let due = ticks % 100 == 0 && (ticks <= 1500 || ticks % 3000 == 0)
        if due || snapshot.resyncs != reportedResyncs {
            reportedResyncs = snapshot.resyncs
            EngineLog.emit("[RemoteIOBurst] " + statsLine(snapshot), category: .swPlayback)
        }
    }

    /// The counters, copied under `lock`; the line is built after it, off the lock the render thread takes.
    private struct Snapshot {
        var stats: Stats
        var played: Int64, missing: Int64, aligned: Int64
        var resyncs: Int
        var range: (from: Int64, to: Int64)?
        var clockRate: Double
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(stats: stats, played: ring.framesFromRing, missing: ring.framesMissing, aligned: ring.framesAligned,
                 resyncs: ring.resyncs, range: ring.hasData ? (ring.validFrom, ring.validTo) : nil, clockRate: clockRate)
    }

    /// Frames as seconds on the renderer axis, so they compare with the clock lines.
    private func statsLine(_ s: Snapshot) -> String {
        func seconds(_ frame: Int64) -> String { String(format: "%.3f", Double(frame) / sampleRate) }
        let ringRange = s.range.map { "[\(seconds($0.from)), \(seconds($0.to)))" } ?? "empty"
        return "cycles=\(s.stats.cycles) played=\(s.played) missing=\(s.missing) aligned=\(s.aligned) "
            + "resyncs=\(s.resyncs) | idle cycles: noClock=\(s.stats.idleNoClock) rate=\(s.stats.idleRate) "
            + "silenced=\(s.stats.idleSilenced) noData=\(s.stats.idleNoData) | "
            + "due=\(s.stats.lastDue.map(seconds) ?? "-") ring=\(ringRange) clockRate=\(String(format: "%.4f", s.clockRate))"
    }

    // MARK: - Render

    private func render(frames: Int, hostTime: UInt64, into buffer: UnsafeMutableRawPointer) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        // The relative rate carries the audio device's drift against host time, so 1 is never exact.
        stats.cycles += 1
        guard clockKnown, abs(clockRate - 1) < 0.01, !silenced, ring.hasData else {
            if !clockKnown { stats.idleNoClock += 1 }
            else if abs(clockRate - 1) >= 0.01 { stats.idleRate += 1 }
            else if silenced { stats.idleSilenced += 1 }
            else { stats.idleNoData += 1 }
            ring.writeIdle(frames: frames, into: buffer)
            ring.forgetPosition()
            return
        }
        let hostSeconds = Double(hostTime) / hostTicksPerSecond + latencySeconds
        let media = anchorMediaSeconds + (hostSeconds - anchorHostSeconds) * clockRate
        let due = Int64((media * sampleRate).rounded())
        stats.lastDue = due
        ring.read(due: due, frames: frames, into: buffer)
    }

    // MARK: - Remote IO

    private func start() -> Bool {
        // AE#1302: Zappy's eight-channel Remote IO runs in the default session mode. Movie playback makes the
        // session eligible for dialogue enhancement, which adds a processor to the mix.
        let session = AVAudioSession.sharedInstance()
        let before = session.mode
        // The primer (Zappy's order) already left the mode, rate and channels as Zappy runs; what it found
        // is what our stop hands back.
        let handBack = Self.primerHandBack.withLock { saved -> HandBack? in defer { saved = nil }; return saved }
        if let handBack {
            if handBack.mode != AVAudioSession.Mode.default.rawValue { restoredMode = AVAudioSession.Mode(rawValue: handBack.mode) }
            restoredChannels = handBack.channels
        }
        if before != .default {
            do {
                try session.setMode(.default)
                restoredMode = before
            } catch {
                EngineLog.emit("[RemoteIOBurst] session mode stays \(before.rawValue): \(error)", category: .swPlayback)
            }
        }
        // AE#1302: the rate is asked for here, right before Remote IO, not seconds earlier in prepare. In
        // audiomxd the HDMI output's IO moved off the time-sync clock only on a restart that came within
        // ~200 ms of the rate change (Zappy's); ours, 2.4 s after it, came back on the time-sync clock.
        var rateWait = 0.0
        if channels == 8 {
            restoredRate = handBack?.rate ?? session.preferredSampleRate
            do { try session.setPreferredSampleRate(sampleRate) } catch {
                EngineLog.emit("[RemoteIOBurst] \(Int(sampleRate)) Hz refused: \(error)", category: .swPlayback)
            }
            while session.sampleRate != sampleRate, rateWait < 1.0 {
                Thread.sleep(forTimeInterval: 0.005)
                rateWait += 0.005
            }
        }
        EngineLog.emit("[RemoteIOBurst] session mode \(session.mode.rawValue) (was \(before.rawValue)), "
                       + "\(Int(session.sampleRate)) Hz after \(Int(rateWait * 1000)) ms", category: .swPlayback)
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            restoreMode(); restoreRate(); stopMediaClock()
            return false
        }
        var made: AudioUnit?
        guard AudioComponentInstanceNew(component, &made) == noErr, let unit = made else {
            restoreMode(); restoreRate(); stopMediaClock()
            return false
        }
        // Int16 interleaved and no channel layout: nothing for CoreAudio to reorder or convert.
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame), mFramesPerPacket: 1, mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, timeStamp, _, frames, ioData in
            let output = Unmanaged<RemoteIOBurstOutput>.fromOpaque(refCon).takeUnretainedValue()
            guard let ioData, let data = UnsafeMutableAudioBufferListPointer(ioData).first?.mData else { return noErr }
            output.render(frames: Int(frames), hostTime: timeStamp.pointee.mHostTime, into: data)
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, size)
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if status == noErr { status = AudioUnitInitialize(unit) }
        var hardware = AudioStreamBasicDescription()
        var hardwareSize = size
        AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hardware, &hardwareSize)
        if status == noErr { status = AudioOutputUnitStart(unit) }
        // The hardware side is the proof: any other channel count or rate means CoreAudio converts, and a
        // converted burst is noise at the receiver.
        let matches = Int(hardware.mChannelsPerFrame) == channels && hardware.mSampleRate == sampleRate
        EngineLog.emit("[RemoteIOBurst] AE#1302 \(status == noErr ? "started" : "FAILED (\(status))"): "
                       + "\(channels) ch \(Int(sampleRate)) Hz Int16 in, hardware \(hardware.mChannelsPerFrame) ch "
                       + "\(Int(hardware.mSampleRate)) Hz\(matches ? "" : " (MISMATCH, the bursts stay on the renderer)"), "
                       + "latency \(String(format: "%.0f", latencySeconds * 1000)) ms", category: .swPlayback)
        guard status == noErr, matches else {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            restoreMode()
            restoreRate()
            stopMediaClock()
            return false
        }
        self.unit = unit
        return true
    }

    /// AE#1302: once Remote IO has played for a moment, stop it until the audio hardware has really stopped,
    /// then start it again. In audiomxd that restart moves the HDMI output's IO from the time-sync clock
    /// (`ATSAC`) to the HDMI device's own clock ("set clock device … on audio device"), and only on that clock
    /// did eight-channel bursts reach a Samsung HW-Q990F intact: every start that played as Multichannel PCM
    /// ran on `ATSAC`, every one that played as Atmos on the HDMI clock. Zappy does this stop and restart
    /// about 70 ms in; the clock then stays on HDMI for every later start, ours included, until the HDMI device
    /// is rebuilt (an Apple TV restart, the soundbar power-cycled). audiomxd made the switch right after Zappy's
    /// stop, on "media clock is <HDMI>"; the audio clock (`startMediaClock`) is the test of what registers it.
    /// A 30 ms stop never reached the hardware; 100 ms did.
    static let clockRestartDelay = 0.06
    static let clockRestartGap = 0.1

    private func scheduleClockRestart(_ unit: AudioUnit) {
        guard channels == 8 else { return }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.clockRestartDelay) {
            [weak self] in
            guard let self, let current = self.unit, current == unit else { return }
            let stopped = AudioOutputUnitStop(current)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.clockRestartGap) {
                [weak self] in
                guard let self, let again = self.unit, again == unit else { return }
                let started = AudioOutputUnitStart(again)
                EngineLog.emit("[RemoteIOBurst] AE#1302 restarted after \(Int(Self.clockRestartDelay * 1000)) ms "
                               + "for the HDMI clock: stop \(stopped), \(Int(Self.clockRestartGap * 1000)) ms "
                               + "stopped, start \(started)", category: .swPlayback)
            }
        }
    }

    /// AE#1302: Zappy's passthrough start, in its order, played with silence and stopped before the renderer
    /// plays, so the HDMI output moves off the time-sync clock. In audiomxd, eight-channel bursts reached a
    /// Samsung HW-Q990F intact only once the output ran on the HDMI device's own clock; the system picked it
    /// ("No clock with UID <HDMI> found!", "media clock is <HDMI>") at Zappy's Remote IO stop ~56 ms after its
    /// start, and kept it until the HDMI device was rebuilt. Zappy's order (first-lock capture, 17:19):
    /// category batch (MediaPlayback, Default, long-form audio) → BestAvailableContentType Multichannel →
    /// 192 kHz → 8 channels → activate (the output restarts at 192 kHz with 576-frame buffers) → 192 kHz again
    /// → Remote IO start (buffers 576 → 2304) → stop ~56 ms later. Our session was active since loading, at
    /// 44.1 kHz; it is deactivated first so the activation here is a fresh one like Zappy's. The rate, mode
    /// and channel preference stay as Zappy leaves them until our own Remote IO stops (`takePrimerHandBack`):
    /// a rate change after the stop reconfigures the output and its clock again.
    static func primeHDMIClock(sampleRate: Double) {
        let session = AVAudioSession.sharedInstance()
        var notes: [String] = []
        let found = HandBack(rate: session.preferredSampleRate, mode: session.mode.rawValue,
                             channels: session.preferredOutputNumberOfChannels)
        primerHandBack.withLock { $0 = found }
        let step: (String, () throws -> Void) -> Void = { name, body in
            do { try body(); notes.append(name) } catch { notes.append("\(name) FAILED (\(error))") }
        }
        step("deactivated") { try session.setActive(false) }
        step("playback/default/\(AetherEngine.audioSessionRouteSharingPolicy.rawValue)") {
            try session.setCategory(.playback, mode: .default, policy: AetherEngine.audioSessionRouteSharingPolicy)
        }
        step("multichannel content") { try session.setSupportsMultichannelContent(true) }
        step("\(Int(sampleRate)) Hz") { try session.setPreferredSampleRate(sampleRate) }
        ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
        step("8 ch") { try session.setPreferredOutputNumberOfChannels(8) }
        let activating = Date()
        step("activated") { try session.setActive(true) }
        notes.append("(\(Int(Date().timeIntervalSince(activating) * 1000)) ms, \(Int(session.sampleRate)) Hz, "
                     + "\(session.outputNumberOfChannels) ch)")
        step("\(Int(sampleRate)) Hz again") { try session.setPreferredSampleRate(sampleRate) }
        var waited = 0.0
        while session.sampleRate != sampleRate, waited < 1.0 {
            Thread.sleep(forTimeInterval: 0.005)
            waited += 0.005
        }
        if waited > 0 { notes.append("rate waited \(Int(waited * 1000)) ms") }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        if let component = AudioComponentFindNext(nil, &description),
           AudioComponentInstanceNew(component, &made) == noErr, let unit = made {
            var format = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 16, mFramesPerPacket: 1, mBytesPerFrame: 16, mChannelsPerFrame: 8,
                mBitsPerChannel: 16, mReserved: 0)
            var callback = AURenderCallbackStruct(inputProc: { _, _, _, _, _, ioData in
                if let ioData {
                    for buffer in UnsafeMutableAudioBufferListPointer(ioData) {
                        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                    }
                }
                return noErr
            }, inputProcRefCon: nil)
            var status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                              &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            if status == noErr {
                status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                              &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            }
            if status == noErr { status = AudioUnitInitialize(unit) }
            if status == noErr { status = AudioOutputUnitStart(unit) }
            notes.append("Remote IO start \(status)")
            if status == noErr {
                Thread.sleep(forTimeInterval: primerPlaySeconds)
                notes.append("stop \(AudioOutputUnitStop(unit)) after \(Int(primerPlaySeconds * 1000)) ms")
            }
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            Thread.sleep(forTimeInterval: primerStoppedSeconds)
        } else {
            notes.append("no Remote IO")
        }
        EngineLog.emit("[RemoteIOBurst] AE#1302 clock primer (Zappy's order): \(notes.joined(separator: ", ")), "
                       + "then \(Int(primerStoppedSeconds * 1000)) ms stopped; now \(Int(session.sampleRate)) Hz "
                       + "\(session.outputNumberOfChannels) ch, mode \(session.mode.rawValue); handed back at our stop: "
                       + "\(Int(found.rate)) Hz, \(found.mode), \(found.channels) ch", category: .swPlayback)
    }

    struct HandBack: Sendable {
        let rate: Double
        let mode: String
        let channels: Int
    }

    /// What the primer found before Zappy's order, handed back when our Remote IO stops.
    static let primerHandBack = OSAllocatedUnfairLock<HandBack?>(initialState: nil)

    static let primerPlaySeconds = 0.056
    static let primerStoppedSeconds = 0.02

    private func startMediaClock() {
        var clock: CMClock?
        let status = CMAudioClockCreate(allocator: kCFAllocatorDefault, clockOut: &clock)
        guard status == noErr, let clock else {
            EngineLog.emit("[RemoteIOBurst] AE#1302 TEST: audio clock not created (\(status))", category: .swPlayback)
            return
        }
        var timebase: CMTimebase?
        let tbStatus = CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: clock,
                                                       timebaseOut: &timebase)
        if tbStatus == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1)
        }
        mediaClock = clock
        mediaTimebase = timebase
        let now = CMClockGetTime(clock).seconds
        EngineLog.emit("[RemoteIOBurst] AE#1302 TEST: audio clock on the output, now \(String(format: "%.3f", now)) s, "
                       + "timebase \(tbStatus == noErr ? "running" : "not made (\(tbStatus))")", category: .swPlayback)
    }

    private func stopMediaClock() {
        guard let clock = mediaClock else { return }
        if let timebase = mediaTimebase { CMTimebaseSetRate(timebase, rate: 0) }
        EngineLog.emit("[RemoteIOBurst] AE#1302 TEST: audio clock released at \(String(format: "%.3f", CMClockGetTime(clock).seconds)) s",
                       category: .swPlayback)
        mediaTimebase = nil
        mediaClock = nil
    }

    private func restoreRate() {
        guard let rate = restoredRate else { return }
        restoredRate = nil
        do { try AVAudioSession.sharedInstance().setPreferredSampleRate(rate) } catch {
            EngineLog.emit("[RemoteIOBurst] sample rate preference not handed back (\(rate)): \(error)", category: .swPlayback)
        }
    }

    private func restoreMode() {
        if let channels = restoredChannels {
            restoredChannels = nil
            let session = AVAudioSession.sharedInstance()
            ChannelPreferenceLedger.shared.noteBeforeWrite(preferredNow: session.preferredOutputNumberOfChannels)
            do { try session.setPreferredOutputNumberOfChannels(max(channels, 0)) } catch {
                EngineLog.emit("[RemoteIOBurst] channel preference not handed back (\(channels)): \(error)", category: .swPlayback)
            }
        }
        guard let mode = restoredMode else { return }
        restoredMode = nil
        do { try AVAudioSession.sharedInstance().setMode(mode) } catch {
            EngineLog.emit("[RemoteIOBurst] session mode not restored to \(mode.rawValue): \(error)", category: .swPlayback)
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        os_unfair_lock_lock(lock)
        onLost = nil
        os_unfair_lock_unlock(lock)
        clockTimer?.cancel()
        clockTimer = nil
        guard let unit else { return }
        self.unit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        stopMediaClock()
        restoreMode()
        restoreRate()
        os_unfair_lock_lock(lock)
        let snapshot = snapshotLocked()
        os_unfair_lock_unlock(lock)
        EngineLog.emit("[RemoteIOBurst] stopped, " + statsLine(snapshot), category: .swPlayback)
    }
}

#endif
