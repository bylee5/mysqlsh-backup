#!/usr/bin/env bash
# 로컬 덤프 -> EC2 MySQL 8.4 로드 (대상 스키마는 매번 DROP 후 새로 적재)
#   사용법: 30_load.sh <RUN_DIR> [설정파일]
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
RUN_DIR="${1:?RUN_DIR 필요}"
load_config "${2:-}"

T0=$(date +%s)
log "===== LOAD ====="
[[ "${LOAD_INDEXES:-true}" == "false" ]] && \
    warn "LOAD_INDEXES=false: 보조 인덱스를 만들지 않음 (deferTableIndexes=${LOAD_DEFER_INDEXES:-all} 대상)"

# ---- 덤프 완전성 확인 (DROP 전에 반드시) --------------------------------------
for s in "${SOURCES[@]}"; do
    [[ -f "$RUN_DIR/$s/@.done.json" ]] || die "[$s] 완료된 덤프가 아님: $RUN_DIR/$s"
done

# ---- DROP 전에 로드를 확실히 실패시킬 설정이 있는지 확인 ------------------------
# (DROP 이후 실패하면 대상 스키마가 빈 상태로 남으므로 미리 막는다)
[[ "$(sh_scalar "$TARGET_URI" "SELECT @@GLOBAL.sql_require_primary_key")" == "1" ]] && \
    die "대상 sql_require_primary_key=ON: PK 없는 테이블 로드가 실패하므로 OFF로 변경 필요"

# ---- 대상 설정 백업 & 원복 trap ---------------------------------------------
ORIG_LOCAL_INFILE="$(sh_scalar "$TARGET_URI" "SELECT @@GLOBAL.local_infile")" \
    || die "대상 접속 실패"
REDO_DISABLED_BY_US=false

restore_target() {
    local rc=$?
    log "대상 설정 원복"
    if [[ "$REDO_DISABLED_BY_US" == "true" ]]; then
        if sh_query "$TARGET_URI" "ALTER INSTANCE ENABLE INNODB REDO_LOG" >/dev/null; then
            log "redo log 재활성화 완료"
        else
            err "redo log 재활성화 실패! 수동 실행 필요: ALTER INSTANCE ENABLE INNODB REDO_LOG"
            notify ERROR "redo log 재활성화 실패 - 수동 조치 필요"
            rc=1
        fi
    fi
    sh_query "$TARGET_URI" "SET GLOBAL local_infile = ${ORIG_LOCAL_INFILE}" >/dev/null \
        || err "local_infile 원복 실패 (원래 값: ${ORIG_LOCAL_INFILE})"
    exit "$rc"
}
trap restore_target EXIT
trap 'exit 130' INT TERM

sh_query "$TARGET_URI" "SET GLOBAL local_infile = 1" >/dev/null || die "local_infile 설정 실패"

if [[ "${LOAD_DISABLE_REDO_LOG:-false}" == "true" ]]; then
    REDO="$(sh_query "$TARGET_URI" "SHOW GLOBAL STATUS LIKE 'Innodb_redo_log_enabled'" | cut -f2)"
    if [[ "$REDO" == "ON" ]]; then
        sh_query "$TARGET_URI" "ALTER INSTANCE DISABLE INNODB REDO_LOG" >/dev/null \
            || die "redo log 비활성화 실패 (INNODB_REDO_LOG_ENABLE 권한 확인)"
        REDO_DISABLED_BY_US=true
        log "redo log 비활성화"
    else
        warn "redo log가 이미 OFF 상태 - 로드 후 활성화함"
        REDO_DISABLED_BY_US=true
    fi
fi

# ---- 기존 스키마 DROP -------------------------------------------------------
while read -r sc; do
    log "DROP DATABASE IF EXISTS \`$sc\`"
    sh_query "$TARGET_URI" "DROP DATABASE IF EXISTS \`$sc\`" >/dev/null || die "DROP 실패: $sc"
done < <(all_target_schemas)

