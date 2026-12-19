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
    /// TEST (AE#1302): frames added to every `due`, so the very first cycle lands on the first burst instead
    /// of playing zeros up to it (the output latency, about 0.1 s). Audio then runs that much ahead of the
    /// picture; a test of whether the receiver locks when the stream opens on a burst, as Zappy's does.
    /// Eight channels only.
    private(set) var startOffset: Int64 = 0
    private var startOffsetSet = false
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
    mutating func read(due clockDue: Int64, frames: Int, into buffer: UnsafeMutableRawPointer) {
        if !startOffsetSet, hasData {
            startOffsetSet = true
            if bytesPerFrame == 16, framesFromRing == 0, clockDue < validFrom, validFrom - clockDue <= Int64(idleFrames) {
                startOffset = validFrom - clockDue
            }
        }
        let due = clockDue + startOffset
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
        var played: Int64, missing: Int64, aligned: Int64, offset: Int64
        var resyncs: Int
        var range: (from: Int64, to: Int64)?
        var clockRate: Double
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(stats: stats, played: ring.framesFromRing, missing: ring.framesMissing, aligned: ring.framesAligned, offset: ring.startOffset,
                 resyncs: ring.resyncs, range: ring.hasData ? (ring.validFrom, ring.validTo) : nil, clockRate: clockRate)
    }

    /// Frames as seconds on the renderer axis, so they compare with the clock lines.
    private func statsLine(_ s: Snapshot) -> String {
        func seconds(_ frame: Int64) -> String { String(format: "%.3f", Double(frame) / sampleRate) }
        let ringRange = s.range.map { "[\(seconds($0.from)), \(seconds($0.to)))" } ?? "empty"
        return "cycles=\(s.stats.cycles) played=\(s.played) missing=\(s.missing) aligned=\(s.aligned) offset=\(s.offset) "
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
        // TEST (AE#1302): Zappy's session order, captured in audiomxd before its working eight-channel start:
        // deactivate, set category and the default mode, ask for the rate and channel count, activate, and
        // only then create Remote IO. Ours was active since the renderer's start, in movie playback.
        let session = AVAudioSession.sharedInstance()
        // TEST (AE#1302): the PCM primer again, now that 192 kHz is asked for only below: 48 kHz PCM, then
        // straight to the 192 kHz bursts, as Zappy's toggle.
        if channels == 8 { Self.playPCMPrimer(session: session) }
        let before = session.mode
        var steps: [String] = []
        func step(_ name: String, _ body: () throws -> Void) {
            do { try body(); steps.append(name) } catch { steps.append("\(name) FAILED (\(error.localizedDescription))") }
        }
        step("deactivate") { try session.setActive(false) }
        step("category") { try session.setCategory(.playback, mode: .default, policy: .longFormAudio) }
        step("rate") { try session.setPreferredSampleRate(sampleRate) }
        step("channels") { try session.setPreferredOutputNumberOfChannels(channels) }
        step("activate") { try session.setActive(true) }
        // TEST (AE#1302): the rate is now asked for here first (not in prepare), so wait for it to land before
        // Remote IO reads the hardware format; anything else is a mismatch and the bursts go nowhere useful.
        var rateWait = 0.0
        while session.sampleRate != sampleRate, rateWait < 1.0 {
            Thread.sleep(forTimeInterval: 0.005)
            rateWait += 0.005
        }
        steps.append("rate landed after \(Int(rateWait * 1000)) ms")
        if before != .default { restoredMode = before }
        EngineLog.emit("[RemoteIOBurst] TEST Zappy's session order: \(steps.joined(separator: ", ")); now mode "
                       + "\(session.mode.rawValue) (was \(before.rawValue)), \(Int(session.sampleRate)) Hz, "
                       + "\(session.outputNumberOfChannels) ch", category: .swPlayback)
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return false }
        var made: AudioUnit?
        guard AudioComponentInstanceNew(component, &made) == noErr, let unit = made else { return false }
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
            return false
        }
        self.unit = unit
        // TEST (AE#1302): back from the builds that worked (d8fc3f2, de4e623): the HDMI channel order declared
        // on the unit. Every build without it failed, the last one 10 starts out of 10.
        if channels == 8 {
            let layoutStatus = Self.setHDMIOrderLayout(on: unit)
            EngineLog.emit("[RemoteIOBurst] AE#1302 TEST: channel layout L R LFE C Ls Rs Rls Rrs "
                           + (layoutStatus == noErr ? "set" : "refused (\(layoutStatus))"), category: .swPlayback)
        }
        // TEST (AE#1302): Zappy starts Remote IO, stops it about 175 ms later and starts it again 10 ms after
        // that, then plays on. Copied as is.
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.175) { [weak self] in
            guard let self, let current = self.unit, current == unit else { return }
            AudioOutputUnitStop(current)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.010) { [weak self] in
                guard let self, let again = self.unit, again == unit else { return }
                let status = AudioOutputUnitStart(again)
                EngineLog.emit("[RemoteIOBurst] TEST second start, as Zappy (status \(status))", category: .swPlayback)
            }
        }
        return true
    }

    /// TEST (AE#1302): what Zappy's passthrough toggle does, the one sequence that unlocked our eight-channel
    /// bursts on a Samsung HW-Q990F (until the Apple TV restarts): 8-channel PCM at 48 kHz playing through a
    /// sample buffer renderer with the 7.1 layout, then straight to 192 kHz and Remote IO, about 170 ms apart.
    /// Here: 2 s of near-silence (noise at -100 dBFS, in case all-zero is skipped somewhere) on a renderer of
    /// its own, then `start()` goes on with Zappy's session order. Runs on the build queue, never under a lock;
    /// the bursts meanwhile wait in the pending list, so the first ~2.5 s of the film are silent.
    static let primerSeconds = 2.0

    private static func playPCMPrimer(session: AVAudioSession) {
        let rate = 48_000.0
        let channels = 8
        var notes: [String] = []
        do { try session.setPreferredSampleRate(rate) } catch { notes.append("rate FAILED (\(error.localizedDescription))") }
        do { try session.setPreferredOutputNumberOfChannels(channels) } catch { notes.append("channels FAILED (\(error.localizedDescription))") }
        var waited = 0.0
        while session.sampleRate != rate, waited < 1.0 {
            Thread.sleep(forTimeInterval: 0.02)
            waited += 0.02
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_7_1_C
        var made: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
            layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &made)
        guard status == noErr, let format = made else {
            EngineLog.emit("[RemoteIOBurst] TEST PCM primer skipped: no format (\(status))", category: .swPlayback)
            return
        }
        let renderer = AVSampleBufferAudioRenderer()
        let synchronizer = AVSampleBufferRenderSynchronizer()
        synchronizer.addRenderer(renderer)
        let framesPerBuffer = 4_800
        let buffers = Int(((primerSeconds + 0.5) * rate) / Double(framesPerBuffer))
        var samples = [Float](repeating: 0, count: framesPerBuffer * channels)
        for index in 0..<buffers {
            for i in samples.indices { samples[i] = Float.random(in: -1e-5...1e-5) }
            let time = CMTime(value: CMTimeValue(index * framesPerBuffer), timescale: CMTimeScale(rate))
            let buffer = samples.withUnsafeBytes {
                AudioSampleBuffers.make(bytes: $0, time: time, formatDescription: format,
                                        sampleCount: framesPerBuffer, compressedPacket: false)
            }
            if let buffer { renderer.enqueue(buffer) }
        }
        synchronizer.setRate(1, time: .zero)
        Thread.sleep(forTimeInterval: primerSeconds)
        let played = synchronizer.currentTime().seconds
        let rendererState = renderer.status == .failed
            ? "failed (\(renderer.error?.localizedDescription ?? "?"))" : "status \(renderer.status.rawValue)"
        synchronizer.setRate(0, time: .invalid)
        renderer.stopRequestingMediaData()
        renderer.flush()
        synchronizer.removeRenderer(renderer, at: .invalid, completionHandler: nil)
        EngineLog.emit("[RemoteIOBurst] TEST PCM primer: 8 ch 48 kHz 7.1 played \(String(format: "%.2f", played)) s, "
                       + "session \(Int(session.sampleRate)) Hz \(session.outputNumberOfChannels) ch after "
                       + "\(String(format: "%.2f", waited)) s, renderer \(rendererState)"
                       + (notes.isEmpty ? "" : ", " + notes.joined(separator: ", "))
                       + "; now straight to 192 kHz and Remote IO", category: .swPlayback)
    }

    private static func setHDMIOrderLayout(on unit: AudioUnit) -> OSStatus {
        let labels: [AudioChannelLabel] = [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_LFEScreen, kAudioChannelLabel_Center,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
            kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
        ]
        let descriptionsOffset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) ?? 12
        let size = descriptionsOffset + labels.count * MemoryLayout<AudioChannelDescription>.stride
        let raw = UnsafeMutableRawPointer.allocate(byteCount: max(size, MemoryLayout<AudioChannelLayout>.size),
                                                   alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: max(size, MemoryLayout<AudioChannelLayout>.size))
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.pointee.mNumberChannelDescriptions = UInt32(labels.count)
        let descriptions = (raw + descriptionsOffset).assumingMemoryBound(to: AudioChannelDescription.self)
        for (index, label) in labels.enumerated() {
            descriptions[index] = AudioChannelDescription(mChannelLabel: label, mChannelFlags: [],
                                                          mCoordinates: (0, 0, 0))
        }
        return AudioUnitSetProperty(unit, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0,
                                    raw, UInt32(size))
    }

    private func restoreMode() {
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
        restoreMode()
        os_unfair_lock_lock(lock)
        let snapshot = snapshotLocked()
        os_unfair_lock_unlock(lock)
        EngineLog.emit("[RemoteIOBurst] stopped, " + statsLine(snapshot), category: .swPlayback)
    }
}

#endif
