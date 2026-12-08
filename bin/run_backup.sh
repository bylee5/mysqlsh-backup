#!/usr/bin/env bash
# 일일 백업/복구 오케스트레이션
#   precheck -> dump -> load -> verify -> cleanup
#
# 사용법:
#   run_backup.sh                         전체 실행 (cron용)
#   run_backup.sh --dry-run               precheck + dump dryRun 만
#   run_backup.sh --steps load,verify --run-dir /backup/mysqlsh/20261204_010000
#                                         기존 덤프로 특정 단계만 재실행
#   run_backup.sh --config /path/backup.env
set -uo pipefail
BIN_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$BIN_DIR/../lib/common.sh"

STEPS="precheck,dump,load,verify,cleanup"
RUN_DIR=""
CONF=""
DRY=false

while (( $# )); do
    case "$1" in
        --steps)   STEPS="$2"; shift 2 ;;
        --run-dir) RUN_DIR="$2"; shift 2 ;;
        --config)  CONF="$2"; shift 2 ;;
        --dry-run) DRY=true; STEPS="precheck,dump"; shift ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "알 수 없는 옵션: $1" ;;
    esac
done
CONF="${CONF:-$BASE_DIR/conf/backup.env}"
load_config "$CONF"

has_step() { [[ ",$STEPS," == *",$1,"* ]]; }

# ---- 실행 디렉터리 ------------------------------------------------------------
RUN_ID="$(date +%Y%m%d_%H%M%S)"
if [[ -z "$RUN_DIR" ]]; then
    has_step dump || die "dump 단계 없이 실행하려면 --run-dir 지정 필요"
    RUN_DIR="$BACKUP_ROOT/$RUN_ID"
else
    RUN_DIR="$(sed -E 's#/+#/#g; s#(.)/$#\1#' <<<"$RUN_DIR")"   # "a//b/" -> "a/b"
    [[ -d "$RUN_DIR" ]] || die "RUN_DIR 없음: $RUN_DIR"
fi

# ---- 로그 -------------------------------------------------------------------
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/backup_${RUN_ID}.log"
exec > >(tee -a "$LOG_FILE") 2>&1
# mysqlsh 자체 로그도 실행별 파일로 분리 → 50_cleanup.sh가 LOG_KEEP_DAYS 기준으로 함께 정리
export MYSQLSH_LOG_FILE="$LOG_DIR/mysqlsh_${RUN_ID}.log"

# ---- 중복 실행 방지 ------------------------------------------------------------
exec 9>"$LOCK_FILE" || die "락 파일 생성 실패: $LOCK_FILE"
flock -n 9 || die "다른 백업이 실행 중 (lock: $LOCK_FILE)"

T0=$(date +%s)
CURRENT="init"

# ---- 상태 파일 (bin/status.sh가 읽음) -----------------------------------------
# 락을 잡은 뒤에 초기화해야 실행 중인 다른 백업의 상태를 지우지 않는다
mkdir -p "$PROGRESS_DIR"
rm -f "$PROGRESS_DIR"/*.txt
printf 'run_id=%s\nrun_dir=%s\nstart=%s\nlog=%s\nsteps=%s\n' \
    "$RUN_ID" "$RUN_DIR" "$T0" "$LOG_FILE" "$STEPS" > "$PROGRESS_DIR/run.txt"
set_state() { printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" > "$PROGRESS_DIR/state.txt"; }

on_exit() {
    local rc=$?
    if (( rc == 0 )); then
        set_state "성공 ($(elapsed "$T0"))"
        log "===== 전체 성공 ($(elapsed "$T0")) run_dir=$RUN_DIR ====="
        [[ "$DRY" == "true" ]] || notify INFO "백업/복구 성공 ($(elapsed "$T0")) $RUN_DIR"
    else
        set_state "실패: 단계=$CURRENT ($(elapsed "$T0"))"
        err "===== 실패: 단계=$CURRENT rc=$rc ($(elapsed "$T0")) log=$LOG_FILE ====="
        notify ERROR "백업/복구 실패: 단계=$CURRENT ($(elapsed "$T0")) log=$LOG_FILE"
    fi
}
trap on_exit EXIT

log "run_dir=$RUN_DIR steps=$STEPS dry_run=$DRY config=$CONF progress=$PROGRESS_ON"

run_step() {
    CURRENT="$1"; shift
    set_state "실행 중: $CURRENT"
    "$@" || exit 1
}

has_step precheck && run_step precheck "$BIN_DIR/10_precheck.sh" "$CONF"

if has_step dump; then
    if [[ "$DRY" != "true" && "${DELETE_OLD_BEFORE_DUMP:-false}" == "true" ]]; then
        run_step cleanup-before "$BIN_DIR/50_cleanup.sh" --before-dump "$RUN_DIR" "$CONF"
    fi
    run_step dump env DRY_RUN="$DRY" "$BIN_DIR/20_dump.sh" "$RUN_DIR" "$CONF"
    if [[ "$DRY" == "true" ]]; then
        rmdir "$RUN_DIR" 2>/dev/null || rm -rf -- "$RUN_DIR"
        exit 0
    fi
fi

has_step load   && run_step load   "$BIN_DIR/30_load.sh"   "$RUN_DIR" "$CONF"
has_step verify && run_step verify "$BIN_DIR/40_verify.sh" "$RUN_DIR" "$CONF"

# 덤프+로드+검증이 모두 이번 실행 또는 이전에 성공했을 때만 성공 표시
if has_step load && has_step verify; then
    date '+%F %T' > "$RUN_DIR/.success"
fi

has_step cleanup && run_step cleanup "$BIN_DIR/50_cleanup.sh" "$RUN_DIR" "$CONF"
exit 0
