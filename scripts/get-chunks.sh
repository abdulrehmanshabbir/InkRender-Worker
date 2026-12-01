#!/usr/bin/env bash
# Download every chunk artifact of a run into ./chunks (Join and save).
#   bash scripts/get-chunks.sh <run id>
# actions/download-artifact reads only the first page of a run's artifacts (100), so a film with more than ~99
# chunks lost the rest. This lists every page, keeps the newest artifact of each name (a re-run job uploads again),
# and downloads them a few at a time, each with retries.
set -euo pipefail
RUN="$1"
API="${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/actions"
auth=(-H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
mkdir -p chunks "$RUNNER_TEMP/art"
list="$RUNNER_TEMP/art/list.tsv"; : > "$list"
page=1
while :; do
  j=$(curl -fsSL --retry 5 --retry-all-errors "${auth[@]}" "$API/runs/$RUN/artifacts?per_page=100&page=$page")
  jq -r '.artifacts[] | select(.name | startswith("chunk-")) | select(.expired | not) | "\(.name)\t\(.id)"' <<< "$j" >> "$list"
  [ "$(jq '.artifacts | length' <<< "$j")" -lt 100 ] && break
  page=$((page + 1))
done
# the newest artifact of each name
sort -t$'\t' -k1,1 -k2,2nr "$list" | awk -F'\t' '!seen[$1]++' > "$list.u"
echo "run $RUN: $(wc -l < "$list.u") chunk artifacts on $page page(s)"
fetch() {
  local name="$1" id="$2" z="$RUNNER_TEMP/art/$1.zip"
  curl -fsSL --retry 5 --retry-all-errors -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
    "$API/artifacts/$id/zip" -o "$z"
  unzip -o -q "$z" -d chunks
  rm -f "$z"
}
export -f fetch
export API RUNNER_TEMP GH_TOKEN
tr '\t' '\n' < "$list.u" | xargs -d '\n' -n 2 -P 8 bash -c 'fetch "$1" "$2"' _
echo "downloaded: $(ls chunks | wc -l) files"
