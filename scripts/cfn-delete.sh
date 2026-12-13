#!/usr/bin/env bash
# Delete a CloudFormation stack that this repo's deploy workflow created.
#
#   preview: run every safety check and show what would be deleted and what
#            would be left behind (Retain/Snapshot). Changes nothing.
#   delete:  the same checks, then delete the stack and wait for it.
#
# Usage: cfn-delete.sh <preview|delete>
# Env:   STACK_NAME, AWS_REGION
#        CONFIRM            delete mode only: must equal STACK_NAME
#        GITHUB_REPOSITORY  only stacks tagged source-repo=<this repo> may be deleted
set -euo pipefail

mode="${1:-}"
[[ "$mode" == preview || "$mode" == delete ]] || { echo "usage: $0 <preview|delete>" >&2; exit 2; }
: "${STACK_NAME:?}" "${AWS_REGION:?}"

summary="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="${GITHUB_REPOSITORY:-local}"
cfn() { aws cloudformation "$@"; }

if [[ "$mode" == delete && "${CONFIRM:-}" != "$STACK_NAME" ]]; then
  echo "::error::Type the stack name '$STACK_NAME' in the confirm field to delete it."
  exit 1
fi

# --- Current stack state -----------------------------------------------------
if ! out=$(cfn describe-stacks --stack-name "$STACK_NAME" --output json 2>&1); then
  if grep -q "does not exist" <<<"$out"; then
    echo "### \`$STACK_NAME\` does not exist in $AWS_REGION; nothing to delete" | tee -a "$summary"
    exit 0
  fi
  echo "$out" >&2; exit 1
fi
stack=$(jq '.Stacks[0]' <<<"$out")
stack_id=$(jq -r '.StackId' <<<"$stack")
status=$(jq -r '.StackStatus' <<<"$stack")
tag() { jq -r --arg k "$1" '[.Tags[]? | select(.Key == $k) | .Value][0] // ""' <<<"$stack"; }

echo "Stack $STACK_NAME ($stack_id) status: $status"

# --- Safety checks: collect every problem, then fail once ---------------------
problems=()

case "$status" in
  DELETE_IN_PROGRESS) problems+=("Stack is already being deleted.") ;;
  REVIEW_IN_PROGRESS) ;; # empty stack left behind by a CREATE change set; safe to remove
  *_IN_PROGRESS)      problems+=("Stack is busy ($status). Try again when it finishes.") ;;
esac

if [[ "$(tag managed-by)" != github-actions || "$(tag source-repo)" != "$repo" ]]; then
  problems+=("Stack was not deployed by $repo (tags managed-by='$(tag managed-by)', source-repo='$(tag source-repo)'). Refusing to delete a stack this repo doesn't own.")
fi
if [[ "$(tag deployer-protected)" == true ]]; then
  problems+=("Stack is tagged deployer-protected=true.")
fi
if [[ "$(jq -r '.EnableTerminationProtection // false' <<<"$stack")" == true ]]; then
  problems+=("Termination protection is on. Turn it off deliberately (outside this workflow) first.")
fi
if [[ -n "$(jq -r '.ParentId // ""' <<<"$stack")" ]]; then
  problems+=("This is a nested stack. Delete or update its parent stack instead.")
fi

# Exports another stack imports make delete-stack fail.
exports=$(cfn list-exports --output json |
  jq -r --arg id "$stack_id" '.Exports[] | select(.ExportingStackId == $id) | .Name')
while IFS= read -r export_name; do
  [[ -z "$export_name" ]] && continue
  if importers=$(cfn list-imports --export-name "$export_name" --query 'Imports' --output text 2>&1); then
    problems+=("Export '$export_name' is imported by: $importers")
  elif ! grep -q "is not imported" <<<"$importers"; then
    echo "$importers" >&2; exit 1
  fi
done <<<"$exports"

# --- What happens to each resource ------------------------------------------
policies=$(cfn get-template --stack-name "$stack_id" --template-stage Original --output json |
  python3 -I "$here/deletion-policies.py")
