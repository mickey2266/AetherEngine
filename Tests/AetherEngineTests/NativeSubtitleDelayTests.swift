import XCTest
@testable import AetherEngine

/// `setNativeSubtitleDelay(_:)`: the renditions AVPlayer draws are served at the host's subtitle delay.
final class NativeSubtitleDelayTests: XCTestCase {
    private func cue(_ id: Int, _ start: Double, _ end: Double, _ text: String) -> SubtitleCue {
        SubtitleCue(id: id, startTime: start, endTime: end, body: .text(text))
    }

    private func store(_ cues: [SubtitleCue], shift: Double = 0, delay: Double = 0) -> NativeSubtitleCueStore {
        let store = NativeSubtitleCueStore()
        store.setShiftSeconds(shift)
        store.setDelaySeconds(delay)
        store.appendCues(cues)
        return store
    }

    func test_aDelayMovesACueIntoTheLaterWindow() {
        let store = store([cue(1, 102, 103, "a")], shift: 100, delay: 3) // axis: 2-3, shown 5-6
        XCTAssertTrue(store.cuesInWindow(start: 0, end: 4).isEmpty)
        let window = store.cuesInWindow(start: 4, end: 8)
        XCTAssertEqual(window.map(\.text), ["a"])
        XCTAssertEqual(window[0].start, 5, accuracy: 0.0001)
        XCTAssertEqual(window[0].end, 6, accuracy: 0.0001)
    }

    func test_anAdvanceMovesACueIntoTheEarlierWindow() {
        let store = store([cue(1, 9, 10, "a")], delay: -3) // shown 6-7
        XCTAssertEqual(store.cuesInWindow(start: 4, end: 8).map(\.text), ["a"])
        XCTAssertTrue(store.cuesInWindow(start: 8, end: 12).isEmpty)
    }

    func test_aCueAdvancedPastTheStartIsCutThereOrLeftOut() {
        let store = store([cue(1, 0, 2, "gone"), cue(2, 2, 5, "cut")], delay: -3)
        let window = store.cuesInWindow(start: 0, end: 4)
        XCTAssertEqual(window.map(\.text), ["cut"])
        XCTAssertEqual(window[0].start, 0, accuracy: 0.0001)
        XCTAssertEqual(window[0].end, 2, accuracy: 0.0001)
    }

    func test_neighbouringWindowsStillShowEveryCue() {
        let cues = (0..<40).map { cue($0, Double($0) * 2.5, Double($0) * 2.5 + 2, "\($0)") }
        for delay in [-7.3, -0.05, 0, 0.05, 7.3] {
            let store = store(cues, delay: delay)
            let served = (0..<30).flatMap { store.cuesInWindow(start: Double($0) * 4, end: Double($0 + 1) * 4).map(\.text) }
            let shown = cues.filter { $0.endTime + delay > 0 }.compactMap(\.text)
            XCTAssertEqual(Set(served), Set(shown), "delay \(delay)")
        }
    }

    func test_theStoredCuesAndTheReadHeadsStay() {
        let store = store([cue(1, 10, 12, "a")], delay: 5)
        XCTAssertEqual(store.snapshotCues()[0].startTime, 10)
        XCTAssertEqual(store.readMaxCueEnd(), 12)
        XCTAssertEqual(store.readHead(fromSource: 10), 12)
    }

    func test_aWindowWaitsForTheCuesTheDelayBringsIntoIt() {
        let plain = store([cue(1, 0, 10, "a")]), late = store([cue(1, 0, 10, "a")], delay: 5)
        XCTAssertTrue(plain.isAboutToCover(start: 11, end: 14, horizon: 30))
        XCTAssertFalse(late.isAboutToCover(start: 11, end: 14, horizon: 30)) // shows 6-9, read already
        XCTAssertTrue(late.isAboutToCover(start: 13, end: 17, horizon: 30))
    }

    func test_backToZero() {
        let store = store([cue(1, 2, 3, "a")], delay: 3)
        store.setDelaySeconds(0)
        XCTAssertEqual(store.cuesInWindow(start: 0, end: 4).map(\.text), ["a"])
    }
}

@MainActor
final class NativeSubtitleDelaySettingTests: XCTestCase {
    func test_theValueIsKeptAndNonFiniteOnesAreIgnored() {
        let engine = AetherEngine()
        XCTAssertEqual(engine.nativeSubtitleDelaySeconds, 0)
        engine.setNativeSubtitleDelay(1.5)
        engine.setNativeSubtitleDelay(.nan)
        engine.setNativeSubtitleDelay(.infinity)
        XCTAssertEqual(engine.nativeSubtitleDelaySeconds, 1.5)
        engine.stop()
        XCTAssertEqual(engine.nativeSubtitleDelaySeconds, 1.5)
        XCTAssertEqual(engine.softwareSubtitleDelaySeconds, 0)
    }
}
