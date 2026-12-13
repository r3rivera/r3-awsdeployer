#!/usr/bin/env bash
# Validate inputs and resolve them into TEMPLATE, STACK_NAME and PARAMS_FILE (written to $GITHUB_ENV).
# Used by the cfn-deploy and cfn-delete actions.
#
# Env: INPUT_STACK_NAME   required
#      AWS_REGION         required
#      INPUT_STACK_DIR    folder in the caller's repo holding template.yaml (+ optional parameters.json)
#      INPUT_BUILTIN      or: name of a template shipped in this repo's templates/ folder
#      INPUT_BUNDLE_DIR   or: a bundle made by cfn-build.sh (template/cfn-template.yml,
#                         parameters.json, tags.json); also writes TAGS_FILE
#      GITHUB_ENV         where results go (stdout if unset)
set -euo pipefail
: "${INPUT_STACK_NAME:?stack-name is required}" "${AWS_REGION:?region is required}"
env_file="${GITHUB_ENV:-/dev/stdout}"
root="$(cd "$(dirname "$0")/.." && pwd)" # this repo, wherever the runner put it

stack="$INPUT_STACK_NAME"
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
tags=""
if [[ -n "${INPUT_BUNDLE_DIR:-}" ]]; then
  dir="${INPUT_BUNDLE_DIR%/}"
  if [[ "$dir" == /* || "/$dir/" == */../* ]]; then
    echo "::error::bundle-dir must be a relative path inside the repo without '..' (got '$dir')"; exit 1
  fi
  template="${dir}/template/cfn-template.yml"
  params="${dir}/parameters.json"
  tags="${dir}/tags.json"
  for f in "$template" "$params" "$tags"; do
    [[ -f "$f" ]] || { echo "::error::$f not found; is $dir a bundle made by the cfn-build action?"; exit 1; }
  done
elif [[ -n "${INPUT_BUILTIN:-}" ]]; then
  [[ "$INPUT_BUILTIN" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "::error::Invalid builtin template '$INPUT_BUILTIN'"; exit 1; }
  template="$root/templates/${INPUT_BUILTIN}.yaml"
  [[ -f "$template" ]] || { echo "::error::No builtin template '$INPUT_BUILTIN'"; exit 1; }
elif [[ -z "${INPUT_STACK_DIR:-}" ]]; then
  template="" # delete needs only the stack name
else
  dir="${INPUT_STACK_DIR%/}"
  if [[ "$dir" == /* || "/$dir/" == */../* ]]; then
    echo "::error::stack-dir must be a relative path inside the repo without '..' (got '$dir')"; exit 1
  fi
  template="${dir}/template.yaml"
  [[ -f "$template" ]] || { echo "::error::$template not found"; exit 1; }
  [[ -f "${dir}/parameters.json" ]] && params="${dir}/parameters.json"
fi

{
  echo "TEMPLATE=$template"
  echo "STACK_NAME=$stack"
  echo "PARAMS_FILE=$params"
  echo "TAGS_FILE=$tags"
} >> "$env_file"
echo "Template: $template | Stack: $stack | Params: ${params:-none} | Tags: ${tags:-none} | Region: $AWS_REGION"
