# r3-awsdeployer

Deploy any CloudFormation template in `templates/` to AWS from the GitHub Actions UI.
The workflow uses the `github-actions-deployer` IAM role through OIDC, so the repo stores no AWS keys.

## How to deploy

1. Go to **Actions → Deploy CloudFormation → Run workflow**.
2. Choose:
   - **template**: a file from `templates/`
   - **action**: `preview` shows the change set and applies nothing. `deploy` applies it.
   - **stack_name**: optional. If blank, the template's file name is used (e.g. `s3-bucket`).
   - **region**: defaults to `us-east-1`.
3. The run summary shows the change set and, after a deploy, the stack outputs.

## How to delete a stack

1. Go to **Actions → Delete CloudFormation stack → Run workflow**.
2. Pick the **template** the stack came from (and **stack_name** if you overrode it when deploying), and the **region**.
3. Run **preview** first. It changes nothing. It checks that the stack can be deleted and lists each resource, along with the ones that will be **left behind** (`DeletionPolicy: Retain` or `Snapshot`).
4. Re-run with **delete**, and type the stack name in **confirm**.

The workflow refuses to delete a stack when:
- this repo didn't deploy it (the stack must have the tags `managed-by=github-actions` and `source-repo=<this repo>`)
- the stack is tagged `deployer-protected=true`
- termination protection is on
- it is a nested stack
- another stack imports one of its exports
- it would delete an S3 bucket that still has objects in it

Resources that are left behind no longer belong to any stack. Delete them by hand, or import them into a stack.
Delete the stack **before** you remove its template from `templates/`. The template must still be in the dropdown to pick the stack.

## Adding a template

1. Add `templates/<name>.yaml`.
2. Optional: add `templates/<name>.parameters.json` in this format:
   ```json
   [{ "ParameterKey": "Foo", "ParameterValue": "bar" }]
   ```
   If the file exists, the workflow picks it up automatically.
3. Add `<name>.yaml` to the `template` → `options` list in `.github/workflows/deploy.yml` **and** `.github/workflows/delete.yml`.
   GitHub's dropdown options are static, so the **Validate templates** workflow fails if either list doesn't match the folder.

## What the deployer role can't do

The role's permissions boundary enforces these rules. A template that breaks them fails during deploy with `AccessDenied`.

- **IAM roles, policies and instance profiles** must use `Path: /workload/`. Every role must also set the boundary:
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
- The deployer can't change the `github-actions-deployer` stack itself. The workflow also refuses that stack name.
- A role session lasts at most 1 hour, which caps how long a single deploy can run.
- Templates are sent inline, so each must be 51,200 bytes or smaller.

## One-time setup

- GitHub **Environment** `production`. The role's trust policy only accepts that exact environment. Add required reviewers so every deploy needs approval.
- Environment variable `AWS_ROLE_ARN` = `arn:aws:iam::999440284167:role/github-actions/github-actions-deployer`
