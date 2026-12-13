# r3-awsdeployer

Reusable GitHub Actions workflows for deploying to AWS. Your app repos keep their own CloudFormation templates and code, and call these workflows with one short job each. AWS access goes through OIDC and the `github-actions-deployer` role, so no repo stores AWS keys.

| Workflow | What it does | AWS access |
|---|---|---|
| [`cfn-deploy.yml`](#cfn-deployyml) | Lint, build, package local code, then preview or apply a change set for one stack | yes |
| [`build-deploy.yml`](#build-deployyml) | Build a repo with the strict layout (template, per-environment params and tags, `src/` code), then preview or apply it | deploy job only |
| [`cfn-delete.yml`](#cfn-deleteyml) | Safety-check, preview and delete a stack your repo deployed | yes |
| [`cfn-validate.yml`](#cfn-validateyml) | Offline checks for pull requests (cfn-lint, parameter files, dropdowns) | no |
| [`bootstrap.yml`](#bootstrapyml) | Create the artifacts bucket for packaged code (once per region) | yes |
| [`lambda-update-code.yml`](#lambda-update-codeyml) | Push new code to an existing Lambda function without a stack deploy | yes |
| [`ecr-push.yml`](#ecr-pushyml) | Build a Docker image and push it to ECR; outputs the image URI | yes |

Ready-to-copy caller workflows are in [`examples/caller-workflows/`](examples/caller-workflows), example stacks in [`examples/stacks/`](examples/stacks), and example strict-layout repos for `build-deploy.yml` in [`examples/repos/`](examples/repos).

```
r3-awsdeployer/                       your-app-repo/
  .github/workflows/  <- call these     .github/workflows/deploy.yml   (uses: r3rivera/r3-awsdeployer/...@v1)
  .github/actions/    (used by them)    stacks/<name>/template.yaml
  scripts/            (used by them)    stacks/<name>/parameters.json  (optional)
  templates/          (builtin stacks)  stacks/<name>/build.sh         (optional)
  examples/                             stacks/<name>/functions/...    (code)
```

There is also a **Claude Code skill** that teaches Claude in your app repos how to use these workflows: the required layout, the caller workflows and the template rules, plus a checker. See [Claude Code skill](#claude-code-skill).

---

## One-time setup

### 1. This repo
- **Share it with your other repos** if it's private: **Settings → Actions → General → Access →** "Accessible from repositories owned by the user". Save. (Outside collaborators on those repos can then read this repo indirectly.)
- **Publish a version.** The workflows call this repo's actions at `@v1`, and callers pin `@v1`, so that tag must exist:
  ```bash
  git tag v1.0.0 && git tag -f v1 && git push origin v1.0.0 && git push -f origin v1
  ```
- **Protect release tags.** Add a tag ruleset for `v*` that restricts creation, update and deletion to you. The role's trust policy relies on `v*` tags (next step), so whoever can move `v1` can change what runs with AWS access.

> **Account ID placeholder.** This guide writes the AWS account ID as `${AWS::AccountId}`, the CloudFormation pseudo parameter. Inside the deployer role's template, `!Sub` fills it in. Anywhere else (the IAM console, the `AWS_ROLE_ARN` repository variable), type your 12-digit account ID instead: `aws sts get-caller-identity --query Account --output text`.

### 2. The deployer role's trust policy (in AWS, outside this repo)
When another repo calls a workflow here, its OIDC token says:
- `sub`, `repository`, `environment`: the **caller** repo and its environment.
- `job_workflow_ref`: **this repo's** workflow, e.g. `r3rivera/r3-awsdeployer/.github/workflows/cfn-deploy.yml@refs/tags/v1`.

Today the role only trusts `repo:r3rivera/r3-awsdeployer:environment:production`, so every caller is rejected until the trust policy changes. The deployer role can't change its own stack, so apply this yourself. It trusts any of your repos, but only when it runs one of this repo's workflows from a `v*` tag in a `production` environment:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Federated": "arn:aws:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com" },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:repository_owner_id": "<your GitHub user id>",
          "token.actions.githubusercontent.com:environment": "production"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:job_workflow_ref": "r3rivera/r3-awsdeployer/.github/workflows/*@refs/tags/v*"
        }
      }
    }
  ]
}
```

- Get your user id with `gh api users/r3rivera --jq .id`. The owner *id* is used instead of the name because ids can't be renamed or reclaimed. Also, repos created after 15 July 2026 get a different default `sub` format, so a `repo:r3rivera/*` pattern on `sub` would not match them.
- To allow only some repos, replace `repository_owner_id` with `token.actions.githubusercontent.com:repository_id` and a list of repo ids (`gh api repos/r3rivera/<repo> --jq .id`).
- Check that IAM accepts these GitHub condition keys before relying on them (the IAM docs list `job_workflow_ref`, `repository_id`, `repository_owner_id` and `environment` for GitHub). **Fallback** if your account rejects them: set each caller repo's OIDC subject template to include the workflow, then match on `sub`:
  ```bash
  gh api -X PUT repos/r3rivera/<caller-repo>/actions/oidc/customization/sub \
    -F use_default=false -f 'include_claim_keys[]=repo' -f 'include_claim_keys[]=context' -f 'include_claim_keys[]=job_workflow_ref'
  ```
  ```json
  "StringLike": { "token.actions.githubusercontent.com:sub":
    "repo:r3rivera/*:environment:production:job_workflow_ref:r3rivera/r3-awsdeployer/.github/workflows/*@refs/tags/v*" }
  ```
- The deployer role also needs `s3:PutObject`/`s3:GetObject` on `awsdeployer-artifacts-*` (packaging), `lambda:UpdateFunctionCode`/`PublishVersion`/`UpdateAlias` (code updates) and ECR push actions (`ecr:GetAuthorizationToken`, `ecr:BatchCheckLayerAvailability`, `ecr:InitiateLayerUpload`, `ecr:UploadLayerPart`, `ecr:CompleteLayerUpload`, `ecr:PutImage`, `ecr:BatchGetImage`) for the workflows that use them.

### 3. Each caller repo
- Create the GitHub **Environment** `production` with **required reviewers**. A called workflow's `environment:` uses the *caller's* environment, so its approval rules gate every AWS run.
- Add a repository **variable** `AWS_ROLE_ARN` = `arn:aws:iam::${AWS::AccountId}:role/github-actions/github-actions-deployer`. It must be a repo variable, not an environment variable: callers pass it as an input, and the calling job has no environment.
- Copy the workflows you need from [`examples/caller-workflows/`](examples/caller-workflows).

### 4. Each region (once)
Run [`bootstrap.yml`](#bootstrapyml) from any caller repo before deploying a stack that has local code paths.

---

## Calling a workflow

Each call is one job. The **calling job must grant `id-token: write`**: a called workflow can keep or reduce permissions but can't raise them.

```yaml
jobs:
  deploy:
    permissions:
      id-token: write
      contents: read
    uses: r3rivera/r3-awsdeployer/.github/workflows/cfn-deploy.yml@v1
    with:
      ...
```

Pin `@v1`, or `@v1.2.0` for an exact version. A branch or commit SHA won't satisfy the trust policy (`refs/tags/v*`).

### cfn-deploy.yml

Deploys one stack from a folder in your repo. Steps: cfn-lint the template → run `build.sh` if present (no AWS credentials yet) → assume the role → `aws cloudformation package` (zip and upload local code) → change set → preview or execute.

| Input | Required | Default | Description |
|---|---|---|---|
| `stack-dir` | yes | | Folder with `template.yaml`, optional `parameters.json`, `build.sh` and code |
| `stack-name` | yes | | Stack name. **Prefix it with your repo/app name**: names are shared by every repo using the account |
| `role-arn` | yes | | Pass `${{ vars.AWS_ROLE_ARN }}` |
| `action` | | `preview` | `preview` shows the change set and changes nothing; `deploy` applies it |
| `region` | | `us-east-1` | |
| `environment` | | `production` | Caller environment; must match the trust policy |
| `parameter-overrides` | | | `Key=Value` lines that add to or replace `parameters.json` values |
| `artifacts-bucket` | | `awsdeployer-artifacts-<account>-<region>` | Bucket for packaged code |

| Output | Description |
|---|---|
| `stack-outputs` | The stack's outputs as JSON: `fromJSON(needs.deploy.outputs.stack-outputs).FunctionArn` |

```yaml
jobs:
  deploy:
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/cfn-deploy.yml@v1
    with:
      stack-dir: stacks/lambda-function
      stack-name: my-app-lambda-function
      action: ${{ inputs.action }}
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```

Behaviour:
- **Ownership:** stacks are tagged `managed-by=github-actions` and `source-repo=<caller repo>`. A deploy **refuses to update a stack owned by another repo**.
- Change sets only. CREATE or UPDATE is chosen automatically. "No changes" counts as success. `ROLLBACK_COMPLETE` and `*_IN_PROGRESS` stacks fail fast. Capabilities `IAM`, `NAMED_IAM` and `AUTO_EXPAND` are always passed.
- Runs that touch the same region and stack name queue behind each other (shared with `cfn-delete`).
- The packaged template must be ≤ 51,200 bytes. Job timeout is 55 minutes, because role sessions last at most 1 hour.

#### Code from files (Lambda and others)
Point properties at paths relative to `template.yaml`. Packaging zips each path, uploads it as `<stack-name>/<content hash>` and rewrites it to `S3Bucket`/`S3Key`. A code change gives a new hash, so the function updates; unchanged code isn't uploaded again.

```yaml
HelloFunction:
  Type: AWS::Lambda::Function
  Properties:
    Handler: index.handler       # functions/hello/index.py -> def handler(event, context)
    Runtime: python3.13
    Code: functions/hello/       # a folder (zipped for you) or a .zip/.jar file
```

This works for every property [`aws cloudformation package`](https://docs.aws.amazon.com/cli/latest/reference/cloudformation/package.html) supports: Lambda `Code`, layer `Content`, SAM `CodeUri`, nested-stack `TemplateURL`, and others. cfn-lint warning W3002 ("may only work with package") is ignored on purpose.

**Several functions:** see [`examples/stacks/lambda-function`](examples/stacks/lambda-function). Each function has `functions/<name>/` plus its own log group, role and function in the template. Group functions that ship together in one stack; a stack holds roughly 25 functions before it reaches the size limit.

**Dependencies:** `<stack-dir>/build.sh` runs from the stack folder before packaging. For example:
```bash
set -euo pipefail
rm -rf build && mkdir -p build/hello
cp -r functions/hello/. build/hello/
pip install -q -r functions/hello/requirements.txt -t build/hello/ --platform manylinux2014_aarch64 --only-binary=:all:
# then use Code: build/hello/ in template.yaml, and git-ignore build/
```

### build-deploy.yml

Builds and deploys a repo that follows a **fixed layout**. Use it instead of `cfn-deploy.yml` when a repo deploys one stack and keeps its parameter values and tags in per-environment files.

```
your-app-repo/
  template/cfn-template.yml          CloudFormation template (exactly this name)
  config/params/<environment>.json   {"ParamName": "value", ...}   parameter values
  config/tags/<environment>.json     {"TagKey": "value", ...}      stack tags
  src/handler.py                     Python Lambda code (+ optional src/requirements.txt)
   or src/handler.go + src/go.mod    Go Lambda code
```

Two jobs:
1. **build** (no AWS access, no environment): checks the layout → cfn-lint → checks the params and tags files against the template → builds `src/` → uploads a bundle as an artifact. The bundle holds the template, the built code, `parameters.json` and `tags.json` in CloudFormation's format, and `build.json` (what was built, from which commit).
2. **deploy** (skipped for `action: build`): downloads the bundle and deploys exactly that, without checking out the repo again. It then runs the same steps as `cfn-deploy.yml`: package, change set, then preview or execute.

| Input | Required | Default | Description |
|---|---|---|---|
| `stack-name` | yes | | Stack name. **Prefix it with your repo/app name** |
| `action` | | `preview` | `build` (checks only, no AWS), `preview` or `deploy` |
| `environment` | | `production` | Caller environment (must match the trust policy). **Also picks** `config/params/<environment>.json` and `config/tags/<environment>.json` |
| `role-arn` | for preview/deploy | | Pass `${{ vars.AWS_ROLE_ARN }}` |
| `region` | | `us-east-1` | |
| `parameter-overrides` | | | `Key=Value` lines that add to or replace values from the params file. They are merged at build time |
| `artifacts-bucket` | | `awsdeployer-artifacts-<account>-<region>` | Bucket for packaged code |

| Output | Description |
|---|---|
| `stack-outputs` | The stack's outputs as JSON |
| `lang` | `python`, `go`, or empty when nothing was built from `src/` |

```yaml
jobs:
  deploy:
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/build-deploy.yml@v1
    with:
      stack-name: my-app-production
      action: ${{ inputs.action }}
      environment: production
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```

The build fails when:
- a required file is missing, or the template is named anything but `cfn-template.yml`;
- the params file sets a key that isn't a template parameter, or leaves out a parameter that has no `Default`;
- a tag is `managed-by`, `source-repo`, `deployer-protected` or starts with `aws:`, or there are more than 48 tags;
- a function's local code path isn't `../src` (the real path from `template/`, so cfn-lint and local tools still work);
- functions use `Code: ../src` but `src/` has no handler, or has both `handler.py` and `handler.go`.

Values in the params and tags files may be strings, numbers or booleans. Params may also be lists, which become comma-separated strings (`CommaDelimitedList`).

**Lambda code.** Point functions at `Code: ../src` (SAM: `CodeUri: ../src`). The bundle keeps the same relative layout, so that path finds the built code:

| `src/` | Template | Build |
|---|---|---|
| `handler.py` | `Runtime: python3.X`, `Handler: handler.<function>` | Copies `src/` (without `tests/`, `__pycache__`), then `pip install -r src/requirements.txt` for the function's Python version and architecture (binary wheels only) |
| `handler.go` (`package main`) + `go.mod` | `Runtime: provided.al2023`, `Handler: bootstrap` | `GOOS=linux go build -tags lambda.norpc` → `bootstrap`, for the function's architecture |

Every function that uses `../src` shares the same code, runtime and architecture; the `Handler` can differ between functions. See [`examples/repos/python-lambda`](examples/repos/python-lambda) and [`examples/repos/go-lambda`](examples/repos/go-lambda), and copy [`examples/caller-workflows/build-deploy.yml`](examples/caller-workflows/build-deploy.yml). That workflow runs `build` on pull requests and `preview` on pushes to main, and the dispatch form can deploy.

**Tags** in `tags.json` become stack tags next to `managed-by` and `source-repo`, and CloudFormation copies them onto every resource that supports tags. Changing only tags updates the stack only when some resource takes the new tags.

### cfn-delete.yml

Deletes a stack your repo deployed. Run `preview` first. It checks that the stack can be deleted and lists every resource, including those **left behind** (`DeletionPolicy: Retain`/`Snapshot`, read from the *deployed* template).

| Input | Required | Default | Description |
|---|---|---|---|
| `stack-name` | yes | | |
| `role-arn` | yes | | |
| `action` | | `preview` | `preview` or `delete` |
| `confirm` | for delete | | Must equal `stack-name` |
| `region` | | `us-east-1` | |
| `environment` | | `production` | |

```yaml
jobs:
  delete:
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/cfn-delete.yml@v1
    with:
      stack-name: my-app-lambda-function
      action: ${{ inputs.action }}
      confirm: ${{ inputs.confirm }}
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```

It refuses when:
- the stack isn't tagged `source-repo=<your repo>`
- it is tagged `deployer-protected=true`
- termination protection is on
- it is a nested stack
- another stack imports one of its exports
- it would delete a non-empty S3 bucket

The stack is deleted by ID, so a stack re-created under the same name in the meantime is never touched. Retained resources no longer belong to any stack: delete them by hand or import them.

### cfn-validate.yml

Offline checks for pull requests, with no AWS access and no environment. For each stack folder it checks: `template.yaml` exists, cfn-lint passes, and `parameters.json` has the right shape. It warns when a template is close to the size limit. It can also check that your deploy/delete dropdowns list exactly your stack folders (`workflow_dispatch` choices are static).

| Input | Default | Description |
|---|---|---|
| `stack-dirs` | `stacks/*` | Folders or globs, separated by spaces or newlines |
| `region` | (us-east-1) | Lint against this region's resource definitions |
| `dropdown-workflows` | | Workflow files to check, e.g. `.github/workflows/deploy.yml .github/workflows/delete.yml` |
| `dropdown-root` | `stacks` | Folder whose subfolders the dropdown must list |
| `dropdown-input` | `stack` | Name of the choice input |

```yaml
on: pull_request
jobs:
  validate:
    permissions: { contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/cfn-validate.yml@v1
    with:
      dropdown-workflows: .github/workflows/deploy.yml .github/workflows/delete.yml
```

### bootstrap.yml

Creates `awsdeployer-artifacts-<account>-<region>` (encrypted, versioned, private, TLS-only; artifacts expire after 365 days) from [`templates/artifacts-bucket.yaml`](templates/artifacts-bucket.yaml). Run it once per region from any caller repo. The stack (`deployer-artifacts`) belongs to that repo.

| Input | Required | Default |
|---|---|---|
| `role-arn` | yes | |
| `action` | | `preview` |
| `region` | | `us-east-1` |
| `environment` | | `production` |
| `stack-name` | | `deployer-artifacts` |

Output: `stack-outputs` (`BucketName`).

### lambda-update-code.yml

Pushes new code to an **existing** function in seconds, without a stack deploy. The function's code then differs from what CloudFormation last deployed. Commit the same code and the next `cfn-deploy` is a no-op; deploy different code and it wins. Use `cfn-deploy` for anything that also changes configuration.

| Input | Required | Default | Description |
|---|---|---|---|
| `function-name` | yes | | Name or ARN |
| `code-path` | yes | | Folder (its contents become the zip root) or a `.zip` file |
| `role-arn` | yes | | |
| `build-script` | | | Script run from its own folder before zipping, without AWS credentials |
| `publish` | | `false` | Publish a version |
| `alias` | | | Point this alias at the new version (needs `publish: true`) |
| `region` | | `us-east-1` | |
| `environment` | | `production` | |

Outputs: `version` (`$LATEST` unless published) and `code-sha256`. Packages over 50 MB must go through `cfn-deploy`.

```yaml
jobs:
  code:
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/lambda-update-code.yml@v1
    with:
      function-name: my-app-lambda-function-hello
      code-path: stacks/lambda-function/functions/hello
      publish: true
      alias: live
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```

### ecr-push.yml

Builds an image from your repo with Buildx and pushes it to an existing ECR repository (see [`examples/stacks/ecr-repository`](examples/stacks/ecr-repository)). The image is pushed without attestations (`provenance: false`), because Lambda rejects image indexes that carry them.

| Input | Required | Default | Description |
|---|---|---|---|
| `repository` | yes | | ECR repository name |
| `role-arn` | yes | | |
| `context` | | `.` | Build context |
| `dockerfile` | | `<context>/Dockerfile` | |
| `image-tag` | | commit SHA | |
| `platform` | | `linux/arm64` | Use `linux/amd64` for x86 |
| `build-args` | | | `KEY=value` lines (not for secrets) |
| `region` | | `us-east-1` | |
| `environment` | | `production` | |

| Output | Example |
|---|---|
| `image-uri` | `${AWS::AccountId}.dkr.ecr.us-east-1.amazonaws.com/repo@sha256:…` (pinned by digest: use this for deploys) |
| `image-tag-uri` | `…/repo:<sha>` |
| `digest` | `sha256:…` |

#### Chaining: build an image, then deploy it
```yaml
jobs:
  image:
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/ecr-push.yml@v1
    with:
      repository: my-app-ecr-repository
      context: services/api
      role-arn: ${{ vars.AWS_ROLE_ARN }}
  deploy:
    needs: image
    permissions: { id-token: write, contents: read }
    uses: r3rivera/r3-awsdeployer/.github/workflows/cfn-deploy.yml@v1
    with:
      stack-dir: stacks/api
      stack-name: my-app-api
      action: deploy
      parameter-overrides: |
        ImageUri=${{ needs.image.outputs.image-uri }}
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```
Each job waits for its own environment approval.

---

## What the deployer role can't do

The role's permissions boundary enforces these rules. A template that breaks them fails during deploy with `AccessDenied`.

- **IAM roles, policies and instance profiles** must use `Path: /workload/`, and every role must set the boundary:
  ```yaml
  MyRole:
    Type: AWS::IAM::Role
    Properties:
      Path: /workload/
      PermissionsBoundary: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/github-actions/github-actions-deployer-boundary
      AssumeRolePolicyDocument: ...
  ```
- No IAM users, groups, access keys or identity providers. No `AdministratorAccess`, `IAMFullAccess` or `job-function/*` policies.
- Resources tagged `deployer-protected=true` can't be changed, and the deployer can't add or remove that tag.
- The `github-actions-deployer` stack is off limits; the workflows also refuse that stack name.

---

## Claude Code skill

This repo is also a Claude Code **plugin marketplace** ([`.claude-plugin/marketplace.json`](.claude-plugin/marketplace.json)) with one plugin, [`awsdeployer`](plugins/awsdeployer). Its skill teaches Claude, working in your app repo:
- which workflow to use;
- the folder structure and config files the workflow needs (`template/cfn-template.yml`, `config/params/<env>.json`, `config/tags/<env>.json`, `src/handler.py|go`, or `stacks/<name>/`);
- how to write the caller workflow;
- the deployer role's template rules;
- how to fix failed runs.

It also ships starter files and an offline checker. Claude uses the skill on its own when you ask things like "set this repo up to deploy with r3-awsdeployer", "add a staging environment" or "why did the build-deploy run fail?". You can also call it directly with `/awsdeployer:awsdeployer`.

You need Claude Code and read access to this GitHub repo. When it's private, `git clone` of it must work on your machine (for example after `gh auth login`).

### Install it for yourself
In Claude Code, from any folder:
```
/plugin marketplace add r3rivera/r3-awsdeployer
/plugin install awsdeployer@r3-awsdeployer
```
(Claude Code 2.1.275+ can do it in one step: `/plugin install awsdeployer --marketplace r3rivera/r3-awsdeployer`.) Or, from a shell: `claude plugin marketplace add r3rivera/r3-awsdeployer && claude plugin install awsdeployer@r3-awsdeployer`. Restart Claude Code to load it.

### Install it for everyone working on an app repo
Commit this to the app repo's `.claude/settings.json`. When people trust the folder, Claude Code offers to add the marketplace and enable the plugin:
```json
{
  "extraKnownMarketplaces": {
    "r3-awsdeployer": {
      "source": { "source": "github", "repo": "r3rivera/r3-awsdeployer" }
    }
  },
  "enabledPlugins": {
    "awsdeployer@r3-awsdeployer": true
  }
}
```

### Or copy the skill into the app repo
No plugin install needed: copy [`plugins/awsdeployer/skills/awsdeployer/`](plugins/awsdeployer/skills/awsdeployer) to `<app-repo>/.claude/skills/awsdeployer/` and commit it. Claude Code loads project skills automatically (invoke as `/awsdeployer`). The copy won't update itself; copy it again after a new release.

### Updating
`/plugin marketplace update r3-awsdeployer`, then restart. The plugin follows this repo's default branch. Bump `version` in [`plugins/awsdeployer/.claude-plugin/plugin.json`](plugins/awsdeployer/.claude-plugin/plugin.json) and in the marketplace entry together when the skill changes, so installed copies see an update.

### Using it
In the app repo, ask Claude, for example:
- "Set this repo up to deploy a Python Lambda with r3-awsdeployer." Claude copies the starter `template/`, `config/`, `src/` and `.github/workflows/build-deploy.yml`, renames them for your app, runs the checker, and lists the GitHub/AWS steps only you can do (the `AWS_ROLE_ARN` variable, Environments, the trust policy, bootstrap).
- "Add a staging environment" / "add a MemorySize parameter" / "add a Go handler".
- "Check this repo against the awsdeployer layout." This runs `python3 <skill>/scripts/check-repo.py .`, which mirrors the build job's checks and checks caller workflows (`@v1` pin, `id-token: write`, `role-arn`).

---

## Working on this repo

- **Scripts** (`scripts/`) are used through the composite actions in `.github/actions/`. Reusable workflows reference those actions as `r3rivera/r3-awsdeployer/.github/actions/<name>@v1`. A workflow can't check this repo out when the repo is private, and the runner *can* fetch actions from it. The trade-off: a workflow pinned to `@v1.0.0` still runs the actions from the current `v1` tag.
- **Releases:** non-breaking change → new `v1.x.y` tag and move `v1`. Breaking change (renamed inputs, new required inputs) → change the actions' refs in the workflows to `@v2` and tag `v2`.
- **Testing changes:** [`self-test.yml`](.github/workflows/self-test.yml) runs on PRs using the *local* actions. It checks the example stacks and dropdowns, lints the builtin templates, runs actionlint and shellcheck, and tests input validation. A real AWS run needs a tag: push a pre-release tag such as `v1.3.0-rc1` and call it from a caller repo. It matches `refs/tags/v*`, but the reusable workflows still use actions at `@v1`.
- **The Claude Code skill** ([`plugins/awsdeployer/skills/awsdeployer/`](plugins/awsdeployer/skills/awsdeployer)) documents the caller side. When a workflow's inputs, the strict layout or the build rules change, update `SKILL.md`, its `references/` and `scripts/check-repo.py`, and run `claude plugin validate --strict .`. Its `assets/` must match `examples/repos/` and `examples/caller-workflows/` exactly (self-test runs `diff -r`).
- **Locally:**
  ```bash
  pip install "cfn-lint>=1,<2" pyyaml
  bash scripts/check-stacks.sh examples/stacks/*
  bash scripts/check-stack-list.sh examples/stacks stack examples/caller-workflows/deploy.yml examples/caller-workflows/delete.yml
  cfn-lint -- templates/*.yaml
  REPO_DIR=examples/repos/python-lambda OUT_DIR=.awsdeployer/py CONFIG_ENV=production bash scripts/cfn-build.sh
  ```
  With AWS credentials, `TEMPLATE=… STACK_NAME=… AWS_REGION=… bash scripts/cfn-deploy.sh preview` works from a laptop (stacks are then tagged `source-repo=local`).

## Migrating stacks deployed by the old dropdown workflow

Stacks that this repo deployed directly (e.g. `s3-bucket`, `lambda-function`) are tagged `source-repo=r3rivera/r3-awsdeployer`. A caller repo can't update or delete them (ownership check), and this repo no longer has deploy workflows. To move one, delete it with the AWS console or CLI (retained resources stay) and redeploy it from the app repo under a prefixed name.
