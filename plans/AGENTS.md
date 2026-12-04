# Plans Workspace Instructions

## Scope

These instructions apply whenever working in this plans directory (`PLANS_DIR` in `~/.customize-agents/config`, called `<plans>` below) or any directory beneath it.

## Required Project Structure is the one 

Every planning effort must have its own descriptively named, kebab-case directory:

```text
<project-name>/
├── requirements.org
├── decisions.org
├── plan.org
└── artifacts/          # Optional
```

This is the `issue-workflow` package format, and every planning workflow uses it.

Do not place project-specific planning documents directly in `<plans>/`.
Do not combine unrelated planning efforts in one project directory.

## Document Format

Use Emacs Org mode (`.org`) for requirements, plans, and other planning documents. Do not create Markdown planning documents unless an external tool explicitly requires Markdown. `AGENTS.md` is an exception because agent harnesses require that filename.

Use the files in `templates/` when creating a new planning project; `<plans>` in their headers stands for this directory's absolute path. Keep every template header keyword, except: omit `#+issue:` when there is no issue, omit `#+baseline:` when there is no implementation repository, and add `#+pr:` below `#+issue:` only once the user shares a PR URL.

Every file carries one `#+status:` value:

- `DRAFT` — being written or revised.
- `READY-FOR-REVIEW` — complete enough for agent or human review; a material change returns it to `DRAFT`.
- `FINAL` — explicitly finalized or approved by the user.
- `RECONCILED` — updated after implementation to describe the as-built result.

`decisions.org` follows the status of `requirements.org` until a plan exists, then the status of `plan.org`.

## Document Responsibilities

- `requirements.org` defines the problem, goals, scope, constraints, acceptance criteria, and unresolved questions. It describes what is needed and why. Its `* Decisions` section only points to `decisions.org`.
- `decisions.org` is the protected ledger of decisions explicitly made or confirmed by the user. Agents must consult the user before changing, weakening, or working around an entry. Non-decision review corrections go under `* Review record`; replaced decisions move to `* Superseded decisions`.
- `plan.org` defines the proposed approach, phases, tasks, dependencies, risks, validation, and progress. It describes how the requirements will be satisfied. Agent judgments made during implementation go in its `* Implementation decisions` section, never in `decisions.org`.
- `artifacts/` contains supporting research, captured output, logs, generated files, and other project-specific evidence.

## Workflow

1. Identify an existing project directory or agree on a new project name before creating documents.
2. Create the project directory and initialize `requirements.org`, `decisions.org`, and `plan.org` from the templates before writing project-specific content.
3. Keep `requirements.org` in `DRAFT` status until the user reviews and explicitly finalizes it.
4. Do not treat `DRAFT` requirements as authorization to proceed unless the user explicitly says to move ahead with the draft.
5. Ask the user about material ambiguities instead of silently inventing requirements.
6. Create or update `requirements.org` before finalizing `plan.org`.
7. Keep `plan.org` consistent with `requirements.org`; update requirements first when scope changes.
8. Clearly mark assumptions, unresolved questions, and deferred decisions.
9. Do not begin implementation unless the user explicitly requests it.
10. Keep implementation repositories and source code outside `<plans>/`; retain only planning material and relevant artifacts here.

## Existing Projects

Preserve useful existing content. When touching a legacy project, move it toward this structure without discarding information or performing an unrelated wholesale rewrite.
