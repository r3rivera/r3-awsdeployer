#!/usr/bin/env python3
"""Print what CloudFormation will do with each resource when its stack is deleted.

Reads `aws cloudformation get-template --output json` from stdin (the template
that is actually deployed, not the one in the repo) and prints a JSON object
{logical_id: policy} where policy is Delete, Retain, RetainExceptOnCreate,
Snapshot, or Conditional (DeletionPolicy is an intrinsic function).
"""
import json
import sys

from cfnlint.decode import decode_str

# Resource types whose default DeletionPolicy is Snapshot, not Delete.
SNAPSHOT_BY_DEFAULT = {"AWS::RDS::DBCluster"}

resp = json.load(sys.stdin)
body = resp["TemplateBody"]
if isinstance(body, str):  # YAML (or JSON) text; the CLI returns JSON templates already parsed
    template, matches = decode_str(body)
    if template is None:
        sys.exit(f"could not parse deployed template: {matches}")
else:
    template = body

out = {}
for logical_id, res in (template.get("Resources") or {}).items():
    policy = res.get("DeletionPolicy")
    if policy is None:
        rtype = res.get("Type", "")
        props = res.get("Properties") or {}
        if rtype in SNAPSHOT_BY_DEFAULT or (
            rtype == "AWS::RDS::DBInstance" and "DBClusterIdentifier" not in props
        ):
            policy = "Snapshot"
        else:
            policy = "Delete"
    elif not isinstance(policy, str):
        policy = "Conditional"
    out[logical_id] = policy
print(json.dumps(out))
