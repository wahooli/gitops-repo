#!/usr/bin/env bash
# Gives a project its own S3 key on SeaweedFS, the same in every cluster. Prints no key.

set -euo pipefail

if (( $# < 2 )); then
  echo "Usage: CONTEXTS='<kubectl context> <another>' $0 <name> <bucket>..." >&2
  exit 1
fi
name="$1"
buckets="$(jq -cn '$ARGS.positional' --args "${@:2}")"
read -ra contexts <<< "${CONTEXTS:?has to name the kubectl contexts of all the clusters that mirror the buckets}"
seaweedfs() { kubectl --context "$context" -n seaweedfs "$@"; }
random() { head -c 200 /dev/urandom | base64 -w0 | tr -dc 'A-Za-z0-9' | cut -c "1-$1"; }
fail() { echo "$1; nothing was changed" >&2; exit 1; }

declare -A identities
sse=""
for context in "${contexts[@]}"; do
  held="$(seaweedfs get secret seaweedfs-s3-config --ignore-not-found -o json)"
  if [[ -n "$held" ]]; then
    identities[$context]="$(jq -r '.data["s3.json"] | @base64d' <<< "$held")"
    key="$(jq -r '.data["sse-key"] | @base64d' <<< "$held")"
    [[ -z "$sse" || "$sse" == "$key" ]] || fail "The clusters' sse-keys differ"
    sse="$key"
  else
    # from before it was a Secret
    identities[$context]="$(seaweedfs get configmap seaweedfs-s3-config -o json | jq -r '.data["s3.json"]')"
  fi
  # an s3.json without identities lets anyone in
  jq -e --arg name "$name" '(.identities | length > 0) and all(.identities[]; .name != $name)' <<< "${identities[$context]}" > /dev/null ||
    fail "$context has no identities, or $name already"
done
sse="${sse:-$(random 40)}"
access="$(random 20)" secret="$(random 40)"
export access secret

for context in "${contexts[@]}"; do
  jq --arg name "$name" --argjson buckets "$buckets" '
      .identities += [{$name, credentials: [{accessKey: env.access, secretKey: env.secret}],
        actions: [$buckets[] as $bucket | ("Read", "Write", "List") | "\(.):\($bucket)"]}]' <<< "${identities[$context]}" |
    kubectl create secret generic seaweedfs-s3-config --from-file=s3.json=/dev/stdin --from-file=sse-key=<(printf %s "$sse") --dry-run=client -o yaml |
    seaweedfs apply --server-side -f -
done
