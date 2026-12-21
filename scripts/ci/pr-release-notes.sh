#!/usr/bin/env bash
# Posts one PR comment per updated image or chart with its upstream release notes and upgrade notes.
# DRY_RUN=true prints the comments instead of posting them.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

HEAD_BRANCH="${HEAD_BRANCH:-main}"
SOURCE_BRANCH="${SOURCE_BRANCH:-flux-image-updates}"
CONFIG="${CONFIG:-scripts/ci/release-notes.yaml}"
DRY_RUN="${DRY_RUN:-false}"
MAX_RELEASES="${MAX_RELEASES:-5}"
MAX_BODY="${MAX_BODY:-3000}"
FLAG_PATTERN='breaking|deprecat|removed|renamed|migrat|incompatib|no longer|now required|is required'

log() { echo "$*" >&2; }
ZWSP=$'\u200b'
sanitize() {
  sed -E -e 's#https?://(www\.)?github\.com/#https://redirect.github.com/#g' \
    -e "s/(^|[^[:alnum:]._%+-])@([[:alnum:]])/\1@${ZWSP}\2/g" \
    -e "s/(^|[^[:alnum:]&\/])#([0-9]+)/\1#${ZWSP}\2/g"
}
version() { grep -oE '[0-9]+(\.[0-9]+)*' <<<"$1" | head -n 1 || true; }
newer() { [[ "$1" != "$2" && $(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1) == "$1" ]]; }
conf() { yq -r ".\"$1\".$2 // \"\"" "$CONFIG"; }
image_of() { local ref=${POLICY_REPO[$1]:-}; if [[ -n "$ref" ]]; then echo "${IMAGE[$ref]:-}"; fi; }

TMP=$(mktemp)
trap 'rm -f "$TMP" "$TMP.post"' EXIT

BASE_SHA=$(git merge-base "origin/${HEAD_BRANCH}" HEAD)
REPO="${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}"
PR=$(gh pr view "$SOURCE_BRANCH" --repo "$REPO" --json number --jq .number)

declare -A POLICY_REPO IMAGE
while IFS=$'\t' read -r kind name ref; do
  if [[ "$kind" == ImagePolicy ]]; then POLICY_REPO[$name]=$ref; else IMAGE[$name]=$ref; fi
