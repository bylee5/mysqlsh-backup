#!/usr/bin/env bash
# Aurora reader -> 로컬 EBS 덤프 (util.dumpSchemas, consistent:false)
#   사용법: 20_dump.sh <RUN_DIR> [설정파일]
#   DRY_RUN=true 환경변수면 dryRun:true 로 실행 (파일 생성 안 함)
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
RUN_DIR="${1:?RUN_DIR 필요}"
load_config "${2:-}"

[[ "$RUN_DIR" == "$BACKUP_ROOT"/* ]] || die "RUN_DIR는 BACKUP_ROOT 하위여야 함: $RUN_DIR"
mkdir -p "$RUN_DIR"
[[ "$PROGRESS_ON" == "true" ]] && mkdir -p "$PROGRESS_DIR"

DRY="${DRY_RUN:-false}"

TABLES_ONLY="${DUMP_TABLES_ONLY:-false}"

# 소스의 뷰 목록 -> excludeTables용 JSON 배열 ["`s`.`v`", ...]
# (dumpSchemas에는 뷰만 끄는 옵션이 없어서 excludeTables에 뷰 이름을 넣는다)
view_excludes_json() {
    local uri="$1" in="$2" rows
    rows="$(sh_query "$uri" \
        "SELECT CONCAT('\"\`', REPLACE(TABLE_SCHEMA,'\`','\`\`'), '\`.\`', REPLACE(TABLE_NAME,'\`','\`\`'), '\`\"')
           FROM information_schema.VIEWS WHERE TABLE_SCHEMA IN ($in)")" || return 1
    echo "[$(paste -sd, <<<"$rows")]"
}

build_opts() {
    local s="$1" o="" views
    o+="\"threads\":${DUMP_THREADS:-8}"
    o+=",\"bytesPerChunk\":\"${DUMP_BYTES_PER_CHUNK:-128M}\""
    o+=",\"compression\":\"${DUMP_COMPRESSION:-zstd}\""
    o+=",\"consistent\":false"
    if [[ "$TABLES_ONLY" == "true" ]]; then
        o+=",\"events\":false,\"routines\":false,\"triggers\":false"
        views="$(view_excludes_json "$(src_uri "$s")" "$(csv_to_sql_in "$(src_schemas "$s")")")" || return 1
        [[ "$views" != "[]" ]] && o+=",\"excludeTables\":${views}"
    else
        o+=",\"events\":true,\"routines\":true,\"triggers\":true"
    fi
    [[ -n "${DUMP_MAX_RATE:-}" ]] && o+=",\"maxRate\":\"${DUMP_MAX_RATE}\""
    o+=",\"showProgress\":${PROGRESS_ON}"
    o+=",\"dryRun\":${DRY}"
    [[ -n "${DUMP_COMPATIBILITY:-}" ]] && o+=",\"compatibility\":$(csv_to_json_array "$DUMP_COMPATIBILITY")"
    echo "{${o}}"
}

dump_one() {
    local s="$1"
    local uri out t0
    uri="$(src_uri "$s")"
    out="$RUN_DIR/$s"
    t0=$(date +%s)

    # 같은 RUN_DIR로 재실행 시 이전의 불완전한 덤프 제거 (mysqlsh는 빈 디렉터리만 허용)
    if [[ -e "$out" ]]; then
        warn "[$s] 기존 출력 디렉터리 제거 후 재덤프: $out"
        rm -rf -- "$out"
    fi

    local opts
    opts="$(build_opts "$s")" || { err "[$s] 덤프 옵션 생성 실패 (뷰 목록 조회)"; return 1; }

    log "[$s] 덤프 시작 ($uri) -> $out (tablesOnly=$TABLES_ONLY)"
    local pf="$PROGRESS_DIR/dump_$s.txt"
    MSB_SCHEMAS="$(csv_to_json_array "$(src_schemas "$s")")" \
    MSB_OUTPUT="$out" \
    MSB_OPTIONS="$opts" \
        sh_script_progress "$uri" "$LIB_DIR/dump.js" "$pf" "dump $s"
    local rc=$?

    if (( rc != 0 )); then
        err "[$s] 덤프 실패 rc=$rc ($(elapsed "$t0"))"
        progress_mark "$pf" "dump $s" "실패 ($(elapsed "$t0"))"
        return "$rc"
    fi
    progress_mark "$pf" "dump $s" "완료 ($(elapsed "$t0"))"
    if [[ "$DRY" != "true" && ! -f "$out/@.done.json" ]]; then
        err "[$s] 덤프 완료 표시(@.done.json) 없음"
        return 1
    fi
    log "[$s] 덤프 완료 ($(elapsed "$t0")) size=$(du -sh "$out" 2>/dev/null | cut -f1)"
}

T0=$(date +%s)
log "===== DUMP (dryRun=$DRY) ====="
RC=0
if [[ "${DUMP_PARALLEL_SOURCES:-true}" == "true" ]]; then
    declare -A PIDS
    for s in "${SOURCES[@]}"; do
        # 소스별 출력은 줄 앞에 [소스명] 접두어를 붙여 한 로그에 섞여도 구분되게 한다
        dump_one "$s" > >(sed -u "s/^/[$s] /") 2>&1 &
        PIDS[$s]=$!
    done
    for s in "${!PIDS[@]}"; do
        wait "${PIDS[$s]}" || { err "[$s] 덤프 프로세스 실패"; RC=1; }
    done
else
    for s in "${SOURCES[@]}"; do
        dump_one "$s" || { RC=1; break; }
    done
fi

(( RC == 0 )) || die "DUMP 실패 ($(elapsed "$T0"))"
log "DUMP 전체 완료 ($(elapsed "$T0"))"
