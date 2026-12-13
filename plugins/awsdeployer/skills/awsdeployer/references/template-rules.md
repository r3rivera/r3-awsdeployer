# Template rules

## Enforced by the deployer role (fail at deploy time with AccessDenied)

```yaml
FunctionRole:
  Type: AWS::IAM::Role
  Properties:
    Path: /workload/                       # roles, managed policies, instance profiles
    PermissionsBoundary: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/github-actions/github-actions-deployer-boundary
    AssumeRolePolicyDocument:
      Version: "2012-10-17"
      Statement:
        - Effect: Allow
          Principal: { Service: lambda.amazonaws.com }
          Action: sts:AssumeRole
          Condition:
            StringEquals:
              aws:SourceAccount: !Ref AWS::AccountId
```

- No `AWS::IAM::User`, `Group`, `AccessKey`, `OIDCProvider` or `SAMLProvider`.
- No `AdministratorAccess`, `IAMFullAccess` or `job-function/*` managed policies.
- Resources tagged `deployer-protected=true` can't be changed. The tag can't be added or removed.
- The `github-actions-deployer` stack is off limits.

## Conventions

- Stateful resources (S3 buckets, log groups, DynamoDB tables, databases): `DeletionPolicy: Retain` and `UpdateReplacePolicy: Retain`.
- S3 buckets:
  - `BucketEncryption`;
  - `VersioningConfiguration: Enabled`;
  - all four `PublicAccessBlockConfiguration` flags `true`;
  - `OwnershipControls` `BucketOwnerEnforced`;
  - a bucket policy denying `aws:SecureTransport: false`.
- Lambda functions:
  - an explicit `AWS::Logs::LogGroup` named `/aws/lambda/<function name>`, with `RetentionInDays`;
  - `LoggingConfig.LogGroup` pointing at it;
  - one role per function, granting `logs:CreateLogStream` / `logs:PutLogEvents` on that log group, plus only what the function needs.
- Name resources from `${AWS::StackName}`, so dev and production stacks don't collide.
- Capabilities `CAPABILITY_IAM`, `CAPABILITY_NAMED_IAM` and `CAPABILITY_AUTO_EXPAND` are always passed, so SAM transforms and named roles work.
- The packaged template is sent inline, so it must be 51,200 bytes or less. Split into another stack well before that.

## Strict layout extras (build-deploy.yml)

- Local code must be `Code: ../src` / `CodeUri: ../src`.
- Python: `Runtime: python3.X`, `Handler: handler.<function>`.
- Go: `Runtime: provided.al2023`, `Handler: bootstrap`.
- All functions using `../src` share one runtime and one architecture.
