#!/usr/bin/env python3
"""Offline check that a repo is ready for the r3rivera/r3-awsdeployer workflows.

  python3 check-repo.py [repo-dir]

Detects the layout (strict build-deploy layout and/or stacks/<name>/ folders) and checks
what the workflows would reject, plus the caller workflows in .github/workflows/.
Needs only python3; uses cfn-lint's decoder or PyYAML to read templates when installed
(without either, template-based checks are reduced). Exits 1 if there are errors.
"""
import glob
import json
import os
import re
import sys

RESERVED_TAGS = {"managed-by", "source-repo", "deployer-protected"}
MAX_USER_TAGS = 48
GO_RUNTIMES = {"provided.al2023", "provided.al2"}
BOUNDARY = "policy/github-actions/github-actions-deployer-boundary"
REPO_REF = "r3rivera/r3-awsdeployer/.github/workflows/"
NO_AWS_WORKFLOWS = {"cfn-validate.yml"}

errors, warnings = [], []


def err(where, msg):
    errors.append(f"ERROR {where}: {msg}")


def warn(where, msg):
    warnings.append(f"WARN  {where}: {msg}")


# --- Template loading --------------------------------------------------------
def load_template(path):
    """Return the template as a dict, or None (with a warning) if it can't be parsed here."""
    try:
        from cfnlint.decode import decode

        template, matches = decode(path)
        if template is None:
            err(path, f"cannot parse template: {matches[0].message if matches else 'unknown error'}")
        return template
    except ImportError:
        pass
    try:
        import yaml
    except ImportError:
        warn(path, "install cfn-lint or PyYAML for full template checks (pip install cfn-lint)")
        return None

    class Loader(yaml.SafeLoader):
        pass

    def any_tag(loader, suffix, node):  # !Ref, !Sub, !GetAtt ... -> plain values
        if isinstance(node, yaml.ScalarNode):
            return {f"Fn::{suffix}": loader.construct_scalar(node)}
        if isinstance(node, yaml.SequenceNode):
            return {f"Fn::{suffix}": loader.construct_sequence(node, deep=True)}
        return {f"Fn::{suffix}": loader.construct_mapping(node, deep=True)}

    Loader.add_multi_constructor("!", any_tag)
    try:
        with open(path) as f:
            return yaml.load(f, Loader=Loader)  # noqa: S506 - SafeLoader subclass
    except yaml.YAMLError as e:
        err(path, f"cannot parse template: {e}")
        return None


def load_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        err(path, f"not valid JSON: {e}")
        return None


def scalar_ok(v, allow_list):
    if isinstance(v, (str, int, float, bool)):
        return True
    return allow_list and isinstance(v, list) and all(isinstance(x, (str, int, float)) for x in v)


# --- Template rules (both layouts) -------------------------------------------
def check_template_rules(path, template):
    resources = template.get("Resources") or {}
    if not resources:
        err(path, "template has no Resources")
    for lid, res in resources.items():
        if not isinstance(res, dict):
            continue
        rtype, props = res.get("Type", ""), res.get("Properties") or {}
        if rtype in ("AWS::IAM::User", "AWS::IAM::Group", "AWS::IAM::AccessKey",
                     "AWS::IAM::OIDCProvider", "AWS::IAM::SAMLProvider", "AWS::IAM::UserToGroupAddition"):
            err(path, f"{lid}: {rtype} is not allowed by the deployer role")
        if rtype in ("AWS::IAM::Role", "AWS::IAM::ManagedPolicy", "AWS::IAM::InstanceProfile"):
            if props.get("Path") != "/workload/":
                err(path, f"{lid}: {rtype} needs Path: /workload/")
        if rtype == "AWS::IAM::Role" and BOUNDARY not in json.dumps(props.get("PermissionsBoundary", "")):
            err(path, f"{lid}: role needs PermissionsBoundary ...:{BOUNDARY}")
        for arn in props.get("ManagedPolicyArns") or []:
            s = json.dumps(arn)
            if "AdministratorAccess" in s or "IAMFullAccess" in s or "job-function/" in s:
                err(path, f"{lid}: managed policy {s} is not allowed by the deployer role")
        if "deployer-protected" in json.dumps(props.get("Tags", "")):
            err(path, f"{lid}: the deployer can't set the deployer-protected tag")
        if rtype in ("AWS::S3::Bucket", "AWS::DynamoDB::Table", "AWS::Logs::LogGroup", "AWS::RDS::DBCluster"):
            if res.get("DeletionPolicy") != "Retain" or res.get("UpdateReplacePolicy") != "Retain":
                warn(path, f"{lid}: stateful resources should use DeletionPolicy and UpdateReplacePolicy: Retain")


