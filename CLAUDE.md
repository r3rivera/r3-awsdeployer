# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A library of **reusable GitHub Actions workflows** (`on: workflow_call`) that other repos call to deploy to AWS: `cfn-deploy`, `build-deploy`, `cfn-delete`, `cfn-validate`, `bootstrap`, `lambda-update-code`, `ecr-push` in `.github/workflows/`. Caller repos own their templates and code (`stacks/<name>/template.yaml`, optional `parameters.json`, `build.sh`, code folders). This repo deploys nothing itself; `examples/` holds example stacks and copy-paste caller workflows. README.md is the user guide with every input and output; keep it in sync with workflow changes.

There is no application code or build — the "code" is workflows, composite actions, bash/Python scripts, and templates. AWS access is via GitHub OIDC assuming the `github-actions-deployer` role; no AWS keys anywhere.

## Local checks (mirror `self-test.yml`)

```bash
pip install "cfn-lint>=1,<2" pyyaml
bash scripts/check-stacks.sh examples/stacks/*                 # template exists, cfn-lint (W3002 ignored), params shape, size
bash scripts/check-stack-list.sh examples/stacks stack examples/caller-workflows/deploy.yml examples/caller-workflows/delete.yml
cfn-lint -- templates/*.yaml                                    # builtin templates
actionlint .github/workflows/*.yml examples/caller-workflows/*.yml
shellcheck scripts/*.sh
REPO_DIR=examples/repos/go-lambda OUT_DIR=.awsdeployer/go CONFIG_ENV=production bash scripts/cfn-build.sh   # needs Go
```

W3002 ("may only work with package") is ignored on purpose: local code paths like `Code: functions/hello/` are packaged at deploy time.

`scripts/cfn-deploy.sh <preview|deploy>` runs locally with AWS credentials and `TEMPLATE`, `STACK_NAME`, `AWS_REGION`, optional `PARAMS_FILE`, `PARAM_OVERRIDES`, `ARTIFACTS_BUCKET`. `scripts/cfn-delete.sh <preview|delete>` needs `STACK_NAME`, `AWS_REGION`, `cfn-lint` importable, and `CONFIRM=$STACK_NAME` for delete. Both treat `${GITHUB_REPOSITORY:-local}` as the owning repo.

## How the pieces fit

