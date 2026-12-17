import XCTest
@testable import WizardMediaHelper

/// try-wizard#435: the Mac's media helper, with a stand-in Files folder and a stand-in ffmpeg (no Mac hardware needed).
final class MediaHelperTests: XCTestCase {
    var dir: URL!
    var files: URL!
    var tools: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)", isDirectory: true)
        files = dir.appendingPathComponent("Wizard", isDirectory: true)
        tools = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: files.appendingPathComponent("Videos"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: files.appendingPathComponent("Videos/clip.mov"))
        // Answers like ffmpeg: the encoder list, or a 2-second encode that reports progress and writes the output.
        try script("ffmpeg", """
        #!/bin/sh
        for a in "$@"; do [ "$a" = "-encoders" ] && { printf ' V....D h264_videotoolbox    VideoToolbox H.264 Encoder (codec h264)\\n A....D aac   AAC\\n V....D libx264  x264\\n'; exit 0; }; done
        echo "args: $*" >&2
        echo "  Duration: 00:00:02.00, start: 0.000000, bitrate: 1 kb/s" >&2
        echo "Stream mapping: Stream #0:0 -> #0:0 (h264 (native) -> h264 (h264_videotoolbox))" >&2
        sleep 0.3
        echo out_time_us=1000000; echo progress=continue
        [ -n "$FAKE_SLOW" ] && sleep 5
        echo out_time_us=2000000; echo progress=end
        for last; do :; done
        printf encoded > "$last"
        """)
        try script("ffprobe", "#!/bin/sh\necho '{\"format\":{\"duration\":\"2.0\"},\"streams\":[]}'\n")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func script(_ name: String, _ body: String) throws {
        let url = tools.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func jobs(root: URL? = nil, ffmpeg: String? = nil, noTool: Bool = false) -> WizardMediaJobs {
        let r = root ?? files!
        let tool = noTool ? nil : (ffmpeg ?? tools.appendingPathComponent("ffmpeg").path)
        return WizardMediaJobs(root: { r }, ffmpeg: { tool }, logs: dir.appendingPathComponent("logs"))
    }

    func object(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
    }

    func waitDone(_ j: WizardMediaJobs, _ id: String) -> [String: Any] {
        var o: [String: Any] = [:]
        for _ in 0..<100 {
            o = object(j.reply("media-status \(id)"))
            if o["status"] as? String != "running" { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return o
    }

    func testCapabilitiesComeFromTheMacsFfmpeg() {
        let caps = object(jobs().reply("media-caps"))
        XCTAssertEqual(caps["helper"] as? String, "mac")
        XCTAssertEqual(caps["hardware"] as? Bool, true)
        XCTAssertEqual(caps["codecs"] as? [String], ["h264"])            // no hevc_videotoolbox in this ffmpeg
        XCTAssertEqual(caps["encoders"] as? [String], ["h264_videotoolbox"])
        XCTAssertEqual(object(jobs(noTool: true).reply("media-caps"))["helper"] as? String, "none")
    }

    func testAnEncodeWritesIntoTheFilesFolderWithTheHardwareEncoder() throws {
        let j = jobs()
        let started = object(j.reply(#"media-encode {"job_id":"a1","input":"Videos/clip.mov","output":"Videos/Edited/clip.mp4","options":{"codec":"h264","bitrate_kbps":8000}}"#))
        XCTAssertEqual(started["status"] as? String, "running")
        XCTAssertEqual(started["encoder"] as? String, "h264_videotoolbox")
        let done = waitDone(j, "a1")
        XCTAssertEqual(done["status"] as? String, "done", "\(done)")
        XCTAssertEqual(done["progress"] as? Double, 1.0)
        XCTAssertTrue((done["log"] as? String ?? "").contains("h264_videotoolbox"))
        XCTAssertEqual(try String(contentsOf: files.appendingPathComponent("Videos/Edited/clip.mp4")), "encoded")
        let log = try String(contentsOf: dir.appendingPathComponent("logs/a1.log"))
        XCTAssertTrue(log.contains("-c:v h264_videotoolbox -allow_sw 0 -b:v 8000k"), log)
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"a1","input":"Videos/clip.mov","output":"Videos/b.mp4"}"#))["error"] as? String,
                       "bad_request")       // a job id is used once
    }

    func testPathsOutsideTheFilesFolderAreRefusedClearly() throws {
        let j = jobs()
        try "secret".write(to: dir.appendingPathComponent("outside.mov"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("link.mov"),
                                                   withDestinationURL: dir.appendingPathComponent("outside.mov"))
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("Out"), withDestinationURL: dir)
        for (input, output) in [("/etc/passwd", "a.mp4"), ("../outside.mov", "a.mp4"), ("link.mov", "a.mp4"),
                                ("Videos/clip.mov", "../a.mp4"), ("Videos/clip.mov", "/tmp/a.mp4"),
                                ("Videos/clip.mov", "Out/a.mp4"), ("~/x.mov", "a.mp4"), ("Videos/./clip.mov", "a.mp4")] {
            let r = object(j.reply(#"media-encode {"job_id":"x","input":"\#(input)","output":"\#(output)"}"#))
            XCTAssertEqual(r["error"] as? String, "outside_files", "\(input) -> \(output): \(r)")
            XCTAssertTrue((r["message"] as? String ?? "").contains("outside the Files folder"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a.mp4").path))
        XCTAssertEqual(object(j.reply(#"media-probe {"job_id":"p","input":"../outside.mov"}"#))["error"] as? String, "outside_files")
    }

    func testOptionsAreAnAllowlistNeverRawArguments() {
        let j = jobs()
        for opts in [#"{"args":"-i /etc/passwd"}"#, #"{"codec":"libx264"}"#, #"{"bitrate_kbps":"8000; rm"}"#,
                     #"{"bitrate_kbps":8000,"quality":50}"#, #"{"audio":"mp3"}"#, #"{"width":99999}"#, #""fast""#] {
            let r = object(j.reply(#"media-encode {"job_id":"o","input":"Videos/clip.mov","output":"o.mp4","options":\#(opts)}"#))
            XCTAssertEqual(r["error"] as? String, "bad_option", opts)
        }
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"o","input":"Videos/clip.mov","output":"o.txt"}"#))["error"] as? String, "bad_request")
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"../x","input":"Videos/clip.mov","output":"o.mp4"}"#))["error"] as? String, "bad_request")
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"h","input":"Videos/clip.mov","output":"o.mp4","options":{"codec":"hevc"}}"#))["error"] as? String,
                       "no_hardware")
        let a = WizardMediaHelper.encodeArguments(input: "/in.mov", output: "/out.mp4",
                                                  options: .init(codec: "hevc", quality: 60, width: 1080, height: 1920, fps: 30, audio: "none"),
                                                  encoder: "hevc_videotoolbox")
        XCTAssertEqual(a, ["-hide_banner", "-nostdin", "-y", "-i", "/in.mov", "-vf", "scale=1080:1920", "-r", "30", "-c:v", "hevc_videotoolbox",
                           "-allow_sw", "0", "-q:v", "60", "-tag:v", "hvc1", "-an", "-movflags", "+faststart", "-progress", "pipe:1", "-nostats", "/out.mp4"])
    }

    func testOneEncodeAtATimeAndCancel() {
        setenv("FAKE_SLOW", "1", 1); defer { unsetenv("FAKE_SLOW") }
        let j = jobs()
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"s1","input":"Videos/clip.mov","output":"s1.mp4"}"#))["status"] as? String, "running")
        XCTAssertEqual(object(j.reply(#"media-encode {"job_id":"s2","input":"Videos/clip.mov","output":"s2.mp4"}"#))["error"] as? String, "busy")
        for _ in 0..<50 { if (object(j.reply("media-status s1"))["progress"] as? Double ?? 0) > 0 { break }; Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertEqual(object(j.reply("media-status s1"))["progress"] as? Double, 0.5)
        XCTAssertEqual(object(j.reply("media-cancel s1"))["status"] as? String, "cancelled")
        XCTAssertEqual(waitDone(j, "s1")["status"] as? String, "cancelled")
        XCTAssertEqual(object(j.reply("media-status nope"))["error"] as? String, "unknown_job")
    }

    func testProbeAndNoSharedFolder() {
        let probe = object(jobs().reply(#"media-probe {"job_id":"p1","input":"Videos/clip.mov"}"#))
        XCTAssertEqual(probe["status"] as? String, "done")
        XCTAssertEqual((probe["probe"] as? [String: Any])?["format"] as? [String: String], ["duration": "2.0"])
        let none = WizardMediaJobs(root: { nil }, ffmpeg: { "/bin/true" }, logs: dir)
        XCTAssertEqual(object(none.reply(#"media-encode {"job_id":"n","input":"a.mov","output":"b.mp4"}"#))["error"] as? String, "no_files_folder")
    }

    func testProgressAndDurationParsing() {
        XCTAssertEqual(WizardMediaHelper.duration(log: "Input #0\n  Duration: 00:02:00.50, start"), 120.5)
        XCTAssertEqual(WizardMediaHelper.progressSeconds("out_time_us=60000000"), 60)
        XCTAssertEqual(WizardMediaHelper.progressSeconds("out_time_ms=30000000"), 30)
        XCTAssertNil(WizardMediaHelper.progressSeconds("out_time_us=N/A"))
        XCTAssertEqual(WizardMediaHelper.fraction(done: 60, of: 120.5), 0.498)
        XCTAssertEqual(WizardMediaHelper.encoders(listing: " V....D h264_videotoolbox  x\n VFS..D libx265 y\nEncoders:\n"),
                       ["h264_videotoolbox", "libx265"])
        XCTAssertEqual(WizardMediaHelper.candidates("ffmpeg", bundled: nil), ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"])
    }
}
