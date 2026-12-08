#!/usr/bin/env bash
# 백업 진행 상황 보기
#   사용법: status.sh [설정파일]
#           watch -n 5 /opt/mysqlsh-backup/bin/status.sh     (5초마다 갱신)
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
load_config "${1:-}"

RUN="$PROGRESS_DIR/run.txt"
if [[ ! -f "$RUN" ]]; then
    echo "진행 정보 없음 ($PROGRESS_DIR). run_backup.sh가 아직 실행되지 않았음"
    exit 0
fi

get() { sed -n "s/^$1=//p" "$RUN"; }
START="$(get start)"
NOW=$(date +%s)

# 락을 잡을 수 있으면 실행 중이 아님
if flock -n "$LOCK_FILE" true 2>/dev/null; then
    RUNNING="아니오 (종료됨)"
    ELAPSED_TO=$(stat -c %Y "$PROGRESS_DIR/state.txt" 2>/dev/null || echo "$NOW")
else
    RUNNING="예"
    ELAPSED_TO=$NOW
fi

fmt_age() {  # 초 -> "12초 전" / "3분 전"
    local s=$1
    if (( s < 60 )); then echo "${s}초 전"; elif (( s < 3600 )); then echo "$((s/60))분 전"; else echo "$((s/3600))시간 전"; fi
}

echo "실행 ID : $(get run_id)    단계: $(get steps)"
S=$((ELAPSED_TO - START))
printf '시작    : %s    경과: %02dh%02dm%02ds\n' \
    "$(date -d "@$START" '+%Y-%m-%d %H:%M:%S')" $((S/3600)) $((S%3600/60)) $((S%60))
echo "실행 중 : $RUNNING"
[[ -f "$PROGRESS_DIR/state.txt" ]] && echo "상태    : $(cut -f2- "$PROGRESS_DIR/state.txt")"
echo "로그    : $(get log)"
echo

shopt -s nullglob
files=("$PROGRESS_DIR"/dump_*.txt "$PROGRESS_DIR"/load_*.txt)
if (( ${#files[@]} == 0 )); then
    echo "(덤프/로드 진행률 없음: precheck 단계이거나 SHOW_PROGRESS=false)"
    exit 0
fi
for f in "${files[@]}"; do
    IFS=$'\t' read -r ts label msg < "$f"
    age=$(( NOW - $(stat -c %Y "$f") ))
    printf '%-28s %s  (%s 갱신)\n' "[$label]" "$msg" "$(fmt_age "$age")"
done
