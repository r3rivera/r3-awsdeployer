---
name: awsdeployer
description: >-
  Repo layout, config files and GitHub Actions caller workflows for deploying to AWS with the
  r3rivera/r3-awsdeployer reusable workflows (build-deploy, cfn-deploy, cfn-delete, cfn-validate,
  bootstrap, lambda-update-code, ecr-push). Use when setting up or changing how a repo deploys
  to AWS through these workflows; when adding or editing template/cfn-template.yml,
  config/params/<env>.json, config/tags/<env>.json or src/handler.py / src/handler.go; when
  adding an environment, a Lambda function, parameters or tags; when writing a workflow that
  uses r3rivera/r3-awsdeployer; or when one of those workflow runs fails on layout, cfn-lint,
  params, tags, AccessDenied or stack ownership.
---

# Deploying with r3-awsdeployer

`r3rivera/r3-awsdeployer` is a library of reusable GitHub Actions workflows. This repo (the
*caller*) owns its CloudFormation template and code, and calls those workflows with one short job.
AWS access is through GitHub OIDC and the `github-actions-deployer` role. **Never add AWS keys or
secrets to the repo.**

## Pick the workflow

| The repo... | Use | Layout |
|---|---|---|
| deploys **one stack**, with per-environment parameter values and tags, and optional Lambda code in `src/` | `build-deploy.yml` (**default for new repos**) | Strict layout, below |
| deploys **several stacks** from `stacks/<name>/` folders | `cfn-deploy.yml` + `cfn-delete.yml` + `cfn-validate.yml` | [references/stack-workflows.md](references/stack-workflows.md) |
| only pushes new code to an existing Lambda, or builds a container image | `lambda-update-code.yml`, `ecr-push.yml` | [references/stack-workflows.md](references/stack-workflows.md) |

If the repo already follows one layout, keep it. Don't mix layouts in one repo unless the user asks.

## Strict layout for build-deploy.yml

```
<repo>/
  template/cfn-template.yml          CloudFormation template; exactly this path and name
  config/params/<environment>.json   flat JSON object: {"ParamName": "value"}
  config/tags/<environment>.json     flat JSON object: {"TagKey": "value"}   (may be {})
  src/handler.py                     Python Lambda code (+ optional src/requirements.txt)
   or src/handler.go + src/go.mod + src/go.sum   Go Lambda code (package main)
  .github/workflows/build-deploy.yml caller workflow
```

Rules the build job enforces (it fails otherwise):

1. Every environment needs **both** `config/params/<env>.json` and `config/tags/<env>.json`. The env
   name (letters, digits, `-`, `_`) is the workflow's `environment` input, which is also a GitHub
   Environment in this repo.
2. Params: every key must be a template `Parameter`. Every parameter without a `Default` must
   have a value. Values are strings, numbers or booleans. Lists become comma-separated strings.
3. Tags: at most 48. Never `managed-by`, `source-repo`, `deployer-protected` or `aws:*`. Values
   are strings, numbers or booleans of 256 characters or fewer. They become stack tags, which CloudFormation copies onto resources.
4. Lambda code is always `Code: ../src` (SAM: `CodeUri: ../src`), the path relative to
   `template/`. Any other local path fails. Inline `ZipFile`, S3 locations and images are fine.
5. `src/` holds `handler.py` **or** `handler.go`, never both.
   - Python: `Runtime: python3.X`, `Handler: handler.<function>`. Dependencies go in
     `src/requirements.txt` and must have binary wheels.
   - Go: `Runtime: provided.al2023`, `Handler: bootstrap`. Commit `go.mod` and `go.sum`.
   - Every function that uses `../src` shares one runtime and one `Architectures` value.
6. Template rules from the deployer role: see [Template rules](#template-rules). Breaking them
   fails at deploy time with `AccessDenied`, not at build time.

Full details, the build output and every input: [references/build-deploy.md](references/build-deploy.md).

## Setting up a new repo

1. Copy a starter from `assets/` in this skill's base directory into the repo root, keeping paths:
   - `assets/python-lambda/` or `assets/go-lambda/` → `template/`, `config/`, `src/`
   - `assets/workflows/build-deploy.yml` → `.github/workflows/build-deploy.yml`
   Then rename things for the user's app. Edit the template, params and tags together, so every
   param key stays a template parameter.
2. In the caller workflow:
   - the calling job grants `permissions: { id-token: write, contents: read }`;
   - pin `@v1` (or `@v1.x.y`). Branches and SHAs fail the role's trust policy;
   - prefix `stack-name` with the repo name (`${{ github.event.repository.name }}-...`), because stack names are shared across every repo in the account;
   - pass `role-arn: ${{ vars.AWS_ROLE_ARN }}`.
3. Run the offline checker (below), and fix everything it reports.
4. Tell the user the one-time GitHub/AWS steps you can't do from the repo (list them; don't run anything):
   - a repository **variable** `AWS_ROLE_ARN` (not a secret, not an environment variable);
   - a GitHub **Environment** per environment name, with required reviewers;
   - the deployer role's trust policy must allow that environment (by default only `production`);
   - the artifacts bucket must exist in the region (`bootstrap.yml`, run once per region from any repo) before deploying Lambda code.

## Check the repo

Run the bundled checker from the repo root after every change to the layout, the template,
config or caller workflows. It lives in this skill's base directory (the folder holding this
SKILL.md). It needs only `python3`, and uses `cfn-lint` or PyYAML when installed:

```bash
python3 <skill base directory>/scripts/check-repo.py .
```

It reports `ERROR`/`WARN` lines and exits 1 on errors. It mirrors the build job's checks and
checks caller workflows (`@v` pin, `id-token: write`). If `cfn-lint` is installed, also run
`cfn-lint --ignore-checks W3002 -- template/cfn-template.yml`; the build job runs it too.

## Template rules

The deployer role's permissions boundary enforces these:

- IAM roles, managed policies and instance profiles: `Path: /workload/`. Every role also sets
  `PermissionsBoundary: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/github-actions/github-actions-deployer-boundary`.
- No IAM users, groups, access keys or identity providers. No `AdministratorAccess`,
  `IAMFullAccess` or `job-function/*` managed policies.
- Don't add, remove or depend on changing the `deployer-protected` tag.
- The stack name is never `github-actions-deployer`.

Conventions: give stateful resources (buckets, log groups, tables) `DeletionPolicy: Retain` and
`UpdateReplacePolicy: Retain`. S3 buckets are encrypted, versioned, public-access-blocked and
`BucketOwnerEnforced`, with a bucket policy that denies non-TLS access. Create each Lambda's log group explicitly, and give each function its own role with least privilege. The packaged template must be 51,200 bytes or less. More in [references/template-rules.md](references/template-rules.md).

## Common tasks

- **Add an environment** (e.g. `staging`): add `config/params/staging.json` and
  `config/tags/staging.json`, add `staging` to the workflow's environment choices, and tell the user
  to create the GitHub Environment and extend the role's trust policy.
- **Add a parameter**: add it to the template's `Parameters` and, unless it has a `Default`, to
  **every** `config/params/*.json`.
- **Value only known at run time** (an image URI, a version): use the workflow's
  `parameter-overrides: | Key=Value` instead of the params file.
- **Add a Lambda function**: copy the LogGroup + Role + Function block in the template. It can
  share `Code: ../src` with a different `Handler` function (Python), or use another stack/repo for unrelated code.
- **Failures**: [references/troubleshooting.md](references/troubleshooting.md).
