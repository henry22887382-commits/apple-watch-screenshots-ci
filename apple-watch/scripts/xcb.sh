#!/usr/bin/env bash
# Run xcodebuild with the full log saved to $1, print a short summary, and keep xcodebuild's exit code.
set -u
log="$1"; shift
xcodebuild "$@" > "$log" 2>&1
status=$?
grep -E "Test Case .* (passed|failed)|Executed [0-9]+ test|error:|\*\* (BUILD|TEST) " "$log" | tail -300 || true
if [ "$status" -ne 0 ]; then
  echo "---- xcodebuild failed (exit $status); last 120 lines ----"
  tail -120 "$log"
fi
exit "$status"
