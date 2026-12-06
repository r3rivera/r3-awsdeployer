#!/usr/bin/env bash
# Fails if the "template" choice list in deploy.yml doesn't match the templates/ folder.
# (workflow_dispatch choice options are static, so this keeps them honest.)
set -euo pipefail
cd "$(dirname "$0")/.."

on_disk=$(find templates -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) \
            ! -name '*.parameters.json' -exec basename {} \; | sort)

in_workflow=$(python3 - <<'EOF'
import yaml
wf = yaml.safe_load(open(".github/workflows/deploy.yml"))
on = wf.get("on", wf.get(True))  # PyYAML parses the key `on` as True
print("\n".join(sorted(on["workflow_dispatch"]["inputs"]["template"]["options"])))
EOF
)

if [[ "$on_disk" != "$in_workflow" ]]; then
  echo "::error::Template choice list in .github/workflows/deploy.yml is out of sync with templates/"
  diff <(echo "$on_disk") <(echo "$in_workflow") --label templates/ --label deploy.yml || true
  exit 1
fi
echo "Template list in sync:"; echo "$on_disk"
