#!/usr/bin/env bash
# Fails if a workflow's workflow_dispatch choice input doesn't list exactly the stack folders
# under a directory (choice options are static, so this keeps dropdowns honest).
#
# Usage: check-stack-list.sh <stacks-root> <input-name> <workflow-file>...
#   e.g. check-stack-list.sh stacks stack .github/workflows/deploy.yml .github/workflows/delete.yml
set -euo pipefail
root="${1:?stacks root}"; input="${2:?input name}"; shift 2
(( $# )) || { echo "::error::No workflow files given"; exit 1; }

on_disk=$(find "$root" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort)

rc=0
for wf in "$@"; do
  in_workflow=$(python3 - "$wf" "$input" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))  # PyYAML parses the key `on` as True
print("\n".join(sorted(on["workflow_dispatch"]["inputs"][sys.argv[2]]["options"])))
PY
) || { echo "::error file=$wf::No workflow_dispatch choice input '$input' in $wf"; rc=1; continue; }
  if [[ "$on_disk" != "$in_workflow" ]]; then
    echo "::error file=$wf::'$input' options in $wf are out of sync with $root/"
    diff <(echo "$on_disk") <(echo "$in_workflow") --label "$root/" --label "$wf" || true
    rc=1
  fi
done
(( rc == 0 )) && { echo "'$input' options in sync with $root/:"; echo "$on_disk"; }
exit "$rc"
