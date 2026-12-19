#!/usr/bin/env bash
# Renders every cluster's Flux Kustomization tree offline at the base commit and in the working tree,
# and reports the clusters whose rendered objects differ and the HelmReleases those changes touch.
set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

OUTPUT_MODE="${OUTPUT_MODE:-github_json}"
HEAD_BRANCH="${HEAD_BRANCH:-main}"
SOURCE_BRANCH="${SOURCE_BRANCH:-flux-image-updates}"
BASE_REF="${BASE_REF:-}"
IGNORE_FILE="${IGNORE_FILE:-.e2eignore}"

log() { echo "$*" >&2; }

# Empty (a branch push), all-zero or unknown (a force-push) compares the whole branch with the default
# branch, and on the default branch itself, where that is HEAD, with the previous commit.
if [[ ! "$BASE_REF" =~ [^0] ]] || ! git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null; then
  BASE_REF="origin/${HEAD_BRANCH}"
  if [[ $(git merge-base "$BASE_REF" HEAD) == $(git rev-parse HEAD) ]]; then
    BASE_REF="HEAD^"
  fi
fi
BASE_SHA=$(git merge-base "$BASE_REF" HEAD)
log "Comparing the working tree with $BASE_REF (merge base ${BASE_SHA:0:12})"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/base"
git archive "$BASE_SHA" | tar -x -C "$WORK/base"

IGNORES=()
if [[ -f "$IGNORE_FILE" ]]; then
  mapfile -t IGNORES < <(sed 's/#.*//; s/[[:space:]]*$//' "$IGNORE_FILE" | grep . || true)
fi

is_ignored() {
  local pattern
  for pattern in "${IGNORES[@]}"; do
    # shellcheck disable=SC2053
    [[ $1 == $pattern ]] && return 0
  done
  return 1
}

