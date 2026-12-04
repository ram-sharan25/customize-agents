# Durable artifacts

The package format and every document's sections live in one place now
(`<plans>` is the plans directory: `PLANS_DIR` in `~/.customize-agents/config`, which `~/.customize-agents/repo/scripts/ca-config PLANS_DIR` prints):

- the Plans workspace rules: `<plans>/AGENTS.md`;
- the templates: `<plans>/templates/` (`requirements.org`, `decisions.org`, `plan.org`);
- what each stage writes into them: that stage's skill, and the shared rules in
  `~/.customize-agents/repo/instructions/shared/workflow-conventions.md`.

`issue-workflow` keeps no copy of them.
