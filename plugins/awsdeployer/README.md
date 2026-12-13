# awsdeployer (Claude Code plugin)

One skill, `awsdeployer`, for repos that deploy to AWS with the
[r3-awsdeployer](../../README.md) reusable workflows. It tells Claude:
- which workflow fits the repo;
- the folder layout and config files each workflow expects;
- how to write the caller workflow;
- the template rules the deployer role enforces;
- how to read failed runs.

It also includes:
- starter files: a Python or Go Lambda repo, and every example caller workflow;
- `scripts/check-repo.py`, an offline checker for that layout.

Install and usage: see [Claude Code skill](../../README.md#claude-code-skill) in the main README.

```
skills/awsdeployer/
  SKILL.md                 main instructions (loaded when the skill triggers)
  references/              build-deploy.md, stack-workflows.md, template-rules.md, troubleshooting.md
  assets/python-lambda/    starter: template/, config/, src/handler.py
  assets/go-lambda/        starter: template/, config/, src/handler.go
  assets/workflows/        copies of examples/caller-workflows/*.yml
  scripts/check-repo.py    offline layout checker (python3 only)
```

`assets/` mirrors `examples/repos/` and `examples/caller-workflows/`. The self-test fails if they drift apart.
