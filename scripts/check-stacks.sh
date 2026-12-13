#!/usr/bin/env bash
# Offline checks for one or more stack folders (no AWS credentials needed):
#   - the folder is a relative path without '..' and holds template.yaml
#   - cfn-lint passes (W3002 ignored: local code paths are packaged at deploy time)
#   - parameters.json, if present, is [{"ParameterKey": ..., "ParameterValue": ...}]
#   - the template is under CloudFormation's inline limit (warning only: packaging changes the size)
#
# Usage: check-stacks.sh [--region <region>] <stack-dir>...
set -euo pipefail

lint_args=(--ignore-checks W3002)
if [[ "${1:-}" == --region ]]; then
  lint_args+=(--regions "$2"); shift 2
fi
(( $# )) || { echo "::error::No stack folders to check"; exit 1; }

rc=0
templates=()
for dir in "$@"; do
  dir="${dir%/}"
  if [[ "$dir" == /* || "/$dir/" == */../* ]]; then
    echo "::error::Stack folder must be a relative path without '..' (got '$dir')"; rc=1; continue
  fi
  if [[ ! -f "$dir/template.yaml" ]]; then
    echo "::error file=$dir::$dir has no template.yaml"; rc=1; continue
  fi
  templates+=("$dir/template.yaml")
  size=$(wc -c < "$dir/template.yaml")
  if (( size > 46000 )); then
    echo "::warning file=$dir/template.yaml::Template is $size bytes; the packaged template must be under 51,200."
  fi
  if [[ -f "$dir/parameters.json" ]]; then
    jq -e 'type == "array" and all(.[]; has("ParameterKey") and has("ParameterValue"))' "$dir/parameters.json" >/dev/null 2>&1 \
      || { echo "::error file=$dir/parameters.json::Must be [{\"ParameterKey\": ..., \"ParameterValue\": ...}]"; rc=1; }
  fi
done

if (( ${#templates[@]} )); then
  cfn-lint "${lint_args[@]}" -- "${templates[@]}" || rc=1
fi
(( rc == 0 )) && echo "Checked: ${templates[*]}"
exit "$rc"
