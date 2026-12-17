// swiftc Sources/TranscriptionEngine.swift Tests/TranscriptionEngineTests.swift -o /tmp/isozoom-transcription-tests && /tmp/isozoom-transcription-tests
import AVFoundation

@main
struct TranscriptionEngineTests {
    static func main() throws {
        testDownsampling()
        try testAbsentSpeaker()
        print("Transcription tests passed")
    }

    static func testAbsentSpeaker() throws {
        let original = TranscriptSegment(startTime: 1, endTime: 4, speaker: "Alex",
                                         isEnrolledSpeaker: true, text: "Did Alex respond?")
        let hidden = original.excluding(["Alex"])
        precondition(hidden.speaker == "待确认" && !hidden.isEnrolledSpeaker)
        precondition(hidden.id == original.id && hidden.text == original.text)
        precondition(original.excluding(["Sam"]) == original && original.speaker == "Alex")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Disable worker startup so testing the session lifecycle needs no models.
        try #"{"liveEnabled":false}"#.write(to: folder.appendingPathComponent("transcription_config.json"),
                                            atomically: true, encoding: .utf8)
        let engine = TranscriptionEngine(baseDirectory: folder)
        engine.beginLiveSession(recordingURL: folder.appendingPathComponent("first.m4a"))
        engine.setSpeakerAbsent("Alex", absent: true)
        precondition(engine.currentSnapshot().absentSpeakers == ["Alex"])
        engine.setSpeakerAbsent("Alex", absent: false)
        precondition(engine.currentSnapshot().absentSpeakers.isEmpty)
        engine.setSpeakerAbsent("Alex", absent: true)
        engine.beginLiveSession(recordingURL: folder.appendingPathComponent("second.m4a"))
        precondition(engine.currentSnapshot().absentSpeakers.isEmpty)
    }

    static func testDownsampling() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        func render(_ sizes: [Int]) -> [Int16] {
            var converter = LiveMonoDownsampler()
            var output = [Int16]()
            var offset = 0
            for size in sizes {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size))!
                buffer.frameLength = buffer.frameCapacity
                for i in 0..<size {
                    buffer.floatChannelData![0][i] = Float((offset + i) % 43) / 43
                    buffer.floatChannelData![1][i] = -0.25
                }
                output += converter.convert(buffer)
                offset += size
                precondition(output.count == offset / 3)
            }
            return output
        }
        let chunks = Array(repeating: 512, count: 93) + [256, 1, 1, 126]
        let whole = render([48_000])
        precondition(whole.count == 16_000 && whole[0] < 0 && whole[10] > 0)
        precondition(render(chunks) == whole)
    }
}
