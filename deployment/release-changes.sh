#!/usr/bin/env bash
# Reads changed paths on stdin and prints "deploy" if any of them can affect
# the running backend, otherwise "skip". Used by CI and by the host's release
# entry point to ignore documentation-only changes.
set -euo pipefail

result=skip
while IFS= read -r path; do
  case "$path" in
    ''|*.md|docs/*|LICENSE) ;;
    *) result=deploy ;;
  esac
done
printf '%s\n' "$result"
