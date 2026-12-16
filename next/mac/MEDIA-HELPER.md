# Media helper: WizardOS encodes with the Mac's hardware (try-wizard#435)

Virtualization.framework gives the Linux guest no GPU, VideoToolbox or media engine, so ffmpeg inside WizardOS is
pure CPU. The media helper lets WizardOS ask Wizard Host to run the Mac's own ffmpeg with VideoToolbox
(`h264_videotoolbox`, `hevc_videotoolbox`) on files in the shared Files folder.

Switch (off by default, experimental): `defaults write org.humanitylabs.wizard.mvp MediaHelper -bool YES`.
With it off the Host answers every `media-*` line `unavailable`, as before, and the guest reports `{"helper":"none"}`.

ffmpeg: from the app (`Contents/Resources/media/ffmpeg`, not bundled yet), else Homebrew (`/opt/homebrew/bin`,
`/usr/local/bin`; `brew install ffmpeg`). ffprobe is taken from the same folder.

## Protocol (Host vsock port 9101, one line in, one JSON line back)

| Line | Answer |
|---|---|
| `media-caps` | `{"helper":"mac","hardware":true,"codecs":["h264","hevc"],"encoders":[...],"kinds":["encode","probe"],"max_jobs":1,"shared":true}`, or `{"helper":"none","reason":"no_ffmpeg"}` |
| `media-encode {"job_id","input","output","options"}` | `{"job_id","status":"running","progress":0,"encoder"}` or a refusal |
| `media-status <job_id>` | `{"job_id","status":"running|done|failed|cancelled","progress":0..1,"encoder","seconds","log"}` |
| `media-cancel <job_id>` | the job's status |
| `media-probe {"job_id","input"}` | `{"job_id","status":"done","probe":<ffprobe json>}` |

- Paths are relative to the Files folder. Absolute paths, `..`, `.` and symlinks that leave the folder are refused:
  `{"status":"refused","error":"outside_files","message":"'…' is outside the Files folder. …"}`.
- `options` is an allowlist: `codec` (`h264`|`hevc`), `bitrate_kbps` or `quality` (1-100), `width`, `height`, `fps`,
  `audio` (`aac`|`copy`|`none`). The guest never passes ffmpeg arguments. Output ends in .mp4, .mov or .m4v.
- VideoToolbox runs with `-allow_sw 0`: no silent software fallback. A Mac whose ffmpeg lacks the encoder answers
  `no_hardware`, and the guest stays on its own CPU path.
- One encode at a time (`busy` otherwise), at background priority; logs in
  `~/Library/Application Support/<Wizard>/media-helper/<job_id>.log`. Resource room on the Mac: the Dedicated Mac
  preset (#434) leaves about 4 GB outside the VM for the Host and this helper.

## In the guest

- Apps: `wizard-mac-bridge` opens a media-only door `mac-media.sock` in the data folder of each app in `MEDIA_APPS`
  (DeFleur Video: `/data/mac-media.sock` in its container). Same lines as above; `/media/…` paths become relative to
  the Files folder. No Mac, an older Mac app or the switch off: `media-caps` -> `{"helper":"none"}`.
- On the box: `python3 /opt/wizard/bin/wizard-mac-bridge media caps`,
  `… media encode Videos/a.mov Videos/Edited/a.mp4 [--codec hevc] [--bitrate-kbps 8000] [--wait]`,
  `… media probe <in>`, `… media status <id>`, `… media cancel <id>`.
