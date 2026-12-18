#!/bin/bash
# Counts, for the running Ombre, what wakes page processes for an extension
# and the extensions' script errors, over the last N minutes (5 by default).
# Usage: scripts/measure-wakeups.sh [minutes] [--now]
#   without --now, waits N minutes first: leave Ombre at rest meanwhile.
#   OMBRE_APP: the copy measured (default: the installed one).
set -euo pipefail
app="${OMBRE_APP:-/Applications/Ombre.app}"
[[ -d "$app" ]] || { echo "No app at $app (set OMBRE_APP)." >&2; exit 1; }
minutes="${1:-5}"
if [[ "${2:-}" != "--now" && "${1:-}" != "--now" ]]; then
    echo "Waiting ${minutes} min: leave Ombre at rest (no clicks, no typing in it)…"
    sleep $((minutes * 60))
fi
[[ "${1:-}" == "--now" ]] && minutes=5
log=$(/usr/bin/log show --last "${minutes}m" --style compact \
    --predicate "processImagePath BEGINSWITH \"${app}/\" AND subsystem == \"com.apple.WebKit\"" 2>/dev/null)
count() { grep -c -- "$1" <<<"$log" || true; }
echo "${app}, last ${minutes} min:"
printf '  %-52s %s\n' "DispatchRuntimeMessageEvent wake-ups (expected 0)" \
    "$(count 'probable wakeup reason: WebExtensionContextProxy_DispatchRuntimeMessageEvent')"
printf '  %-52s %s\n' "Extension script errors, Code=7 (expected 0)" \
    "$(count 'WKWebExtensionContextErrorDomain Code=7')"
printf '  %-52s %s\n' "WebProcess::prepareToSuspend" "$(count 'WebProcess::prepareToSuspend')"
printf '  %-52s %s\n' "getFrameInfo: certificateInfo mismatch" "$(count 'certificateInfo mismatch')"
