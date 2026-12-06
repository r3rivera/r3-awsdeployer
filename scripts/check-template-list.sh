#!/usr/bin/env bash
# Fails if the "template" choice list in deploy.yml or delete.yml doesn't match the templates/ folder.
# (workflow_dispatch choice options are static, so this keeps them honest.)
set -euo pipefail
cd "$(dirname "$0")/.."

on_disk=$(find templates -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) \
            ! -name '*.parameters.json' -exec basename {} \; | sort)

rc=0
for wf in .github/workflows/deploy.yml .github/workflows/delete.yml; do
  in_workflow=$(python3 - "$wf" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))  # PyYAML parses the key `on` as True
print("\n".join(sorted(on["workflow_dispatch"]["inputs"]["template"]["options"])))
PY
)
  if [[ "$on_disk" != "$in_workflow" ]]; then
    echo "::error file=$wf::Template choice list in $wf is out of sync with templates/"
    diff <(echo "$on_disk") <(echo "$in_workflow") --label templates/ --label "$wf" || true
    rc=1
  fi
done
(( rc == 0 )) && { echo "Template lists in sync:"; echo "$on_disk"; }
exit "$rc"