resources=$(cfn list-stack-resources --stack-name "$stack_id" --output json |
  jq '[.StackResourceSummaries[] | select(.ResourceStatus != "DELETE_COMPLETE")]')

# Buckets that will be deleted must be empty, or the delete fails partway through.
while IFS=$'\t' read -r logical bucket; do
  [[ -z "$bucket" ]] && continue
  # shellcheck disable=SC2016 # backticks are JMESPath literals, not shell
  if objs=$(aws s3api list-object-versions --bucket "$bucket" --max-keys 1 --no-paginate \
              --query 'length([Versions || `[]`, DeleteMarkers || `[]`][])' --output text 2>&1); then
    if [[ "$objs" != 0 ]]; then
      problems+=("Bucket $bucket ($logical) is not empty and would be deleted; the delete would fail. Empty it first or set DeletionPolicy: Retain.")
    fi
  else
    echo "::warning::Could not check whether bucket $bucket is empty: $objs"
  fi
done < <(jq -r --argjson p "$policies" \
  '.[] | select(.ResourceType == "AWS::S3::Bucket" and ($p[.LogicalResourceId] // "Delete") == "Delete")
       | [.LogicalResourceId, .PhysicalResourceId] | @tsv' <<<"$resources")

{
  echo "### Stack delete ($mode): \`$STACK_NAME\` ($status, $AWS_REGION)"
  echo
  echo "| Logical ID | Type | Physical ID | On delete |"
  echo "|---|---|---|---|"
  jq -r --argjson p "$policies" \
    '.[] | "| \(.LogicalResourceId) | \(.ResourceType) | \(.PhysicalResourceId // "") | \($p[.LogicalResourceId] // "Delete") |"' \
    <<<"$resources"
  echo
} >> "$summary"

retained=$(jq -r --argjson p "$policies" \
  '.[] | select(($p[.LogicalResourceId] // "Delete") != "Delete")
       | "- `\(.PhysicalResourceId // .LogicalResourceId)` (\(.ResourceType), \($p[.LogicalResourceId]))"' \
  <<<"$resources")
if [[ -n "$retained" ]]; then
  {
    echo "**Left behind after delete** (no longer managed by any stack; delete by hand or re-import):"
    echo
    echo "$retained"
    echo
  } >> "$summary"
fi

if (( ${#problems[@]} )); then
  { echo "**Cannot delete:**"; echo; printf -- '- %s\n' "${problems[@]}"; } >> "$summary"
  for p in "${problems[@]}"; do echo "::error::$p"; done
  exit 1
fi

if [[ "$mode" == preview ]]; then
  echo "_Preview only — nothing was changed. Re-run with **delete** and type the stack name in **confirm**._" >> "$summary"
  echo "Preview complete; all checks passed."
  exit 0
fi

# --- Delete ------------------------------------------------------------------
# Use the stack ID, not the name, so a stack re-created under the same name
# mid-run is never touched.
cfn delete-stack --stack-name "$stack_id"
echo "Waiting for stack-delete-complete ..."

if ! cfn wait stack-delete-complete --stack-name "$stack_id"; then
  final=$(cfn describe-stacks --stack-name "$stack_id" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo unknown)
  if [[ "$final" == DELETE_FAILED ]]; then
    {
      echo "### Delete FAILED"
      echo
      echo '```'
      cfn describe-stack-events --stack-name "$stack_id" --max-items 30 \
        --query "StackEvents[?ResourceStatus=='DELETE_FAILED'].[LogicalResourceId,ResourceStatusReason]" \
        --output text || true
      echo '```'
      echo
      echo "Fix the cause and re-run. Resources already deleted stay deleted."
    } | tee -a "$summary"
    echo "::error::Stack $STACK_NAME failed to delete; see the events above."
  else
    echo "::error::Stopped waiting while the stack was '$final'. CloudFormation may still be deleting it (role sessions last at most 1 hour); check the console before re-running."
  fi
  exit 1
fi

echo "### Deleted \`$STACK_NAME\` ✅" >> "$summary"
echo "Delete complete."
