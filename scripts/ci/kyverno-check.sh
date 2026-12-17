#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TENANT="${1:?usage: kyverno-check.sh <tenant>}"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"

python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

if [[ -z "${KYVERNO_VERSION:-}" ]]; then
  read -r chart_url chart_range < <(python3 -c '
import sys, yaml
repo = yaml.safe_load(open(sys.argv[1]))
hr = yaml.safe_load(open(sys.argv[2]))
print(repo["spec"]["url"], hr["spec"]["chart"]["spec"]["version"])
' "$REPO/infrastructure/base/kyverno/helmrepository.yaml" "$REPO/infrastructure/core/base/kyverno/helmrelease.yaml")
  KYVERNO_VERSION="$(helm show chart kyverno --repo "$chart_url" --version "$chart_range" | python3 -c 'import sys, yaml; print(yaml.safe_load(sys.stdin)["appVersion"])')"
fi

if ! command -v kyverno >/dev/null 2>&1 || [[ "$(kyverno version 2>/dev/null)" != *"${KYVERNO_VERSION#v}"* ]]; then
  bin_dir="${RUNNER_TEMP:-/tmp}/kyverno-${KYVERNO_VERSION}"
  mkdir -p "$bin_dir"
  curl -sSfL "https://github.com/kyverno/kyverno/releases/download/${KYVERNO_VERSION}/kyverno-cli_${KYVERNO_VERSION}_linux_x86_64.tar.gz" \
    | tar xz -C "$bin_dir" kyverno
  export PATH="$bin_dir:$PATH"
fi

python3 "$SCRIPT_DIR/kyverno-check.py" "$TENANT"