# --- Strict layout -----------------------------------------------------------
def check_strict(repo):
    tpath = os.path.join(repo, "template", "cfn-template.yml")
    for wrong in ("cfn-template.yaml", "template.yaml", "template.yml"):
        if os.path.isfile(os.path.join(repo, "template", wrong)):
            err(f"template/{wrong}", "the template must be named template/cfn-template.yml")
    if not os.path.isfile(tpath):
        err("template/cfn-template.yml", "missing")
        return

    params_envs = {os.path.basename(p)[:-5] for p in glob.glob(os.path.join(repo, "config/params/*.json"))}
    tags_envs = {os.path.basename(p)[:-5] for p in glob.glob(os.path.join(repo, "config/tags/*.json"))}
    if not params_envs:
        err("config/params/", "no <environment>.json files (e.g. config/params/production.json)")
    for env in sorted(params_envs ^ tags_envs):
        have, missing = ("params", "tags") if env in params_envs else ("tags", "params")
        err(f"config/{missing}/{env}.json", f"missing (config/{have}/{env}.json exists; both are required)")
    for env in sorted(params_envs | tags_envs):
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", env):
            err(f"config/*/{env}.json", "environment names use letters, digits, '-' and '_'")

    template = load_template(tpath)
    declared = (template or {}).get("Parameters") or {}

    for env in sorted(params_envs):
        p = f"config/params/{env}.json"
        data = load_json(os.path.join(repo, p))
        if data is None:
            continue
        if not isinstance(data, dict):
            err(p, 'must be a flat JSON object like {"ParamName": "value"}')
            continue
        for k, v in data.items():
            if not scalar_ok(v, allow_list=True):
                err(p, f"'{k}': value must be a string, number, boolean or list of strings")
            if template is not None and k not in declared:
                err(p, f"'{k}' is not a parameter of template/cfn-template.yml")
        if template is not None:
            for k, spec in declared.items():
                if k not in data and "Default" not in (spec or {}):
                    warn(p, f"parameter '{k}' has no Default and no value (fine only if passed in parameter-overrides)")

    for env in sorted(tags_envs):
        p = f"config/tags/{env}.json"
        data = load_json(os.path.join(repo, p))
        if data is None:
            continue
        if not isinstance(data, dict):
            err(p, 'must be a flat JSON object like {"TagKey": "value"}')
            continue
        if len(data) > MAX_USER_TAGS:
            err(p, f"{len(data)} tags; at most {MAX_USER_TAGS}")
        for k, v in data.items():
            if k in RESERVED_TAGS or k.lower().startswith("aws:"):
                err(p, f"tag '{k}' is reserved")
            elif not 1 <= len(k) <= 128:
                err(p, f"tag key '{k}' must be 1-128 characters")
            if not scalar_ok(v, allow_list=False):
                err(p, f"tag '{k}': value must be a string, number or boolean")
            elif len(str(v)) > 256:
                err(p, f"tag '{k}': value longer than 256 characters")

    src = os.path.join(repo, "src")
    has_py, has_go = os.path.isfile(os.path.join(src, "handler.py")), os.path.isfile(os.path.join(src, "handler.go"))
    if has_py and has_go:
        err("src/", "has both handler.py and handler.go; keep one")
    if has_go:
        for f in ("go.mod", "go.sum"):
            if not os.path.isfile(os.path.join(src, f)):
                (err if f == "go.mod" else warn)(f"src/{f}", "missing (run go mod tidy in src/ and commit it)")
        with open(os.path.join(src, "handler.go")) as f:
            if not re.search(r"^package main\b", f.read(), re.M):
                err("src/handler.go", "must be package main")

    if template is None:
        if not os.path.isfile(tpath):
            return
        with open(tpath) as f:  # fallback: just the code paths
            for m in re.finditer(r"^\s*(?:Code|CodeUri):\s*([^\s#{!]+)\s*$", f.read(), re.M):
                if not m.group(1).startswith("s3://") and os.path.normpath(m.group(1)) != "../src":
                    err("template/cfn-template.yml", f"local code path must be ../src (got '{m.group(1)}')")
        return

    check_template_rules("template/cfn-template.yml", template)
    globals_fn = (template.get("Globals") or {}).get("Function") or {}
    users, runtimes, archs = [], set(), set()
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
            continue
        if os.path.normpath(code) != "../src":
            err("template/cfn-template.yml", f"{lid}: local code path must be ../src (got '{code}')")
            continue
        users.append(lid)
        rt, handler = merged.get("Runtime"), merged.get("Handler")
        runtimes.add(str(rt))
        archs.add(json.dumps(merged.get("Architectures", ["x86_64"])))
        if has_py and not (isinstance(handler, str) and re.fullmatch(r"handler\.[A-Za-z_]\w*", handler)):
            err("template/cfn-template.yml", f"{lid}: Handler must be handler.<function> (got '{handler}')")
        if has_py and not str(rt).startswith("python"):
            err("template/cfn-template.yml", f"{lid}: src/handler.py needs Runtime pythonX.Y (got '{rt}')")
        if has_go and rt not in GO_RUNTIMES:
            err("template/cfn-template.yml", f"{lid}: src/handler.go needs Runtime provided.al2023 (got '{rt}')")
    if users and not (has_py or has_go):
        err("src/", f"{', '.join(users)} use Code: ../src but there is no src/handler.py or src/handler.go")
    if len(runtimes) > 1:
        err("template/cfn-template.yml", f"functions using ../src need one Runtime (got {sorted(runtimes)})")
    if len(archs) > 1:
        err("template/cfn-template.yml", f"functions using ../src need one Architectures value (got {sorted(archs)})")
    if (has_py or has_go) and not users:
        warn("src/", "a handler exists but no function uses Code: ../src; it won't be built")


