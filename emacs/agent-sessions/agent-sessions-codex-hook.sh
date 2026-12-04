#!/bin/sh
# Forwards Codex hooks.json events to rsr/agent-hook-notify via emacsclient.
# Referenced from ~/.codex/hooks.json. Gated on EMACS_AGENT_SESSION_ID, which
# modules/agent-sessions/agent-sessions.el injects into every vterm buffer's
# shell env.
payload=$(cat)
if [ -z "$payload" ]; then
  exit 0
fi
# emacsclient.sh beside this script finds emacsclient off PATH too.
emacsclient=
here=$(dirname "$0")
[ ! -r "$here/emacsclient.sh" ] || { . "$here/emacsclient.sh" && find_emacsclient; }
if [ -z "$EMACS_AGENT_SESSION_ID" ] || [ -z "$emacsclient" ]; then
  exit 0
fi
emacs_hook_payload_file=$(mktemp "${TMPDIR:-/tmp}/emacs-agent-hook.XXXXXX")
printf '%s' "$payload" > "$emacs_hook_payload_file"
# Emacs is down or unreachable: hold the event for `rsr/agent-sessions-spool-replay'.
# Whole into spool/tmp first, then renamed onto a reserved name: a replay
# never reads half a payload.
spool=${EMACS_AGENT_SPOOL:-$HOME/.emacs.d/agent-sessions-spool}
"$emacsclient" --no-wait -e "(rsr/agent-hook-notify \"${EMACS_AGENT_SESSION_ID}\" \"codex\" \"${emacs_hook_payload_file}\")" >/dev/null 2>&1 \
  || { mkdir -p "$spool/hooks" "$spool/tmp" \
         && t=$(mktemp "$spool/tmp/h.XXXXXX") && mv -f "$emacs_hook_payload_file" "$t" \
         && mv -f "$t" "$(mktemp "$spool/hooks/${EMACS_AGENT_SESSION_ID}.codex.XXXXXX")"; } 2>/dev/null \
  || rm -f "$emacs_hook_payload_file" "${t:-}"
exit 0
