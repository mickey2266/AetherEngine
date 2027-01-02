import Foundation
import Testing
import AetherLibavformat
import AetherLibavutil
import AetherLibavcodec
@testable import AetherEngine

/// The drain loop runs every 0.5 s. A line the source gives up only once it is due can't wait for that:
/// it showed up to 0.5 s late at every start and after every seek.
@MainActor
struct SubtitleEarlyDrainTests {

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func store(_ store: SubtitlePacketStore, _ pts: Double, _ text: String, stream: Int32 = 0) {
        store.append(streamIndex: stream, ptsSeconds: pts, durationSeconds: 2, payload: Data(text.utf8))
    }

    @Test("the store tells of the next line that is due, once", .timeLimit(.minutes(3)))
    func storeTellsOnce() {
        let packets = SubtitlePacketStore(), told = Count()
        packets.watchForArrival(on: [0], through: 12) { told.add() }
        store(packets, 30, "later")
        store(packets, 11, "another track", stream: 1)
        #expect(told.value == 0)
        store(packets, 11, "due")
        store(packets, 11.5, "due too")
        #expect(told.value == 1)
        packets.watchForArrival(on: [0], through: 12) { told.add() }
        store(packets, 12, "due again")
        #expect(told.value == 2)
        packets.watchForArrival(on: [], through: 12) { told.add() }
        store(packets, 12, "nobody asks")
        #expect(told.value == 2)
    }

    @Test("the rest of a run stored after the cursor passed it is still to decode", .timeLimit(.minutes(3)))
    func restOfTheRun() {
        let packets = SubtitlePacketStore()
        for text in ["a", "b"] { store(packets, 8, text) }
        let decoded = packets.entries(streamIndex: 0, from: 0, through: 20).last
        let cursor = (pts: 8.0, sequence: decoded?.sequence ?? 0)
        func left() -> [String] {
            SubtitleOverlayDrainer.undecoded(packets.entries(streamIndex: 0, from: 8, through: 20), after: cursor)
                .map { String(decoding: $0.payload, as: UTF8.self) }
        }
        #expect(left().isEmpty)
        store(packets, 9, "d")
        store(packets, 8, "c")
        #expect(left() == ["c", "d"])
    }

    @Test("lines read late are published without the loop, those that start together too", .timeLimit(.minutes(3)))
    func publishesAsRead() async throws {
        let format = try #require(avformat_alloc_context())
        defer { avformat_free_context(format) }
        let stream = try #require(avformat_new_stream(format, nil))
        stream.pointee.time_base = AVRational(num: 1, den: 1_000)
        stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        stream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_SUBRIP

        let engine = AetherEngine()
        defer { engine.clearSubtitle() }
        engine.loadedURL = URL(string: "https://example.invalid/movie.mkv")!
        engine.subtitleTracks = [TrackInfo(id: 0, name: "Text", codec: "srt", language: nil, isDefault: true)]
        let packets = SubtitlePacketStore()
        engine.softwareSubtitlePacketStore = packets
        engine.subtitleDrainDecoderFactoryForTesting = { index in
            index == 0 ? EmbeddedSubtitleDecoder(stream: stream, sourceVideoWidth: 1920,
                                                 sourceVideoHeight: 1080) : nil
        }
        engine.clock.sourceTime = 10
        engine.selectSubtitleTrack(index: 0)
        // Only what is read may start a run here, not the loop's 0.5 s beats.
        engine.subtitleDrainerTask?.cancel()
        try await waitFor { engine.subtitleDrainTickInFlight == nil }
        #expect(engine.subtitleCues.isEmpty)

        store(packets, 10.5, "one")
        try await waitFor { engine.subtitleCues.count == 1 }
        // The reader was between lines that start together.
        store(packets, 10.5, "two")
        try await waitFor { engine.subtitleCues.count == 2 }
        store(packets, 11, "three")
        try await waitFor { engine.subtitleCues.count == 3 }
        #expect(engine.subtitleCues.compactMap(\.text) == ["one", "two", "three"], "each once, in the source's order")
    }
}
