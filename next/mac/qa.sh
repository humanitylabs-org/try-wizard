#!/bin/bash
# QA driver for Wizard.app on Thales: post a QA command to the running app.
# usage: qa.sh "<command> [arg]"   e.g. qa.sh choose-this-mac | qa.sh snapshot /tmp/x.png | qa.sh state
# The poster is built once and rebuilt only when its source changes (try-wizard#404: every call rewrote the source and
# recompiled over the binary the check was using, errors thrown away). A rebuild goes to a temporary file moved into
# place in one step, so nobody runs a half-written poster. Exit code: the poster's, 127 when it can't be built.
POST=${QA_POSTER:-/tmp/wizard-mvp-qa-post}   # tests point it elsewhere
SRC="$POST.$$.swift"
cat > "$SRC" <<'EOF'
import Foundation
DistributedNotificationCenter.default().postNotificationName(Notification.Name("org.humanitylabs.wizard.mvp.qa"),
    object: CommandLine.arguments[1], userInfo: nil, deliverImmediately: true)
RunLoop.main.run(until: Date().addingTimeInterval(0.3))
EOF
if [[ ! -x "$POST" ]] || ! cmp -s "$SRC" "$POST.swift"; then
  if xcrun swiftc -O "$SRC" -o "$POST.new.$$" 2>"$POST.build.log" && [[ -x "$POST.new.$$" ]]; then
    mv -f "$POST.new.$$" "$POST" && cp -f "$SRC" "$POST.swift"
  else
    rm -f "$POST.new.$$"
    echo "qa.sh: could not build the QA poster: $(tail -1 "$POST.build.log" 2>/dev/null)" >&2
  fi
fi
rm -f "$SRC"
[[ -x "$POST" ]] || exit 127
"$POST" "$1"
