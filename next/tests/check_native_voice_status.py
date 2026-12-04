#!/usr/bin/env python3
"""Thales-only focused Swift presentation check (run under the parent's worker.lock).
Does not build the app or alter shared source. Native UI/VM checks remain separate.
"""
import os
from pathlib import Path
import platform
import subprocess
import tempfile


def main():
    if platform.system() != "Darwin":
        raise SystemExit("Run only on Thales/macOS under worker.lock; no VPS Swift compilation.")
    # try-wizard#267: the model and the strip's rule live in Shared/LocalVoiceBar.swift (XCTest Tests/LocalVoiceBar).
    model = (Path(__file__).resolve().parents[1] / "mac/Shared/LocalVoiceBar.swift").read_text()
    checks = r'''
func check(_ json: String) throws -> LocalVoiceStatus {
    try JSONDecoder().decode(LocalVoiceStatus.self, from: Data(json.utf8))
}
let preparing = try check(#"{"state":"preparing","stage":"Loading voice model","downloaded":100,"total":100}"#)
precondition(!preparing.isReady && !preparing.canRetry)
precondition(WizardLocalVoiceBar.view(preparing).text == "Loading voice model" && WizardLocalVoiceBar.view(preparing).progress == nil)
let ready = try check(#"{"state":"ready","stage":"Local voice ready","downloaded":100,"total":100}"#)
precondition(ready.isReady && !ready.canRetry && !WizardLocalVoiceBar.view(ready).visible)
let retrying = try check(#"{"state":"retrying","stage":"Local voice will retry","downloaded":50,"total":100}"#)
precondition(!retrying.isReady && retrying.canRetry && WizardLocalVoiceBar.view(retrying).showsRetry)
let failed = try check(#"{"state":"error","stage":"Local voice status unavailable","downloaded":0,"total":0}"#)
precondition(!failed.isReady && failed.canRetry && !WizardLocalVoiceBar.view(failed).text.contains("KB"))
let unknown = try check(#"{"state":"bogus","stage":"","downloaded":0,"total":0}"#)
precondition(!unknown.isReady && WizardLocalVoiceBar.view(unknown).text == "Local voice needs attention")
print("PASS: LocalVoiceStatus preparing/full-bytes-not-ready/ready/retrying/error/unknown")
'''
    with tempfile.TemporaryDirectory(prefix="wizard-voice-swift-", dir=os.environ.get("TMPDIR")) as tmp:
        script = Path(tmp) / "main.swift"
        script.write_text(model + checks)
        subprocess.run(["swift", str(script)], check=True, timeout=90)


if __name__ == "__main__":
    main()
