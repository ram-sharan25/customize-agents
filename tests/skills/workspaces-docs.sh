#!/usr/bin/env bash
# The workspace documents hold the keys and rules the code has: the design
# notes, the user's guide, the workspaces page and the core rule.
source "$(dirname "$0")/lib.sh"
c="$repo/emacs/agent-sessions/CLAUDE.md"
u="$repo/docs/USAGE.org"
w="$repo/docs/WORKSPACES.org"
core="$repo/instructions/shared/core.md"

require_text "$c" "## Workspaces"
require_text "$c" "rsr/agent-sessions-reload"
forbid_text "$c" "O menu"
forbid_text "$c" "\`O c\`"
forbid_text "$c" "\`O p\`"

require_text "$u" "C-c s s"
require_text "$u" "emacs-share attach"
require_text "$u" "C-b s"
require_text "$u" "WORKSPACES.org"
forbid_text "$u" "Switching repositories"

require_text "$w" "rsr/agent-sessions-reload"
require_text "$w" "emacs-share attach"
require_text "$w" ".v3-"
require_text "$w" "Upgrading a running Emacs from =main="
require_text "$w" "misc-info"
forbid_text "$w" "TODO(verify"

require_text "$core" "C-c s c"
forbid_text "$core" "O c"
forbid_text "$repo/docs/LIMITATIONS.org" "=O="

finish