# ---- 로드 -------------------------------------------------------------------
# build_opts <진행파일 이름> [원본 스키마]
#   원본 스키마를 주면 그 스키마만 골라(includeSchemas) 프리픽스가 붙은 이름(schema)으로 적재
build_opts() {
    local tag="$1" src_schema="${2:-}" o=""
    o+="\"threads\":${LOAD_THREADS:-16}"
    o+=",\"deferTableIndexes\":\"${LOAD_DEFER_INDEXES:-all}\""
    o+=",\"loadIndexes\":${LOAD_INDEXES:-true}"
    o+=",\"analyzeTables\":\"${LOAD_ANALYZE_TABLES:-off}\""
    o+=",\"ignoreVersion\":${LOAD_IGNORE_VERSION:-false}"
    o+=",\"skipBinlog\":true"
    o+=",\"loadUsers\":false"
    o+=",\"updateGtidSet\":\"off\""
    o+=",\"resetProgress\":true"
    o+=",\"showProgress\":${PROGRESS_ON}"
    o+=",\"progressFile\":\"$RUN_DIR/load-progress.$tag.json\""
    if [[ -n "$src_schema" ]]; then
        o+=",\"includeSchemas\":[\"$src_schema\"]"
        o+=",\"schema\":\"$(tgt_schema "$src_schema")\""
    fi
    echo "{${o}}"
}

load_one() {
    local s="$1" t0 sc rc pf="$PROGRESS_DIR/load_$s.txt"
    t0=$(date +%s)
    if [[ -z "$TARGET_SCHEMA_PREFIX" ]]; then
        # 프리픽스 없음: 소스 덤프 하나를 한 번에 적재 (원래 이름 그대로)
        log "[$s] 로드 시작 <- $RUN_DIR/$s"
        MSB_INPUT="$RUN_DIR/$s" MSB_OPTIONS="$(build_opts "$s")" \
            sh_script_progress "$TARGET_URI" "$LIB_DIR/load.js" "$pf" "load $s"
        rc=$?
    else
        # 프리픽스 있음: loadDump의 schema 옵션은 스키마 1개씩만 이름을 바꿔 적재할 수 있다
        rc=0
        while read -r sc; do
            log "[$s] 로드 시작 <- $RUN_DIR/$s ($sc -> $(tgt_schema "$sc"))"
            MSB_INPUT="$RUN_DIR/$s" MSB_OPTIONS="$(build_opts "$s.$sc" "$sc")" \
                sh_script_progress "$TARGET_URI" "$LIB_DIR/load.js" "$pf" "load $s ($sc)" \
                || { rc=$?; break; }
        done < <(tr ',' '\n' <<<"$(src_schemas "$s")" | sed 's/^ *//; s/ *$//' | grep -v '^$')
    fi
    if (( rc != 0 )); then
        err "[$s] 로드 실패 rc=$rc ($(elapsed "$t0"))"
        progress_mark "$pf" "load $s" "실패 ($(elapsed "$t0"))"
        return "$rc"
    fi
    progress_mark "$pf" "load $s" "완료 ($(elapsed "$t0"))"
    log "[$s] 로드 완료 ($(elapsed "$t0"))"
}

if [[ "$PROGRESS_ON" == "true" ]]; then
    mkdir -p "$PROGRESS_DIR"
    for s in "${SOURCES[@]}"; do progress_mark "$PROGRESS_DIR/load_$s.txt" "load $s" "대기"; done
fi

RC=0
if [[ "${LOAD_PARALLEL_SOURCES:-false}" == "true" ]]; then
    declare -A PIDS
    for s in "${SOURCES[@]}"; do
        load_one "$s" > >(sed -u "s/^/[$s] /") 2>&1 &
        PIDS[$s]=$!
    done
    for s in "${!PIDS[@]}"; do
        wait "${PIDS[$s]}" || { err "[$s] 로드 프로세스 실패"; RC=1; }
    done
else
    for s in "${SOURCES[@]}"; do
        load_one "$s" || { RC=1; break; }
    done
fi

(( RC == 0 )) || die "LOAD 실패 ($(elapsed "$T0"))"
log "LOAD 전체 완료 ($(elapsed "$T0"))"
