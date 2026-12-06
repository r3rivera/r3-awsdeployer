#!/usr/bin/env bash
# Create a change set for a CloudFormation stack, then either show it (preview)
# or execute it (deploy).
#
# Usage: cfn-deploy.sh <preview|deploy>
# Env:   TEMPLATE, STACK_NAME, AWS_REGION, PARAMS_FILE (optional)
set -euo pipefail

mode="${1:-}"
[[ "$mode" == preview || "$mode" == deploy ]] || { echo "usage: $0 <preview|deploy>" >&2; exit 2; }
: "${TEMPLATE:?}" "${STACK_NAME:?}" "${AWS_REGION:?}"

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
cs_name="gha-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"
cfn() { aws cloudformation "$@"; }

# --template-body is limited to 51,200 bytes; bigger templates need an S3 upload.
size=$(wc -c < "$TEMPLATE")
if (( size > 51200 )); then
  echo "::error::$TEMPLATE is ${size} bytes; inline templates are limited to 51,200. Upload to S3 and use --template-url."
  exit 1
fi

# --- Current stack state -----------------------------------------------------
if out=$(cfn describe-stacks --stack-name "$STACK_NAME" --query 'Stacks[0].StackStatus' --output text 2>&1); then
  status="$out"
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
  --template-body "file://$TEMPLATE"
  --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND
  --tags "Key=managed-by,Value=github-actions" "Key=source-repo,Value=${GITHUB_REPOSITORY:-local}"
)
[[ -n "${PARAMS_FILE:-}" ]] && args+=(--parameters "file://$PARAMS_FILE")

cfn create-change-set "${args[@]}" >/dev/null

if ! cfn wait change-set-create-complete --stack-name "$STACK_NAME" --change-set-name "$cs_name" 2>/dev/null; then
  reason=$(cfn describe-change-set --stack-name "$STACK_NAME" --change-set-name "$cs_name" \
             --query StatusReason --output text 2>/dev/null || echo "unknown")
  cleanup_changeset
  if [[ "$reason" == *"didn't contain changes"* || "$reason" == *"No updates are to be performed"* ]]; then
    echo "### $STACK_NAME: no changes" >> "$summary"
    echo "No changes to deploy."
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
echo "Deploy complete."
