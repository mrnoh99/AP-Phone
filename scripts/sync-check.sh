#!/usr/bin/env bash
# 원본(AllPlayer, AllPlayerRemote)에서 기준 커밋(docs/sync-base.txt) 이후 바뀐 파일을 보여 준다.
# AP-Phone 의 Sources/ 는 AllPlayer 의 Sources/, RemoteKit/ 은 AllPlayerRemote 의 AppleMusicRemote/ 에서 가져온 것이다.
# 이 저장소의 파일은 직접 고친 부분이 있어 통째로 덮어쓰지 않는다 — 바뀐 파일의 diff 를 보고 필요한 것만 옮긴다.
#
#   scripts/sync-check.sh            # 바뀐 파일 목록
#   scripts/sync-check.sh -v         # 파일별 diff 까지
#   scripts/sync-check.sh --update   # 기준 커밋을 원본의 최신 main 으로 갱신(다 옮긴 뒤에)
set -euo pipefail
cd "$(dirname "$0")/.."
base_file=docs/sync-base.txt
get() { grep -E "^$1=" "$base_file" | cut -d= -f2; }

check() { # 이름 저장소 원본접두 이쪽접두
  local name=$1 repo=$2 from=$3 to=$4 base head
  base=$(get "$name"); head=$(gh api "repos/$repo/commits/main" --jq .sha)
  echo "== $name: ${base:0:7} → ${head:0:7}"
  if [ "$base" = "$head" ]; then echo "   (변경 없음)"; return; fi
  gh api "repos/$repo/compare/$base...$head" --jq ".files[] | select(.filename | startswith(\"$from\")) | \"\\(.status)\\t\\(.filename)\"" |
  while IFS=$'\t' read -r status file; do
    echo "   $status  $file  →  ${to}${file#$from}"
    if [ "${VERBOSE:-0}" = 1 ]; then
      gh api "repos/$repo/compare/$base...$head" --jq ".files[] | select(.filename == \"$file\") | .patch // \"(바이너리)\"" | sed 's/^/      /'
    fi
  done
}

case "${1:-}" in
  -v) VERBOSE=1 ;;
  --update)
    for pair in "allplayer:mrnoh99/allplayer" "allplayerremote:mrnoh99/AllPlayerRemote"; do
      n=${pair%%:*}; r=${pair#*:}
      sha=$(gh api "repos/$r/commits/main" --jq .sha)
      sed -i.bak -E "s/^$n=.*/$n=$sha/" "$base_file"; rm -f "$base_file.bak"
    done
    echo "기준 커밋을 갱신했습니다."; exit 0 ;;
esac
check allplayer mrnoh99/allplayer "Sources/" "Sources/"
check allplayerremote mrnoh99/AllPlayerRemote "AppleMusicRemote/" "RemoteKit/"
