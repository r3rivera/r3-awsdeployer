#!/usr/bin/env bash
# Resolve workflow inputs into TEMPLATE, STACK_NAME and PARAMS_FILE (written to $GITHUB_ENV).
# Shared by deploy.yml and delete.yml so both derive the same stack name from a template.
#
# Env: INPUT_TEMPLATE, INPUT_STACK_NAME (optional), AWS_REGION, GITHUB_ENV
set -euo pipefail
: "${INPUT_TEMPLATE:?}" "${AWS_REGION:?}"
env_file="${GITHUB_ENV:-/dev/stdout}"

template="templates/${INPUT_TEMPLATE}"
[[ -f "$template" ]] || { echo "::error::$template not found"; exit 1; }

base="${INPUT_TEMPLATE%.*}"
stack="${INPUT_STACK_NAME:-$base}"
if [[ ! "$stack" =~ ^[A-Za-z][A-Za-z0-9-]{0,127}$ ]]; then
  echo "::error::Invalid stack name '$stack' (letters, digits, hyphens; must start with a letter)"; exit 1
fi
if [[ "$stack" == "github-actions-deployer" ]]; then
  echo "::error::Refusing to touch the deployer role's own stack"; exit 1
fi
if [[ ! "$AWS_REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]]; then
  echo "::error::Invalid region '$AWS_REGION'"; exit 1
fi

params=""
[[ -f "templates/${base}.parameters.json" ]] && params="templates/${base}.parameters.json"

{
  echo "TEMPLATE=$template"
  echo "STACK_NAME=$stack"
  echo "PARAMS_FILE=$params"
} >> "$env_file"
echo "Template: $template | Stack: $stack | Params: ${params:-none} | Region: $AWS_REGION"
