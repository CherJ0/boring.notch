#!/bin/bash
# Claude Code hook -> Boring Notch.
# Usage: boring-notch-hook.sh permission   (PermissionRequest: waits for your answer in the notch)
#        boring-notch-hook.sh event        (Notification / Stop: fire and forget)
# If Boring Notch is not running, this exits silently and Claude Code behaves as usual.
mode="${1:-event}"
port="${BORING_NOTCH_PORT:-47890}"
# App running this session (Claude desktop, Terminal, iTerm…): the notch stays quiet while it is in front.
host="${__CFBundleIdentifier:-}"
input="$(cat)"

if [ "$mode" = "permission" ]; then
  out="$(printf '%s' "$input" | curl -s --connect-timeout 1 --max-time 290 \
    -X POST -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:${port}/permission?host=${host}")" || exit 0
  case "$out" in
    '{"hookSpecificOutput"'*) printf '%s' "$out" ;;
  esac
else
  printf '%s' "$input" | curl -s --connect-timeout 1 --max-time 2 \
    -X POST -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:${port}/event?host=${host}" >/dev/null 2>&1
fi
exit 0
