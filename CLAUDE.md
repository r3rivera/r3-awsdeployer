# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A thin deployer: CloudFormation templates in `templates/` are deployed to AWS from the GitHub Actions UI (`workflow_dispatch` in `.github/workflows/deploy.yml`, and deleted via `delete.yml`). There is no application code, build, or test suite — the "code" is templates, a few bash/Python scripts, and workflows. AWS access is via GitHub OIDC assuming the `github-actions-deployer` role; the repo holds no AWS keys.

## Local checks (mirror `validate.yml`)

```bash
pip install "cfn-lint>=1,<2" pyyaml
bash scripts/check-template-list.sh               # deploy.yml + delete.yml dropdowns match templates/
cfn-lint -- templates/<name>.yaml                 # lint one template
cfn-lint --regions us-east-1 -- templates/<name>.yaml   # what deploy.yml runs
jq -e 'type == "array" and all(.[]; has("ParameterKey") and has("ParameterValue"))' templates/<name>.parameters.json
```

`scripts/cfn-deploy.sh <preview|deploy>` can be run locally with AWS credentials and env vars `TEMPLATE`, `STACK_NAME`, `AWS_REGION`, optional `PARAMS_FILE`. `preview` creates a change set, prints it, then deletes it (and the empty `REVIEW_IN_PROGRESS` stack if it was a CREATE). Without `GITHUB_STEP_SUMMARY` the summary goes to stdout. `scripts/cfn-delete.sh <preview|delete>` works the same way (needs `cfn-lint` importable; `delete` also needs `CONFIRM=$STACK_NAME`, and only touches stacks whose `source-repo` tag equals `${GITHUB_REPOSITORY:-local}`).

## How the pieces fit

- **scripts/resolve-inputs.sh** is shared by deploy.yml and delete.yml; it resolves inputs (stack name defaults to the template file name minus extension; validates stack name and region; refuses the `github-actions-deployer` stack), auto-picks `templates/<base>.parameters.json` if present. **deploy.yml** then runs cfn-lint, assumes the role via OIDC, then calls `scripts/cfn-deploy.sh`. It runs in the `production` GitHub Environment — the role's trust policy only accepts `repo:r3rivera/r3-awsdeployer:environment:production`, so don't rename/remove that. Job timeout is 55 min because role sessions cap at 1 hour. Both workflows share the concurrency group `cfn-<region>-<template>` so a deploy and a delete of the same stack can't overlap.
- **cfn-deploy.sh** always goes through change sets (never `deploy`/`update-stack` directly). It picks CREATE vs UPDATE from current stack status, fails fast on `ROLLBACK_COMPLETE` or `*_IN_PROGRESS`, treats "no changes" as success, always passes `CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND`, and tags stacks `managed-by=github-actions` / `source-repo`. Templates are sent inline via `--template-body`, so each must be ≤ 51,200 bytes.
- **delete.yml / cfn-delete.sh** run all pre-checks before deleting: ownership tags, `deployer-protected`, termination protection, nested stack, imported exports, non-empty S3 buckets that would be deleted. They also list resources that will be left behind, using the *deployed* template's DeletionPolicy (`scripts/deletion-policies.py`, which parses YAML short-form intrinsics with cfn-lint's decoder). The stack is deleted by stack ID, not name.
- **validate.yml** (PRs and pushes to main) runs `check-template-list.sh`, cfn-lint on all templates, and checks parameter-file shape.

## Adding a template

1. Add `templates/<name>.yaml` (optionally `templates/<name>.parameters.json` as `[{"ParameterKey": ..., "ParameterValue": ...}]`).
2. Add `<name>.yaml` to the `template` → `options` list in both `deploy.yml` and `delete.yml`. GitHub choice options are static; validation fails if the list and the folder drift.

## Constraints enforced by the deployer role's permissions boundary

Templates that violate these fail at deploy time with `AccessDenied`, not at lint time:

- IAM roles, policies and instance profiles must use `Path: /workload/`, and every role must set
  `PermissionsBoundary: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/github-actions/github-actions-deployer-boundary`.
- No IAM users, groups, access keys, or identity providers. No `AdministratorAccess`, `IAMFullAccess`, or `job-function/*` managed policies.
- Resources tagged `deployer-protected=true` can't be modified, and that tag can't be added or removed.
- The `github-actions-deployer` stack itself is off limits.

## Template conventions (from `s3-bucket.yaml`)

Stateful resources use `DeletionPolicy: Retain` and `UpdateReplacePolicy: Retain`; S3 buckets are encrypted, versioned, public-access-blocked, `BucketOwnerEnforced`, and deny non-TLS access via bucket policy.
