# Fresh Mac check: wait like a person (try-wizard#387). Sourced by fresh-mac-check.sh; plain bash + curl + python3, so
# tests/test-fresh-mac-wait.py runs it on Linux against a fake setup page that restarts.
#
# A person does not type the Wizard's name while the setup page is restarting after its update (r5, 6 Dec 2026, failed
# on exactly that and never retried). So every step first waits until its screen reports ready, the same signal a person
# sees (setup's /api/state answers 200 with JSON twice in a row, and the field is shown in the window), then acts, and
# when the action does not take it waits for ready again and retries. Only a step that is still not done when its time
# is up decides pass or fail.
#
# Needs: B (setup's front door, e.g. http://127.0.0.1:48030). Optional: FMW_FIELD_CHECK, a command run with the
# field's element id that exits 0 shown / 1 not shown / 2 can't tell (fresh-mac-check.sh asks the window through
# qa.sh eval; unset = the API alone decides). FMW_SETTLE (seconds between the two ready answers, default 3).

# fmw_ready: setup's /api/state answers 200 with a JSON object, twice FMW_SETTLE seconds apart (a page that is going
# down answers once more and then refuses).
fmw_state_ok() {
  local body code
  body=$(curl -s -m 10 -w '\n%{http_code}' "$B/api/state" 2>/dev/null) || return 1
  code=${body##*$'\n'}; body=${body%$'\n'*}
  [ "$code" = 200 ] || return 1
  printf '%s' "$body" | python3 -c 'import json,sys;sys.exit(0 if isinstance(json.load(sys.stdin),dict) else 1)' 2>/dev/null
}
fmw_ready() { fmw_state_ok && sleep "${FMW_SETTLE:-3}" && fmw_state_ok; }

# fmw_field <id>: 0 shown, 1 not shown, 2 can't tell (no checker, or the checker could not answer).
fmw_field() {
  [ -n "${FMW_FIELD_CHECK:-}" ] || return 2
  $FMW_FIELD_CHECK "$1"; local rc=$?
  [ $rc -le 2 ] || rc=2
  return $rc
}

# fmw_wait_ready <seconds> [field id]: until setup is ready (and the field is shown, when the window can tell).
# Sets FMW_WAITED (seconds) and FMW_FIELD_SEEN (yes | no | unknown). 0 ready, 1 timed out.
fmw_wait_ready() {
  local limit=$1 field=${2:-} t0 rc hidden_since=""
  t0=$(date +%s); FMW_FIELD_SEEN=unknown
  while :; do
    if fmw_ready; then
      if [ -z "$field" ]; then FMW_WAITED=$(( $(date +%s) - t0 )); return 0; fi
      fmw_field "$field"; rc=$?
      case $rc in
        0) FMW_FIELD_SEEN=yes; FMW_WAITED=$(( $(date +%s) - t0 )); return 0;;
        2) FMW_FIELD_SEEN=unknown; FMW_WAITED=$(( $(date +%s) - t0 )); return 0;;
        *) FMW_FIELD_SEEN=no; hidden_since=${hidden_since:-$(date +%s)}
           if (( $(date +%s) - hidden_since >= ${FMW_FIELD_GRACE:-90} )); then FMW_WAITED=$(( $(date +%s) - t0 )); return 0; fi;;
      esac
    fi
    (( $(date +%s) - t0 >= limit )) && { FMW_WAITED=$(( $(date +%s) - t0 )); return 1; }
    sleep "${FMW_POLL:-2}"
  done
}

# fmw_post <seconds> <path> <json> <out file> [field id]: wait until ready, POST, and retry (wait for ready again)
# until the page answers 200 or the time is up. Sets FMW_CODE (last HTTP code), FMW_TRIES and FMW_WAITED.
# 0 done (200), 1 setup never became ready, 3 setup was ready but the POST never took (a product answer).
fmw_post() {
  local limit=$1 path=$2 data=$3 out=$4 field=${5:-} t0 left
  t0=$(date +%s); FMW_TRIES=0; FMW_CODE=000
  while :; do
    left=$(( limit - ($(date +%s) - t0) )); (( left > 0 )) || left=1
    if ! fmw_wait_ready "$left" "$field"; then
      FMW_WAITED=$(( $(date +%s) - t0 )); (( FMW_TRIES > 0 )) && return 3; return 1
    fi
    FMW_TRIES=$(( FMW_TRIES + 1 ))
    FMW_CODE=$(printf '%s' "$data" | curl -s -o "$out" -w '%{http_code}' -m "${FMW_MAX_TIME:-60}" -H content-type:application/json \
      -X POST "$B$path" --data-binary @- 2>/dev/null); FMW_CODE=${FMW_CODE:-000}
    [ "$FMW_CODE" = 200 ] && { FMW_WAITED=$(( $(date +%s) - t0 )); return 0; }
    echo "  $path answered HTTP $FMW_CODE (try $FMW_TRIES); waiting for setup to be ready again"
    (( $(date +%s) - t0 >= limit )) && { FMW_WAITED=$(( $(date +%s) - t0 )); return 3; }
    sleep "${FMW_POLL:-2}"
  done
}

# fmw_until <seconds> <every> <command...>: run the command until it succeeds or the time is up. 0 / 1.
fmw_until() {
  local limit=$1 every=$2 t0; shift 2; t0=$(date +%s)
  until "$@"; do
    (( $(date +%s) - t0 >= limit )) && return 1
    sleep "$every"
  done
}
