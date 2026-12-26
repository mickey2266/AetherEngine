import Testing
@testable import AetherEngine

/// Under `preserveASSMarkup` the software PiP window drew the raw ASS event line instead of its text.
@Suite("Raw ASS cues in the software PiP window")
struct SoftwarePiPRawASSCueTests {
    private func cue(_ id: Int, _ text: String, placement: SubtitleTextPlacement? = nil) -> SubtitleCue {
        SubtitleCue(id: id, startTime: 0, endTime: 4, body: .text(text), placement: placement)
    }

    private func texts(_ cues: [SubtitleCue]) -> [String?] {
        SubtitleFrameCompositor.plainTextCues(cues).map(\.text)
    }

    @Test("an event line shows its text without fields, tags and comments")
    func eventLine() {
        #expect(texts([cue(1, "45,4,Default,,0,0,0,,You should know Senjougahara{**-sama},\\Nright?")])
            == ["You should know Senjougahara,\nright?"])
        #expect(texts([cue(1, "7,0,Default,Araragi,0010,0010,0020,,{\\an8\\i1}Up here")]) == ["Up here"])
    }

    @Test("a line repeated on several layers is drawn once")
    func repeatedLayers() {
        let cues = [cue(1, "1,0,Sign,,0,0,0,,{\\blur4}Class 3"), cue(2, "2,1,Sign,,0,0,0,,{\\c&HFFFFFF&}Class 3"),
                    cue(3, "3,0,Default,,0,0,0,,Good morning")]
        #expect(SubtitleFrameCompositor.plainTextCues(cues).map(\.id) == [1, 3])
    }

    @Test("a line that only draws shapes is left out")
    func drawingOnly() {
        #expect(texts([cue(1, "1,0,Sign,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0}")]).isEmpty)
    }

    @Test("several event lines in one cue are each cleaned")
    func joinedLines() {
        #expect(texts([cue(1, "1,0,Default,,0,0,0,,One\n2,0,Default,,0,0,0,,Two")]) == ["One\nTwo"])
    }

    @Test("other cues stay as they are, commas, braces and repeats included")
    func otherText() {
        let plain = ["1, 2, 3, 4, 5, 6, 7, 8, 9, go!", "10,9,8,7,6,5,4,3,2,1", "a {b} c", "Yes.", "Yes."]
        #expect(texts(plain.enumerated().map { cue($0.offset, $0.element) }) == plain)
        let placed = SubtitleTextPlacement(alignment: 8, position: nil)
        #expect(SubtitleFrameCompositor.plainTextCues([cue(1, "Top", placement: placed)]).first?.placement == placed)
    }
}
