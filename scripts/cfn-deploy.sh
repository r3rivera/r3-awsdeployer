#!/usr/bin/env bash
# Create a change set for a CloudFormation stack, then either show it (preview)
# or execute it (deploy).
#
# The template is first run through `aws cloudformation package`, so properties
# that point at local paths (e.g. Lambda `Code: src/`, Serverless `CodeUri`,
# nested stack `TemplateURL`) are zipped, uploaded to the artifacts bucket and
# rewritten to S3 locations. Templates with no local paths upload nothing.
#
# Usage: cfn-deploy.sh <preview|deploy>
# Env:   TEMPLATE, STACK_NAME, AWS_REGION
#        PARAMS_FILE       optional [{"ParameterKey","ParameterValue"}] file
#        PARAM_OVERRIDES   optional, one Key=Value per line; added to / replacing PARAMS_FILE values
#        TAGS_FILE         optional [{"Key","Value"}] file of extra stack tags (made by cfn-build.sh)
#        ARTIFACTS_BUCKET  optional; default awsdeployer-artifacts-<account>-<region>,
#                          created by the bootstrap workflow
#        GITHUB_OUTPUT     if set, receives stack-outputs=<JSON object of the stack's outputs>
set -euo pipefail

mode="${1:-}"
[[ "$mode" == preview || "$mode" == deploy ]] || { echo "usage: $0 <preview|deploy>" >&2; exit 2; }
: "${TEMPLATE:?}" "${STACK_NAME:?}" "${AWS_REGION:?}"

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
cs_name="gha-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
cfn() { aws cloudformation "$@"; }

# Write the stack's current outputs as one JSON object for later jobs ({} if none).
emit_outputs() {
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  local json
  json=$(cfn describe-stacks --stack-name "$STACK_NAME" --query 'Stacks[0].Outputs' --output json 2>/dev/null |
           jq -c 'if . == null then {} else map({(.OutputKey): .OutputValue}) | add end' 2>/dev/null) || json=""
  [[ -n "$json" ]] || json='{}'
  echo "stack-outputs=$json" >> "$GITHUB_OUTPUT"
}

# --- Parameters: file + overrides -------------------------------------------
params_json='[]'
[[ -n "${PARAMS_FILE:-}" ]] && params_json=$(jq -c . "$PARAMS_FILE")
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"  # trim
  [[ -z "$line" ]] && continue
  key="${line%%=*}"; value="${line#*=}"
  if [[ "$line" != *=* || ! "$key" =~ ^[A-Za-z0-9]+$ ]]; then
    echo "::error::Bad parameter override '$key' (expected Key=Value, Key alphanumeric)"; exit 1
  fi
  params_json=$(jq -c --arg k "$key" --arg v "$value" \
    'map(select(.ParameterKey != $k)) + [{ParameterKey: $k, ParameterValue: $v}]' <<<"$params_json")
done <<<"${PARAM_OVERRIDES:-}"
params_file=""
if [[ "$params_json" != '[]' ]]; then
  params_file="$(mktemp -d)/parameters.json"
  echo "$params_json" > "$params_file"
  echo "Parameters: $(jq -r 'map(.ParameterKey) | join(", ")' <<<"$params_json")"
fi

# --- Stack tags: ours + TAGS_FILE --------------------------------------------
# Passed as JSON, so values may contain commas and spaces.
tags_file="$(mktemp -d)/tags.json"
jq -n --arg repo "${GITHUB_REPOSITORY:-local}" --slurpfile extra "${TAGS_FILE:-/dev/null}" '
  ($extra[0] // []) as $x
  | if any($x[]; .Key == "managed-by" or .Key == "source-repo" or .Key == "deployer-protected")
    then error("TAGS_FILE may not set managed-by, source-repo or deployer-protected") else . end
  | [{Key: "managed-by", Value: "github-actions"}, {Key: "source-repo", Value: $repo}] + $x' > "$tags_file"
[[ -n "${TAGS_FILE:-}" ]] && echo "Tags: $(jq -r 'map(.Key) | join(", ")' "$tags_file")"

# --- Package local artifacts -------------------------------------------------
if [[ -z "${ARTIFACTS_BUCKET:-}" ]]; then
  account=$(aws sts get-caller-identity --query Account --output text)
  ARTIFACTS_BUCKET="awsdeployer-artifacts-${account}-${AWS_REGION}"
fi
packaged="$(mktemp -d)/packaged.yaml"
# Keys are content hashes, so unchanged code is not re-uploaded and changed code
# gets a new key (which is what makes CloudFormation update the function).
if ! pkg_out=$(cfn package --template-file "$TEMPLATE" --output-template-file "$packaged" \
                 --s3-bucket "$ARTIFACTS_BUCKET" --s3-prefix "$STACK_NAME" 2>&1); then
  echo "$pkg_out" >&2
  if grep -qE "Unable to upload artifact|NoSuchBucket|AccessDenied|Forbidden" <<<"$pkg_out"; then
    echo "::error::Could not upload code to s3://$ARTIFACTS_BUCKET. Run the bootstrap workflow for $AWS_REGION first (or pass artifacts-bucket)."
  else
    echo "::error::aws cloudformation package failed for $TEMPLATE"
  fi
  exit 1
fi
echo "Packaged $TEMPLATE (artifacts bucket: $ARTIFACTS_BUCKET)"

# --template-body is limited to 51,200 bytes; bigger templates need an S3 upload.
size=$(wc -c < "$packaged")
if (( size > 51200 )); then
  echo "::error::$TEMPLATE is ${size} bytes after packaging; inline templates are limited to 51,200. Upload to S3 and use --template-url."
  exit 1
fi

# --- Current stack state -----------------------------------------------------
repo="${GITHUB_REPOSITORY:-local}"
if out=$(cfn describe-stacks --stack-name "$STACK_NAME" --output json 2>&1); then
  status=$(jq -r '.Stacks[0].StackStatus' <<<"$out")
  owner=$(jq -r '[.Stacks[0].Tags[]? | select(.Key == "source-repo") | .Value][0] // ""' <<<"$out")
  # Many repos deploy into the same account: never update a stack another repo owns.
  if [[ "$status" != REVIEW_IN_PROGRESS && "$owner" != "$repo" ]]; then
    echo "::error::Stack $STACK_NAME already exists and belongs to '${owner:-no source-repo tag}', not $repo. Pick another stack-name."
    exit 1
  fi
elif grep -q "does not exist" <<<"$out"; then
  status=NONE
else
  echo "$out" >&2; exit 1
fi

case "$status" in
  NONE|REVIEW_IN_PROGRESS) cs_type=CREATE ;;
  ROLLBACK_COMPLETE)
    echo "::error::Stack $STACK_NAME is ROLLBACK_COMPLETE (its first create failed). Delete it, then re-run."
    exit 1 ;;
  *_IN_PROGRESS)
    echo "::error::Stack $STACK_NAME is busy ($status). Try again when it finishes."
    exit 1 ;;
  *) cs_type=UPDATE ;;
