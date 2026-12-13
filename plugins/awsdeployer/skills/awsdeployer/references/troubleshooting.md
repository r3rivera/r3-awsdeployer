# Troubleshooting workflow runs

| Message | Cause and fix |
|---|---|
| `Missing template/cfn-template.yml` / `config/params/<env>.json` / `config/tags/<env>.json` | Strict layout. Create the file for that `environment` (tags may be `{}`) |
| `The template must be named template/cfn-template.yml` | Rename it (`.yml`, not `.yaml`) |
| `'X' is not a parameter of ...` | Remove the key from the params file, or add the parameter to the template |
| `parameter 'X' has no Default and no value` | Add it to **every** `config/params/*.json`, give it a `Default`, or pass it in `parameter-overrides` |
| `tag 'X' is reserved` | Remove `managed-by`, `source-repo`, `deployer-protected` and `aws:*` tags; the workflow sets its own |
| `local code path must be ../src` | Set `Code: ../src` and move the code into `src/` |
| `has both handler.py and handler.go` | Keep one language per repo |
| `Handler must be handler.<function>` | Python handlers live in `src/handler.py`; set `Handler: handler.<function name>` |
| `src/handler.go needs src/go.mod` | `cd src && go mod init <module> && go get github.com/aws/aws-lambda-go && go mod tidy`, then commit `go.mod` and `go.sum` |
| pip `No matching distribution` | The dependency has no binary wheel for Lambda's platform. Pick a version with a wheel, or vendor a pure-Python package |
| cfn-lint `E...` errors | Fix the template; run `cfn-lint --ignore-checks W3002 -- template/cfn-template.yml` locally |
| `Not authorized to perform sts:AssumeRoleWithWebIdentity` | Several possible causes; check each:<br>• the job lacks `id-token: write`;<br>• the workflow isn't pinned to a `v*` tag;<br>• the environment isn't allowed by the role's trust policy;<br>• `vars.AWS_ROLE_ARN` is empty, or is an environment variable instead of a repo variable |
| `AccessDenied` during the change set or deploy | The template breaks a deployer-role rule (IAM `Path: /workload/`, `PermissionsBoundary`, no IAM users, ...). See template-rules.md |
| `belongs to '<other>', not <repo>` | The stack name is taken by another repo. Choose a different `stack-name` (prefix with the repo name) |
| `ROLLBACK_COMPLETE` | The first create failed. Read the failure events, delete the stack with `cfn-delete.yml`, fix, and re-deploy |
| `Could not upload code to s3://awsdeployer-artifacts-...` | Run `bootstrap.yml` for that region once |
| `is N bytes after packaging` | The template is over 51,200 bytes. Split it into more stacks |
| Run waits forever | The environment has required reviewers. Approve it in the run's page |
