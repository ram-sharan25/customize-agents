# agent-sessions — design notes

A dashboard for Claude Code / Codex sessions running in terminal buffers. The
code says *what* it does; this file records *why*, so the intent survives edits.

## Orientation (just enough to navigate)

- `agent-sessions.el` — the entry: it requires the library packages, the
  sixteen modules below in this order, the keel backend, its layouts and the
  spool, then binds the dashboard's keys and defines `rsr/agent-session-setup`,
  `rsr/agent-sessions-list` and `rsr/agent-sessions-reload`. The modules sit
  beside it, each requiring only the ones before it (an upward call is a
  `declare-function`); every `defvar`, `defcustom` and `defconst` is in the
  base when needed across modules (except `rsr/agent-sessions--previewing`, which
  stays with `agent-sessions-picker.el` behind `rsr/agent-sessions--previewing-p`);
  module-specific options stay with their code:
  - `agent-sessions-base.el` — config and paths, identity and buffer-local
    variables, options, the status table, repo and worktree facts, and all data.
  - `agent-sessions-wiring.el` — hook wiring and `rsr/agent-sessions-install`.
  - `agent-sessions-db.el` — the SQLite store, schema, migrations (the
    changeover to workspaces and its backup among them), meta, reap,
    heartbeat and the session log.
  - `agent-sessions-terminals.el` — terminal introspection and lookups, fork
    detection, `--live-entries`, the terminal advice and primitives, the mail
    model.
  - `agent-sessions-store.el` — notes, manual order, folders, workflow states.
  - `agent-sessions-picker.el` — the thin completion adapter, optional Consult
    preview state and exact window restoration.
  - `agent-workspace.el` — the workspace store: workspaces, members (which
    workspace and folder an agent or terminal is in), the working view,
    saved screens, the current workspace, history by name.
  - `agent-attachments.el` — the attachments store: one row per thing
    attached to a workspace, folder or session, plain or inbox, with
    pass-up, bring-in and rekeying; and the kind registry (what a thing
    is, how it is recognised, opened, found missing).
  - `agent-sessions-shared.el` — shared files, links and registered folders
    as views of the attachments store, Linear and the openers.
  - `agent-sessions-render.el` — row faces, icons, the row insert, the tree
    build, the render entry and the help.
  - `agent-sessions-display.el` — row navigation, jump and display, the ace
    helpers, the major mode.
  - `agent-sessions-commands.el` — the folder picker, terminal creation, the
    session commands, the note editor, rename, spawn, start, open, Org links.
  - `agent-sessions-restore.el` — the log rows and the `R` picker.
  - `agent-sessions-orchestration.el` — delivery, spawn, the `emacs-agent` verbs.
  - `agent-sessions-worktrees.el` — worktree migration and `Z`.
  - `agent-sessions-hooks.el` — desktop notification, the hook ingest and
    the OSC 7501 change hook, the two sources of a row's status.

  The keel backend (`agent-sessions-keel.el`), its layouts
  (`agent-sessions-keel-layout.el`), held events (`agent-sessions-spool.el`)
  and the workflow keys (`agent-workflow.el`) are separate files.
  `agent-sessions-claude-hook.sh`, `agent-sessions-codex-hook.sh` and
  `agent-sessions-agy-hook.sh` are the event forwarders (see "Wiring").
  Pi needs neither: its extension is TypeScript in-process, so
  `agent-sessions-pi-hook.ts` is the forwarder itself, copied into
  `~/.pi/agent/extensions/` by `rsr/agent-sessions-install`.
- `bin/` — commands agents run *inside* a session terminal: `emacs-share`
  (see "Shared files") and `emacs-agent` (see "Orchestration"). On every session
  terminal's PATH.
- `agent-workflow.el` — the planning workflow's keys (see "Workflow keys").
- `agent-search.el` — `M-x rsr/agent-search`: one editable breadcrumb, filter
  chips and search field over the live attachment levels. It binds no entry keys.
- `bin/agent-launch` — the core launcher (see "Workflow keys").
- `../../skills/orca/` (the repo's top-level `skills/`) — the `/orca` skill an
  agent loads to learn orchestration, and the two guides `emacs-agent guide`
  serves.  install.sh links it like every other skill.
- `orchestration/` — notes on how *Orca* (the app) does the same thing; read
  before redesigning this, not as a description of what is here.
- Wiring is `rsr/agent-sessions-install` (see "Wiring"); there is no separate
  config file.

## Live Emacs safety

**Never kill, signal, restart, or force-quit the user's Emacs process or server.**
This includes sending `SIGINT` to interrupt a hung diagnostic. If an
`emacsclient` call hangs, stop only that client invocation or leave it alone;
do not target the Emacs process with `kill`, `pkill`, or `killall`. Stop live
diagnostics and tell the user if the server is unresponsive. Continue with
isolated batch Emacs tests where possible, leaving the user's live sessions
untouched.

## Why it's built this way

**Zero-friction tracking beats an explicit launcher.** Rather than a wrapper
command you must remember to use, every terminal buffer gets a unique id
injected into its shell env, so *any* `claude`/`codex` you type in *any*
keel terminal is tracked automatically. The cost is that we advise the terminal
packages' internals — accepted deliberately in exchange for never having to
think about launching sessions specially.

**The row on screen is marked by overlays, not by a render.** The row whose
terminal is in a window gets `▸` in its first indent column and a faint
background (left off an attention or error row, whose own background says
more). It is drawn over the rows the last render recorded
(`--row-buffers`, beside `--row-status`), so moving it when a window changes
costs ~0.01ms instead of a full render. `window-buffer-change-functions` fires
at every buffer switch, and `window-configuration-change-hook` is added
because only it fires when a window closes; either schedules at most one
update, and none while the dashboard is off screen. The timer gets the
dashboard as an argument, not through a lambda: this file is dynamically
bound, and the first version's lambda failed with `void-variable` on every
update, which batch tests missed by running the timer function in place.

**Opening never splits behind your back.** `rsr/agent-sessions-other-window-action`
replaces the window beside the dashboard. Called from an ordinary window with
no other beside it (a notification click, an Org link, a new terminal), its
`inhibit-same-window` left nothing usable and Emacs split; the selected window
is used then, and also when it already shows the buffer (otherwise a second
copy appeared beside it). Only `o` and ace's `b`/`v` split.

**No pane or file ever goes in a minibuffer window.** A buffer put in the
active minibuffer window hides the prompt and nothing puts the prompt back but
a hand.  Two ways in, and the rule covers both.  *Placement:* timers (a
staggered restore, a spawn) and the preview run while a prompt is up, when the
selected window is the minibuffer window, so "the selected window" is not a
place to show anything.  *Restore:* `set-window-configuration` without
DONT-SET-MINIWINDOW, which is what `save-window-excursion` calls, writes the
buffer it saved for the minibuffer window over the ACTIVE one (the echo area's,
or a pane's if one was in it).  Only the preview's `reset` passes the flag.

One set of helpers in `agent-sessions-base.el` is the rule, and every placement
uses it, not a guard per call site:
`rsr/agent-sessions--pane-window-p` (live, not a minibuffer window),
`rsr/agent-sessions--window-for-pane` (the window to start from: itself when
ordinary, else the window the minibuffer was entered from, else the frame's
first ordinary, non-dedicated one; the preview and `--open-size` use it),
`rsr/agent-sessions--buffer-window` (`get-buffer-window` that does not count a
minibuffer window as the buffer being on screen), and
`rsr/agent-sessions--put-buffer` (`set-window-buffer` that signals for a
minibuffer window; keel's puts, splits and `--replace-in-windows` go through
it).  The display actions and the ace picker (whose `aw-window-list` includes
the active minibuffer window) filter with the same predicate.  A new
`set-window-buffer`, `window-state-put` or display action in this package takes
its window from these, never from `(selected-window)` alone.

Background code that shows a terminal wraps it in
`rsr/agent-sessions--save-window-excursion` (keel.el calls
`--call-with-window-excursion`, as it loads before the macro), never
`save-window-excursion`: it restores the windows with DONT-SET-MINIWINDOW.  A
structural test fails on any `(save-window-excursion` in the package's sources.

None of that is self-healing, so a tripwire backs it:
`rsr/agent-sessions--guard-minibuffer-window` runs after
`set-window-configuration` and from `window-buffer-change-functions`, and when
a keel pane is in the active minibuffer window it puts the prompt's own buffer
back, then records the command, the keys and a backtrace in
`rsr/agent-sessions--minibuffer-trips` (the newest twenty).  The repair comes
first and the whole body is guarded: it is global advice on a core primitive,
so it must never signal (in a tty Emacs `backtrace` once did, before the repair
ran).  Only the advice path records the caller; the hook runs from redisplay,
at the next window change rather than at once, so its record names the
redisplay's command.  For a Lisp `set-window-buffer`, trace that call
instead.  Read the list when the symptom is reported again.  It repairs panes
only, so it never fights another package's use of the window.  Loading
`agent-sessions-base` installs both pieces (idempotent), and unloading it
(`agent-sessions-base-unload-function`) removes them, so no advice outlives the
function it calls.  Advising a primitive needs a trampoline under native-comp.
The path that first put a pane there on the live Emacs was never identified;
the ace picker and a timer's `save-window-excursion` are the candidates.

**The per-buffer id is the identity, not the agent's own session id.** Sessions
sharing a worktree must still resolve to the right buffer, and the agent's own
UUID isn't known until a hook fires (and isn't in every payload). So the stable
key is the injected `EMACS_AGENT_SESSION_ID`; the agent's UUID is tracked
separately, only for resume/branch/links.

**The dashboard is ephemeral; the record of what happened is not.** Rows are
rebuilt from live buffers on every render and nothing on disk feeds them —
that is what stops a dead session ever being displayed as alive, which was the
original point of the rule. What *is* persisted lives in one SQLite file
(`rsr/agent-sessions-db-file`), and the bar for adding to it is that it must be
either something the user chose, or something they cannot reconstruct once it
is gone:

- **notes** (`e`) and **manual order** (`M-n`/`M-p`) — things the user wrote or
  arranged by hand; evaporating on restart would make them useless.
- **the session log** — observed session state, which the rule above would
  otherwise forbid. It earns its place because a session id is the one thing
  you cannot get back after a crash, and because it records endings as
  faithfully as beginnings. A log that knows a session died isn't lying about
  it; it is the only way `R` and `rsr/agent-sessions-restore-previous` can offer
  it back. What would break the rule is letting it populate rows.

A live row still comes only from a live buffer, and a buffer whose terminal is
gone makes no live row. A not-running row is the one other kind: it comes from
`keel_terminals`, read into memory (`rsr/agent-keel--lost`) at startup and when
the sync sees the owner restarted,
never by the render path querying `keel_terminals` per row. Its glyph `◌` and its face say it is not running, and `RET` opens
nothing. `R` on a not-running row restarts it through
`rsr/agent-keel--restore-job`; on a folder heading or a workspace heading it
restarts every not-running row under it, two seconds apart; elsewhere it is the
picker, and picking a session that already has a row is the same act. A shell
whose directory is gone restarts in its checkout; an agent whose worktree is
gone (`R`, the restore picker, or `rsr/agent-session-start`) offers via
`y-or-n-p` to resume in the recorded repository's main checkout (resolved via
`rsr/agent-sessions--checkout`) while keeping its workspace membership, or
reports in one message when no main checkout exists. `k` on a row whose restart is
pending cancels it, and `C-x k` on a dead pane keeps its row.

One store, not three files, because the log forced the issue: it is
append-heavy, queried by recency, and unbounded, so the old rewrite-the-file
approach didn't fit it — and once a database existed, a second and third
persistence format was pure cost. Notes, workflow states, manual order, folders, and workspace membership are
read through their in-memory tables (loaded once, updated or invalidated on
write); **the render path must never run per-row or per-group database queries
or spawn subprocesses.** A warm redraw runs four fixed queries once per redraw —
`PRAGMA data_version` (via `rsr/agent-sessions--sync-db-caches`),
`rsr/agent-workspace--live` (live workspaces),
`rsr/agent-workspace--working-view` (working-view workspace ids), and
`rsr/agent-attachments--unread-table` (grouped unread inbox counts) — because
multiple Emacs instances share the SQLite file. Reading those three tables
fresh per redraw reflects writes another Emacs made; `PRAGMA data_version` is
bumped by SQLite only when another connection commits, so comparing it against
the value last seen on the current handle drops any load-once caches
(`rsr/agent-sessions--folders-invalidate`, notes, manual order, workflow states,
and `rsr/agent-attachments--changed`) that another Emacs's commits could make
stale. A load-once cache dropped by a write or a `data_version` bump reloads on
the next redraw; while another Emacs is active (writing session log events or
its minute heartbeat), the redraw after its commit reloads every load-once cache.

Two consequences of persisting things keyed by identity: a note keyed on a
session id outlives the session that had it (nothing prunes it — a stale row
is invisible and cheap, and guessing that a session is gone *for good* is
exactly the kind of lying the ephemerality rule exists to avoid), and note
keys are type-tagged (`("repo" …)` vs `("worktree" …)`) because a repo's main
worktree has the same canonical path as the repo itself and would otherwise
share its note. The order table carries the same tag as `kind`, and its scope
columns default to `''` rather than `NULL` — SQLite treats `NULL`s as distinct
under a primary key, so a `NULL` scope would silently turn every upsert into a
duplicate insert.

**A session that reports under a Claude event name rides every existing path.**
Pi has no hooks.json — extensions are whole files — so its forwarder translates
its own events (`agent_end` → `Stop`, `before_agent_start` → `UserPromptSubmit`,
`session_shutdown` → `SessionEnd`) into the vocabulary the status table already
keys on, and delivers them through the same `rsr/agent-hook-notify` channel. That
is why `rsr/agent-session-status-alist` grows a two-line `pi` entry instead of a
parallel pipeline: an agent that speaks the common event language gets attention
tracking, the session log, and restore for free, and cannot drift out of sync
with them. What pi deliberately does not get: fork parentage (Claude-only,
transcript-based) and native queueing (no known-safe composer moment, so
mail to a pi agent stays unread for `emacs-agent wait`).

**How a session ended is inferred from which hook fired, not from a flag.**
Emacs runs `kill-emacs-hook` on exit but does *not* run `kill-buffer-hook` for
live buffers at that point (verified, not assumed). That asymmetry is the whole
scheme, and it is why `k` needs no special case: it is a plain `kill-buffer`,
so it and `C-x k` land in the same place.

| ending | what fired | means |
|---|---|---|
| `killed` | `kill-buffer-hook` | you closed it |
| `agent-exit` | `SessionEnd` | agent quit, terminal lives on |
| `superseded` | a new agent id in the same terminal | previous one ended unheard |
| `emacs-exit` | `kill-emacs-hook` | Emacs quit with it running |
| `crash` | nothing — found open at the next startup | Emacs died |

restore-previous offers only the last two ("it was taken from you"), as one
batch. `R` lists every ended session and shows the ending as a note, so the
reason never hides a session from it.