done < <(git grep -l -E '^kind: Image(Policy|Repository)$' -- apps infrastructure tenants clusters |
  xargs yq e -N 'select(.kind == "ImagePolicy" or .kind == "ImageRepository") |
    .kind + "\t" + .metadata.name + "\t" + (.spec.imageRepositoryRef.name // .spec.image)')

# The first line of each comment is a marker listing the policy@from..to keys it covers.
declare -A EXISTING_KEYS COMMENT_OF_POLICY UPDATED
mapfile -t existing < <(gh api --paginate "repos/$REPO/issues/$PR/comments" \
  --jq '.[] | select(.body | startswith("<!-- release-notes ")) | "\(.id)\t\(.body | split("\n")[0])"')
for line in "${existing[@]}"; do
  for key in $(sed -E 's/^[0-9]+\t<!-- release-notes //; s/ -->$//' <<<"$line"); do
    EXISTING_KEYS[$key]=1
    COMMENT_OF_POLICY[${key%%@*}]=${line%%$'\t'*}
  done
done

# Candidate GitHub repos, best first: the config, the image's source label, then ghcr.io/<owner>/<repo>.
source_repos() {
  local policy=$1 new=$2 repo image label
  repo=$(conf "$policy" repo)
  if [[ -n "$repo" ]]; then echo "$repo"; return; fi
  image=$(image_of "$policy")
  if [[ -z "$image" ]]; then return; fi
  label=$(docker buildx imagetools inspect "$image:$new" --format '{{json .Image}}' 2>/dev/null |
    jq -r '[.. | objects | .config?.Labels?["org.opencontainers.image.source"]? // empty] | first // empty' 2>/dev/null || true)
  if [[ "$label" =~ github\.com[/:]([^/]+)/([^/]+) ]]; then echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}"; fi
  if [[ "$image" =~ ^ghcr\.io/([^/]+)/([^/]+)$ ]]; then echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
}

# Sets releases, flagged and skipped for the releases of $1 in (old_v, new_v], skipping -rc/-beta style tags.
fetch_releases() {
  local repo=$1 prefix=$2 page batch rel tag v body shown=0
  releases=""; flagged=""; skipped=0
  for page in 1 2 3; do
    batch=$(gh api "repos/$repo/releases?per_page=100&page=$page" 2>/dev/null || echo '[]')
    if [[ $(jq length <<<"$batch") -eq 0 ]]; then break; fi
    while IFS= read -r rel; do
      tag=$(jq -r .tag_name <<<"$rel")
      if [[ -n "$prefix" && "$tag" != "$prefix"* ]]; then continue; fi
      v=$(version "${tag#"$prefix"}")
      if [[ -z "$v" ]] || ! newer "$v" "$old_v" || newer "$v" "$new_v"; then continue; fi
      body=$(jq -r '.body // ""' <<<"$rel" | tr -d '\r')
      flagged+=$(grep -i -E "$FLAG_PATTERN" <<<"$body" | sed -E 's/^[[:space:]]*[-*][[:space:]]*//' | cut -c1-220 || true)$'\n'
      if ((shown >= MAX_RELEASES)); then skipped=$((skipped + 1)); continue; fi
      shown=$((shown + 1))
      if ((${#body} > MAX_BODY)); then body="${body:0:$MAX_BODY}"$'\n\n'"… [full release notes]($(jq -r .html_url <<<"$rel"))"; fi
      releases+="<details><summary>$tag ($(jq -r '.published_at[:10]' <<<"$rel"))</summary>"$'\n\n'"$body"$'\n\n'"</details>"$'\n'
    done < <(jq -c '.[] | select(.tag_name | test("-(rc|alpha|beta|pre|dev)"; "i") | not) | {tag_name, published_at, body, html_url}' <<<"$batch")
  done
}

# Upgrading sections of a chart README for the majors in between, e.g. "#### 5.x to 6.x" when going 4 -> 6.
chart_upgrade_notes() {
  local image=$1 new=$2 old_major=$3
  command -v helm >/dev/null || return 0
  helm show readme "oci://$image" --version "$new" 2>/dev/null | awk -v old="$old_major" '
    /^#+ / {
      level = length($1)
      if (tolower($0) ~ /upgrad/) { in_sec = level; keep = 0; next }
      if (in_sec && level <= in_sec) { in_sec = 0 }
      if (in_sec) {
        keep = 0; s = $0
        while (match(s, /[0-9]+/)) { if (substr(s, RSTART, RLENGTH) + 0 > old) keep = 1; s = substr(s, RSTART + RLENGTH) }
      }
    }
    in_sec && keep' || true
}

declare -A GROUP_KEYS GROUP_POLICIES GROUP_ROW CURRENT_KEYS
while IFS=$'\t' read -r bump policy old new _count; do
  key="$policy@$old..$new"
  CURRENT_KEYS[$key]=1
  [[ -n "${EXISTING_KEYS[$key]:-}" ]] && continue
  repos=$(source_repos "$policy" "$new" | awk '!seen[$0]++' | paste -sd' ')
  group="${repos:-policy:$policy}|$(version "$old")|$(version "$new")"
  GROUP_KEYS[$group]+="$key "
  GROUP_POLICIES[$group]+="${GROUP_POLICIES[$group]:+, }$policy"
  GROUP_ROW[$group]="$bump"$'\t'"$old"$'\t'"$new"$'\t'"$repos"
done < <(scripts/ci/image-changes.sh "$BASE_SHA")

for group in "${!GROUP_KEYS[@]}"; do
  IFS=$'\t' read -r bump old new repos <<<"${GROUP_ROW[$group]}"
  policies="${GROUP_POLICIES[$group]}"
  old_v=$(version "$old"); new_v=$(version "$new")
  notes=""
  for policy in ${policies//,/}; do
    note=$(conf "$policy" note)
    [[ -n "$note" ]] && notes+="- $note"$'\n'
  done

  repo=""; releases=""; flagged=""; skipped=0
  for candidate in $repos; do
    fetch_releases "$candidate" "$(conf "${policies%%,*}" tagPrefix)"
    if [[ -n "$releases" ]]; then repo=$candidate; break; fi
  done

  image=$(image_of "${policies%%,*}")
  if [[ "$bump" == major && "$image" == */charts/* ]]; then
    chart_notes=$(chart_upgrade_notes "$image" "$new" "${old_v%%.*}")
    [[ -n "$chart_notes" ]] && notes+=$'\n'"From the chart README:"$'\n\n'"$chart_notes"$'\n'
  fi
  flagged=$(grep -v '^[[:space:]]*$' <<<"$flagged" | awk '!seen[$0]++' | head -n 15 | sed 's/^/- /' || true)

  if [[ -z "$notes$flagged$releases" ]]; then
    log "No notes for $policies ($old -> $new)"
    continue
  fi
  {
    echo "<!-- release-notes ${GROUP_KEYS[$group]% } -->"
    echo "### $policies: \`$old\` → \`$new\` ($bump)"
    [[ -n "$repo" ]] && echo "Releases: https://github.com/$repo/releases"
    if [[ -n "$notes$flagged" ]]; then
      echo; echo "#### Upgrade notes"
      [[ -n "$notes" ]] && echo "$notes"
      [[ -n "$flagged" ]] && printf 'Lines in the release notes that mention breaking changes, removals or migrations:\n%s\n' "$flagged"
    fi
    if [[ -n "$releases" ]]; then
      echo; echo "#### Release notes"; echo "$releases"
      if ((skipped)); then echo "_$skipped older releases not shown._"; fi
    fi
  } >"$TMP"
  { head -n 1 "$TMP"; tail -n +2 "$TMP" | sanitize; } | head -c 65000 >"$TMP.post"
  # A policy that already has a comment gets it updated in place; the comment covers the whole range from main.
  target=""
  for policy in ${policies//,/}; do
    target=${COMMENT_OF_POLICY[$policy]:-}
    if [[ -n "$target" ]]; then break; fi
  done
  if [[ "$DRY_RUN" == true ]]; then
    echo "${target:+(updates comment $target)}"; cat "$TMP.post"; echo; echo "----"
  elif [[ -n "$target" ]]; then
    gh api -X PATCH "repos/$REPO/issues/comments/$target" -F body=@"$TMP.post" >/dev/null
    log "Updated release notes for $policies ($old -> $new)"
  else
    gh pr comment "$PR" --repo "$REPO" --body-file "$TMP.post" >/dev/null
    log "Posted release notes for $policies ($old -> $new)"
  fi
  if [[ -n "$target" ]]; then UPDATED[$target]=1; fi
done

# Delete comments whose versions are no longer in the PR and that weren't updated above.
for line in "${existing[@]}"; do
  id=${line%%$'\t'*}
  if [[ -n "${UPDATED[$id]:-}" ]]; then continue; fi
  current=false
  for key in $(sed -E 's/^[0-9]+\t<!-- release-notes //; s/ -->$//' <<<"$line"); do
    [[ -n "${CURRENT_KEYS[$key]:-}" ]] && current=true
  done
  if [[ "$current" == false ]]; then
    if [[ "$DRY_RUN" == true ]]; then log "Would delete outdated comment $id"; else gh api -X DELETE "repos/$REPO/issues/comments/$id" >/dev/null; fi
  fi
done
