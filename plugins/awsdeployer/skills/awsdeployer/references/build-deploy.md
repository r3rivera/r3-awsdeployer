# build-deploy.yml in detail

## Calling it

```yaml
jobs:
  build-deploy:
    permissions:
      id-token: write   # required even for build-only runs: a called workflow can't raise permissions
      contents: read
    uses: r3rivera/r3-awsdeployer/.github/workflows/build-deploy.yml@v1
    with:
      stack-name: ${{ github.event.repository.name }}-production
      action: preview            # build | preview | deploy
      environment: production    # GitHub Environment AND config/{params,tags}/production.json
      region: us-east-1
      role-arn: ${{ vars.AWS_ROLE_ARN }}
```

| Input | Required | Default | Notes |
|---|---|---|---|
| `stack-name` | yes | | Prefix with the repo name; unique per account and region |
| `action` | | `preview` | `build` = checks only, no AWS (use on pull requests); `preview` = change set only; `deploy` = apply |
| `environment` | | `production` | Picks the config files; the deploy job runs in this GitHub Environment |
| `role-arn` | preview/deploy | | `${{ vars.AWS_ROLE_ARN }}` |
| `region` | | `us-east-1` | |
| `parameter-overrides` | | | `Key=Value` lines, merged over the params file at build time |
| `artifacts-bucket` | | `awsdeployer-artifacts-<account>-<region>` | |

Outputs: `stack-outputs` (JSON object: `fromJSON(needs.<job>.outputs.stack-outputs).FunctionArn`)
and `lang` (`python`, `go` or empty).

Use one stack per environment (e.g. `<repo>-dev`, `<repo>-production`) so environments never share a stack.

## What the jobs do

**build** (no AWS credentials, no environment):
1. Checks the strict layout: the template is `template/cfn-template.yml`, and both config files exist for the environment.
2. Runs `cfn-lint --ignore-checks W3002` on the template. W3002 is about local code paths, which are packaged at deploy time.
3. Checks the params and tags against the template, and merges `parameter-overrides`.
4. Builds `src/`:
   - Python: copies `src/` without `tests/`, `__pycache__`, `*.pyc` or `.venv`. Then runs `pip install -r src/requirements.txt --platform manylinux2014_<arch> --python-version <X.Y> --only-binary=:all:`.
   - Go: `CGO_ENABLED=0 GOOS=linux GOARCH=<arm64|amd64> go build -tags lambda.norpc -o bootstrap .`, in `src/`. The Go version comes from `src/go.mod`.
5. Uploads the bundle as artifact `cfn-bundle-<region>-<stack-name>`:
   ```
   template/cfn-template.yml   copy of the template (Code: ../src now points at the built code)
   src/                        built code
   parameters.json             [{"ParameterKey","ParameterValue"}]
   tags.json                   [{"Key","Value"}]
   build.json                  environment, lang, arch, files used, commit
   ```

**deploy** (skipped for `build`; waits for the environment's reviewers):
- unpacks the bundle (no checkout, so it deploys exactly what was built);
- runs `aws cloudformation package` against the artifacts bucket;
- creates a change set, then shows it (`preview`) or executes it (`deploy`);
- adds stack tags `managed-by=github-actions` and `source-repo=<owner/repo>`, plus the tags file.

Behaviour shared with cfn-deploy:
- It refuses to update a stack whose `source-repo` tag names another repo.
- "No changes" counts as success.
- `ROLLBACK_COMPLETE` and `*_IN_PROGRESS` stacks fail fast. Delete a `ROLLBACK_COMPLETE` stack with `cfn-delete.yml`, then re-run.
- Runs on the same region and stack queue behind each other.

## Example config

`config/params/production.json`:
```json
{
  "Environment": "production",
  "LogRetentionDays": 90,
  "MemorySize": 256,
  "AllowedOrigins": ["https://a.example.com", "https://b.example.com"]
}
```

`config/tags/production.json`:
```json
{
  "environment": "production",
  "app": "my-app",
  "cost-center": "1234"
}
```

## Example caller workflow

`assets/workflows/build-deploy.yml` runs:
- `build` on pull requests;
- `preview` on pushes to `main`;
- whatever the dispatch form picks (build, preview or deploy) for the chosen environment.

When adding an environment, add it to that workflow's `environment` choice list.
