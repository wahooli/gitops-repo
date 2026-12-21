#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

OUTPUT_MODE="${OUTPUT_MODE:-github_json}"
HEAD_BRANCH="${HEAD_BRANCH:-main}"
SOURCE_BRANCH="${SOURCE_BRANCH:-flux-image-updates}"
BASE_REF="${BASE_REF:-}"
IGNORE_FILE="${IGNORE_FILE:-.e2eignore}"

log() { echo "$*" >&2; }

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
  image_rows=$(scripts/ci/image-changes.sh "$BASE_SHA" | awk -F'\t' '{printf "| %s%s | %s | `%s` | `%s` | %s |\n", ($1 == "major" ? "⚠️ " : ""), $1, $2, $3, $4, $5}')
  if [[ -n "$image_rows" ]]; then
    printf '## Updated images and charts\n| Bump | Policy | From | To | Files |\n|---|---|---|---|---|\n%s\n\n' "$image_rows"
  fi

  manual_commits=$(git log --no-merges --perl-regexp --author='^(?!fluxcdbot)' --format='- %h %s (%an)' "${BASE_SHA}..HEAD")
  if [[ -n "$manual_commits" ]]; then
    printf '## Manual commits\n%s\n\n' "$manual_commits"
  fi

  capped=$(git grep -l -E '^kind: ImagePolicy$' -- apps infrastructure tenants clusters |
    xargs yq e -N 'select(.kind == "ImagePolicy" and .spec.policy.semver.range != null) |
      "| " + .metadata.name + " | `" + .spec.policy.semver.range + "` | " + (.spec.policy.semver.range | key | head_comment) + " |"' |
    sort -u | grep -v -E '\| `(v?x\.x\.x(-x)?|>=[0-9][^ <]*|<999\.999\.999)` \|' || true)
  if [[ -n "$capped" ]]; then
    printf '<details><summary>Pinned and capped image policies (%s)</summary>\n\n| Policy | Range | Note |\n|---|---|---|\n%s\n</details>\n\n' \
      "$(grep -c . <<<"$capped")" "$capped"
  fi

  jq -r 'select(.helmreleases | length > 0) | "<details><summary>Affected HelmReleases on \(.cluster) (\(.helmreleases | length))</summary>\n", (.helmreleases[] | "- \(.)"), "</details>\n"' "$RESULTS"

  files=$(git diff --name-only "$BASE_SHA")
  printf '<details><summary>Changed files (%s)</summary>\n\n' "$(grep -c . <<<"$files" || true)"
  sed 's/^/- /' <<<"$files"
  printf '</details>\n'
fi
