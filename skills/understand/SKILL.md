---
name: understand
description: Explain a concept, paper, system or error at the depth a `~~` marker sets (`~~1` overview, `~~2` mechanism, `~~3` full depth, `~~a` all three; `~~1` when none). Use when the user types such a marker or asks what something is or how it works. For code (a function, file, review comment, bug or fix) use explain-code.
---

# understand

Explain one thing at one depth. The depth is a dial the user sets; your job is
to read that dial correctly and then not exceed it.

## Step 1 - Read the dial

Depth is set by an explicit marker: `~~` followed by a level.

| Marker | Level |
|---|---|
| `~~1` | 1 - what and why |
| `~~2` | 2 - how it works |
| `~~3` | 3 - how to build, extend or debug it |
| `~~a` | all three, in sequence, each under its own heading |
| `~~raw` | no ladder - answer as you normally would |
| no marker | **1** |

The same ladder is a standing rule in your harness's global instructions file
(`~/.claude/CLAUDE.md`, `~/.pi/agent/APPEND_SYSTEM.md`, Codex's `AGENTS.md`, or agy's `GEMINI.md`) and applies to
ordinary replies too. This skill is the expanded reference for the shape of
each level.

Position is irrelevant. `~~3 explain the scheduler` and `explain the scheduler
~~3` are the same request. The marker is a control token, never part of the
subject - strip it before working out what they actually asked about.

**Only `~~` immediately followed by `1`, `2`, `3`, `a` or `raw` is a dial.** Plain
`~~struck through~~` is ordinary text; leave it alone.

**Only a marker sets the depth.** `~~1 give me everything` is level 1: typing
the dial *is* the instruction, and second-guessing it defeats the point of
having one. Words alone - "deep dive", "walk me through", "full detail" - do
not move it: no marker means level 1, and stop. Do not climb because the topic
feels big, because the answer is interesting, or because you happen to have a
lot of context loaded. An unasked-for level 3 is the main failure mode of this
skill.

Never announce the selected level or offer a deeper level. Give a normal,
clean reply shaped to the selected depth.

## Step 2 - Ground it before explaining

Depth is worthless if it is invented. Before writing:

- **In this repo?** Read the actual file, function, config or test. Cite as
  `path/to/file.rs:142`. Never explain local code from the name alone.
- **A paper, library, or API?** Use the real source if it is reachable (the
  installed package, the docs, the vendored code). If it is not, say which
  parts are from memory, and flag anything that may have changed.
- **A concept?** Memory is fine, but mark genuine uncertainty rather than
  smoothing over it.

At level 3 this is not optional: no derivation, no line-level claim, and no
edge case goes in unless you have looked at the thing it describes.

## Step 3 - Write to the level's shape

**Code has its own shape.** When the thing to explain is code - a review
comment, what a function or file does, why something is wrong or failing, how
a fix resolves it - load the `explain-code` skill
(`~/.customize-agents/repo/skills/explain-code/SKILL.md`) and follow it. It
replaces the Level 1 shape below (up to three bold labels, 300-500 words when
all three apply), and Levels 2 and 3 start the same way before adding their depth. The shapes below are for everything else.

### Level 1 - What and why
Target 100-200 words. No subheadings.

- One sentence: what it is, in plain language.
- Two or three: the problem it exists to solve, and the single core idea that
  makes it work.
- Where it sits - what it replaces, what it talks to, when you'd reach for it.
- At most 3 key terms, each defined in a half-line.

No code blocks unless the thing *is* a one-liner. No history, no taxonomy of
variants, no caveats. Someone should finish this in under a minute knowing
what the thing is and whether they care.

### Level 2 - How it works
Target 400-800 words. Subheadings allowed.

- Two-line recap of level 1, then move on - don't re-explain it.
- The mechanism: the main parts and how control or data moves between them.
- One worked example, concrete and small - real values, real call, real input
  and output. This is the centerpiece, not a garnish.
- The key design decisions and what each one trades away.
- Two or three things people get wrong about it, and the correction.

A short code block or a plain-text diagram is welcome here if it carries
something prose can't.

### Level 3 - How to build, extend or debug it
No length target - as long as the content demands, no longer.

- Three-line recap, then straight into depth.
- The full mechanism: every significant step, in order, with the reasoning or
  derivation behind each. Line-level for code (`file.py:88`), equation-level
  for math.
- Edge cases, failure modes, and what each one looks like from the outside -
  the error you'd actually see.
- Performance and cost: complexity, the hot path, what dominates at scale.
- Invariants and assumptions - including the ones that are implicit and would
  bite someone who broke them.
- Interactions: what else in the system this touches, and what breaks together.
- Where the real knowledge lives: the files, the spec sections, the tests that
  encode the behavior.
- What's genuinely unsettled or version-dependent.

The bar: after level 3 the user could reimplement it, or debug it at 3am.

## Rules that hold at every level

- **One thing.** If the ask covers several, name the split in one line and
  explain the one they most likely meant; offer the others by name.
- **Levels replace, they don't stack.** Level 3 is not level 1 plus appendices.
  Recap in two or three lines and spend the rest on new ground. (Code is the
  exception: `explain-code` keeps its plain start at every level.)
- **Match their vocabulary.** If they used domain terms, assume they know them.
  If they asked plainly, define as you go. Never explain a term they just used
  correctly themselves.
- **No padding.** No "great question", no restating the question, no closing
  summary of what you just said.
- **Say what you don't know.** "I'd have to read X to be sure" beats a fluent
  guess, hardest at level 3 where confident wrongness is most expensive.

## If the level doesn't fit the ask

Answer at the level asked without announcing the level or suggesting a deeper
one. The user sets the dial; do not override it.
