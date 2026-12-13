#!/usr/bin/env python3
"""Check a strict-layout repo's template against its config files and write the
deploy inputs. Used by cfn-build.sh; needs cfn-lint (for its CloudFormation YAML decoder).

  build-config.py --template T --params P --tags G --src-dir S --out-dir O

Reads:
  T  template/cfn-template.yml
  P  config/params/<env>.json  flat object {"ParamName": value}
  G  config/tags/<env>.json    flat object {"TagKey": value}
  PARAM_OVERRIDES (env)        optional Key=Value lines, added to / replacing P

Writes O/parameters.json ([{"ParameterKey","ParameterValue"}]) and O/tags.json
([{"Key","Value"}]), then prints a JSON object on stdout describing the code to build:
  {"lang": "python"|"go"|null, "arch": "x86_64"|"arm64", "python_version": "3.13"|null}

Fails (exit 1, one ::error:: line per problem) on anything the strict layout forbids.
"""
import argparse
import json
import os
import re
import sys

from cfnlint.decode import decode

# Stack tags the deployer sets itself, or that the deployer role's boundary forbids.
RESERVED_TAGS = {"managed-by", "source-repo", "deployer-protected"}
MAX_USER_TAGS = 50 - 2  # CloudFormation allows 50 stack tags; managed-by and source-repo take two
CODE_PATH = "../src"  # the only local code path allowed, relative to template/
GO_RUNTIMES = {"provided.al2023", "provided.al2"}

errors = []


def error(msg, file=None):
    errors.append(f"::error file={file}::{msg}" if file else f"::error::{msg}")


def load_object(path, what):
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        error(f"{what} is not valid JSON: {e}", path)
        return {}
    if not isinstance(data, dict):
        error(f'{what} must be a JSON object like {{"Key": "value"}}', path)
        return {}
    return data


