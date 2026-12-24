#!/usr/bin/env bash
set -euo pipefail

BUNDLE="${1:?usage: tenant-policies-smoke.sh <bundle-dir>}"
FIXTURES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tenant-policies-smoke"
VERSION="$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["kyvernoVersion"])' "$BUNDLE/VERSION")"

if ! command -v kyverno >/dev/null 2>&1 || [[ "$(kyverno version 2>/dev/null)" != *"${VERSION#v}"* ]]; then
  bin_dir="${RUNNER_TEMP:-/tmp}/kyverno-${VERSION}"
  mkdir -p "$bin_dir"
  curl -sSfL "https://github.com/kyverno/kyverno/releases/download/${VERSION}/kyverno-cli_${VERSION}_linux_x86_64.tar.gz" \
    | tar xz -C "$bin_dir" kyverno
  export PATH="$bin_dir:$PATH"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
python3 - "$BUNDLE/namespace.yaml" "$work/values.yaml" <<'PY'
import sys, yaml
text = open(sys.argv[1]).read().replace("${tenant_name}", "smoke").replace("${tenant_vm_account_id}", "0")
ns = yaml.safe_load(text)
yaml.safe_dump({"apiVersion": "cli.kyverno.io/v1alpha1", "kind": "Value", "metadata": {"name": "values"},
                "namespaceSelector": [{"name": "smoke", "labels": ns["metadata"]["labels"]}]}, open(sys.argv[2], "w"))
PY

summary() {
  { kyverno apply "$BUNDLE/validating" --resource "$1" --values-file "$work/values.yaml" --remove-color 2>&1 || true; } \
    | grep -E '^pass:' | tail -1
}
allowed="$(summary "$FIXTURES/allowed.yaml")"
denied="$(summary "$FIXTURES/denied.yaml")"
echo "allowed: ${allowed:-no summary}"
echo "denied:  ${denied:-no summary}"
[[ "$allowed" =~ fail:\ 0,.*error:\ 0 ]] && [[ "$denied" =~ fail:\ [1-9].*error:\ 0 ]]
