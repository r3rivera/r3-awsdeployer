# The other workflows (stacks/ layout, code-only, images, bootstrap)

All calls need the calling job to grant `id-token: write` (except `cfn-validate`) and pin
`@v1`, and take `role-arn: ${{ vars.AWS_ROLE_ARN }}`. Copy the caller workflows from
`assets/workflows/`.

## stacks/ layout (cfn-deploy, cfn-delete, cfn-validate)

```
<repo>/
  stacks/<name>/template.yaml        required, exactly this name
  stacks/<name>/parameters.json      optional: [{"ParameterKey": "...", "ParameterValue": "..."}]
  stacks/<name>/build.sh             optional: runs from the folder before packaging, without AWS credentials
  stacks/<name>/functions/<fn>/      Lambda code; template uses Code: functions/<fn>/
  .github/workflows/deploy.yml       assets/workflows/deploy.yml
  .github/workflows/delete.yml       assets/workflows/delete.yml
  .github/workflows/validate.yml     assets/workflows/validate.yml
```

Notes:
- Local code paths are relative to `template.yaml`, and any folder can be used.
- Dependencies are installed by `build.sh` into a git-ignored `build/` folder; the template then points at `build/<fn>/`.
- `parameters.json` is an **array** in CloudFormation's format, unlike the strict layout's flat object.
- `workflow_dispatch` choice lists are static. The `stack` options in `deploy.yml` and `delete.yml` must list exactly the `stacks/*` folders; `cfn-validate` checks this when given `dropdown-workflows`.

**cfn-deploy.yml** inputs:

| Input | Required | Default |
|---|---|---|
| `stack-dir` | yes | |
| `stack-name` | yes | |
| `role-arn` | yes | |
| `action` | | `preview`, or `deploy` |
| `region` | | `us-east-1` |
| `environment` | | `production` |
| `parameter-overrides` | | |
| `artifacts-bucket` | | |

Output: `stack-outputs`.

**cfn-delete.yml** inputs: `stack-name`, `role-arn`, `action` (`preview` | `delete`), `confirm` (must equal `stack-name` for delete), `region` and `environment`.

It refuses when:
- the stack isn't tagged `source-repo=<this repo>`;
- it is tagged `deployer-protected=true`;
- termination protection is on;
- it is a nested stack;
- one of its exports is imported elsewhere;
- it would delete a non-empty bucket.

Resources with `DeletionPolicy: Retain` are left behind and listed.

**cfn-validate.yml** runs on pull requests, with no AWS access and only `contents: read`. Inputs:
- `stack-dirs` (default `stacks/*`)
- `region`
- `dropdown-workflows`
- `dropdown-root` (default `stacks`)
- `dropdown-input` (default `stack`)

## bootstrap.yml

Creates the artifacts bucket `awsdeployer-artifacts-<account>-<region>` (stack `deployer-artifacts`).
Run it **once per region from one repo**, before any deploy that packages local code. Inputs:
`role-arn`, `action` (`preview` | `deploy`), `region`, `environment`, `stack-name`.

## lambda-update-code.yml

Pushes code to an **existing** function without a stack deploy.

| Input | Required | Notes |
|---|---|---|
| `function-name` | yes | |
| `code-path` | yes | A folder or a `.zip` |
| `role-arn` | yes | |
| `build-script` | | |
| `publish` | | |
| `alias` | | Needs `publish: true` |
| `region` | | |
| `environment` | | |

Outputs: `version` and `code-sha256`. Use a stack deploy for configuration changes, and for packages over 50 MB.

## ecr-push.yml

Builds a Docker image and pushes it to an existing ECR repository.

| Input | Required | Default |
|---|---|---|
| `repository` | yes | |
| `role-arn` | yes | |
| `context` | | `.` |
| `dockerfile` | | |
| `image-tag` | | commit SHA |
| `platform` | | `linux/arm64` |
| `build-args` | | |
| `region` | | |
| `environment` | | |

Outputs: `image-uri` (pinned by digest; use it for deploys), `image-tag-uri` and `digest`.

To deploy the image, chain jobs with `needs:` and pass the URI as a parameter:
- `cfn-deploy.yml`: `parameter-overrides: | ImageUri=${{ needs.image.outputs.image-uri }}`
- `build-deploy.yml`: the same `parameter-overrides` input.

See `assets/workflows/container-release.yml`.