def as_string(value, key, path):
    """Parameter/tag values may be strings, numbers, booleans or (params only) lists of strings."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (str, int, float)):
        return str(value)
    if isinstance(value, list) and all(isinstance(v, (str, int, float)) for v in value):
        return ",".join(str(v) for v in value)  # CommaDelimitedList / List<...>
    error(f"'{key}': value must be a string, number, boolean or list of strings", path)
    return None


def main():
    ap = argparse.ArgumentParser()
    for name in ("template", "params", "tags", "src-dir", "out-dir"):
        ap.add_argument(f"--{name}", required=True)
    a = ap.parse_args()

    template, matches = decode(a.template)
    if template is None:
        for m in matches:
            error(f"cannot parse template: {m.message}", a.template)
        return None
    if not isinstance(template, dict):
        error("template is not a mapping", a.template)
        return None

    # --- Parameters ---------------------------------------------------------
    declared = template.get("Parameters") or {}
    values = {}
    for key, raw in load_object(a.params, "params file").items():
        if key not in declared:
            error(f"'{key}' is not a parameter of {a.template}", a.params)
            continue
        value = as_string(raw, key, a.params)
        if value is not None:
            values[key] = value
    for line in os.environ.get("PARAM_OVERRIDES", "").splitlines():
        line = line.strip()
        if not line:
            continue
        key, sep, value = line.partition("=")
        if not sep or not re.fullmatch(r"[A-Za-z0-9]+", key):
            error(f"bad parameter override '{key}' (expected Key=Value, Key alphanumeric)")
        elif key not in declared:
            error(f"parameter override '{key}' is not a parameter of {a.template}")
        else:
            values[key] = value
    for key, spec in declared.items():
        if key not in values and "Default" not in (spec or {}):
            error(f"parameter '{key}' has no Default and no value in {a.params}", a.params)

    # --- Tags ---------------------------------------------------------------
    tags = {}
    for key, raw in load_object(a.tags, "tags file").items():
        if key in RESERVED_TAGS or key.lower().startswith("aws:"):
            error(f"tag '{key}' is reserved; remove it", a.tags)
            continue
        if not 1 <= len(key) <= 128:
            error(f"tag key '{key}' must be 1-128 characters", a.tags)
            continue
        if isinstance(raw, list):
            error(f"tag '{key}': value must be a string, number or boolean", a.tags)
            continue
        value = as_string(raw, key, a.tags)
        if value is None:
            continue
        if len(value) > 256:
            error(f"tag '{key}': value is longer than 256 characters", a.tags)
            continue
        tags[key] = value
    if len(tags) > MAX_USER_TAGS:
        error(f"{len(tags)} tags; at most {MAX_USER_TAGS} are allowed", a.tags)

    info = code_info(template, a)
    if not errors:
        os.makedirs(a.out_dir, exist_ok=True)
        with open(os.path.join(a.out_dir, "parameters.json"), "w") as f:
            json.dump([{"ParameterKey": k, "ParameterValue": v} for k, v in sorted(values.items())], f, indent=2)
        with open(os.path.join(a.out_dir, "tags.json"), "w") as f:
            json.dump([{"Key": k, "Value": v} for k, v in sorted(tags.items())], f, indent=2)
    return info


def code_info(template, a):
    """Check functions whose code is built from src/ and say what to build."""
    globals_fn = (template.get("Globals") or {}).get("Function") or {}
    runtimes, archs, handlers = set(), set(), {}
    for lid, res in (template.get("Resources") or {}).items():
        if not isinstance(res, dict):
            continue
        rtype, props = res.get("Type"), res.get("Properties") or {}
        if rtype == "AWS::Lambda::Function":
            code, merged = props.get("Code"), props
        elif rtype == "AWS::Serverless::Function":
            code, merged = props.get("CodeUri", globals_fn.get("CodeUri")), {**globals_fn, **props}
        else:
            continue
        if not isinstance(code, str) or code.startswith("s3://"):
            continue  # inline ZipFile, S3 location, image or intrinsic: nothing to build
        if os.path.normpath(code) != CODE_PATH:
            error(f"{lid}: local code path must be {CODE_PATH} (got '{code}'); code lives in src/", a.template)
            continue
        runtime = merged.get("Runtime")
        if not isinstance(runtime, str):
            error(f"{lid}: Runtime must be set to a plain string", a.template)
            continue
        runtimes.add(runtime)
        arch = merged.get("Architectures", ["x86_64"])
        archs.add(arch[0] if isinstance(arch, list) and len(arch) == 1 and isinstance(arch[0], str) else repr(arch))
        handlers[lid] = merged.get("Handler")

    has_py = os.path.isfile(os.path.join(a.src_dir, "handler.py"))
    has_go = os.path.isfile(os.path.join(a.src_dir, "handler.go"))
    info = {"lang": None, "arch": "x86_64", "python_version": None}
    if has_py and has_go:
        error(f"{a.src_dir} has both handler.py and handler.go; keep one", a.src_dir)
    if not handlers:
        if has_py or has_go:
            print(f"::warning::{a.src_dir} has a handler but no function uses Code: {CODE_PATH}; nothing built",
                  file=sys.stderr)
        return info
    if not (has_py or has_go):
        error(f"functions use Code: {CODE_PATH} but there is no {a.src_dir}/handler.py or handler.go")
        return info

    if len(archs) > 1 or not archs <= {"x86_64", "arm64"}:
        error(f"functions using {CODE_PATH} must share one Architectures value, x86_64 or arm64 (got {sorted(archs)})",
              a.template)
    info["arch"] = next(iter(archs))

    if has_py:
        info["lang"] = "python"
        versions = {r[len("python"):] for r in runtimes if r.startswith("python")}
        if versions != {r[len("python"):] for r in runtimes} or len(versions) != 1:
            error(f"src/handler.py: every function using {CODE_PATH} needs the same pythonX.Y Runtime "
                  f"(got {sorted(runtimes)})", a.template)
        else:
            info["python_version"] = versions.pop()
        for lid, h in handlers.items():
            if not (isinstance(h, str) and re.fullmatch(r"handler\.[A-Za-z_][A-Za-z0-9_]*", h)):
                error(f"{lid}: Handler must be handler.<function> for src/handler.py (got '{h}')", a.template)
    elif has_go:
        info["lang"] = "go"
        if not runtimes <= GO_RUNTIMES:
            error(f"src/handler.go: functions using {CODE_PATH} need Runtime provided.al2023 "
                  f"(got {sorted(runtimes)})", a.template)
        if not os.path.isfile(os.path.join(a.src_dir, "go.mod")):
            error(f"src/handler.go needs {a.src_dir}/go.mod", a.src_dir)
    return info


info = main()
if errors:
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)
print(json.dumps(info))