**The `R` picker shows what a session was about, from what is already keyed
to it.** The log only has a worktree label and the agent's last title, which
is missing for an unused session and repeated for workflow stages
(`plan-implementation`). So each line adds the workflow state and the start of
the agent session id, and the annotation the Plans folder, code folders and
note — all read through the same `--session-note-keys` lookups the dashboard
uses, with a stand-in session holding just the agent id. The id is not
decoration: the picker looks the choice up by the line's text, and before it
was there two sessions with the same label and title collapsed into one line,
leaving the other unreachable. Under keel, `R` on a not-running row, a folder
heading or a workspace heading restarts rows without the picker (see "The
dashboard is ephemeral" above). A session with nothing to resume is dimmed, not
hidden, so the list still accounts for everything the log knows. The list is
unfiltered; `C-c C-r` inside it narrows to one repo and widens again, an opt-in
lens rather than a default that hides sessions. The table declares an identity
sort, or a completion UI sorting by history or length would undo newest-first. A
`t` rename is written to the log at once (`--log-title`) rather than at the
next hook, so a session renamed and closed straight away keeps its new name;
the agent's own title changes still wait for a hook, because they include a
spinner that would otherwise write on every frame. **Crash detection asks whether the owning Emacs is
still running.** A row left open belongs to a dead Emacs only if the pid at the
front of its terminal id (`PID-COUNTER`) no longer names a running Emacs. The
first version assumed a single Emacs and reaped every open row, and a second
Emacs did open the file: a batch test run, from one test that wrote to the
real log. Every such run closed the live Emacs's sessions as `crash`. Their
terminals never reopen a closed row, so those sessions dropped out of the log
for good. restore-previous later missed them, and killing one could no longer
be recorded, so `R` offered sessions back that had been closed by hand. The
check costs one `process-attributes` per open Emacs, still with no instances
table. Because a crash runs no code, close *times* come from a periodic
heartbeat in `meta` — the last moment Emacs is known to have been alive.

**A reorder writes two rows, not the group.** `M-n`/`M-p` are adjacent
transpositions, and `--merge-order` turns one into a list differing from the
saved one in exactly two slots, so `--order-write-group` diffs old against new
and upserts only what moved. Positions stay contiguous forever without
renumbering, because a transposition preserves the *set* of positions and only
exchanges which member holds which. Note what this depends on: if a
"move to top" or drag-to-position operation is ever added, arbitrary placement
between two neighbours is where gap or fractional positions start to earn their
keep — `position` can become `REAL` without touching the read path.

**Hooks are unordered and untrusted for sequencing.** Hook invocations are
independent async processes with no delivery-order guarantee, so an
informational event can land *after* a `Stop`. The status map therefore only
promotes known events and leaves everything else untouched — status must never
be clobbered back to "running" by a straggler. This is the single most
important invariant when editing the status logic. A row whose program
reports its own state (OSC 7501, below) takes its status from that report
instead, which arrives in order; the hooks' status is still kept, by this
rule, for the rows without one and for what reads the registry.

**A row's status has two sources, and the program's own report wins.** The
hooks are one (`rsr/agent-session-status-alist`). The other is OSC 7501: a
program writes its state into its terminal's output (`idle`, `working`,
`done`, `blocked` with a kind `permission`, `question` or `auth`, `error`,
optional progress and message, and child records by id), and ghostel, which
draws every keel pane, keeps the reports as the buffer-local
`ghostel-program-status`. Claude sends a root record (id `""`) and a child per
running subagent; pi a root record; about ten panes older than 2026-12-09
carry none. `rsr/agent-sessions--source-status` is the one decision of a
row's status, and everything that asks gets it from there: the row drawn
(`--row-session`, which adds only the `u` mark) and both sides of every change
an alert compares. With a root record that still holds, the record's state
mapped by `rsr/agent-session-program-status-alist` (`working` → `running`,
`blocked` and `done` → `needs-attention`, `error` → `error`, `idle` →
`stopped`), the record itself riding along as `:program-status`; without one,
the hooks' status, reconciled. Not a merge of the two: a merge is two answers
to "what is it doing", and the ordered one is right where it exists. The
status vocabulary stays the dashboard's own, so `N`/`P`, the `u` mark, alerts
and the on-screen mark need nothing new; the record is a detail on top, which
the row draws (the kind of block, done apart from blocked, progress, the
message in `help-echo` and eldoc). `rsr/agent-sessions--program-records` is
the only reader of ghostel's variable, a variable read the render path may
make; the subagent count `↳N` comes from the records that hold, as
`:subagents`.

A report holds only while it is still true. `done` and `error` wait to be seen
(ghostel drops them on input). The others describe the job that sent them, so
they hold only while that job holds the terminal: each report the program
sends notes the foreground group then (`rsr/agent-sessions--records-job`;
ghostel's own removals, an acknowledgement, a drop or a clear, note nothing),
and `--holding-records` compares it with the one now. Under the shell, or
under the next job (a `sleep` that reports nothing), a dead program's
`working`, `blocked` or `idle` says nothing, and the turn it reported on is
settled (below); a report read while the shell was in front is a dead
program's late output and never holds. A sender never noted (reports in a
pane when this code is first loaded, or from before the terminal was tracked)
holds until the shell is in front. The groups are read as a pair, once (`rsr/agent-sessions--foreground-job`):
a group other than the shell's is a job even when its command line cannot be
read, and an unknown pair decides nothing, so every record holds where the
platform cannot say. A program `exec`'d in place of the shell keeps the
shell's group and reads as the shell; the terminals here start a shell and
run programs as its jobs (every keel pane on 2026-12-09), so that is the
accepted limit.

The hooks keep everything else: the session id, title, fork parentage, mail
delivery (its gates read the registry's hook status), the session log, keel's
record and restore. They also keep the registry's status current, because it
is what a row falls back to the moment its record goes.

Seen follows ghostel, not the dashboard. ghostel drops `done` and `error`
records when the user types into the pane (`ghostel-status-auto-acknowledge`
`input`); a row with a record shows `✓` until then, focus or no focus. What
the row shows once the record is dropped cannot be the hooks of that turn:
their `Stop` may have landed while the user was already looking (so focus
never demoted it), their `StopFailure` is never demoted, and their `Stop` may
come after the typing and alert a second time. The same holds when the program
goes away mid-turn: a `PermissionRequest` answered in the program leaves the
hooks at `needs-attention` until the next tool event, and a kill (or the keel
terminal ending) in between would bring that back, amber, and on `?x` with a
second alert. So the pane notes that its program has reported on the current
turn, `rsr/agent-session--turn-reported`: set by a root OSC 7501 report,
cleared by a hook that opens a turn (`UserPromptSubmit`, `PreInvocation`), by
a new agent, and by a `TeammateIdle` while no record holds. A teammate gone
idle between turns is news of another agent, not a late hook of the reported
turn, so it shows and alerts, even when it arrives after a turn already typed
past; mid-turn, with the program's record holding, the program still speaks
for its turn, and a kill then settles it as any other would. With the mark set
and no record holding, the turn is settled, the program having said it was
over or gone away in it, and the row is `stopped` until the next turn,
whatever the hooks of this one say. ConEmu OSC 9;4 progress does not set it:
ghostel puts that on the root record too (only while no 7501 report has been
seen, `ghostel-status--osc7501-seen`), but a bar that comes and goes speaks
for no turn, and setting the mark on it silenced the hooks' `Stop` and
`PermissionRequest` once the bar went. A 7501 root `clear` from a program
still running settles the turn too; that is kept, because Claude sends one as
it exits, racing the shell taking the terminal back, so "is its job still in
front" cannot tell an exit from a mid-session clear, and checking it would
bring back a killed agent's stale hooks. One residual of unordered hooks
stays: a `UserPromptSubmit` delivered after the whole turn it opened (its
`working` and `done` already read) opens the turn again for the hooks, and
once the `done` is typed past that turn's `Stop` turns the row amber; it needs
a hook later than a turn. The mark is the pane's, apart from the registry,
which stays as the hooks wrote it for mail and the log; the focus hook still
demotes the registry's `needs-attention` there, for the panes with no report.

**`running` means mid-turn, and two guards keep it that way.**
`SessionStart` maps to `stopped` for pi and Claude — both fire it when the TUI
opens at an idle prompt (Claude also on `--resume`), so without the mapping a
fresh session fell through to the `running` default in `rsr/agent-hook-notify`
and read as mid-turn while sitting at its prompt. Codex deliberately gets no
mapping: its `SessionStart` fires lazily on the first prompt, in the same
instant as `UserPromptSubmit`, so mapping it could clobber `running` under
unordered delivery. The other hole is an agent killed mid-turn — no shutdown
hook fires, so the status freezes at `running` forever.
`rsr/agent-sessions--reconcile-status` demotes that to `stopped` at display
time when the terminal can name a foreground group (`tpgid` present in
`process-attributes`) and it is the shell's own group — the shell then owns the pty, so
no turn can be in progress. An idle pi still holds the foreground with its
TUI, which is why the SessionStart mapping exists at all. Demotion is
display-time only, on a copy, exactly like the unread mark — the registry
stays the hook's record. A record has the same hole in a keel pane. ghostel
drops `working` and `blocked` at the program's exit or the next shell prompt,
but a pane's process is the owner's connection, and the owner's shell sends no
prompt marks (no pane had any on 2026-12-09), so neither ever comes. So a
report holds only while the job that sent it is in front (above); `done` and
`error` outlive their program by design.

The opposite hole: a `PermissionRequest` (a tool approval, or Claude's
question picker) sets needs-attention mid-turn, looking at it turns that
`stopped`, and once answered the agent works on with only tool events, which
change nothing, so the row read `○` for the rest of the turn. So the session
records `:turn-open` (opened by `UserPromptSubmit`, closed by `Stop`,
`StopFailure`, `SessionEnd`, `SessionStart`), and a `PostToolUse` inside an
open turn puts `running` back. That keeps the straggler rule: a late
`PostToolUse` after `Stop` finds the turn closed. `PreToolUse` is left out on
purpose, since it races the `PermissionRequest` of the same tool and would clear
the attention before it was seen.

**Notifications fire on the transition into attention, once.** Only members
of the working view trigger an alert; this does not gate attention state or
agent mail. A session that
sits waiting must not re-announce on every subsequent event. If you add states,
preserve "edge-triggered, not level-triggered." Both sources alert through
`rsr/agent-sessions--alert-on-attention`, each with `--source-status` read
before and after its change, the same rule, at the same moment, that draws the
row; so an alert fires exactly when the row moves into attention. Neither
keeps a remembered "last status": a report lapses with no event when its job
leaves, and a remembered one would then miss the next real move. A hook event
in a pane whose record holds leaves the status as it was, so the `Stop` and
the `done` of one turn alert once, whichever lands first. A report in keel's
replay is old output and alerts nothing, or every reattach would announce old
turns; ghostel applies it from a zero-delay timer, after the replay has ended,
so the replay wraps each effect it lets through
(`rsr/agent-keel--run-replayed`) and the provenance rides to the timer as
`rsr/agent-keel--replayed`. One owner per alert: registering a terminal,
native or keel, makes `ghostel-status-inhibit-notify` local and t
(`rsr/agent-sessions--take-status-alerts`), which turns off ghostel's own
status alert there and nothing else.

**The manual unread mark (`u`) rides on the buffer, not on the status.** It
makes a row *look* like needs-attention (face, marker, `N`/`P`)
without ever being written into the registry, for three reasons: a plain
terminal that no hook has fired for has no registry entry to write to; hook
status computation falls back to the *previous* status for informational
events, so a written-in `needs-attention` would outlive the thing the user
wanted to be reminded of; and inventing a registry entry for a bare terminal
would suppress fork auto-detection, which is guarded on the session being new.
So the flag is buffer-local and applied at display time on a *copy* of the
plist — never mutate the registry entry from the render path. It clears the
same way a real one does, by focusing the session, and is deliberately not
persisted: it's session state, which by the rule above evaporates on restart.
On a row whose record does not already claim attention it also drops the
record, which would otherwise draw a state the row no longer shows.

**A row with no registry entry names whatever is running, from the kernel.**
Hooks can't be relied on to say what a terminal is running, because Codex
creates its session *lazily*: its `SessionStart` fires on the first prompt
submission, in the same instant as `UserPromptSubmit`, not when the process
starts (measured, not assumed — a fresh Codex TUI sat drawn at its prompt for
~90s emitting nothing, and wrote no rollout file either, so watching
`~/.codex/sessions` is the same dead end). Claude fires `SessionStart` on
`--resume`, so before this, a batch of restored sessions left every Codex row
reading `eat` while the Claude rows read `claude`.

`rsr/agent-sessions--foreground-command` instead asks the pty for its
*foreground process group* (`tpgid` from `process-attributes`) and names that
job. Why this shape:

- **It generalises past the two agents.** Any command shows its own name, and
  the label returns to the backend when it exits, with no state to keep in
  sync. A python REPL reads `Python`; `sleep 40` reads `sleep`.
- **It is self-correcting, which a launch-time tag is not.** The first attempt
  here stamped the agent onto the buffer at spawn; a terminal where Codex had
  since been replaced by Claude kept the stale label, and no amount of care in
  the spawn path fixes that class of bug.
- **`args`, never `comm`.** Claude's executable lives in a version-numbered
  directory, so its `comm` reads `2.1.231`.
- **No subprocess.** `process-attributes` is a kernel read, not a `ps` fork —
  which is what makes this affordable at all.
- **Cached exactly, never on a timer.** Uncached this took a warm hook-tick
  refresh from 23ms to 41ms — nearly double, exactly the hot-path cost the git
  note below exists to prevent. Reading the *command line* is the expensive
  half, so the name is cached and reused while `tpgid` is unchanged: an exact
  test, not a heuristic, since the same foreground group is the same job. That
  alone brings it to ~+3ms. A 0.3s time-based layer on top was tried and
  **removed**: it saved only the remaining ~3.6ms of group reads (12 terminals
  × one kernel read; `--live-entries` runs once per render, so there is no
  duplicate work to collapse) and paid for it with a label up to a third of a
  second stale. For a display whose purpose is showing what is running now,
  that is the wrong trade — and `g` already costs ~1.4s, so this was never the
  expensive thing on the path. If this ever does need to be cheaper, cut the
  number of rows or the refresh rate, not the freshness.

`:status` stays `idle` for these rows rather than being promoted to `running`:
knowing a process holds the terminal says nothing about whether the agent is
working or waiting, and inventing that is the kind of lying the rules here
exist to prevent. Registry rows are untouched — a hook that has reported
carries its agent type *and* real status, which the process table cannot give
once the process is gone.

The corollary, learned the hard way: **a row's status is whatever was
rendered, so nothing may re-derive it from the registry.** `N`/`P` did exactly
that (`gethash` on `rsr/agent-sessions`) and so navigated past every row `u` had
marked, while the face and marker — both fed by `--live-entries`,
which applies the overlay — agreed the row needed attention. The render now
records `(line-pos . status)` into `rsr/agent-sessions--row-status` as it draws,
and navigation reads that. Any future consumer of "what state is this row in"
belongs on that list, not on a second lookup.

**Row order must not depend on anything that changes while a session runs.**
The dashboard re-renders frequently as sessions report hook events, so ordering
by activity time would make two concurrently busy sessions swap places repeatedly —
the row you were aiming at would move out from under point. Row order therefore
uses only keys that never change: buffer creation time, then buffer name as a
deterministic final tie-break (hash iteration order must never leak into the
layout), so a row never moves on its own.
Repos and worktrees are alphabetical.
A row reads status glyph, title, (for a plain terminal, its abbreviated cwd),
agent, `↳N` when its program has N child records (subagents), a progress bar
(`▰▰▰▱▱ 60%`) when a working program reports one, then the workflow state
last, so a row with no state spends no blank column before its title. An agent
with an icon of its own (claude, pi, codex, agy) is the icon alone, which pays
for the bar's width; anything else keeps its name (a command in a plain
terminal, the backend at its prompt, every agent with icons off), since a
generic icon would not say what runs. The glyph is the status's, refined by
the record: `●` working (filling `◔◑◕` with progress), `!` `?` `⚷` blocked on a
permission, a question or a login (`!` for a block of no kind), `✓` done, `✖`
error, `○` idle; a row without a record keeps the hooks' glyphs. Each status
that wants the user has a band across the row: green
(`rsr/agent-session-done`) for done, amber for any other attention, red for
an error, so "finished, look when you like" reads apart from "stuck until you
act". Only the progress bar is extra text: a message chip was tried in the
mockup and rejected as noise, so the message is the row's `help-echo`, which
eldoc shows as point moves. The body after the status glyph is built from
`rsr/agent-sessions-row-parts`, an ordered list of functions returning a string
or nil, so parts can be reordered or extended without touching `--insert-session`.
The title drops the `✳`/spinner glyph Claude puts in front of it, which the
status glyph already conveys. The `@` worktree label sits on the heading above,
the folder's or, for rows in no folder, the repo's; a row repeats it, after its
title, only when its own differs.