- **Layering:** reusable workflow (`.github/workflows/*.yml`) → composite action (`.github/actions/{cfn-check,cfn-build,cfn-deploy,cfn-delete}`) → script (`scripts/`). Actions reach scripts via `$GITHUB_ACTION_PATH/../../../scripts`. This exists because a reusable workflow's `actions/checkout` checks out the *caller*, and the caller's token can't read this repo if it is private — but the runner can fetch actions from it. Consequence: workflows reference actions as `r3rivera/r3-awsdeployer/.github/actions/<name>@v1` (hardcoded; `uses:` can't take expressions). Breaking changes need a `v2` tag and updated refs. `lambda-update-code` and `ecr-push` are self-contained (inline `run:` + public actions).
- **Caller context:** in a called workflow, `environment:` is the caller's environment (its reviewers gate the run), `github.repository` is the caller, and the OIDC token's `sub`/`repository`/`environment` describe the caller while `job_workflow_ref` names the workflow here. The role's trust policy (README "One-time setup") pins `job_workflow_ref` to `r3rivera/r3-awsdeployer/.github/workflows/*@refs/tags/v*` — don't add OIDC-using workflows here that shouldn't get deployer access, and don't rely on branch refs. The calling job must grant `id-token: write`. `role-arn` is an explicit input (callers pass `vars.AWS_ROLE_ARN`).
- **resolve-inputs.sh** validates stack name (refuses `github-actions-deployer`), region, and `stack-dir` (relative, no `..`), `builtin-template` (from `templates/`) or `bundle-dir` (a cfn-build bundle), writing `TEMPLATE`/`STACK_NAME`/`PARAMS_FILE`/`TAGS_FILE` to `$GITHUB_ENV`.
- **cfn-deploy.sh** merges `PARAM_OVERRIDES` (`Key=Value` lines) into `PARAMS_FILE`, runs `aws cloudformation package` against `$ARTIFACTS_BUCKET` (default `awsdeployer-artifacts-<account>-<region>`, created by `bootstrap.yml` from `templates/artifacts-bucket.yaml`; templates without local paths upload nothing), refuses to update a stack whose `source-repo` tag isn't the caller, then always uses change sets (CREATE vs UPDATE from status; fails fast on `ROLLBACK_COMPLETE`/`*_IN_PROGRESS`; "no changes" = success; capabilities IAM/NAMED_IAM/AUTO_EXPAND; tags `managed-by=github-actions`, `source-repo`, plus optional `TAGS_FILE`, passed as a JSON file). Writes `stack-outputs` (JSON object) to `$GITHUB_OUTPUT`. Packaged template must be ≤ 51,200 bytes.
- **build-deploy.yml** (strict layout): the build job (no AWS, no environment) runs the `cfn-build` action → `cfn-build.sh` + `build-config.py` on the caller's `template/cfn-template.yml`, `config/params/<environment>.json`, `config/tags/<environment>.json` (flat JSON objects) and `src/handler.py|handler.go`. Its output is a bundle with the same relative layout (`template/cfn-template.yml`, `src/` built, `parameters.json`, `tags.json`, `build.json`), so `Code: ../src` resolves to the built code without rewriting the template. The bundle is tarred (keeping Go's `bootstrap` executable bit) and uploaded as artifact `cfn-bundle-<region>-<stack>`. The deploy job does no checkout: it unpacks the bundle and calls `cfn-deploy` with `bundle-dir` (resolve-inputs.sh then sets `TAGS_FILE`). Parameter overrides are merged at build time. Reserved tags: `managed-by`, `source-repo`, `deployer-protected`, `aws:*`.
- **cfn-delete.sh** runs all pre-checks before deleting (ownership tags, `deployer-protected`, termination protection, nested stack, imported exports, non-empty buckets that would be deleted), lists left-behind resources from the *deployed* template's DeletionPolicy (`deletion-policies.py`, cfn-lint's decoder), deletes by stack ID.
- Jobs with AWS access: `environment: ${{ inputs.environment }}` (default `production`), `timeout-minutes` ≤ 55 (role sessions cap at 1 hour), `mask-aws-account-id: false` where job outputs contain ARNs/registry hosts (masked values are dropped from outputs). cfn-deploy/build-deploy (deploy job)/cfn-delete/bootstrap share concurrency group `cfn-<region>-<stack-name>`.

## Claude Code skill for caller repos

This repo is also a plugin marketplace (`.claude-plugin/marketplace.json`) with one plugin, `plugins/awsdeployer`. Its skill (`skills/awsdeployer/SKILL.md` + `references/`) tells Claude in *caller* repos which layout, config files and caller workflows to use, and `scripts/check-repo.py` (stdlib python, optional cfn-lint/PyYAML) checks a caller repo offline. Keep it in sync when workflow inputs, the strict layout or build rules change: the checker duplicates `build-config.py`'s rules on purpose, because it runs in the caller repo where this repo's scripts aren't available. `assets/` must equal `examples/repos/*` and `examples/caller-workflows/` (self-test `diff -r`). Bump `version` in both `plugin.json` and the marketplace entry when the skill changes. Validate with `claude plugin validate --strict .` and `claude plugin validate --strict plugins/awsdeployer`.

## Constraints enforced by the deployer role's permissions boundary

Templates that violate these fail at deploy time with `AccessDenied`, not at lint time:

- IAM roles, policies and instance profiles must use `Path: /workload/`, and every role must set
  `PermissionsBoundary: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/github-actions/github-actions-deployer-boundary`.
- No IAM users, groups, access keys, or identity providers. No `AdministratorAccess`, `IAMFullAccess`, or `job-function/*` managed policies.
- Resources tagged `deployer-protected=true` can't be modified, and that tag can't be added or removed.
- The `github-actions-deployer` stack itself is off limits.

## Template conventions (from `examples/stacks/s3-bucket/template.yaml`)

Stateful resources use `DeletionPolicy: Retain` and `UpdateReplacePolicy: Retain`; S3 buckets are encrypted, versioned, public-access-blocked, `BucketOwnerEnforced`, and deny non-TLS access via bucket policy. Multiple Lambdas: one LogGroup + Role + Function block per function, code in `functions/<name>/` (see `examples/stacks/lambda-function`).