esac
echo "Stack $STACK_NAME status: $status -> change set type $cs_type"

cleanup_changeset() {
  cfn delete-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" >/dev/null 2>&1 || true
  # A CREATE change set leaves an empty REVIEW_IN_PROGRESS stack behind; remove it.
  if [[ "$cs_type" == CREATE ]]; then
    st=$(cfn describe-stacks --stack-name "$STACK_NAME" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)
    if [[ "$st" == REVIEW_IN_PROGRESS ]]; then
      cfn delete-stack --stack-name "$STACK_NAME" || true
    fi
  fi
}

# --- Create change set -------------------------------------------------------
args=(
  --stack-name "$STACK_NAME"
  --change-set-name "$cs_name"
  --change-set-type "$cs_type"
  --template-body "file://$packaged"
  --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND
  --tags "file://$tags_file"
)
[[ -n "$params_file" ]] && args+=(--parameters "file://$params_file")

cfn create-change-set "${args[@]}" >/dev/null

if ! cfn wait change-set-create-complete --stack-name "$STACK_NAME" --change-set-name "$cs_name" 2>/dev/null; then
  reason=$(cfn describe-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" \
             --query StatusReason --output text 2>/dev/null || echo "unknown")
  cleanup_changeset
  if [[ "$reason" == *"didn't contain changes"* || "$reason" == *"No updates are to be performed"* ]]; then
    echo "### $STACK_NAME: no changes" >> "$summary"
    echo "No changes to deploy."
    emit_outputs
    exit 0
  fi
  echo "::error::Change set failed: $reason"
  exit 1
fi

# --- Show the change set -----------------------------------------------------
{
  echo "### Change set for \`$STACK_NAME\` ($cs_type, $AWS_REGION)"
  echo
  echo "| Action | Logical ID | Type | Replacement |"
  echo "|---|---|---|---|"
  cfn describe-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" \
    --query 'Changes[].ResourceChange.[Action,LogicalResourceId,ResourceType,Replacement]' --output text |
    while IFS=$'\t' read -r action id type repl; do
      echo "| $action | $id | $type | ${repl:-} |"
    done
  echo
} >> "$summary"

if [[ "$mode" == preview ]]; then
  cleanup_changeset
  echo "_Preview only — nothing was changed. Re-run with **deploy** to apply._" >> "$summary"
  echo "Preview complete; change set removed."
  emit_outputs
  exit 0
fi

# --- Execute -----------------------------------------------------------------
cfn execute-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name"
waiter=$([[ "$cs_type" == CREATE ]] && echo stack-create-complete || echo stack-update-complete)
echo "Waiting for $waiter ..."

if ! cfn wait "$waiter" --stack-name "$STACK_NAME"; then
  {
    echo "### Deployment FAILED"
    echo
    echo '```'
    cfn describe-stack-events --stack-name "$STACK_NAME" --max-items 30 \
      --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatus,ResourceStatusReason]" \
      --output text || true
    echo '```'
  } | tee -a "$summary"
  echo "::error::Stack $STACK_NAME failed to deploy; see the failure events above."
  exit 1
fi

{
  echo "### Deployed \`$STACK_NAME\` ✅"
  echo
  echo "| Output | Value |"
  echo "|---|---|"
  cfn describe-stacks --stack-name "$STACK_NAME" \
    --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output text |
    while IFS=$'\t' read -r k v; do [[ -n "$k" && "$k" != None ]] && echo "| $k | $v |"; done
} >> "$summary"
emit_outputs
echo "Deploy complete."
