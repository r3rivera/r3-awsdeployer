#!/usr/bin/env bash
# Build step for repos with the strict layout. Needs no AWS credentials.
#
#   <repo>/template/cfn-template.yml      the CloudFormation template (required)
#   <repo>/config/params/<env>.json       {"ParamName": "value", ...}  (required, may be {})
#   <repo>/config/tags/<env>.json         {"TagKey": "value", ...}     (required, may be {})
#   <repo>/src/handler.py | handler.go    Lambda code, for functions with Code: ../src (optional)
#
# It checks the layout, cfn-lints the template, checks params/tags against it,
# builds src/ and writes a deploy bundle with the same relative layout, so
# Code: ../src in the template points at the built code:
#
#   <out>/template/cfn-template.yml   the template deploy uses
#   <out>/src/                        built code: handler.py + pip deps, or the Go `bootstrap` binary
#   <out>/parameters.json             [{"ParameterKey","ParameterValue"}], overrides merged in
#   <out>/tags.json                   [{"Key","Value"}]
#   <out>/build.json                  what was built from where
#
# Usage: cfn-build.sh
# Env:   CONFIG_ENV        environment name; picks config/params/<env>.json and config/tags/<env>.json
#        OUT_DIR           bundle folder (default .awsdeployer/build); emptied first
#        REPO_DIR          caller repo root (default .)
#        PARAM_OVERRIDES   optional Key=Value lines, added to / replacing params values
#        LINT_REGION       optional region for cfn-lint
set -euo pipefail
: "${CONFIG_ENV:?CONFIG_ENV (environment) is required}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="${REPO_DIR:-.}"
out="${OUT_DIR:-.awsdeployer/build}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

[[ "$CONFIG_ENV" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || { echo "::error::Invalid environment name '$CONFIG_ENV'"; exit 1; }
[[ "$out" != /* && "/$out/" != */../* && "$out" != . ]] || { echo "::error::OUT_DIR must be a relative path inside the repo without '..' (got '$out')"; exit 1; }

template="$repo/template/cfn-template.yml"
params="$repo/config/params/$CONFIG_ENV.json"
tags="$repo/config/tags/$CONFIG_ENV.json"
src="$repo/src"

# --- Strict layout -----------------------------------------------------------
rc=0
for f in "$template" "$params" "$tags"; do
  [[ -f "$f" ]] || { echo "::error::Missing $f (required layout: template/cfn-template.yml, config/params/<env>.json, config/tags/<env>.json)"; rc=1; }
done
for f in "$repo/template/cfn-template.yaml" "$repo/template/template.yaml" "$repo/template/template.yml"; do
  [[ -f "$f" ]] && { echo "::error file=$f::The template must be named template/cfn-template.yml"; rc=1; }
done
(( rc == 0 )) || exit 1

# --- Lint ----------------------------------------------------------------------
lint_args=(--ignore-checks W3002) # local code paths are packaged at deploy time
[[ -n "${LINT_REGION:-}" ]] && lint_args+=(--regions "$LINT_REGION")
cfn-lint "${lint_args[@]}" -- "$template"

# --- Params, tags, code checks -----------------------------------------------
rm -rf "$out" && mkdir -p "$out/template"
info=$(python3 "$here/build-config.py" --template "$template" --params "$params" --tags "$tags" \
         --src-dir "$src" --out-dir "$out")
lang=$(jq -r '.lang // ""' <<<"$info")
arch=$(jq -r .arch <<<"$info")
pyver=$(jq -r '.python_version // ""' <<<"$info")
cp "$template" "$out/template/cfn-template.yml"

# --- Build src/ ----------------------------------------------------------------
case "$lang" in
  python)
    mkdir -p "$out/src"
    # Everything in src/ ships, except build/test clutter.
    tar -C "$src" --exclude='__pycache__' --exclude='*.pyc' --exclude='.venv' --exclude='tests' -cf - . |
      tar -C "$out/src" -xf -
    rm -f "$out/src/requirements.txt"
    if [[ -f "$src/requirements.txt" ]]; then
      platform=$([[ "$arch" == arm64 ]] && echo manylinux2014_aarch64 || echo manylinux2014_x86_64)
      echo "Installing src/requirements.txt for python$pyver on $platform"
      python3 -m pip install --quiet --disable-pip-version-check -r "$src/requirements.txt" -t "$out/src" \
        --platform "$platform" --implementation cp --python-version "$pyver" --only-binary=:all:
    fi
    echo "Built src/handler.py (python$pyver, $arch)"
    ;;
  go)
    mkdir -p "$out/src"
    goarch=$([[ "$arch" == arm64 ]] && echo arm64 || echo amd64)
    abs_out="$(cd "$out" && pwd)"
    (cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" \
       go build -trimpath -tags lambda.norpc -ldflags='-s -w' -o "$abs_out/src/bootstrap" .)
    chmod 755 "$out/src/bootstrap"
    echo "Built src/handler.go -> bootstrap (linux/$goarch)"
    ;;
  *) echo "No function uses Code: ../src; no code to build." ;;
esac

jq -n --arg env "$CONFIG_ENV" --arg lang "$lang" --arg arch "$arch" \
      --arg params "${params#"$repo"/}" --arg tags "${tags#"$repo"/}" \
      --arg commit "${GITHUB_SHA:-local}" \
  '{environment: $env, lang: (if $lang == "" then null else $lang end), arch: $arch,
    params_file: $params, tags_file: $tags, commit: $commit}' > "$out/build.json"

size=$(wc -c < "$out/template/cfn-template.yml")
if (( size > 46000 )); then
  echo "::warning file=$template::Template is $size bytes; the packaged template must be under 51,200."
fi

{
  echo "### Build ($CONFIG_ENV)"
  echo
  echo "- Template: \`template/cfn-template.yml\`"
  echo "- Params: \`${params#"$repo"/}\` → $(jq -r 'map(.ParameterKey) | if length == 0 then "none" else join(", ") end' "$out/parameters.json")"
  echo "- Tags: \`${tags#"$repo"/}\` → $(jq -r 'map(.Key) | if length == 0 then "none" else join(", ") end' "$out/tags.json")"
  echo "- Code: ${lang:-none}${lang:+ ($arch)}"
} >> "$summary"
echo "Bundle written to $out"
