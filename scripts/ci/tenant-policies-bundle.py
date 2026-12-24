#!/usr/bin/env python3
import os
import re
import shutil
import subprocess
import sys
import tarfile

import yaml

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
VAR = re.compile(r"(\$?)\$\{([_a-zA-Z][_a-zA-Z0-9]*)(?::=([^}]*))?\}")
KINDS = {"ValidatingPolicy": "validating", "MutatingPolicy": "mutating"}

yaml.SafeDumper.add_representer(
    str, lambda d, s: d.represent_scalar("tag:yaml.org,2002:str", s, style="|" if "\n" in s else None))


def substitute(text):
    return VAR.sub(lambda m: m.group(0)[1:] if m.group(1) else (m.group(3) or ""), text)


def build(path):
    out = subprocess.run(["kubectl", "kustomize", "--load-restrictor", "LoadRestrictionsNone", os.path.join(REPO, path)],
                         capture_output=True, text=True, check=True)
    return [d for d in yaml.safe_load_all(substitute(out.stdout)) if isinstance(d, dict)]


def kyverno_version():
    repo = yaml.safe_load(open(os.path.join(REPO, "infrastructure/base/kyverno/helmrepository.yaml")))
    hr = yaml.safe_load(open(os.path.join(REPO, "infrastructure/core/base/kyverno/helmrelease.yaml")))
    out = subprocess.run(["helm", "show", "chart", "kyverno", "--repo", repo["spec"]["url"],
                          "--version", hr["spec"]["chart"]["spec"]["version"]],
                         capture_output=True, text=True, check=True)
    return yaml.safe_load(out.stdout)["appVersion"]


def main():
    cluster, outdir = sys.argv[1], sys.argv[2]
    name = f"tenant-policies-{cluster}"
    root = os.path.join(outdir, name)
    shutil.rmtree(root, ignore_errors=True)
    counts = {}
    for path in (f"infrastructure/platform/{cluster}/kyverno-policies", f"infrastructure/platform/{cluster}/tenancy"):
        for doc in build(path):
            sub = KINDS.get(doc.get("kind"))
            if not sub:
                continue
            os.makedirs(os.path.join(root, sub), exist_ok=True)
            with open(os.path.join(root, sub, doc["metadata"]["name"] + ".yaml"), "w") as f:
                yaml.safe_dump(doc, f, sort_keys=False)
            counts[sub] = counts.get(sub, 0) + 1
    shutil.copy(os.path.join(REPO, "tenants/base/namespace.yaml"), os.path.join(root, "namespace.yaml"))
    revision = subprocess.run(["git", "-C", REPO, "rev-parse", "HEAD"], capture_output=True, text=True,
                              check=True).stdout.strip()
    with open(os.path.join(root, "VERSION"), "w") as f:
        yaml.safe_dump({"cluster": cluster, "revision": revision, "kyvernoVersion": kyverno_version(), **counts}, f)
    with tarfile.open(os.path.join(outdir, name + ".tar.gz"), "w:gz") as tar:
        tar.add(root, arcname=name)
    print(f"{name}: {counts}, revision {revision[:12]}")


if __name__ == "__main__":
    main()