# --- stacks/ layout ----------------------------------------------------------
def check_stacks(repo):
    for d in sorted(glob.glob(os.path.join(repo, "stacks", "*", ""))):
        name = os.path.relpath(d, repo).rstrip("/")
        tpath = os.path.join(d, "template.yaml")
        if not os.path.isfile(tpath):
            err(name, "has no template.yaml")
            continue
        pfile = os.path.join(d, "parameters.json")
        if os.path.isfile(pfile):
            data = load_json(pfile)
            if data is not None and not (isinstance(data, list) and all(
                    isinstance(x, dict) and "ParameterKey" in x and "ParameterValue" in x for x in data)):
                err(f"{name}/parameters.json", 'must be [{"ParameterKey": ..., "ParameterValue": ...}]')
        template = load_template(tpath)
        if template is not None:
            check_template_rules(f"{name}/template.yaml", template)


# --- Caller workflows ----------------------------------------------------------
def check_workflows(repo):
    files = sorted(glob.glob(os.path.join(repo, ".github/workflows/*.y*ml")))
    used = False
    for path in files:
        rel = os.path.relpath(path, repo)
        with open(path) as f:
            text = f.read()
        refs = re.findall(re.escape(REPO_REF) + r"([\w.-]+)@(\S+)", text)
        if not refs:
            continue
        used = True
        for wf, ref in refs:
            if not re.fullmatch(r"v\d+(\.\d+){0,2}", ref):
                err(rel, f"{wf}@{ref}: pin a release tag like @v1 (branches and SHAs fail the role's trust policy)")
            if wf not in NO_AWS_WORKFLOWS and not re.search(r"id-token:\s*write", text):
                err(rel, f"{wf}: the calling job must grant permissions id-token: write")
            if wf not in NO_AWS_WORKFLOWS and "role-arn:" not in text:
                err(rel, f"{wf}: pass role-arn: ${{{{ vars.AWS_ROLE_ARN }}}}")
        if re.search(r"aws-access-key-id|AWS_SECRET_ACCESS_KEY", text):
            err(rel, "uses AWS keys; the workflows use OIDC, remove the keys")
        if "stack-name:" in text and "github.event.repository.name" not in text:
            warn(rel, "prefix stack-name with ${{ github.event.repository.name }}; stack names are shared across repos")
    if not used:
        warn(".github/workflows/", f"no workflow calls {REPO_REF}*.yml@v1 yet")


def main():
    repo = sys.argv[1] if len(sys.argv) > 1 else "."
    strict = any(os.path.exists(os.path.join(repo, p)) for p in ("template", "config"))
    stacks = os.path.isdir(os.path.join(repo, "stacks"))
    if not strict and not stacks:
        err(repo, "no deploy layout found: add template/cfn-template.yml + config/ (build-deploy.yml) "
                  "or stacks/<name>/template.yaml (cfn-deploy.yml)")
    if strict:
        check_strict(repo)
    if stacks:
        check_stacks(repo)
    check_workflows(repo)
    layout = " + ".join(n for n, on in (("strict (build-deploy.yml)", strict), ("stacks/ (cfn-deploy.yml)", stacks)) if on)
    for line in errors + warnings:
        print(line)
    print(f"{len(errors)} error(s), {len(warnings)} warning(s); layout: {layout or 'none'}")
    return 1 if errors else 0


sys.exit(main())
