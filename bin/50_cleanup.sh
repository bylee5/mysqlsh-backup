#!/usr/bin/env bash
# 덤프/로그 보관 정리
#   사용법: 50_cleanup.sh <RUN_DIR> [설정파일]          성공 후: 최신 성공 KEEP_DUMPS개 외 삭제
#           50_cleanup.sh --before-dump <RUN_DIR> [설정]  덤프 전: 현재 RUN_DIR 외 전부 삭제
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"

MODE="after"
if [[ "${1:-}" == "--before-dump" ]]; then MODE="before"; shift; fi
RUN_DIR="${1:?RUN_DIR 필요}"
load_config "${2:-}"

log "===== CLEANUP ($MODE) ====="

# BACKUP_ROOT 바로 아래의 YYYYMMDD_HHMMSS 형식 디렉터리만 대상 (오삭제 방지)
list_runs() {
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
        -regex '.*/[0-9]{8}_[0-9]{6}$' | sort
}

remove_run() {
    local d="$1"
    [[ "$d" == "$BACKUP_ROOT"/* && "$d" != "$RUN_DIR" ]] || { warn "삭제 건너뜀: $d"; return; }
    log "삭제: $d ($(du -sh "$d" 2>/dev/null | cut -f1))"
    rm -rf -- "$d"
}

if [[ "$MODE" == "before" ]]; then
    while read -r d; do
        [[ -n "$d" && "$d" != "$RUN_DIR" ]] && remove_run "$d"
    done < <(list_runs)
else
    # 성공 표시(.success)가 있는 실행 중 최신 KEEP_DUMPS개 유지, 나머지(실패 포함) 삭제
    mapfile -t KEEP < <(list_runs | while read -r d; do [[ -f "$d/.success" ]] && echo "$d"; done \
                        | tail -n "$KEEP_DUMPS")
    while read -r d; do
        [[ -z "$d" || "$d" == "$RUN_DIR" ]] && continue
        printf '%s\n' "${KEEP[@]}" | grep -qxF "$d" && continue
        remove_run "$d"
    done < <(list_runs)
fi

# 로그 정리
if [[ -d "$LOG_DIR" ]]; then
    find "$LOG_DIR" -maxdepth 1 -type f -name 'backup_*.log' -mtime +"${LOG_KEEP_DAYS:-30}" \
        -print -delete | sed 's/^/로그 삭제: /'
fi
log "CLEANUP 완료 (남은 덤프: $(list_runs | wc -l)개, 디스크 여유: $(df -h "$BACKUP_ROOT" | awk 'NR==2{print $4}'))"