A plain terminal's path comes from its buffer's `default-directory` and
nothing else: the render never calls keel, so it never waits, signals or
touches `rsr/agent-keel--instance`, and the file-memo invariant below stays
true. A `cd` sends no event; keel's minute `--sync` copies the owner's cwd into
`default-directory` and redraws, so the path is up to one sync interval stale
after a `cd`. Each row part runs under `condition-case`: one that signals adds
nothing to the row and is logged once, so a part never fails the dashboard.
Every part takes `(ENTRY CTX)`. The subagent count and the progress bar read
the row session (`:subagents`, `:program-status`), never the pane: one reader
of the records, through `--source-status`. Children count in any state that
holds.
`rsr/agent-sessions--program-status-changed`, the one function on
`ghostel-program-status-functions`, schedules the coalesced hook refresh for
any change to the root record and for a child appearing or vanishing; a
child's own changes show nowhere and redraw nothing. A terminal the dashboard
does not track is ignored. Progress reports are frequent, and the coalescing
caps them at one redraw per delay, as it does a burst of hooks; ghostel runs
the hook for a report that repeats the record unchanged too, and that one
redraws nothing.

**Manual order overrides the automatic one per group, and only per group.**
`M-n`/`M-p` move the repo, worktree, folder, or row at point within its siblings and
persist that group's key list. Design points worth keeping: items with no
recorded key keep the automatic order and sort *after* the placed ones, so a new
session never displaces a slot the user chose; rewriting a group splices the
visible keys back into the saved list instead of replacing it, so a repo or
session whose terminal is closed doesn't lose its remembered slot; and
keys are stable identities (canonical paths, buffer name for a row) rather than
display labels, which change on a branch checkout. A not-running row has no
buffer, so its key is `keel:<owner-id>`; `R` renames that key to the restarted
pane's buffer name in every group, so the row comes back where it was placed.
Reordering acts on the flat
per-repo list that `--insert-entries` then nests, so moving a *fork* row
past a sibling of its parent's group may not visibly move it — the nesting wins.