# render_tree ROOT ENTRY OUT LABEL: builds the Flux Kustomization in ENTRY against the tree at ROOT, then every
# Kustomization the build creates that reads the same source, and appends each object to OUT as a JSON line.
# Kustomizations with any other source (another repository, a tenant's own repo) are left out.
render_tree() {
  local root=$1 out=$3 label=$4 source="" n=0
  local -a queue=("$2")
  local -A seen=()
  : >"$out"
  while ((${#queue[@]})); do
    local ks_file=${queue[0]}
    queue=("${queue[@]:1}")
    local name ns path ref
    IFS='|' read -r name ns path ref < <(yq -r '
      (.metadata.namespace // "flux-system") as $ns |
      [.metadata.name, $ns, (.spec.path // "" | sub("^\./"; "") | sub("/$"; "")),
       .spec.sourceRef.kind + "/" + (.spec.sourceRef.namespace // $ns) + "/" + .spec.sourceRef.name] | join("|")' "$ks_file")
    [[ -n "${seen[$ns/$name]:-}" ]] && continue
    seen[$ns/$name]=1
    source=${source:-$ref}
    if [[ "$ref" != "$source" ]]; then
      log "  $label: skip $ns/$name, its source $ref is not this repository"
      continue
    fi
    if is_ignored "$path"; then
      log "  $label: skip $ns/$name, $path is listed in $IGNORE_FILE"
      continue
    fi
    if ! flux build kustomization "$name" -n "$ns" --path "$root/$path" --kustomization-file "$ks_file" \
        --dry-run >"$WORK/rendered.yaml" 2>"$WORK/build.err"; then
      log "  $label: build of $ns/$name failed:"
      cat "$WORK/build.err" >&2
      return 1
    fi
    yq -o=json -I=0 'select(. != null)' "$WORK/rendered.yaml" >"$WORK/rendered.jsonl"
    cat "$WORK/rendered.jsonl" >>"$out"
    while IFS= read -r child; do
      n=$((n + 1))
      echo "$child" >"$WORK/ks-$n.json"
      queue+=("$WORK/ks-$n.json")
    done < <(jq -c 'select((.apiVersion | startswith("kustomize.toolkit.fluxcd.io/")) and .kind == "Kustomization")' \
      "$WORK/rendered.jsonl")
  done
}

# Objects are keyed by API group, kind, namespace and name, so an apiVersion bump alone is a change, not a
# remove and an add. A HelmRelease counts as changed when it, a valuesFrom object or its chart source changed.
DIFF_JQ='
  def key: (.apiVersion | split("/") | if length > 1 then .[0] + "/" else "" end) + .kind
           + "/" + (.metadata.namespace // "") + "/" + .metadata.name;
  def by_key: map({key: key, value: .}) | from_entries;
  def ref($ns): "\(.kind)/\(.namespace // $ns)/\(.name)";
  ($base | by_key) as $b | ($head | by_key) as $h
  | [$h | keys[] | select($b[.] != $h[.])] as $changed
  | [$b | keys[] | select($h[.] == null)] as $removed
  | ([$changed[] | $h[.] | {key: "\(.kind)/\(.metadata.namespace // "")/\(.metadata.name)", value: true}]
     | from_entries) as $touched
  | [$h[]
     | select(.kind == "HelmRelease" and (.apiVersion | startswith("helm.toolkit.fluxcd.io/")))
     | .metadata.namespace as $ns
     | select(["HelmRelease/\($ns)/\(.metadata.name)",
               (.spec.valuesFrom[]? | ref($ns)),
               (.spec.chart.spec.sourceRef // empty | ref($ns)),
               (.spec.chartRef // empty | ref($ns))] | any(.[]; $touched[.]))
     | .metadata.name] | unique as $helmreleases
  | {changed: $changed, removed: $removed, helmreleases: $helmreleases}'

group_start() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then log "::group::$1"; else log "--- $1"; fi; }
group_end() { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then log "::endgroup::"; fi; }

RESULTS="$WORK/results.jsonl"
: >"$RESULTS"
while IFS= read -r entry; do
  cluster_dir=$(dirname "$(dirname "$entry")")
  cluster=$(basename "$cluster_dir")
  group_start "Cluster $cluster"

  yq -o=json -I=0 'select(.kind == "Kustomization")' "$entry" >"$WORK/entry-head.json"
  render_tree "$REPO_ROOT" "$WORK/entry-head.json" "$WORK/$cluster-head.jsonl" head

  if [[ -f "$WORK/base/$entry" ]]; then
    yq -o=json -I=0 'select(.kind == "Kustomization")' "$WORK/base/$entry" >"$WORK/entry-base.json"
    if ! render_tree "$WORK/base" "$WORK/entry-base.json" "$WORK/$cluster-base.jsonl" base; then
      log "  base: does not build, so everything in $cluster counts as changed"
      : >"$WORK/$cluster-base.jsonl"
    fi
  else
    : >"$WORK/$cluster-base.jsonl"
  fi

  result=$(jq -n -c --arg cluster "$cluster" \
    --slurpfile base "$WORK/$cluster-base.jsonl" --slurpfile head "$WORK/$cluster-head.jsonl" \
    "$DIFF_JQ"' | {cluster: $cluster} + .')
  echo "$result" >>"$RESULTS"
  jq -r '"  changed: \(.changed | length), removed: \(.removed | length), helmreleases: \(.helmreleases | join(" "))",
         (.changed[] | "    ~ \(.)"), (.removed[] | "    - \(.)")' <<<"$result" >&2
  group_end
done < <(find . -path ./.git -prune -o -path '*/flux-system/gotk-sync.yaml' -print | sed 's|^\./||' | sort)

if [[ "$OUTPUT_MODE" == "github_json" ]]; then
  matrix='[]'
  while IFS= read -r result; do
    cluster=$(jq -r .cluster <<<"$result")
    if [[ ! -f "local-clusters/$cluster/k3d-config.yaml" ]]; then
      log "Skipping $cluster: no k3d config"
      continue
    fi
    flux_version=$(yq -r 'select(.kind == "Namespace") | .metadata.labels."app.kubernetes.io/version"' \
      "clusters/$cluster/flux-system/gotk-components.yaml" 2>/dev/null || true)
    matrix=$(jq -c --arg v "${flux_version:-latest}" --argjson r "$result" \
      '. + [{tenant: $r.cluster, flux_version: $v, helmreleases: $r.helmreleases}]' <<<"$matrix")
  done < <(jq -c 'select((.changed | length) + (.removed | length) > 0)' "$RESULTS")
  log "test_matrix=$matrix"
  echo "test_matrix=$matrix" >>"${GITHUB_OUTPUT:-/dev/stdout}"

elif [[ "$OUTPUT_MODE" == "pr_description" ]]; then
  affected=$(jq -r 'select(.helmreleases | length > 0) | "### Cluster: \(.cluster)", (.helmreleases[] | "- \(.)")' "$RESULTS")
  if [[ -n "$affected" ]]; then
    printf '## Affected HelmReleases\n%s\n\n' "$affected"
  fi

  changed_images=()
  parsing_images=false
  while IFS= read -r line; do
    if [[ "$line" == "Images:" ]]; then
      parsing_images=true
    elif [[ "$parsing_images" == true && "$line" == -* ]]; then
      changed_images+=("$line")
    else
      parsing_images=false
    fi
  done < <(git log "origin/${HEAD_BRANCH}..${SOURCE_BRANCH}" --format="%B")
  if ((${#changed_images[@]})); then
    printf '## Updated images\n'
    printf '%s\n' "${changed_images[@]}"
    printf '\n'
  fi

  echo "## Changed files"
  git diff --name-only "$BASE_SHA" | sed 's/^/- /'
fi
