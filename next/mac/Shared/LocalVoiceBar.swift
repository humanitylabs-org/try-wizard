import Foundation

/// What the guest's setup server answers on `/api/voice/status` (next/guest/overlay/opt/wizard/setup/server.py
/// `voice_status`): an allowlisted state and stage label plus model bytes.
struct LocalVoiceStatus: Decodable, Equatable {
    let state: String
    let stage: String
    let downloaded: Int64
    let total: Int64

    var isReady: Bool { state == "ready" }
    /// Only an actual failure: the installer gave up for now (`retrying`) or the status is broken (`error`, or a
    /// state this app doesn't know). Installing, downloading and loading are normal progress, never a failure.
    var failed: Bool { !isReady && state != "preparing" }
    var canRetry: Bool { failed }
    /// A model download is running: the installer writes the model's total before it has fetched a byte (while it
    /// installs the runtime), so a known total alone is not a download.
    var downloading: Bool {
        guard state == "preparing", total > 0 else { return false }
        return stage == "Downloading voice model" || (downloaded > 0 && downloaded < total)
    }
}

/// The native strip at the bottom of a This Mac window while local voice gets ready (try-wizard#267). Quiet and
/// small while things go normally, a Retry only after a failure, gone when voice is ready or nothing is known.
enum WizardLocalVoiceBar {
    static let quietHeight = 22.0
    static let failedHeight = 28.0

    struct View: Equatable {
        var visible = false
        var text = ""
        /// 0...1 while a download runs; nil = no byte count to show (an indeterminate bar).
        var progress: Double? = nil
        var showsRetry = false
        var height: Double { !visible ? 0 : showsRetry ? WizardLocalVoiceBar.failedHeight : WizardLocalVoiceBar.quietHeight }

        static let hidden = View()
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    /// `status` nil = the setup server could not be read (booting, restarting, an update): say nothing rather than
    /// show a failure the owner can't fix. While WizardOS updates, local voice is down on purpose.
    static func view(_ status: LocalVoiceStatus?, osUpdating: Bool = false) -> View {
        guard let status, !status.isReady, !osUpdating else { return .hidden }
        if status.failed {
            let text = status.state == "retrying" ? "Local voice hit a problem and will try again"
                : status.stage.isEmpty || status.stage == "Local voice needs attention" ? "Local voice needs attention"
                : "Local voice needs attention · \(status.stage)"
            return View(visible: true, text: text, progress: nil, showsRetry: true)
        }
        if status.downloading {
            guard status.downloaded > 0 else { return View(visible: true, text: "Downloading voice model") }
            let done = min(status.downloaded, status.total)
            return View(visible: true, text: "Downloading voice model · \(bytes(done)) of \(bytes(status.total))",
                        progress: Double(done) / Double(status.total))
        }
        return View(visible: true, text: status.stage.isEmpty ? "Preparing local voice" : status.stage)
    }
}