**Folders belong to workspaces.** The dashboard tree is workspace → folder → session. Sessions in no folder are listed directly under the workspace, before its folders
and with no heading: a "No folder" heading was noise, alone under every workspace
that had no folders, and rows placed after the folders would read as the last
folder's. Their headingless section stays (value nil), as a `:flat` worktree's
does, so `+` and reordering still find the group. Rows put the worktree
name first and the branch after the title; sessions in a repository other than the workspace's home prefix their repository name (`@repo:branch`). `Shift+TAB`
advances one
hierarchy level at a time: workspaces, folders, sessions. At the deepest level it cycles back to workspaces only. The cycle skips
absent levels and survives a dashboard refresh.
Manual TAB expansion of an individual section also survives refresh: Magit's
visibility cache records it, so a hook-driven render must not reapply the
global Shift+TAB level over those individual choices.
`+` places the new terminal from point instead of asking: on a row it joins
that row's folder, on a folder heading that folder, and on a workspace
heading it lands directly at that workspace's unfiled level (no folder prompt).  The
worktree follows the same idea: a row's own; on a folder heading the one its
sessions share, asked for only when they span several (a folder in a
multi-worktree repo asked every time before, though its rows already said);
on a workspace heading asked for when its repository has several. `C-u +` asks on a folder
regardless, the way out when a single-worktree folder should get a session
in another checkout. `C-c i i`/`C-c i p` (`rsr/agent-keel-agent`) do the
same from the dashboard; anywhere else there is no point to read, so they open
in the current directory.
Empty real folders are shown dimmed (`(0)`) so `F` and reordering reach them.
`F` on a row (live or stopped) moves it (and its attachments) across all live
workspaces (own workspace first): `<Workspace>` (unfiled), `<Workspace> / <Folder>`,
and `<Workspace> / new folder…` (creates and moves in one go).
`F` on a folder heading renames or deletes that folder.
`F` on a workspace heading renames the workspace (`rsr/agent-workspace-rename`).
`W` toggles the workspace at point in or out of the working view; `RET` on a
workspace heading switches to it (`rsr/agent-workspace--switch-to`).  Folder names may
repeat in different workspaces. Since schema 4 a folder belongs to a workspace
(see "Workspaces and attachments in the store"), and who is in a folder is the member row.
A fork (`b`, or an auto-detected one) starts in its parent's folder. The parent's
folder is copied onto the child's terminal at its first hook, the same moment
parentage is decided, and is then persisted like any other folder choice. It is
a default, not a rule: it never overrides a folder already chosen for the
terminal, never crosses repos, and is not re-applied later, so moving the child
out of the folder sticks. A top-level session `agent-launch` opens from a
dashboard session (a plan opening its implementer at the user's request) gets
the same default from its opener, set at spawn and persisted by the first hook,
without being nested under it.
**A non-git child is placed with its parent, not with its group.** A review
or exploration runs in its Plans folder, outside git. Grouped on its own, a
child whose parent runs in a repo landed in a different group from the parent:
no nesting, and the folder could not be inherited because folders never cross
repos. `--buffer-repo-info` takes the repo fields from the live parent (found
by agent session id) first, and falls back to the pane's keel group only
without one; the group's name stays the worktree label and the child's own
directory the worktree path, so the session log still resumes it in the right
place. The registry row carries the placement because folder inheritance and
the session log both read it at the first hook.

**`Z` lays a repo out as REPO/<branch>/, and the name lives in git config.**
`Z` (Magit's worktree key) adds a worktree for a branch at REPO/<branch>/,
`/` made `-`, beside the main checkout, then a folder of the same name and a
keel terminal running the default agent. The main checkout's folder is a branch name
too, so the repo's name cannot come from a folder any more; migration records
it as `agent-sessions.repo-name`, and `rsr/agent-sessions--recorded-repo-name`
reads `.git/config` directly so placing a terminal still runs no git. A repo not
laid out so is offered a migration, which moves the checkout into
REPO/<its branch>/. Moving a repo breaks everything that names its path. An
agent left running would keep the old path, which is now the bare container,
and write there; but refusing while one runs was a deadlock, because the
dashboard lists a repo only while a session runs in it. So the migration
stops every terminal in the repo, moves it, and reopens each at the new path,
resuming an agent's conversation (staggered, like restore-previous). It still
refuses over unsaved buffers, lists symlinks into the repo, load-path entries
and the Claude/pi history folders named after it, and asks before
re-pointing each kind. Its own
stored paths (folders, order, the log) are rewritten in every TEXT column,
since all of them key on canonical paths. History folders are matched by the
`cwd` in their transcripts, not by name: Claude's encoding maps `_` to `-`, so
`repo_side` would otherwise pass for a subfolder of `repo`. Codex keys history
by date, so it has nothing to rename.

**A stray key closes the dispatch menu instead of trapping you in it.** `RET`
on a repo/worktree heading opens project.el's switch menu, whose own
`project--switch-project-command` loops until it reads a key it recognises —
fine when you deliberately invoked `project-switch-project`, wrong here, where
`RET` is a glance at what's available and every *other* dashboard key is a
one-shot action. `rsr/agent-sessions--switch-project` therefore swaps in a
one-shot reader (returning `ignore` for unknown input) via `cl-letf`, scoped to
that single call so the looping behaviour survives everywhere else. Build the
keymap and prompt from project.el's own `project-switch-commands` /
`project-prefix-map` / `project--menu-prompt` rather than a private list, so a
user's customised menu keeps working.

**A note follows the most durable identity its subject has.** Repos and
worktrees are keyed by canonical path, as above, but a *session* prefers the
agent's own session id and falls back to the buffer name only for a plain
terminal that has no id yet — otherwise renaming a terminal (which the `t`
title flow encourages) would silently orphan its note. Both keys are read, and
writing collapses them to the preferred one, so a note typed into a bare
terminal survives `claude` starting inside it.

**Re-rendering has to re-apply fold state itself.** Notes render as their own
magit subsection (first line as heading, rest as body) so `TAB` collapses a
long one. Magit caches visibility per section identity and revives it into the
new sections' `hidden` slots, but nothing applies it to the freshly inserted
*text* — `magit-refresh-buffer` does that with a `magit-section-show` pass over
the root, and since this dashboard erases and rebuilds by hand it must do the
same. Without that pass a folded note silently springs open on the next hook
event.

**Re-rendering is on the hot path, so git is cached aggressively.**
`magit-list-worktrees` and repo-info each spawn git subprocesses; doing that per
refresh made trivial actions (sorting, a hook tick) slow. Hence the worktree /
repo-info / transcript-uuid caches. The tension is freshness vs. speed: the
internal refresh trusts the caches; only `g` re-reads git from disk. Keep new
per-refresh work off the git path.

Within a single call, `rsr/agent-sessions--with-file-memo` also memoizes
`--canonical-path`, `--head-branch`, and `--recorded-repo-name` in
`rsr/agent-sessions--file-memo`, dynamically `let`-bound per call (for
`--refresh`, `--refresh-all`, `--picker-entries`, and search snapshot/scope
builds) so nothing persists across calls, reloads, or tests. This is only sound
because nothing inside a binder waits for process output, sleeps, or runs user
hooks or timers that could create or rename directories; nested binders share
the outer table, so never wrap a long or waiting operation in `with-file-memo`.

**Hook events coalesce redraws, not side effects.** `rsr/agent-hook-notify`
still updates status, attention notifications, mail delivery, keel state, and
the session log synchronously on each hook, and throttles redraws from the first
pending event with one wall-clock `run-at-time` timer
(`rsr/agent-sessions--schedule-hook-refresh`, delay
`rsr/agent-sessions-hook-refresh-delay`, default 0.05 s) rather than calling
`rsr/agent-sessions--refresh-if-visible` synchronously. A wall-clock timer is
used rather than an idle timer so typing or continuous events cannot starve
redraws. Events arriving while a timer is live in `timer-list` (checked via
`rsr/agent-sessions--hook-refresh-pending-p` rather than `timerp` alone, so an
externally cancelled timer does not freeze later redraws) share it; a burst
longer than the delay yields more than one redraw, at most once per delay.
Interactive commands and keys still redraw synchronously via
`--refresh-if-visible` and `--refresh-all` (keeping `--goto-terminal-row` and
test callers unchanged), cancelling any pending hook timer; `--refresh-if-visible`
also catches and `message`s errors per dashboard buffer so one failure does not
skip the other. Module reloads cancel any live timer from the previous code and
reschedule it (`rsr/agent-sessions--reload-hook-refresh`) so a pending redraw is
not dropped. The timer passes `#'rsr/agent-sessions--flush-hook-refresh`
directly, not a lambda over dynamic variables.

**A dashboard no window shows is not drawn; it is marked dirty and drawn when
shown.** `rsr/agent-sessions--refresh-if-visible` (the end of every hook redraw
and of most commands) redraws only the dashboard buffers a window shows
(`get-buffer-window` over all frames) and sets the buffer-local
`rsr/agent-sessions--dirty` on the others; `--refresh-all` draws its own buffer
and does the same for the other. `--refresh` clears the flag, so a buffer drawn
by `--open-buffer` or `V` before it is displayed is not drawn again.
`rsr/agent-sessions--redraw-dirty` is on `window-buffer-change-functions` and
`window-configuration-change-hook` (`rsr/agent-session-setup`): per dashboard
it reads one flag, and only a dirty one that has just got a window is drawn, so
`switch-to-buffer`, `C-x b`, `winner-undo` and a restored configuration all show
current rows without going through `--open-buffer`. Anything that reads a
dashboard's rendered rows must be right for a hidden buffer: `--goto-row`
(`N`/`P`) and `--goto-session-id` call `rsr/agent-sessions--ensure-fresh`
first, which redraws a dirty current buffer (other readers of
`--row-locations`, such as `k`, run only in the shown current buffer);
`--goto-terminal-row` leaves a hidden dirty one's target in
`rsr/agent-sessions--pending-goto`, which the draw that shows it applies; the
on-screen mark (`--mark-on-screen-now`) covers the dashboards a window on any frame shows, as `--refresh-if-visible` does, and a
hidden one gets it from its own draw or from the show that runs
`--mark-on-screen-soon`; keel's pane order and `--group-at-point` read data
(`--display-order`, `--build-tree`), and `emacs-agent` verbs read the registry,
none a buffer. A new reader of `--row-status`, `--row-buffers` or section
positions must `ensure-fresh` or read data. A test that counts or reads redraws
puts the buffers in windows first (`rsr/agent-sessions-test--show`).

**Back to the last agent: `C-c i l`, because `previous-buffer` can't see agents.**
`previous-buffer` walks every buffer, shells and files included.
`rsr/agent-sessions-visit-last-agent` goes by agent instead. Its record is the
existing `viewed-at` stamp, not a new history: the focus hook and
`--show-terminal` already stamp the agent shown, and a second record would
only drift from it. Only
`rsr/agent-sessions` entries count (plain shells are skipped, as are closed
agents), and when an agent is in front its own newest stamp is skipped; showing
the target stamps it, so a second press toggles. It replaces the selected
window (`--display-buffer-here`), never the dashboard.

## The keel backend — terminals owned outside Emacs

Files: `agent-sessions-keel.el` (the pane, the socket, adoption),
`agent-sessions-keel-layout.el` (split sets, the C-b keys, the
project search entry and the agent commands), `agent-sessions-spool.el` (held events). The owner is the separate `keel` program; its protocol is in its own
`docs/PROTOCOL.md`. `tests/keel/leanness.sh` counts what this backend added.

**Every terminal has a hidden pane, so the rest of the file is unchanged.**
Everything here keys on a buffer, so each keel terminal gets a ghostel buffer
(`rsr/agent-keel-pane-p`) fed from the socket. It is a real terminal buffer:
ghostel draws it, there is no screen read-back and no liveness polling (the
owner says when a terminal ends). A pane
a person is not looking at still exists, hidden, so hooks, mail and
`emacs-agent` reach it without a window. Killing a pane asks once whether to
end the terminal too (`rsr/agent-keel--query-kill`, a `y-or-n-p`): `n`
detaches, the terminal keeps running under the owner and gets a new hidden pane
at once; `y` ends it. One key, not a typed answer: `k` on the dashboard
is already a deliberate act.
The question is on the global query hook because a programmatic kill binds that
hook to nil, and such a kill must never ask. The detaching answer is the point of
the backend: closing a window never costs a running agent.

**Two ids per terminal: the owner's survives, the dashboard's does not.** The
owner names a terminal for its life (`rsr/agent-keel--id`). The dashboard id
(`<emacs-pid>-<counter>`, `rsr/agent-keel--new-id`) is what hooks and mail carry
and is new after every Emacs restart. `keel_terminals` maps owner id -> the
identity (agent, title, status) kept in the session log, and the ids a terminal
had before are kept as *aliases* in `rsr/agent-session-id->buffer`, so a hook or
a letter addressed to an old id still lands on the new pane. A new id skips any
id an alias already holds. Layouts name panes `keel:<owner-id>`, the one name
that outlives a restart.

**A split set is the only thing kept together; a group is a label.** The one
unit the dashboard keeps side by side is a split set, made by `C-b %` or
`C-b "`. Its id is kept on each member's record (`set_id` in
`keel_terminals`) and its saved layout in `keel_sets`, so it follows the
terminal through an owner or Emacs restart and never lives on a window or a
buffer; `R` copies the id onto the restarted terminal's record. Its place
is one rule, in order: the remembered place while
that window lives; else the window of the one member that is on screen; else
the window the user is in; and when members are on screen in windows that are
not one place (plain Emacs scattered them), no place, and nothing is
rearranged. The layout is saved when the windows change, but only while every
member is on screen, and is put back into the window a member is opened in.
Another terminal opened into a member's window takes the whole place. `C-x 0`
never breaks a set: it closes a window, not a membership.

A group is a label: the headings, the mode line, where a new shell starts, the
reach of `C-b n` / `C-b p` (terminals of the workspace, in the dashboard's row
order, computed from data by `rsr/agent-sessions--display-order`, never read
from a buffer's text, so it is right with no dashboard or a hidden one; a pane
with no row follows, oldest first). It owns no window, and nothing is saved per group. `C-b s` is the
workspace switch, not a chooser of groups.

`window-combination-limit` is forced to `t` in the splits and the puts. A set
put into a split in the same direction as its parent would otherwise be flattened
into the parent's window combination, and the place would then include a window
that is not the set's.

**Held events are files, written whole, replayed in order.** While Emacs is
down the hook scripts and `emacs-agent` write the payload to `<spool>/tmp/`
and rename it onto a name reserved in `hooks/` or `mail/`; the replay at
startup reads in write order and treats an empty file as still being written.
Anything new that writes into the spool must do the same. Replay resolves a
letter's address through the aliases, so mail sent before a restart still finds
its terminal. An unreachable owner reads as "unknown" (`rsr/agent-keel--call`
returns nil), never as an error in a hook or a render.

**Leanness is reported, not gated.** The backend adds about 2.1k lines of Lisp
against the tmux backend's 953 it replaced, but those lines carry what tmux did
through other programs (persistence, replay after a reboot, held events,
layouts). `tests/keel/leanness.sh` prints the numbers and
asserts the old workarounds did not come back (no proxy buffer, no `~view-`
session, no `env` for PATH, no resurrect hook).

## Orchestration — an agent spawning and talking to other agents

`agent-pick` reads quota from CodexBar's widget snapshot. The app refreshes the
snapshot only now and then, so a reading older than `max_age_minutes` (or a
missing or unusable one) is not a reason to refuse: for each provider that could
win, `agent-pick` runs `codexbar usage --provider P --format json` and uses that
reading instead. All such calls share one 30-second budget
(`AGENT_PICK_REFRESH_TIMEOUT` shortens it for tests). The CLI does not update
the snapshot, so the next run asks again. A CLI that is missing, fails, times
out or returns no window for the provider refuses the pick (exit 5) with the
snapshot's reason and the CLI's; nothing is guessed. The week window comes from
`secondary`, from a `weekly` row in `usageRows`, or from the 10080-minute entry
of `extraRateWindows`, which is where the CLI puts it for antigravity.

Some limits are in no reading at all. agy has a per-user limit ("Individual
quota reached ... Resets in 2h19m20s", HTTP 429) that `agy usage` and
`codexbar usage --provider antigravity` do not report: both go on showing the
shared 5-hour and weekly windows mostly free while every request is refused
(checked 2026-12-05; the message appears only in agy's own log after the
refusal). So the coordinator records it: `agent-pick --block agy --for
2h19m20s` (or `--until TIME`) writes `{"agy": "<UTC time>"}` into
`~/.customize-agents/quota-blocks.json` (`AGENT_QUOTA_BLOCKS` moves it).
`--unblock agy` removes it. The name may be an agent, family or quota name from
the catalog, and `--unblock` takes any name for the same models (or a subset of
them); a block that reaches models the name does not (`google` for two agents,
unblocking one) stays, and exit 1 says which. When several blocks cover an
option, the reason quotes the one that lasts longest. Block writes hold a lock
on `quota-blocks.json.lock`. An unexpired block rules the options out before any quota is read
(reason "agy blocked until ... (quota refusal recorded)", so it never costs a
CLI refresh); an expired one is ignored and dropped on the next write. A
damaged file is exit 2 rather than "no blocks". The tests point
`AGENT_QUOTA_BLOCKS` at a scratch path so a real block file never reaches them.

`bin/emacs-agent` lets an agent start another agent in another worktree and
block until it reports. Its verbs are spawn, send, send-and-wait, done, ask,
check, wait, list, worktrees, and kill. It reaches Emacs the way `emacs-share`
does, and returns its failures as the printed value for the same reason.

**Emacs owns only what an agent cannot do for itself.** There are no task rows,
no dependency graph and no scheduler, and adding them is the obvious wrong turn.
The orchestrator is an agent with a context window; that context *is* the plan,
and a second copy in a table would be a second thing to keep honest — with the
table losing, because only the agent knows why it changed its mind. What is left
is the part an agent genuinely cannot do: start a terminal, address a live one,
and wait for it.

**A finished worker is ended through the dashboard's own end, not by keel.**
`emacs-agent kill` exists because `keel kill ID` ends only the process: the
pane buffer, the row and the ended record stayed, and dozens of dead workers
piled up for the user to clear by hand. Ending a worker is killing its pane
buffer without the question `k` asks (`rsr/agent-sessions--end-buffer`, with
the query functions bound to nil as every programmatic kill does), because the
buffer's own hooks are the end: a keel pane tells the owner to kill and forget,
marks the record ended and calls `rsr/agent-workspace--member-ended`, which passes
its attachments up and ends the workspace with its last row. So there is one
teardown, `rsr/agent-sessions-end-terminal`, and the verb, `k` and any future
caller share it; a second implementation would drift from what `k` does.
`C-b x` (`rsr/agent-keel-kill-pane`) asks once and then calls it too, so it
too refuses to end a pane whose owner cannot be reached, keeping the pane and
its window and saying why, instead of detaching and leaving the program running
with no pane.
`C-c i k` (`rsr/agent-sessions-kill-agent`) also routes through it: it resolves
the target from the current terminal buffer, else the dashboard row at point,
else a live-only picker across all workspaces (`rsr/agent-sessions--picker-entries`
and `rsr/agent-sessions--pick`), confirms once (`Kill <title>? `), and calls
`rsr/agent-sessions-end-terminal`.

The query functions are bound inside the buffer, because a buffer-local one is
what a binding made from another buffer would not shadow, and the
`rsr/agent-sessions--ending` mark is cleared by `unwind-protect`, so a `C-g` at
`k`'s question (which unwinds past the kill) leaves no mark that would silence
the owner's report of a later outside `keel kill`. One
case it refuses: an unreachable owner, where the hook can only detach and the
terminal would go on running under a pane that is gone.

**A plain `keel kill` takes the same road, because keel now says it was a kill.**
The exit status cannot: `keel kill` gives 129 (`SIGHUP`) or, when the program
ignores it, 137, and so does a `kill -HUP` or `kill -9` from anywhere else, and
the `x` frame carries the status alone. So the owner marks the terminal before
it signals and reports `"killed": true` in `list` (and its `.meta` file), left
out for an exit, a crash and a kill of an ended terminal. On an `x` frame
(deferred by a zero timer, since the frame is handled inside the process filter)
and in the sync, `rsr/agent-keel--end-if-killed` asks `list` and, for a killed
terminal, calls the one teardown above. Only a confirmed end removes
membership, and an explicit kill is one; an exit or crash still leaves the
stopped row until `k`. Two readings go with it: a terminal missing from the
table right after its `x` was forgotten (`keel kill --forget`, which is as
explicit and leaves no record to ask), and a missing field means not killed, so
an owner that predates the change ends nothing, and an Emacs that predates it
ignores the field. `rsr/agent-sessions--ending` marks a buffer already being
ended, so the owner's report of the kill `k` or `emacs-agent kill` caused ends
nothing twice.

A kill that happened while no pane held the terminal (Emacs down, or the pane
detached) never reaches an `x` frame, and the owner lists the terminal with
`killed`. `rsr/agent-keel--take-up`, which startup, the sync and
`rsr/agent-keel-adopt-all` use to give panes to terminals that have none, ends
such a terminal without ever adopting it (`rsr/agent-keel--end-killed-orphan`,
which is `rsr/agent-keel-kill-terminal`: forget at the owner, mark the record
ended, end the member). Adopting it first would open a log row and a registry
entry, and the spool replay and the screen restore that follow the take-up
would deliver mail to, or restore a workspace around, a terminal about to be
torn down. A terminal another running Emacs holds is still left to it.

The same gap exists for a pane that is already exited, or whose connection
dropped, when `keel kill --forget` runs: no `x` frame reaches it, and the
terminal is simply gone from the table. With the owner unrestarted (the same
instance id as the last sync), the sync ends every pane whose owner id the list
no longer holds (`rsr/agent-keel--end-forgotten`, through
`rsr/agent-sessions-end-terminal`). A restarted owner is the other case, and
unchanged: those panes read as `gone`, their rows stay until `k`, and a `gone`
pane is never ended here.

The checks are about what the coordinator could lose, not about who may kill.
A worker that has not sent `done` and has a dirty worktree is refused, because
its edits are the one thing nothing can bring back; a clean tree or a `done` is
enough for an explicit kill, and `--done` asks for both. "Sent `done`" is the
type of the last mail *from* the worker in the mail record (so a `done` followed
by a status is not done), read under both identities the sender could have been
filed under, and only mail sent since the terminal began: a revived worker has
the conversation's id, so a `done` the terminal before it sent would otherwise
read as its own and let a kill take the revived worker at its first minute. A terminal that is not a worker of the caller (the user's own
shells, another coordinator's worker) needs `--force`, and the caller's own
terminal is refused even then: its reply would never be read. "A worker of the
caller" is the buffer-local coordinator tag spawn and revival set, compared by
buffer as well as id so an id an Emacs restart replaced still matches.

**Several workers may share a worktree, and nothing here stops them.** The
constraint is not one agent per checkout — parallel readers (research, review,
audit) writing findings to separate files want the *same* tree, and a checkout
each would be overhead that also gives each a different view of a dirty tree.
What actually collides is concurrent writes to one file, and git state: the
index and HEAD belong to the worktree, so a co-tenant running `git add` stages
everyone's half-finished edits. So `spawn` deliberately has no exclusivity
check — adding one would forbid the cheapest useful case — and the rule lives
where it can be stated with its exception: the launch preamble tells every
worker to touch only the files its task names and to leave git alone unless the
task says the worktree is its own, and the coordinator guide tells the
orchestrator to say which of those it is.  `emacs-agent worktrees` reports the
count of agents in each worktree rather than free/busy for the same reason: the
caller needs the facts, not our verdict on whether it may work there.

**A worker learns who it is from its environment, not from its launch command.**
The id a worker is addressed by is minted inside the vterm/eat advice that
builds its environment, so at the moment we assemble the command there is no id
to write into it. Hence `rsr/agent-sessions--extra-terminal-env`, bound around
the create call: role, coordinator and brief path ride in alongside
`EMACS_AGENT_SESSION_ID`, and `emacs-agent` reads them so the worker never has
to be told its own name.

**The task is passed at launch, as a file the shell reads.** `claude "$(cat
BRIEF)"` rather than starting the agent and sending the task afterwards: a TUI
that is still booting silently drops input, and a two-kilobyte multi-line prompt
as one quoted argument is exactly the line a TUI mangles. The brief file is kept
after launch — it is the only record of what a worker was actually told, and
re-running that one line reproduces the launch by hand.

**A model is a hole in the launch command, not another agent type.** Before
`--model`, running a worker on a different model meant the human adding a whole
type to `rsr/agent-orchestration-launch-commands` (`claude-opus`, `claude-haiku`,
…), which multiplies types by models and hides a per-spawn choice in a config
file. So the template grew placeholders — `%b` for the brief, `%m` for the model
flag — and a second alist says how each type *spells* that flag. Two knobs
rather than one because the two facts are independent: how to start an agent, and
what that agent calls the option. A type absent from the flag alist takes no
model and a spawn naming one is refused, rather than being launched with a
guessed flag: an unknown CLI rejecting `--model` exits on its usage message, and
what the orchestrator would see is a worker that never reports — the failure
this whole path is built to avoid. Model *names* are not validated for the same
reason a list of them would be wrong within a release; the spawn line echoes the
model instead, so a worker that dies at launch has a spelling to check. Old
single-`%s` templates still render, since `format-spec` is only reached when the
template actually uses the new placeholders.

**Spawning restores the window configuration.** `+` showing its new terminal is
right because the user asked for it; three background spawns rearranging the
layout the user is reading is not. Same `save-window-excursion` the restore path
uses, for the same reason.

**Mail is persisted, and keyed by durable identity — not by the address it was
sent to.** Unread mail is exactly what the persistence rule above is for: the
recipient cannot reconstruct a message it never saw, and a crash between a
worker reporting and its coordinator reading would otherwise lose the report
silently. A caller may address mail by current terminal id, raw agent session
id, or a complete `agent-session:' link. Resolution turns each form into the
current terminal or the metadata needed to revive the conversation; the record
then files the message under the same identity a note or shared file uses: the
agent's own session id, falling back to the terminal id. That fallback is
deliberately not the buffer name that notes fall back to — a name is reused by a
later terminal, and inheriting a stranger's unread mail (which is then *pasted
into its prompt*) is a different order of wrong than inheriting a stale note.
Mail under a terminal key therefore never survives a restart, which is correct:
nothing can resume a bare shell.

So there are two structures, and they answer different questions. The hash table
is the working copy, keyed the way mail is addressed, and it is what the render
path reads — the render path runs no per-row or per-group database queries. The `mail` table is
the record; `rsr/agent-orchestration--hydrate` copies unread rows into the working
copy at the two moments a session's durable identity becomes known: a hook event
(which is also how a session restored with `R` gets its mail back, attached to
the conversation rather than to the terminal that used to hold it) and an
explicit inbox read. Hydration is idempotent by message id, and ids carry the
minting Emacs's pid so a restored message cannot collide with a new one. Reads
write `read_at` through, or a restart would redeliver mail the agent has already
acted on. A killed terminal drops its working copy in
`rsr/agent-session--cleanup`, never the record.

One consequence worth stating: a message can outlive the terminal that sent it,
so the sender is resolved through its durable key at display time. The reply
command names the durable agent session id when one exists, whether or not its
terminal is currently live; only mail from a bare terminal falls back to an
ephemeral address and becomes unreplyable when that terminal dies.

**A durable or killed address revives its conversation on the next send.** A
raw session id is resolved from the live registry and then the session log; a
full `agent-session:' link is self-contained even when the log lacks a row. An
old terminal id falls back to the newest resumable session logged under it. Each
path first follows the durable agent-session key to an already-restored terminal,
avoiding a duplicate; otherwise it resumes the conversation and supplies the
formatted mail as the CLI's initial prompt. Passing the prompt at launch is what
makes this reliable for Codex, whose first hook does not fire until its first
prompt. The message is persisted and marked read because launch itself delivered
it, and the send result names the replacement terminal id. Revival also installs
the sender as the new terminal's coordinator and parent, including the worker
environment, so the dashboard nests the revived session under the agent that
brought it back. The revived terminal takes the place of its not-running row.
Mail sent while `R` is already restarting that agent starts no second copy: it
is filed under the agent's session key and read at the restarted terminal's
first hook.
A bare terminal has no agent-session key and therefore remains
unaddressable after death.

**Waiting polls from the shell, not from Emacs.** An emacsclient call runs on
Emacs's only thread, so a blocking wait inside Emacs would freeze the editor for
its whole duration — which for this feature is minutes. `emacs-agent wait` loops
over cheap `check` calls instead.  A wait reads and consumes every message; its
type filter only decides whether a batch ends the wait.  This distinction lets a
coordinator see progress without stale `status' mail accumulating, while it
continues polling until an actionable message arrives.  Emacs snapshots,
classifies and consumes the batch in one call, avoiding the race where a
terminal message arrives between a peek for matching types and a separate
consume-all call.  The actionable filter includes `answer' because follow-up
work after a worker's lifecycle `done' replies with that type.

**A polling wait holds its session's mail.** Delivery to the conversation
consumes mail, and a wait sees only unread mail, so mail that arrived during a
wait used to show up in the conversation while the wait polled on to its
timeout, two or three minutes with the answer already on screen. Each wait poll
now records, in `rsr/agent-orchestration--waiting', a time two intervals (plus
a margin) ahead, and `rsr/agent-orchestration-deliver' delivers nothing to the
session before then; the poll that stops the wait clears it. It is a time, not
a flag, because a wait killed with its tool call never says it stopped: the
hold lapses by itself, and the next hook (the turn's `Stop') delivers what it
held. The guide also tells a coordinator to yield rather than wait, so the
hold is the backstop, not the main path.

`send-and-wait' composes the existing shell-side send and poll operations.  It
defaults to the common conversational pair — outgoing `question', incoming
`answer' — while preserving their independent type overrides.  Because the
send must succeed before polling begins, address routing, revival, persistence,
timeout behavior and incremental status output remain owned by their existing
chokepoints.  `ask' uses the same composition for its coordinator-directed
question flow.

**Agent mail preserves the human's terminal composer.** Codex has a native
session queue, so its mail never touches the terminal. Claude Code does not
expose a session-addressed CLI queue. Its rendered prompt is therefore the
safety boundary: delivery proceeds only when the current composer is known not
to contain an unsent draft. If it does contain a human draft, mail stays unread
and the draft is never moved. The next `UserPromptSubmit` hook proves that the
human has sent that draft; delivery then bracket-pastes the mail into the
available composer and invokes `chat:queueSubmit`, putting it behind the
human's message.
The queue-submit key bytes are customizable as
`rsr/agent-orchestration-claude-queue-submit-key` for users who rebind that
Claude action.

Claude's inline Tab completion also occupies the composer, but it is not a
draft until the human accepts or edits it. Claude renders that suggestion with
the terminal's ANSI faint attribute (`ESC[2m … ESC[22m` on the default
colour). Eat preserves it as `eat-term-faint`. ghostel, which draws every keel
pane, keeps no attribute: it writes faint as a `:foreground` blended 166/256
from the foreground and 90/256 from the background (`dimColor` in its
`src/style_face.zig`), and its module has no call that reads a cell's
attributes. `rsr/agent-orchestration--ghostel-faint-p` therefore recomputes
that blend from `ghostel-default`'s colours, with `ghostel--face-hex-color` as
ghostel does when it draws, and a run whose colour matches is faint. Faint on
an explicit colour, text drawn before `ghostel-default` changed and not yet
redrawn, or a change to ghostel's blend all read as typed text, the safe side.
Agent-sessions treats a composer whose entire non-whitespace body is faint as
empty. A typed prefix is non-faint, so mixed typed-plus-suggested text
continues to block delivery.

Claude does not always clear submitted text from the rendered composer before
the hook callback tries delivery; it can retain that text through the turn or
until the next edit. `UserPromptSubmit` includes the authoritative
`user_prompt`, so the session remembers it. A non-empty composer whose
whitespace-normalized text still equals that submitted prompt is safe; changed
text is a new human draft and remains protected. This comparison also absorbs
visual hard wrapping. Without it, a Stop or mail-arrival check can see the old
prompt, withhold mail, and receive no further event until the human submits
again.

An hour-long turn is exactly when a question, answer, blocked report, or done
report must not wait for `Stop'. When one of those types arrives for a running
conversation, delivery queues all pending mail in order. For Codex it calls
`codex queue --thread … --message …`; for Claude it uses the TUI action sequence
above. Codex keeps the actionable-type steering policy: a plain `status' does
not trigger its native queue, but an earlier status rides along with later
actionable mail so delivery cannot reorder the inbox. Claude instead queues all
pending types whenever its composer is known to be safe. Its hook status can
remain `running' while the main chat is waiting on background work, so using
message type or status there would strand ordinary mail despite an available
composer. Codex must acknowledge the queue before messages are consumed;
failure leaves them unread for `check' or a later retry. Resting Codex sessions
use the same native queue: terminal paste would share the human's composer, so
a half-written human prompt could otherwise be submitted as part of agent mail.
Resting Claude sessions use the same composer gate. An unrecognized Claude
display is treated conservatively as non-empty and waits for the next user
submission. Other agents keep the idle behavior because typing into a busy TUI
is not a portable queue API.

Idle delivery fires on the `Stop` hook (via
`rsr/agent-orchestration-deliver`) and on arrival. It requires both a non-running
status and something holding the terminal's foreground, and is only the fallback
for agents without a known queue action. Inbox reads, queue acceptance, and
idle delivery consume mail on Emacs's single thread, so whichever gets a message
first owns it and the others see no pending mail.

Both gates are phrased as exclusions on purpose. Enumerating the states
that *are* fine has already failed once: the first version listed `idle' and
`needs-attention', and `needs-attention' becomes `stopped' the moment the user
looks at the terminal, so delivery quietly stopped for exactly the session an
orchestrator is most likely to be watched in. And the foreground test is not
tidiness — with the shell's own prompt in front, a paste plus Enter is not
reaching a TUI at all, it is the shell *running the message as a command line*,
where the message was written by another agent. Mail for a bare shell stays
queued for `emacs-agent check' instead.
Idle delivery is one bracketed paste plus a delayed Enter: typed plainly, every
newline in the message would submit, firing the agent's turn on the first line.

**Every rendered message identifies `$orca (/orca)' in its header.** The
recipient may be a peer agent that was never spawned by the sender and has not
loaded the skill, so "orchestration mail" or a coordinator/worker label is not
enough context. Naming the skill in the payload makes both pushed mail and
explicit inbox reads self-routing while the sender line states the relationship
that actually exists.

**Pre-trusting the spawn directory is a deliberate widening, not a convenience.**
Both agent CLIs gate a directory they have never run in behind an interactive
trust prompt, and a worker stopped there never reads its brief — so for the case
this feature exists for, spawning into a just-allocated worktree, every spawn
would be a wait for a report that cannot come. `spawn` therefore registers the
directory with the agent first, additively and idempotently, leaving an existing
entry alone even when it says untrusted. The cost is that any directory an
orchestrator spawns into becomes trusted for that agent from then on, which is
why it is a defcustom and why each registration is reported in what `spawn`
prints rather than done quietly.

**The dashboard needed almost nothing.** A worker records its coordinator in the
same `:branched-from` slot a `b`-branch uses, so the existing nesting renders it
under its parent (same worktree) or tags it `↳ from …` (elsewhere), and its task
becomes the row's title override. The only addition is the `✉N` badge, which
reads the in-memory mailbox — no per-row database query on the render path, as
the rule above requires.

**An exploration child is opened by Emacs.** The `explore-session` skill
(`skills/explore-session/`) spins one tangent off into a new terminal through
`agent-launch`, which asks `rsr/agent-sessions-launch-spawn` to open it beside
the parent's terminal (`EMACS_AGENT_SESSION_ID`). A child opened any other way
would never reach the dashboard: without a tracked id in its environment its
hooks exit before forwarding, and adopting it afterwards does not help, since
the agent's environment is fixed by then. So with no Emacs answering, nothing
opens. The script keeps ownership of everything that is not Emacs's to decide
— the child's command, its environment, the folder layout — and Emacs adds only
what the agent cannot give itself: a tracked id in the environment, the
terminal, the nesting and the brief as an attachment. That is the same line
"Emacs owns only what an agent cannot do" draws for orchestration.

Two details follow from that. The terminal is opened `:silent`, in a
`save-window-excursion`, for the reason spawn is: an agent's action must not
rearrange Emacs. And the attachments split by reader: `brief.md` and
`findings.md` go under the child (what it was told, what it found), while
`summary.md` goes under the *parent* through `emacs-share file --to`, since an
unread row under the parent is what "ready to bring in" looks like on this
dashboard. The child's one-line notice stays on the agents' native channel
(Claude's SendMessage, pi's socket) and is deliberately not also sent as
`emacs-agent` mail: Claude mail is pasted into the recipient's composer and
queue-submitted, which would deliver the same sentence twice and start a turn.
If the user later wants the notice in the mailbox too, it is a single
`emacs-agent send --to "$EMACS_AGENT_PARENT"` line in the skill's report step;
nothing here needs to change.

**The skill is a stub; the guide ships with the tool.** `/orca` (and `/orca
--main`) tell an agent when to engage and to run `emacs-agent guide [--main]`;
the guides themselves live next to the command and are symlinked, not copied,
into `~/.claude/skills` and `~/.codex/prompts`. Two copies of a protocol, one of
them cached in a config directory, is how a skill ends up describing flags the
command no longer has. This is the one idea worth keeping from Orca's own design
(`orchestration/provenance.md`).

**Org links are composed by Org and pasted by the terminal backend.** `C-c C-l`
in vterm and Eat's default semi-char mode runs `org-insert-link' in a temporary
Org buffer, preserving the normal stored-link completion and description
prompt. The finished Org markup is then bracket-pasted into the terminal input
without Enter, so an agent-session link can be copied from the dashboard and
included in a prompt without either teaching the terminal Org syntax or
submitting a half-finished message. The bracketed-paste implementation is shared
with orchestration delivery; terminal-specific string handling has one owner.

## Fork/branch tracking — the one place with no ground truth

There is **no hook event or transcript field that names a fork's parent** (this
was verified, not assumed — Claude's `SessionStart` `source` has no "fork", and
the child transcript carries no parent id). Three consequences shaped the
design:

- **We infer parentage from evidence, not authority.** A fork copies the
  parent's transcript verbatim, so the child's message uuids contain (nearly)
  all of the parent's and share the same root. Auto-detection is a *heuristic*
  built on that fact — good enough to be worth doing automatically, but with
  honest failure modes (misses a fork if you keep working in the parent before
  the child's first hook; Claude-only). It's a convenience, not a source of
  truth.
- **Manual `B` is the escape hatch, not a fallback afterthought.** Because
  detection is heuristic, there must always be a way to state the relationship
  by hand (Codex forks, closed parents, mis-detections).
- **A fork briefly *is* its parent.** At `SessionStart`, `--fork-session`
  reports the resumed (parent) id before minting its own, so a fresh child's
  session id transiently equals its parent's. This is why nesting resolves a
  parent to a *different entry* carrying the id, and why cycle-safety comes from
  a visited set — **not** from a `sid == parent-sid` rejection. That check looks
  like a reasonable simplification and would silently break fork nesting; don't
  add it back.

  The transient also reaches the session log, which briefly records the parent's
  id against the child's terminal. `--log-supersede` cleans that up by asking
  the *log* whether the same id is open on another row — if so the row is an
  artifact of the fork and is deleted rather than offered by `R` as a resumable
  duplicate. Note where that test lives: in the log, on log rows. It is exactly
  the `sid == parent-sid` reasoning the bullet above forbids, and it is only
  safe because it never touches parentage detection. Keep it that side of the
  line.

## The inbox — shared files and work links, not a file manager

`emacs-share file FILE ["why"]` lets an agent hand the user something to read;
it lands as an unread inbox attachment of the session that receives it (the
caller without `--to`), counted as `✉N` on its row and workspace and listed in
the attachment search (`C-c s b`), and stays unread until opened. It exists because a terminal is a bad inbox: "look at
/tmp/plan.md" scrolls away, and is only seen at all if you are already in that
buffer.

`emacs-share link linear|pr URL [LABEL]` uses the same UI
for the external work that explains a session. A session can have multiple
Linear tickets and PRs; each URL has its own row. Re-registration is a no-op
that keeps the row's label and read state: since schema 4 a link is a plain
attachment of the session (`issue` or `pr`), and attaching the same thing
again keeps the label it has. A new URL adds a new row.

**`emacs-share attach KIND TARGET [LABEL] [--to ID]` is the one verb; `file`,
`link` and `folder` are spellings of it.** All of them end in
`rsr/agent-sessions-share-attach`, which resolves the session (the receiver
`--to` names, else the caller by the durable agent id before the terminal id,
never falling back from an unknown agent id to the terminal's session), checks the kind against the registry and the target
against the disk or as a URL, and writes one attachment through the store.
`--to` reads its receiver the way `emacs-agent send --to` does
(`rsr/agent-sessions--session-for-address`): a terminal id, a durable agent id,
an `agent-session:` link, an id an Emacs restart replaced (so a child's
`$EMACS_AGENT_PARENT` still finds its parent) and a shell's `keel:OWNER-ID`
key, for `file` as for `attach` and `link`; a receiver only `emacs-agent send`
could resume is refused, since a thing sent there would sit in a row nobody
runs. An `agent` or `terminal` target is read the same way and stored as `C-c s A`
stores it (`rsr/agent-sessions--share-resolve-session`): `attach agent
thread-2`, by terminal id or as the link, is the `agent-session:` row the key
makes, and a shell by terminal id is `agent-terminal:keel:OWNER`, so the same
thing attached either way is one entry; one that names no live session is
refused ("No such agent: X"), unless it is already a well-formed link, which an
agent that quit still is. The rule that decides unread: *what an agent records is an attachment, what it
sends is inbox*. So `attach` and `link` without `--to` are plain attachments of
the caller, never unread; with `--to` they are unread inbox items of the
receiver, and a file sent that way has its versions saved. `file` is the
hand-over verb and stays inbox with or without `--to`. The old words map to the
new kinds: `folder plans` is a `plan`, `folder code` a `codebase` or `worktree`
at a checkout's root (else a `file`), `link linear` an `issue`. A target is
the canonical spelling, so `~/Plans/x` and its true name are one row. The
shell makes a path absolute before sending it (the dashboard outlives the
caller's directory) and never clears the durable id of the *sender* except for
a `--to`, where it would send the thing back to the caller. `emacs-share
history` prints the history of the caller's workspace (the Lisp side is
`rsr/agent-sessions-share-history`). The brief
`agent-launch --attach` puts under the new row goes through the same function
as a plain `file` attachment labelled `brief`, since nothing was sent.

`emacs-share history` prints what earlier workspaces of the caller's
workspace name held (see "History is the list over a name's ended
workspaces").

`emacs-share state STATE|--clear` sets the session's workflow state, the same
field `t` cycles. The middle of `rsr/agent-sessions-states` is the
issue-workflow skill's phases, so an agent running it reports each transition
and the column shows whose turn it is; the *-REVIEW states and `PR-OPEN` are the
skill's gates, where the agent has stopped for the user. **One field, last
writer wins.** The agent overwrites a state the user set by hand on its next
transition, and the user can override the agent at any time with `t`; a
separate agent-owned column would show two answers to "where is this session"
and leave the user to reconcile them. A state outside the list is refused, not
stored, because an agent typo would otherwise render as a plausible-looking
unstyled state that no `t` cycle passes through.

**It is attached to the session, by the session's most durable identity.** The
key is the member key (`--member-keys`, built on `--session-note-keys`) — the
agent's own session id when it has one, a keel shell's owner id, the terminal
id otherwise — and the file is an unread inbox attachment of that member. So renaming a terminal keeps its attachments, one added to a
bare shell survives `claude` starting in it, and a session brought back with
`R` gets them back. The *caller* passes the terminal id, because that is what
the shell environment has; `rsr/agent-sessions-share-file` and
`rsr/agent-sessions-share-link` resolve it to a session (through
`rsr/agent-sessions-share-attach`), the same split the hook path makes. Like a note, a row outlives the session that owned it and nothing
prunes it — the same trade, for the same reason.

**Re-sharing a path means "I changed it, look again", not "add it twice".**
This is why the row carries two timestamps. `read_at` is cleared so the row
lights up exactly as it did the first time, but `attached_at` — the sort key —
is left at the original share, so the row does not move. That is the
ordering rule the dashboard already lives by: a row may move when something
meaningful changes, and a row jumping to the bottom of its list is precisely
the thing the user was trying to aim at moving out from under them.

**Submitting refreshes an open buffer only when it has no unsaved changes.**
The Emacs entry point looks for a buffer already visiting the submitted path
and reverts it from disk, so an open plan immediately shows the version the
agent just handed over. It does not open a buffer merely to revert it, and a
modified visiting buffer is left exactly as it is: sharing a file must never
discard the user's edits.

**`k` detaches and never touches disk.** This list is an inbox; clearing an
item out of it must not be able to destroy the thing it points at. There is
deliberately no prefix argument that deletes the file — if that is ever added,
it is a different key, not a modifier on this one.

**An unopened attachment borrows the needs-attention face, deliberately.** An
unread file or link and a waiting session are the same claim on the user's
attention, and the dashboard should not make anyone learn two highlights for
it. The dashboard draws these items only as the `✉N` badge of the row, folder
or workspace that holds them: it has no attachment rows, so `N`/`P` walk
session rows only.  See `--row-status`'s docstring for why status is
recorded at render time rather than looked up.

**Reading clears it, however the file was opened.** Opening an item from the
list stamps it. The focus hook that already clears the `u` mark also matches
the selected window's `buffer-file-truename` against the shared paths, so a
file shared by one path and opened by another still counts as read. That hook
runs at every buffer switch, so the check is a set lookup and is gated on the
database being already open — which it is whenever a terminal has ever existed,
and is not in an Emacs with no sessions. The dashboard draws no file or link
rows, so its `d`, `V`, and the file and link branches of `k`, `w`, `u`, `v`,
`RET` and `D` are gone; `D` on a row only forgets a fork parent.

**A Linear link opens in Emacs first, the app second, the browser last.** Opening
it from the list (`rsr/agent-sessions--open-url`) jumps to the issue's heading in `rsr/agent-sessions-linear-org-file` (the
`linear.org` that linear-emacs pulls into), matched on the `ID-LINEAR`
property against the identifier in the URL — not the URL itself, because the
pulled `:LINK:` drops the workspace segment the shared URL carries. You are in Emacs when you open it, and the
heading already carries the description and state, so staying is the cheap
default. The file is a snapshot of issues assigned to the user as of the last
pull, so a miss is normal, not an error: a ticket that is not there opens in
`rsr/agent-sessions-linear-app`. Without the app — nil, not
installed, or not macOS — it falls to `browse-url`. agent-sessions reads the
Org file directly and never requires linear-emacs, so the jump works in an
Emacs that has not loaded it, and a missing file only costs the jump.

**The sharing command fails loudly, unlike the hook forwarders.** Those exit 0 into the
void by design: a hook firing into a dead Emacs must not break the agent's
turn. This one is the opposite — an agent that believes it has handed over a
file when it has not will go on to tell the user about it — so a missing file,
a terminal outside Emacs, an unreachable server and a refusal from Emacs each
print to stderr and exit non-zero. `rsr/agent-sessions-share-file` therefore
*returns* its failures as strings rather than signalling: emacsclient's printed
value is the only channel back to the agent. `emacs-share-file` is a symlink to
`emacs-share` that selects file mode implicitly, so already-running agents keep
working while new instructions use the unified command.

**PATH injection is additive by construction.** The terminal env sets
`PATH=<our bin>:<the PATH the terminal was going to inherit anyway>`, read from
`process-environment`. Building it from any other source could silently shrink
the shell's PATH.

## Wiring is self-owned and additive, never authoritative

`rsr/agent-sessions-install` / `-uninstall` manage the hook entries in
`~/.claude/settings.json` and `~/.codex/hooks.json`. The design constraints,
which are the whole point of these commands existing:

- **Own our forwarders, depend on nothing external.** The package ships its own
  `agent-sessions-{claude,codex}-hook.sh` and points the configs at them, so it
  works with orca absent/removed. (The machine this was written on happened to
  be wired through orca's script; that's incidental, not required.)
- **Only ever touch our own entries.** Add/remove is keyed by the forwarder
  *filename* in the command string, so any other hook (orca's, the user's) is
  invisible to us. Install and uninstall are therefore both safe to run blind,
  and both idempotent. Install self-heals stale entries (moved package, edited
  event list) by stripping ours and re-adding. This is why several hooks can
  coexist forwarding the same events — double-forwarding is harmless (status is
  edge-triggered), and not-clobbering-others matters more than deduping.
- **Round-trip the config losslessly.** Parse/emit uses the *native* JSON with
  arrays as **vectors** — a Lisp list would be re-serialized as an alist/plist
  object and corrupt the file. Everything not ours (permissions, model, …) must
  survive untouched; verify round-trips by equality against the original, not by
  eyeballing. A `.bak` is written before each change.

Setup does **not** auto-run install — it writes user config files, so it stays
an explicit `M-x`. Point users there rather than editing the JSON by hand.

## Workflow keys — a layer on top, not part of the dashboard

`agent-workflow.el` holds the planning workflow's commands: the `C-c i w`
map (bound in `~/.emacs.d/modules/personal/ai-sessions-config.el`), the
dashboard's `c` (child of the row's session) and `a` (review in Plannotator),
while `y` (`rsr/agent-sessions-bring-in`, in `agent-sessions-commands.el`) is
bound in both the dashboard and `agent-workflow-map`. On a folder heading `y`
offers the inbox of the folder and its members, on a workspace heading everything
in it (the set the heading's `✉N` counts), each choice named by its owner. The dashboard's old
menu of attach keys was retired in favor of the workspace jump (`C-c s`). Both `agent-sessions.el` and `agent-workflow.el` clear the old `O` binding when loaded, because loading over an older copy keeps its key bindings. It is a separate file because it only *uses*
the dashboard: everything it needs from `agent-sessions.el` is a public
entry point or a small helper, and keeping it out stops the dashboard
from absorbing a workflow that may change on its own schedule.

**Machine-local agent preference.** Set
`(setq rsr/agent-sessions-default-agent 'pi)` in `local.el`, before loading
this package, to use Pi for fresh sessions on that computer. The package
fallback is Claude. `rsr/agent-keel-default` (the primary agent shortcut),
workflow top-level/child keys and dashboard `Z` use this preference;
`C-u` selects the other agent. Explicit Claude/Pi commands and recorded
session identities (resume, branch, restore, migration) remain unchanged.
`rsr/agent-sessions-worktree-agent` is nil by default; a non-nil command
string remains a worktree-only override, bypassed by `C-u`.

Session terminals and workflow subprocesses receive `AGENT_DEFAULT` from
this setting. `agent-launch` uses explicit `--agent` first, then
`AGENT_DEFAULT`, then Claude. It carries the configured preference into
children through both openers, even when a one-off explicit/alternate agent
is selected. Thus skill-launched reviews without `--agent` use the machine
preference too. Existing shell environments are not retroactively updated;
standalone shells outside Emacs can export `AGENT_DEFAULT=pi` themselves.

**One workflow launcher.** Every session a workflow key opens goes through `bin/agent-launch`,
the same script agents use to open review, bug-fix and exploration children
(`explore-session`'s `open-window.sh` is a thin wrapper over it). The script
decides the command and environment; Emacs only opens the terminal
(`rsr/agent-sessions-launch-spawn`). Keys run
the script asynchronously (`make-process`, reported from the sentinel) with
`EMACS_SOCKET_NAME` set to this Emacs's socket, so the request comes back to
the Emacs that asked. It must stay asynchronous: under `call-process` Emacs
cannot answer the script's `emacsclient`, and both wait forever.

**Registered folders are stored, never derived.** `emacs-share folder plans|code
PATH` (`emacs-share attach plan|codebase|worktree|file PATH` says the same) attaches the folder to the session (a `plan`, or a `codebase` or
`worktree` at a checkout's root) under the same durable session identity as
notes (`--member-keys`), so a folder registered on a bare terminal survives
the agent getting an id. Registering only adds: a folder
already attached keeps its label and takes the kind asked for (one attached as
a `file` and then registered as a plan folder is a `plan`; the store reports
`retyped`, and the last word on what a thing is wins), and no other is removed (a plan folder the
user attached by hand used to be deleted by the next registration). A
session works on one task, so its Plans folder is the one registered (or
attached) last, listed first; the older ones stay attached, and a child or a
review opened from the session **asks which plan** when it has several
(`rsr/agent-workflow--task-folder`, "Which plan: ", no default: the first is
not a guess to make for the user), takes the one when there is one, and asks
for a task folder as a top-level key does when there is none. A task folder
named at launch (`rsr/agent-workflow-open-child`'s TASK) is used as is, with
no prompt, and decides both the child's `--task` and the folder its brief and
`--dir` are in. Only a `plan` attachment that is a directory counts as a task
folder. Code folders accumulate, one per repository of a
multi-repository task. `C-c s c` opens the attachment search filtered to
`@codebase` when there are several (or none); it never falls back to the
session's directory, because a planning session's directory is the Plans
folder and opening it in magit would be a guess.

**The user registers folders too, through the same write.** `C-c s c`/`C-c s p`
with nothing attached open the attachment search filtered to `@codebase`/
`@plan` (where `C-c +` attaches one), and `C-c s C`/`C-c s P` attach one
directly even when there is one; both go through the same store
(`rsr/agent-attachments--attach`, the function behind `emacs-share attach`), so
the user and the agent share the owner's rows and the last writer wins, as
with the state column. The level at point decides the owner: a session, a folder
or a workspace. The code picker offers projectile's known projects, magit's
`magit-repository-directories` scan, the dashboard's repositories and every
registered code folder, and both pickers end with a typed path. There is no
unassign key; nobody has needed one yet.

**`a` is the user's own review, and it arrives the way a child's does.** It
opens a document of the row's Plans folder in Plannotator's browser view by
running the CLI itself, not through the agent, because the sessions are
Claude, Pi or anything else interchangeably and only Pi has an in-session
command. The decision is written to `artifacts/<date>-human-review/` and its
summary is attached to the session as an inbox item with its versions saved
(sent, not recorded), "ready to bring in", so `y` hands it over when the user
chooses, beside the agent review's findings. Pasting it into the session on
submit was rejected: it could land in a half-typed draft and would start a
turn before the user meant to. A dismissal or failure removes the folder. The
process is asynchronous and left queryable on exit, since quitting Emacs
ends the review.

## Workspaces and attachments — the keys over the attachments core

`agent-jump.el` holds the two keymaps and their commands: `rsr/agent-jump-map`
(`C-c s`) and `rsr/agent-jump-all-map` (`C-c S`). It stores, recognises and
opens nothing itself: it calls `agent-search.el` for finding, `agent-attachments.el`
for the store, kind pickers and openers, and `agent-workspace.el` for the workspace. The
rule of the keys: **lowercase finds, uppercase attaches one of that kind here,
`l` attaches the thing at point, `s` switches workspace.**

| key | does |
|---|---|
| `p c w a t g n i r f o` | find that kind at the level at point and below: one attachment opens directly (inbox items don't count); otherwise the line starts with `LEVEL › @kind ` |
| `SPC`, `e` | search from `LEVEL › `; use Embark to edit |
| `b` | search from `LEVEL › @inbox ` |
| `P C W A G N I R F O` | attach one of that kind to the level at point, by its picker (`A` an agent or a shell; `C-u` asks the owner first) |
| `l` | attach the thing at point; always asks the owner, the level at point preselected |
| `s` | switch workspace (`all › @workspace `); a new name creates one |
| `j` | `C-b f` from anywhere: `all › @workspace @project ` |
| `m` | move the agent or shell at point (with its attachments) to another workspace or folder |
| `h` | search the current workspace name's history (`WORKSPACE › @ended `) |
| `d` | the dashboard, in the view it was last opened in (`V` switches) |
| `v` | search working-view agents and terminals (`all › @view `); `C-u` opens the working-view sidebar |
| `T` | a new shell, at the checkout's root, in the workspace and folder at point |

`C-u` before a find key, or `C-c S` followed by the same key, starts at the
current workspace. A find in a terminal starts at that session: `C-c ^` in the
box goes up to its parent, and `C-u` before the find starts at the workspace.
With no workspace alive these keys offer to create one. `C-b s` in a keel pane is the
same workspace switch. `C-b f` opens the same search with
`all › @workspace @project ` prefilled: `RET` switches to a live workspace and
restores its screen, or opens a project's repository workspace, named after
the repository and made with a shell when there is none. A project outside git
is refused.

**Attaching names the find key.** After `P` the message says "Attached plan to
agent A1 in folder F in workspace W; C-c s p opens it", the key being the kind's
own letter, and attaching what is already there says so instead of adding it
again. A find looks down from the level at point, so when the owner is elsewhere
in the current workspace the message says "C-u C-c s p opens it". When neither
scope reaches the owner, it says "it is in another workspace" and names no key.
A new repository workspace's first shell answers `C-c s c` with `@codebase` at
the shell level, not the home codebase one `C-u` away.

**Moving the terminal in view follows it.** `rsr/agent-workspace-move` lands on the
destination (`--land`, no screen restored) when the selected window shows the
moved member and the source was current, before an emptied source ends, so
`--after-end` does not pick some other workspace and replace the view.

**`m` shares `F`'s picker.** The destination question, workspace then folder or
a new folder, is `rsr/agent-sessions--read-move-destination`, used by the
dashboard's `F` and by `m`; the move itself is `rsr/agent-workspace-move`, the
one end of membership.

**The keys live in the user's `keymaps.el`.** The package defines the two maps
and binds nothing globally: `C-c` + letter is the user's, one letter per area.
They add `(keymap-global-set "C-c s" 'rsr/agent-jump-map)` and the same for
`C-c S`.

**Listing runs no process; attaching runs whatever `C-c l` would.** Live
sessions come from `rsr/agent-sessions--live-entries`, whose per-terminal
repository cache is the one place a listing may run git, for a terminal the
dashboard never drew. `l` calls `org-store-link`, whose `agent-session:` and
`orgit` handlers may run git, exactly as `C-c l` does.

## Workspaces and attachments in the store (schema 4)

`agent-workspace.el` and `agent-attachments.el` own the tables that replaced
the grouping by repository and the four attachment stores: `workspaces`,
`folders` (each in one workspace), `members` (which workspace and folder an
agent or terminal is in), `working_view`, `screens`, and `attachments` (one
row per thing on a workspace, folder or session; category `inbox` is what an
agent sent). `shared_links`, `registered_folders`, `shared_files` and
`session_folders` are gone; `shared_file_snapshots` stays, and an inbox row
names its saved versions in its `snapshot_*` columns, so a row that moves
keeps them. When rows that each had versions merge into one (two agents of a
folder sent the same file and both passed up, or the changeover merged two
spellings), the newest history stays the row's own, the one a new send adds
to, and every other is kept in `attachment_snapshots` beside it, so no sent
version becomes unreachable; a trigger drops them with the row.

**The submission diff is an Embark action in the attachment search.** Saved
versions exist so the user can ask "what changed between the last two times an
agent sent me this file", without git and across uncommitted edits. That was
the dashboard's `d`/`D` on a file row; when the dashboard stopped drawing file
rows the diff moved to attachments. Use Embark `=` in the attachment search,
including `@ended` (`rsr/agent-attachments-submission-diff`). It acts on a stored inbox row of kind
`file` and refuses anything else. Without a prefix it diffs the newest two
versions of the item, histories merged (`--submitted-versions`, oldest first,
each history ordered by when it was last saved); `C-u` asks for any version of
any history to diff against the newest, or each against the next
(`--diff-versions`), which is what keeps a merged item's other histories
reachable. A row with no snapshot saves the file as it is as the first
version and shows nothing. The row is marked read only once a diff is shown;
a single version or a cache that lost a file is an error and leaves it
unread.

**The current workspace is shown in the mode line.** Setup loads the id
from SQLite and installs one mode-line entry; redisplay reads a cached name.
`rsr/agent-workspace-switch` switches by name or creates a fresh workspace
and shell; called interactively (`C-c s s`, `C-b s`), it opens `rsr/agent-search`
at `all › @workspace `. `rsr/agent-workspace-from-repo` resolves a linked worktree to its
main checkout and reuses a live workspace with that home.

**Placement is decided before showing a new terminal.** User keys use the
member or folder at point, else current. A worker takes its parent's workspace
and folder; a launcher without a parent uses its opener, then current. A
background start does not change the selected window. A terminal discovered
by a hook joins current, or the first workspace named after its directory.
Selecting another workspace's terminal lands there without restoring its
layout. Selecting a file never lands. Keel's group label comes from the
terminal's workspace, not its current checkout, and follows a rename.
A placement bound for an opening (`--landing-override`, `--resume-key`,
`--replace-key`) belongs to the terminal being opened alone:
`--register-terminal` reads it only when its caller says it just opened the
buffer (`OPENING`: the native register, `--create-terminal`, `keel-open`).
Opening waits for the owner, and the hook and sync events of other terminals
that run meanwhile would otherwise take it.

**Removing a terminal is different from detaching a pane.** Only a confirmed
end removes membership. Exited or lost terminals remain rows until removed;
`C-x k` with `n` just detaches. The model passes the removed member's things
up to its folder or workspace and keeps unread inbox items unread. The last
row ends the workspace; its folders, items and heading note remain in history
(clearing a name's history deletes them, with the workspace's manual-order
places: workspace ids are reused, so a later workspace must not inherit them), and Emacs
returns to the most recently used live workspace. Moving a terminal instead
carries its items and can end an empty source without passing anything up.
A merge onto a session that already has a row (a known agent resumed in a
fresh shell) drops the shell's row and ends its workspace if that was the last
row. An error ending a member never aborts a kill or turns a confirmed end
into a detach.
Native terminals die with Emacs without running their kill hook, so at
startup `--prune-orphans` ends the rows nothing can show: a terminal id of an
Emacs no longer running, a `keel:` key with no keel record, an agent id with
no keel record, no live buffer and no other running Emacs holding it open. Its
things pass up like any end; keel's records are reconciled as lost rows
instead.

**A workspace screen includes the whole selected frame.** The workspace
model tracks the current and previous window states and saves the current
one after a short delay, on a package jump, and at shutdown. A workspace
switch restores panes by keel owner id, reopens existing files by path, and
skips missing buffers. At startup, restore the current workspace once after
keel reattachment and spool replay. If the owner hasn't started, defer both
replay and restoration until the first successful sync; don't save the
interim frame over the stored screen. Waiting has an end: an error in keel's
startup restores at once, and `rsr/agent-workspace-startup-timeout` (30 s)
gives up, with a warning and no restore. A restore that fails keeps the stored
screen: the frame as it stands is saved only once it changes. A save skipped
during a restore is tried again. The hooks run from redisplay report a
database error instead of signalling, since a hook that signals is removed.
Loading the package into an Emacs that has already started seeds tracking and
restores nothing: the windows are the user's. Jumping to a terminal through `C-c s` shows just that
terminal; dashboard `RET` still brings its keel split set.

**A member is keyed by the most durable identity a terminal has.** The
agent's session id (or the one it is resuming); else `keel:` and the keel
owner's id, which outlives an Emacs restart where the dashboard id does not;
else the terminal id (`--member-keys`, `rsr/agent-workspace--session-key`).
A plain shell's folder used to live only in a buffer-local; it is a member
row now, so it survives a restart. When a key becomes more durable (the agent
reports its id, keel reattaches a pane, `R` restarts a lost row),
`rsr/agent-sessions--rekey-session` moves the member row and its attachments.
A new agent in a terminal whose agent ended (a `/clear`, `claude` again) takes
over the old agent's row the same way, so it stays in its workspace and folder.
A restarted shell has a new owner too, so `--take-lost-place` also moves its
note and workflow state from the old owner's key (or, older, its terminal
id) to the new owner's.

**The dashboard tree is workspaces, folders, rows.** `--build-tree` groups live and lost entries by their member's workspace id (`--workspace-assignments` loaded by `--load-folders`; rendering never writes a member), ordered manually or by workspace recency (`used_seq`). Workspace headings carry `● ` when current, ` [view]` when in the working view, the rows that want the user counted by kind (` !1 ?1 ⚷1 ✓1 ✖1`, `rsr/agent-sessions--status-counts`: each under its glyph, a hooks' `needs-attention` of no kind under `!`), and ` ✉N` for unread inbox rows across the workspace, its folders, and its members, so a folded workspace still says whether something is stuck or just finished. The dashboard's mode name carries the same counts over the rows the buffer drew, with `●N` for working ones (`rsr/agent-sessions--mode-line-counts`, set by each render; in `mode-name`, as `emacs-lisp-mode` puts its binding there, because some mode lines, the owner's doom-modeline layout among them, show the name and not `mode-line-process`). Folder headings carry ` ✉N` for the folder's own unread items (the ones an agent's closing passes up) and its members', so `y` has a visible target. Workspace summaries and folder unread counts read membership from the same loaded member maps (`--workspace-members-cached` over `--workspace-assignments` and `--folder-assignments`, grouped once per redraw as `--members-by-workspace`), so one redraw reads membership from one place with zero `members` queries. A warm redraw runs only four fixed queries — `PRAGMA data_version` (which SQLite bumps when another connection commits, dropping stale load-once caches via `--sync-db-caches`), `rsr/agent-workspace--live`, `rsr/agent-workspace--working-view` (bound once per refresh as `rsr/agent-sessions--working-view-ids`), and `rsr/agent-attachments--unread-table` (bound as `rsr/agent-sessions--unread-table`) — never per-row or per-group queries; a load-once cache dropped by a write or a `data_version` bump reloads on the next redraw. Empty folders are shown dimmed; session rows carry ` ✉N` for unread inbox items and no file/link subsections. A live terminal whose member row is missing from every live workspace is not drawn as a row; the full dashboard ends with a `no workspace: TITLE` line for each so the miss is visible (rendering still writes nothing), and `k` on that line ends the terminal (asking, as on a row) or forgets a not-running one.

**The working view shares the mode.** `rsr/agent-sessions-working-view` (`C-u C-c s v`) opens `*agent-sessions: working*` through `rsr/agent-sessions--open-buffer` with buffer-local `rsr/agent-sessions--view-filter` set to `'working`; `V` (`rsr/agent-sessions-toggle-dashboard-view`) toggles the sidebar between `*Agent Sessions*` and `*agent-sessions: working*` through `--open-buffer`, preserving `magit-section-ident` point when present. `--open-buffer` writes the view it opens to `meta` (`dashboard_view`), a choice the user made and so persisted, and `C-c s d` (`rsr/agent-sessions-open-last-view`) opens that view: the sidebar comes back as it was left, across restarts. `C-c s v` opens `all › @view ` in workspace search instead. `rsr/agent-sessions--refresh` filters `--build-tree`'s workspace nodes via `--visible-nodes` against `rsr/agent-workspace--working-view` and inserts `"No workspace in the working view; W on a workspace adds it\n"` when none match (and "No active sessions." when no live workspace exists at all). `M-n`/`M-p` on a workspace heading there swap only among the workspaces the buffer draws (`--group-at-point` filters its key list by the working view; `--merge-order` keeps the hidden ones' slots), so a move is always visible. `rsr/agent-sessions--refresh-if-visible` refreshes whichever of `*Agent Sessions*` and `*agent-sessions: working*` a window shows and marks the other dirty (see "A dashboard no window shows is not drawn"). The on-screen mark (`--mark-on-screen-soon`/`-now`) and the point `+` leaves on the new row (`--goto-terminal-row`) cover both buffers (`rsr/agent-sessions--dashboard-buffers`); the keel pane order follows the full dashboard's order from data (`--display-order`), not its text. A command that changes what both show (titles, state, notes, order, folders) ends in `rsr/agent-sessions--refresh-all`: this buffer, then the other one if shown, else dirty.

**Alerts are gated by the working view, mail is not.** The attention path asks
`rsr/agent-workspace--alerts-p` about the workspace of the agent whose status
changed: outside the working view it draws no message, sound or desktop
notification, only the attention flag the full dashboard shows. Agent mail
delivery never asks. The changeover puts every converted workspace into the
view so no agent goes quiet at once.

**The old functions are adapters until their callers move.**
`--session-files`, `--share-file`,
`--session-folder-paths` (the restore picker's detail line still reads it), `--set-visited`, `--shared-files-table`
and `--folder-for-session` keep their signatures and return shapes
over the new store. `--share-link`, `--detach-file`, `--detach-link`, `--set-link-visited`, `--shared-links-table`, `--session-links`, `--file-at-point` and `--link-at-point` are gone, with the dashboard's file and link row branches (nothing draws those rows): the CLI's `rsr/agent-sessions-share-*`
entry points go through `rsr/agent-sessions-share-attach` (and
`--attach-to`, which writes the row); `--share-file` stays as the step of that
function that saves a sent file's versions. Historical records without a terminal
can still reach the repository adapter (`rsr/agent-workspace--ensure-member`,
`--for-home`); starting a live terminal uses the placement rules above.
The caches the dashboard draws from are updated or dropped on every local write
(`rsr/agent-attachments--changed`, `--folders-invalidate`, and member
write-throughs) and dropped when `PRAGMA data_version` changes after another
Emacs commits, so the render path runs no per-row or per-group queries (a warm
redraw runs only the four fixed per-redraw reads: `PRAGMA data_version`, live
workspaces, the working view, and grouped unread counts; a dropped load-once
cache reloads on the next redraw).

**The changeover from schema 3 runs once, on the user's live file, so it is
careful.** It runs only after a copy, taken with `VACUUM INTO` on the open
handle (which sees what is still in the WAL), reads back as the old version
with a clean integrity check: `<db>.v3-<time>.bak`, never reused. SQLite will
not `VACUUM` inside a transaction, so the copy comes first; without one,
nothing runs and a warning says why. The change itself adds no transaction:
it is part of the one the schema runs in, and it uses only that handle, so
an error anywhere leaves the file as it was (with a warning). Either failure
fails closed: the handle is closed, not kept (code expecting schema 4 would
write the old file, and the reap would close its open sessions as crashed),
and `--db` signals why (`rsr/agent-sessions--db-failed`) without trying
again, since once per hook would be a backup per hook; a reload or a restart
tries again. A reload that fails closes the handle the old code held. WAL is
switched on only once the file is up to date: that rewrites the header, and a
refused file stays byte for byte as it was. The
change takes every schema-3 release: the first had no `registered_folders`,
and keel's record had no `ended` before it gained one (keel's own
`rsr/agent-keel--db-columns` adds it, on the changeover's handle); a shape
no release wrote stops it. It never reaches another host: a remote code
link, repository or terminal directory is kept as written, not resolved or
read for a checkout (that would connect, or ask, inside the transaction); a
remote code link stays a `file`. Before the old
tables go, every one of their rows is checked against where it went, and
every saved-version history a sent file had must be reachable from an
attachment; one unaccounted for undoes the lot. What becomes what:

- Each terminal the dashboard showed (a keel terminal not ended, stopped or
  not; an open session of an Emacs still running) is a member, in its
  folder's workspace when it had a folder, else its repository's. A
  directory is not a repository: outside git, `--log-open` records a keel
  pane's own directory as its `repo` and any session's as its `worktree`.
  So a live terminal with no repository is in a workspace of its keel
  group, without a home, one per group as the dashboard showed them (and
  what its directory owned goes there); a closed one's things pass up to
  `(unsorted)`. An agent that quit left a shell (`rsr/agent-keel--log-kind`),
  which is the member; the agent's things pass up. A
  workspace with a member is live; every other repository is an ended
  workspace, its folders and things the history of its name — a workspace
  lives while it has an agent or terminal, so one with only folders would
  have nothing that could ever end it.
- Folders keep their ids. Links, registrations and sent files keep their
  owner; a session that is not a member passes its things up, as a closed
  agent's are: to its folder, else its repository's workspace, else an ended
  `(unsorted)`, labelled "from TITLE". Two spellings of one target on one
  owner merge, keeping the newest label.
- Two homes with one name: the one used last keeps it, live or not (R2:
  history goes by name, so liveness must not decide it); the other is
  "NAME (PARENT)", and a message lists every rename. A workspace without a
  home never takes a home's name: it is "NAME (FOLDER)", FOLDER the one its
  terminal ran in, or "NAME (no home)". The live
  workspace used last is current, and every live one is in the working view,
  so no alert goes quiet until the user takes one out.

**The kinds are a registry, and the classifier is the only recogniser.**
`rsr/agent-attachments-kinds` lists the kinds in picker group order, with their
letters, labels, icons and five dispatch functions: `:at-point`, `:pick`,
`:open`, `:missing-p` and `:preview` (defaulting to
`rsr/agent-attachments--preview-target`; `agent` and `terminal` override it
with `--preview-agent` and `--preview-terminal` so they only show an existing
live pane and never start one). `--classify` takes any link, bracketed or not, and returns
`(:kind :target :label)`: the first kind in `--classification-order` that
accepts the normalised link wins, and the target is the canonical spelling
(true name, directories with a slash, a search part kept only for a heading),
so two spellings of one thing are one attachment. `--thing-at-point` captures
the cursor and hands it to the classifier: on a dashboard row the agent or
shell, on a workspace heading the home codebase, on a folder heading nothing, in
a terminal that session, anywhere else `org-store-link`. The Plans and Notes
folders are read from the config on each call (`PLANS_DIR`, `NOTES_DIR`), so one
rule decides plan, agenda and note whichever buffer the link came from. A TODO
heading is `agenda`, a plain heading `note`; a path in `Areas/<Area>/` is `agenda`
unless it is the Area's hub file; an `orgit:` link at a checkout's root is that
root, any other `orgit` link a `file`. A `::42` line search is dropped so two
links into one file are one thing.

**A shell is `agent-terminal:KEY`, KEY its durable member key.** For a keel
terminal that is `keel:<owner-id>` (it outlives a restart, where the dashboard
id does not), otherwise the terminal id.  `org-store-link` in a terminal or on
a row stores it for a shell and `agent-session:` for an agent;
`rsr/agent-sessions--register-org-links` registers both types, and following
either shows the one terminal (`--show-terminal` with SINGLE, so no split set
comes with it).

**Opening is stamped after it succeeds.** `--open` saves the screen
(`--before-jump`), calls the kind's opener, and only then sets `visited_at` (and
`read_at` for an unread inbox row), so a `C-g` in the opener, or a target found
missing, marks nothing. A missing target says so and opens nothing. A link opens
through `rsr/agent-sessions--open-url`, the same function the dashboard's
`RET` on an issue or pr attachment uses: a Linear issue to its Org heading, else the app, else the
browser.

**A picker per kind, all through one reader.** `rsr/agent-attachments--read-new-item
KIND OWNER` runs the kind's `:pick` and returns `(:kind :target :label)`, or nil
on `C-g` or an empty answer, writing nothing. List-based kind prompts use
`--read` to supply groups (a workspace's agents under its name, a plan's tasks
apart from "[a file…]") and a default to the shared picker. The picker names the kind the user asked for and the classifier
supplies the canonical target, so a file picked with `P` outside the Plans
folder is still a `plan`, while the same file captured at point would be a
`file`; the URL pickers refuse a URL their kind does not recognise. A codebase
is always offered as its main checkout (a worktree maps to it, a directory
outside git is dropped), from Projectile, Magit's repository scan, the
dashboard, every attached codebase or worktree and every live workspace's
home. Worktrees come from the owner's workspace home: `MAIN/.git/worktrees/*/gitdir`
read as files, so listing runs no process; with no home the codebase is asked
first. An agent or shell is never offered to itself, and a terminal that is not
running is not offered; `both` (the `A` key) lists agents and shells together.

**The level is what is under the cursor, else the current workspace.**
`rsr/agent-attachments--level` gives an owner `(KIND . KEY)` with a string key:
in a terminal that is a member, that session; on a dashboard or working-view
line the row, folder or workspace (a workspace heading never changes the
current workspace); anywhere else the current workspace, and nil with no
workspace alive. Owners are always conses of a symbol
and a string, the store takes integer ids (`--owner`, `--owner-id` convert).
`--below` is OWNER, then a workspace's folders and members or a folder's
members; `--up` is the inverse. `--read-owner` asks workspace, then folder or
"[the workspace]", then agent or "[the folder]", skipping a step with nothing to
choose, with the default's workspace and folder preselected.

**A level gives rows nobody attached.** `--derived` computes them: for a
workspace with a home, its codebase and a worktree row per linked worktree
(`.git/worktrees/*/gitdir`), and for a session in a linked worktree that
worktree. A workspace and a folder also give their members: an `agent` row per
agent and a `terminal` row per shell the dashboard knows (a workspace's own are
those in no folder, so a member is on one level), so `C-c s a` and `C-c s t`
reach what the level holds, which is what "a workspace holds agents, terminals
and folders" and "jump to any of it" ask for. All are `:id` nil and `:derived`
t, never stored, so a restart cannot lose them (a member row is `:member` t and
reads "(member)", the repository's "(repository)"); a member nothing can open
(no terminal, no directory to resume in) gives none. `--collect` is the stored
rows plus the derived ones, a derived row dropped when a stored attachment is
the same thing: the same kind and `--identity` (the target, an agent by type and
session id), so the home attached as a `file` does not hide its codebase.
Every list and find goes through it; `k`, `l`, `K` and `m` on a derived row
refuse, and opening one stamps nothing; a member row opens as an attachment of
its agent or shell does, showing just that terminal.

**Workspace search uses standard completion.** `rsr/agent-search` puts the
level path, `@` filters, then search text on one line. For example,
`W › F › @plan report` matches `report` against plans in that folder and below,
including hidden target and owner text. Multiple kinds match any of those kinds;
`@inbox`, `@unread`, and `@here` specialize or restrict them, and `@workspace`
(`@s`) and `@project` (`@j`) are offered at `all ›` (ignored in attachment matching below the root).
At `all ›` with `@workspace` (`C-c s s`, `C-b s`), the rows are the live
workspaces under `Live workspaces`, showing home, member count, current (`●`),
working view (`[view]`), attention by kind (`!1 ?1 ✓1`…), and unread (`✉N`) markers, ordered
unread-first, then most recently used, with the current workspace last. Root
workspace candidates and summaries are populated lazily on first use in
`@workspace` mode so plain `all ›` searches do not compute them. When typed
search text in `@workspace` mode is non-empty, does not start with `@`, and is
not an exact live workspace name, an explicit `Create workspace “TEXT”` row
appears under `New` (first when no visible workspace name matches, ignoring
hidden home text; last when some visible name matches). The user's
styles get fuzzy matching in this prompt when `rsr/agent-attachments-fuzzy` is on,
and `vertico-sort-override-function` preserves the `Create workspace` placement
when `flex` adjusts metadata sorting.

`@view` (`@v`, `C-c s v`) restricts search to the working view's agents and
terminals, including not-running rows. The search builds its view index once
on entering `@view` or offering filter chips, reusing its live-entries snapshot
and `--working-view-entries` (the dashboard's workspace/folder/member ordering).
Rows carry hidden workspace, folder and provider text and share the dashboard's
icons, faces, status glyphs and unread markers; the glyph says what a row
wants, so no attention marker repeats it, except on a row without a report,
whose `needs-attention` (or `u` mark) draws the running row's `●` and keeps
its ` !` (`rsr/agent-sessions--attention-mark`), as in the kill picker. The row itself isn't
an attachment and doesn't participate in attachment actions. `@agent` and
`@terminal` narrow by kind; `TAB` or `/` on a typed workspace or folder name
settles that level while keeping `@view`. `RET` on a live row calls
`--show-terminal` with `SINGLE`, not a workspace switch with screen restore.
`@ended` and `@view` are not combined: when `@ended` is settled, history
takes precedence and the working-view rows are hidden, in rows, lookup, counts
and chip projections alike. `@ended` typed where it is not offered (`all ›`, or
below a workspace) still parses and shows nothing, so the hint line says it
searches a workspace breadcrumb.

`TAB` completes a level or filter, and `TAB` or `/` enters a child level (type
`/` after a uniquely matching level name, except in `@workspace` mode where `/`
enters only on an empty field or an exact case-insensitive name match so names
with `/` can be typed; entering a workspace drops `@workspace`).
`DEL` just after a level or filter
removes it (from `all › @workspace `, `DEL` returns to the full `all › ` search);
`M-DEL` removes the preceding piece or search word. `C-c ^` goes
up, past the workspace to `all ›`; `C-c .` toggles `@here`; `C-c k` opens a
transient keymap (`rsr/agent-search--kind-key`) showing all filter letters,
even with the footer hidden. It drops labels if they do not fit in two lines,
marks active chips, includes `s` and `j` only at `all ›` and `h` only at a workspace
breadcrumb, and `C-g` cancels without
leaving the minibuffer. The next letter toggles that filter; `C-c DEL` clears
settled filters but leaves an unfinished `@` word. `C-c ?` toggles key hints
for the search session (also across `C-c f` and return). Setting
`rsr/agent-search-key-hints` to `nil` starts each session hidden, but `C-c ?`
can still show the footer. `C-c +` attaches at the settled
level even with no matching rows. `RET` enters a folder, switches to a
workspace, creates a workspace only when `Create workspace “TEXT”` is selected
(empty input picks the first workspace, usually the previous one; nothing else
creates from the search box, and `@`-prefixed names cannot be typed because `@`
begins chip input, though moving selects them), jumps to an agent or
shell, or opens the selected attachment.

For the search and file prompts, `vertico--arrange-candidates` reserves space
for the footer in Vertico-buffer's display window or the active Posframe
sizing function's bounds. `vertico--display-candidates` appends the footer to
`vertico--candidates-ov` without putting it in `vertico--candidates`, completion
matching, or Embark targets. Other prompts keep their usual display; unloading
`agent-search` detaches both pieces of advice. The footer is truncated with `…`
to the popup width. Its renderer reads cached row capabilities from affixation
instead of querying SQLite or touching the disk, and offers `C-.` only when
bound to `embark-act`. Typing an unfinished `@` word narrows the choices; `TAB`
sets the selected chip and `DEL` only cancels a bare `@`. Chip annotations show
the short letter, meaning, and how many search rows adding it
would keep (with `0` dimmed). `rsr/agent-search--filter-counts` projects these
from the snapshot, caching by scope and set of already settled chips.

**Finding inside a folder is a separate prompt, not an attachment visit.**
`C-c f` on a directory attachment (codebase, worktree, plan or file) reads
relative paths in `agent-attachment-file`. The key runs one Git file listing
in a checkout, including untracked, non-ignored files; if Git fails or finds
nothing it walks the folder breadth-first, skipping metadata, dependency
directories and directory symlinks. Both lists cap candidates at 20,000 and
show `(first 20000)` in the file prompt when exceeded. This is outside the file
memo and never runs from completion. The footer omits `C-c f` for missing or
known-empty folders; if the explicit listing finds no files, the file prompt
says so and offers no file to visit.
The search reader unwinds its preview before the file prompt starts; `C-g`
or `DEL` on empty input recreates the search from the same snapshot, line,
point and selected row. Consult previews the path temporarily, and Embark
receives it as an absolute file target. Opening a child does not stamp the
folder's `visited_at` or `read_at`.

Child levels are under Go to, then Inbox and the kinds in registry order. Each
attachment group sorts by unread, then most recently opened. Search rows keep
the same title when it repeats; if the hidden search text also matches, an
invisible suffix keeps the rows distinct even after completion strips text
properties. Editable breadcrumbs still disambiguate like-named levels. Search
keeps the `agent-attachment` completion category; Embark actions receive the
row via a candidate property, not by parsing a label. `k`, `m`, and `l` are Embark
multi-target actions; all editing is validated and written in a single SQLite
transaction with one refresh. Remove confirms
once; move and relabel only ask for their shared destination or label (apart
from Embark's own optional confirmation). Derived rows are skipped in a batch.

**One completion layer.** `rsr/agent-sessions--pick` provides the same
category, grouping, affixation and identity sorting to Consult and stock
`completing-read`. The layer disambiguates `(label . value)` pairs once and
uses the same index for group titles, affixes, preview, final selection and
Embark. In workspace search, `@project` (`@j`) at `all ›` adds a separate
Projects group, from Magit's configured local repository scan and Projectile's
already-known projects. The list is cached for the prompt, does not run git
or load Projectile, and omits checkouts of a repository already open as a
workspace, including linked worktrees. `@workspace @project` keeps both kinds
and still offers the Create workspace row. Like `@workspace`, `@project` is
offered only at `all ›` and is ignored once `@view` or `@ended` is settled
(`@workspace` too under `@view`). Project rows rank by name: a name containing the
typed text first, then a fuzzy name match, then a match on the path only; a
query with `/` keeps the path order.
The live kill picker uses `agent-live-session` and keeps its own formatting
and height. Workspace rows share marker formatting with the dashboard;
`rsr/agent-workspace--ordered` puts unread workspaces first (preserving
`used_seq` order) and the current workspace last. Workspace search (including
`@ended` history and `@view`) can opt into Vertico-posframe. `agent-attachment-choice`
is separate for the ordinary minibuffer prompts to choose what or where to
attach. The repo does not manage the popup.

**Previews are not visits.** `rsr/agent-sessions--pick` takes one optional
`:preview (MODE . FN)` argument, where `MODE` is `auto` (Consult's default
preview key, used by the file prompt) or `on-demand` (`M-.`, used by
the live kill picker). `FN` displays
the looked-up value using `rsr/agent-sessions--preview-file` for temporary file
buffers. Workspace search uses the same preview state with a per-candidate
`:preview-key` predicate: attachment rows preview on move (`auto`), while
workspace and `@view` rows preview only on demand (`M-.`) and project rows do
not preview.
`rsr/agent-sessions-picker-preview` (boolean, default `t`) toggles preview
globally; when `nil` or when Consult is not loaded, there is no preview.
Consult state shows existing panes or temporary local file buffers, and
workspace preview reads its saved state at most once per prompt without calling
switch, arrival, or save code. While a preview is on screen,
`rsr/agent-sessions--previewing-p` (owned by `agent-sessions-picker.el` around
`rsr/agent-sessions--previewing`) inhibits layout tracking, keel layout saves,
and `rsr/agent-session--clear-attention-on-focus` (along with binding
`buffer-list-update-hook` to `nil` around preview display and restore), and the
state restores the original frame configuration before the real selection or on
abort. While a preview is displayed, `rsr/agent-keel--resize` also ignores the
preview geometry so it cannot send a PTY resize to a live agent.

**History is a filter at a workspace breadcrumb.** `C-c s h` starts at the
current workspace with `@ended` (`@h`). It replaces the live rows with stored
attachments of ended workspaces of that name; the newest ended workspace breaks
unread and visit-time ties. The history snapshot is loaded once per name in the
prompt, on entry to `@ended` or when projecting its chip count. It retains
former owner and end date and combines with kind filters (`@ended @p` means
historical plans). The completion category remains `agent-attachment`; only
Embark's target type changes to `agent-attachment-history`, so live edit
actions are not offered. `a` reattaches to the current workspace without
removing the old row, `w` copies, and `=` diffs submitted versions. `C-c D`
leaves the prompt and asks before clearing the breadcrumb name's ended
workspaces, folders and rows. `emacs-share history` is still backed by
`rsr/agent-attachments--history-lines`, a tab-separated text view that also
includes empty historical folders.

## Editing

**A schema addition needs the load-time re-migration to be reachable.**
`--db` runs the schema only when it *opens* the file and then caches the handle
for the life of the Emacs, so adding a table left every running Emacs querying
one its connection had never created — a flood of `no such table`, not a clean
failure. The top-level `when (sqlitep …)` form after `--db` re-runs the
statements against an already-open handle; every statement is `IF NOT EXISTS`,
so it is free, and it makes a reload behave like a restart. Keep it in step
with the schema list. Note what it does *not* do: it cannot alter an existing
table, so a change that is not a pure addition needs a real migration keyed on
`meta.schema_version`. Shared links moved from one row per kind to one row per
URL in version 2; folders moved to repos in 3; version 4 is the changeover to
workspaces ("Workspaces and attachments in the store"); it also moves what
is keyed by repository to the workspace's key: a `repo` note becomes the
`workspace` note of that id (two keys of one workspace merge, text joined by a
blank line), and the order scopes (`repos`, `folders`, `folder-sessions`,
`sessions`) go by workspace id and the folder's new id. `--db-migrate`
handles existing databases, including reloads into a running Emacs: the open
path and the reload both go through `rsr/agent-sessions--db-install`, one
transaction, so a reload into an Emacs on an older schema changes over
exactly as a restart would.

**Tests never open the user's database.** `emacs -Q --batch` keeps
`~/.emacs.d` as `user-emacs-directory`, so a test that opened the database
without binding `rsr/agent-sessions-db-file` reached the live file — and once
reached it was migrated to schema 4 by a half-finished change. Every test
Emacs (`tests/run.sh`, `tests/shell/*.sh`) first evals `TEST_EMACS_ISOLATE`
from `tests/emacs.sh`: a temporary `user-emacs-directory`, the database file
inside it set before the package loads, and `sqlite-open` refusing the live
file; `run.sh` fails when a test even tried. The live file is the one of the
user running the tests, worked out once from the HOME `tests/emacs.sh` is
first read under and exported as `AGENT_SESSIONS_PROTECTED_DB`: a test Emacs
the config checks start under a scratch HOME computed its own directory's
instead, and could open the real one by its path (`tests/shell/test-guard.sh`). Bind the database file in a new
test anyway, and run a single test file with the same first `--eval`.

Reload into the running server after any change (definitions don't hot-swap):
`emacsclient -e '(rsr/agent-sessions-reload)'`, or `(load-file
".../agent-sessions/agent-sessions.el")`, which is the same thing. A `require`
of a feature already provided does nothing, so the entry itself loads again
every module already provided, before its `require`s: keel's
(`rsr/agent-sessions--backend-modules`: spool, keel, its layouts) first, as the
base requires them, then `rsr/agent-sessions--modules` in order. Without that
the modules would stay stale and the schema re-run in `agent-sessions-db.el`
would never reach the open handle; without keel's, a reload kept the old
registrar, and a reattach could not move a member to its new key
(`tests/shell/agent-sessions-hot-reload.sh` loads the release before the
changeover and reloads this one over it). The extensions that use the
dashboard without being required by it (`rsr/agent-sessions--extension-modules`:
`agent-workflow`, `agent-jump`) load again last, when they were loaded. Do not load one
module on its own after changing several: load the entry.

Loading again keeps two things the earlier release set, and each change to
them has to carry itself over. A `defcustom` keeps its value: a value that is
still one of the earlier defaults takes today's (`rsr/agent-sessions-row-parts`
through `rsr/agent-sessions--past-row-parts`; add the old default there when
changing it), and a part a user's own list may name keeps working as an alias
(`rsr/agent-sessions--row-part-children`). A dashboard already open keeps what
its mode set up then, and running the mode again would clear its state, so
the mode's set-up is `rsr/agent-sessions--set-up-dashboard`, run again for
open dashboards at load; anything a dashboard buffer needs goes there, not in
the mode's body. The hot-reload check loads over 16c2422 with a dashboard open
for both. A
`-L modules` batch byte-compile mis-resolves `(require 'magit)` against the
sibling `modules/magit.el` config file, so trust the live load for validation.
