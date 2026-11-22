#!/usr/bin/env bash
#
# publish.sh — Obsidian vault의 블로그 글을 v5 브랜치로 발행/미리보기합니다.
#
# 배경: 배포는 GitHub Actions가 "커밋된 content"를 빌드하므로, content는
# git에 실제 파일로 있어야 합니다(심링크 불가). 이 스크립트는 iCloud
# Obsidian vault의 글을 repo/content로 복사(실제 파일)합니다.
#
# 사용법:
#   ./publish.sh            발행: vault→content 동기화 → 커밋 → v5 push → CI 배포
#   ./publish.sh preview    미리보기: vault 반영 후 `quartz build --serve` (커밋·푸시 안 함)
#   ./publish.sh sync       동기화만: vault→content (커밋·푸시 안 함)
#
# vault 경로 재정의:  BLOG_VAULT=/path/to/content ./publish.sh
#
# 초안: 프런트매터에 `draft: true`가 있는 글은 (번들이면 폴더째) content로 복사하지
# 않습니다. content는 공개 저장소에 커밋되므로 초안 원문·메모·이미지가 노출되기 때문.
# 미리보기에서만 포함하려면:  INCLUDE_DRAFTS=1 ./publish.sh preview
#
set -euo pipefail

MODE="${1:-publish}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VAULT="${BLOG_VAULT:-/Users/hayoung/Library/Mobile Documents/iCloud~md~obsidian/Documents/vault/blog/content}"
BRANCH="v5"

cd "$REPO"

# content가 심링크면 중단 (심링크는 CI 배포와 충돌하고 vault를 덮을 위험)
if [ -L content ]; then
  echo "✗ content가 심링크입니다. 심링크를 제거하고 실제 디렉토리로 두세요." >&2
  exit 1
fi

# vault 존재 확인
if [ ! -d "$VAULT" ]; then
  echo "✗ vault 경로를 찾을 수 없습니다: $VAULT" >&2
  exit 1
fi

# 프런트매터(첫 --- ~ 다음 ---)에 `draft: true`가 있으면 성공(0)
is_draft() {
  awk '
    NR == 1 { if ($0 !~ /^---[ \t\r]*$/) exit 1; next }
    /^---[ \t\r]*$/ { exit 1 }
    /^draft:[ \t]*["\x27]?true["\x27]?[ \t\r]*$/ { found = 1; exit 0 }
    END { exit !found }
  ' "$1"
}

# rsync 패턴 특수문자 이스케이프
rsync_escape() {
  printf '%s' "$1" | sed -e 's/[][\\*?]/\\&/g'
}

# 초안 제외 규칙을 DRAFT_FILTERS 배열에 채운다. 번들(폴더명 == 글 이름, 또는 index.md)은
# 폴더째(img/ 포함), 단일 md는 파일만 제외. `H`(hide)는 송신 측에서만 가려서
# --delete가 content에 남은 기존 초안을 지우게 한다.
DRAFT_FILTERS=()
collect_drafts() {
  DRAFT_FILTERS=()
  # preview 외 모드에서는 무시한다 (환경변수가 남아 있어도 초안이 발행되지 않도록)
  [ "$MODE" = "preview" ] && [ "${INCLUDE_DRAFTS:-0}" = "1" ] && return 0
  local f rel dir base target
  while IFS= read -r -d '' f; do
    is_draft "$f" || continue
    rel="${f#"$VAULT"/}"
    dir="$(dirname "$rel")"
    base="$(basename "$rel" .md)"
    if [ "$dir" != "." ] && { [ "$(basename "$dir")" = "$base" ] || [ "$base" = "index" ]; }; then
      target="/$(rsync_escape "$dir")/"
    else
      target="/$(rsync_escape "$rel")"
    fi
    DRAFT_FILTERS+=(--filter "H $target")
    echo "  초안 제외: ${target#/}"
  done < <(find "$VAULT" -type f -name '*.md' \
    -not -path '*/.obsidian/*' -not -path '*/.trash/*' -print0)
}

# vault → repo/content 미러링 (내용 기준, v5의 .gitkeep 보존, Obsidian 잡파일 제외, 초안 제외)
sync_vault() {
  collect_drafts
  rsync -a --checksum --delete \
    ${DRAFT_FILTERS[@]+"${DRAFT_FILTERS[@]}"} \
    --exclude '.git' \
    --exclude '.gitkeep' \
    --exclude '.DS_Store' \
    --exclude '.obsidian' \
    --exclude '.trash' \
    "$VAULT/" content/
}

case "$MODE" in
  preview)
    sync_vault
    echo "▶ 미리보기: vault를 content에 반영했습니다(미커밋). http://localhost:8080/blog"
    [ "${INCLUDE_DRAFTS:-0}" = "1" ] || echo "  (초안 포함: INCLUDE_DRAFTS=1 ./publish.sh preview)"
    echo "  종료(Ctrl-C) 후 발행하려면 ./publish.sh"
    # checkout만으로는 새로 복사된(untracked) 글·초안이 남으므로 clean까지 안내한다
    echo "  되돌리려면: git restore --source=HEAD --staged --worktree -- content && git clean -fd -- content"
    exec npx quartz build --serve --baseDir blog
    ;;

  sync)
    sync_vault
    echo "✓ vault→content 동기화 완료 (미커밋). 발행: ./publish.sh"
    git status --short -- content | head
    ;;

  publish)
    # v5로 전환 + 원격과 동기화
    git switch "$BRANCH"
    git fetch origin "$BRANCH" --quiet

    # preview/sync가 남긴 미커밋 content 변경은 ff-merge를 막는다.
    # content는 아래 sync_vault가 vault에서 다시 만드므로 버려도 안전하다.
    git restore --source=HEAD --staged --worktree -- content
    git clean -qfd content

    # 원격과 ff 동기화 실패 시 중단 (뒤처진 커밋 위에 발행하면 push가 거부된다)
    if ! git merge --ff-only "origin/$BRANCH"; then
      echo "✗ origin/$BRANCH와 fast-forward 동기화 실패 (로컬이 원격과 갈라졌습니다)." >&2
      echo "  git log --oneline v5..origin/$BRANCH 로 확인 후 수동 정리하세요." >&2
      exit 1
    fi

    sync_vault

    git add -A content
    if git diff --cached --quiet -- content; then
      echo "변경 없음 — 발행 생략"
      exit 0
    fi

    echo "=== 발행될 변경 ==="
    git --no-pager diff --cached --stat -- content

    git commit -m "publish: sync notes from vault ($(date '+%Y-%m-%d %H:%M'))"
    git push origin "$BRANCH"
    echo "✓ 발행 완료 → GitHub Actions가 v5를 빌드·배포합니다 (1~2분)"
    ;;

  *)
    echo "사용법: ./publish.sh [publish|preview|sync]" >&2
    exit 1
    ;;
esac
