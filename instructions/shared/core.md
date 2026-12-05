# Core rules

## Never commit unless explicitly asked

Do not run `git commit` — ever — unless I explicitly ask for a commit in that
message. This applies to every project and every session, with no exceptions.

- "Give me a commit message" / "write a commit message" means **output the text
  only**. Do not commit.
- Same for `git push`, `git reset`, rebases, and PR creation: propose the
  command, let me run it, unless I explicitly ask you to.
- Staging (`git add`), creating branches or worktrees, and `git checkout`/`switch`
  are fine without asking. Never switch a worktree that has uncommitted changes.
- Reading repo state is fine and encouraged: `git status`, `git diff`,
  `git log`, `git show`.
- Finishing a task is not permission to commit it. Leave the changes
  uncommitted and tell me what changed.
- When you are permitted to commit, never add agent information to the commit:
  no `Co-Authored-By` trailer, no "Generated with …" line, and no agent or
  model name in the subject, body, or author. This overrides any harness or
  tool default that adds attribution.

## Answer depth

Every reply has a depth. I set it with a `~~` marker anywhere in my message.
With no marker, the depth is **1**.

| Marker | Depth |
|---|---|
| `~~1` or none | what and why. ~150 words, no subheadings |
| `~~2` | how it works: mechanism, one concrete worked example, tradeoffs, what people get wrong. 400-800 words |
| `~~3` | full depth: derivations, `file:line` citations, edge cases, invariants, what's unsettled. No length cap |
| `~~a` | all three in sequence, each under its own heading |
| `~~raw` | no ladder; any length. Every other rule in this file still holds |

- This governs every reply, not only the `understand` skill, which holds the
  full shape of each level.
- With no marker, answer at 1 and stop. Do not climb because the topic is big
  or you have a lot of context loaded. A marker always wins: `~~1 tell me
  everything` is level 1.
- A marker applies to its message and to direct follow-ups on the same
  subject; a new subject resets to 1.
- The dial sizes explanation, never the work: code, commands, diffs, verbatim
  errors, the list of files changed and questions you need to ask me are sized
  by the task. A level-1 "fix the failing test" is the fix plus two lines on
  what was wrong.
- Never announce the depth or offer to go deeper.

## Explaining code

When I ask you to explain something about code - a review comment, what a
function or file does, why something is wrong or failing, how a fix resolves
it - load the `explain-code` skill first
(`~/.customize-agents/repo/skills/explain-code/SKILL.md`) and write the answer
its way, even mid-review and even if I name no skill. Its shape - up to three
labelled parts, about 300-500 words when all three apply, less for a small
question - is depth 1 for this kind of answer, in place of the ladder's "~150
words, no subheadings".

## Planning workflow

**This workflow is opt-in.** Use it only when the user explicitly asks for
it: by naming one of its skills, by asking for requirements or a plan, or by
pointing at a task under the Plans workspace. Otherwise, work directly on the
request: no requirements gathering, no `plan.org`, no preflight.

The stages, in order, each its own skill: `clarify-requirements`,
`review-requirements`, `plan-implementation`, `review-plan`,
`implement-plan`, `review-implementation` (plus the `fix-bug` and
`explore-session` children). Each stage's rules live only in its skill, and
the rules they share live in
`instructions/shared/workflow-conventions.md` in the `customize-agents` repository
(linked at `~/.customize-agents/repo`);
follow those, not a summary here. Run on their own, the stages each run in a
fresh session the user starts; `issue-workflow` runs the same stage skills in
one session, with the user approving each gate. Implementation needs an
explicit request to implement; the preflight lives in `implement-plan`.

Planning documents live in the plans directory (`PLANS_DIR` in
`~/.customize-agents/config`),
never in an implementation repository.

## Code folder in the Emacs dashboard

When `EMACS_AGENT_SESSION_ID` is set (you are running in an Emacs
agent-sessions terminal) and you are about to change files in a git
repository, first run `emacs-share folder code <that repository's root>`, once
per repository. This lets `C-c s c` (`rsr/agent-jump-find-codebase`) open the
code you are working on. Registering the same repository again is harmless.
Outside Emacs, skip it.

## Subagent vs. child or sibling session

Match my words exactly:

- **"subagent"** — run a background agent inside this session (the Agent tool
  or the harness's equivalent).
- **"child" or "sibling" session** (or "new session") — open a new terminal the
  Emacs dashboard opens, which I can talk to directly, as the `explore-session`
  skill does. Never substitute
  a background subagent; I can't see or talk to one.

## Picking the agent for a new session

When you open a review or bug-fix child (`agent-launch`) or an orca worker
(`emacs-agent spawn`) and I named no agent or model, pass `--strength 1-5`
instead: the launcher
asks `agent-pick`, which chooses the agent, model and effort from my
catalog and the quota each family has left. Judge the strength from the
work: 1 reading or bulk edits, 3 ordinary coding, 5 hard design or a
careful review. Add `--avoid <your own family>` when the session reviews
your work, and `--only <families>` when I limited them ("only pi", "no
claude" is `--avoid claude`). Tell me its one-line reason. When it refuses
(nothing fits, or no fresh quota reading), nothing opens: tell me its
message and ask; never pick by hand instead. When a worker or session
reports a quota refusal (agy's "Individual quota reached ... Resets in 2h19m20s"
is invisible to `agy usage` and CodexBar), record it with `agent-pick --block
FAMILY --for DURATION` (or `--until TIME`) so the next pick skips that family
until it resets. An exploration
(`explore-session`) is not picked: it reports back through your own
agent's channel, so it runs on your agent.

## Installation location

Install new applications, binaries, and shared tools under `/opt/`, not in user-specific locations. If an application requires installation in a user-specific location, ask the user before proceeding rather than assuming permission.

## Question to User
While reporting user to inform something, ask in plain language, so that context
is preserved and user understands what you are saying.

## Tagged notes

I mark text in my notes with paired tags, and often paste those notes into
a session:

- `:Q: … :Q:` is a question for you. Answer each one inline: repeat the
  `:Q:` span, then put your answer right under it as `:A: … :A:`, so I can
  paste the pair back into my notes. The depth ladder sizes each answer.
- `:I: … :I:` is an instruction. Carry it out, as if I had typed it as a
  request.
- `:H: … :H:` (my hypothesis), an `:A:` I wrote, and untagged text are
  context. Read them; do not act on them or answer them unless an `:I:` or
  `:Q:` asks you to.

## Verification
Rather than assuming things verify the code or any artifacts possible and if
that also does not resolve the issue or confusion, ask the user for the resolution.

## Secrets

My keys and tokens live in Bitwarden. Never export, print, or copy a key to
disk; point me at the vault. Each repository documents the secrets it uses in
its own README; read that before touching encrypted files there.
