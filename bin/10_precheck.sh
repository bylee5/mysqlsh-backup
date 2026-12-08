#!/usr/bin/env bash
# 사전 점검: mysqlsh 버전, 소스/대상 접속, reader 여부, 스키마 존재, 디스크 용량
#   사용법: 10_precheck.sh [설정파일]
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
load_config "${1:-}"

FAIL=0
fail() { err "$*"; FAIL=1; }
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"; }
disk_free() { df -PB1 "$1" | awk 'NR==2{print $4}'; }

log "===== PRECHECK ====="

# ---- mysqlsh ---------------------------------------------------------------
[[ -x "$MYSQLSH_BIN" ]] || die "mysqlsh 실행 파일 없음: $MYSQLSH_BIN"
SH_VER="$("$MYSQLSH_BIN" --version | grep -oE 'Ver [0-9]+\.[0-9]+\.[0-9]+' | awk '{print $2}')"
log "mysqlsh 버전: $SH_VER"
if [[ "$(printf '%s\n' "8.4.0" "$SH_VER" | sort -V | head -n1)" != "8.4.0" ]]; then
    fail "mysqlsh는 8.4.0 이상이어야 함 (대상 서버 버전 이상)"
fi

if [[ "${SHOW_PROGRESS:-true}" == "true" && "$PROGRESS_ON" != "true" ]]; then
    warn "SHOW_PROGRESS=true 이지만 GNU awk(gawk)가 없어 진행률 표시를 끔"
else
    log "진행률 표시: $PROGRESS_ON (bin/status.sh)"
fi

# ---- 대상 ------------------------------------------------------------------
TGT_VER="$(sh_scalar "$TARGET_URI" "SELECT @@version")" || die "대상 접속 실패: $TARGET_URI"
log "대상 버전: $TGT_VER ($TARGET_URI)"
[[ "$TGT_VER" == 8.4.* ]] || warn "대상이 8.4.x가 아님: $TGT_VER"

log "대상 스키마: $(all_target_schemas | paste -sd, | sed 's/,/, /g')"
TGT_DATADIR="$(sh_scalar "$TARGET_URI" "SELECT @@datadir")"
TGT_SRPK="$(sh_scalar "$TARGET_URI" "SELECT @@sql_require_primary_key")"
[[ "$TGT_SRPK" == "1" ]] && fail "대상 sql_require_primary_key=ON: PK 없는 테이블 로드가 실패하므로 OFF로 변경 필요"

if [[ "${LOAD_DISABLE_REDO_LOG:-false}" == "true" ]]; then
    REDO="$(sh_query "$TARGET_URI" "SHOW GLOBAL STATUS LIKE 'Innodb_redo_log_enabled'" | cut -f2)"
    [[ "$REDO" == "ON" ]] || warn "대상 redo log가 이미 OFF 상태임 (이전 실행이 비정상 종료되었을 수 있음)"
fi

# ---- 소스 ------------------------------------------------------------------
TOTAL_DATA=0
TOTAL_ALL=0
for s in "${SOURCES[@]}"; do
    uri="$(src_uri "$s")"
    schemas="$(src_schemas "$s")"
    in_list="$(csv_to_sql_in "$schemas")"

    row="$(sh_query "$uri" "SELECT @@version, @@innodb_read_only, @@hostname")" \
        || { fail "[$s] 소스 접속 실패: $uri"; continue; }
    IFS=$'\t' read -r ver ro host <<<"$row"
    aurora="$(sh_scalar "$uri" "SELECT AURORA_VERSION()" 2>/dev/null || true)"
    log "[$s] $uri  version=$ver aurora=${aurora:-N/A} read_only=$ro"

    if [[ "$ro" != "1" ]]; then
        if [[ "${REQUIRE_READ_ONLY_SOURCE:-true}" == "true" ]]; then
            fail "[$s] innodb_read_only=0: writer 인스턴스로 보임. reader 인스턴스 엔드포인트를 지정할 것"
        else
            warn "[$s] innodb_read_only=0 (REQUIRE_READ_ONLY_SOURCE=false 이므로 계속)"
        fi
    fi

    found="$(sh_query "$uri" "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME IN ($in_list)" | sort)"
    want="$(tr ',' '\n' <<<"$schemas" | sed 's/^ *//; s/ *$//' | grep -v '^$' | sort)"
    missing="$(comm -23 <(echo "$want") <(echo "$found"))"
    [[ -z "$missing" ]] || fail "[$s] 소스에 없는 스키마: $(echo "$missing" | paste -sd,)"

    IFS=$'\t' read -r d i <<<"$(sh_query "$uri" \
        "SELECT COALESCE(SUM(DATA_LENGTH),0), COALESCE(SUM(INDEX_LENGTH),0)
           FROM information_schema.TABLES WHERE TABLE_SCHEMA IN ($in_list)")"
    log "[$s] 크기(추정) data=$(human "$d") index=$(human "$i")"
    TOTAL_DATA=$(( TOTAL_DATA + d ))
    TOTAL_ALL=$(( TOTAL_ALL + d + i ))
done

# ---- 덤프 디스크 ------------------------------------------------------------
mkdir -p "$BACKUP_ROOT" || die "BACKUP_ROOT 생성 실패: $BACKUP_ROOT"
NEED_DUMP="$(awk -v d="$TOTAL_DATA" -v r="${DUMP_SIZE_RATIO:-0.5}" 'BEGIN{printf "%.0f", d*r}')"
FREE_DUMP="$(disk_free "$BACKUP_ROOT")"
OLD_SIZE=0
if [[ "${DELETE_OLD_BEFORE_DUMP:-false}" == "true" ]]; then
    OLD_SIZE="$(du -sb "$BACKUP_ROOT" 2>/dev/null | awk '{print $1}')"
fi
log "덤프 디스크: 여유 $(human "$FREE_DUMP") (+삭제예정 $(human "$OLD_SIZE")) / 예상 필요 $(human "$NEED_DUMP")"
(( FREE_DUMP + OLD_SIZE > NEED_DUMP )) || fail "덤프 디스크 공간 부족 ($BACKUP_ROOT)"

# ---- 대상 데이터 디스크 ------------------------------------------------------
tgt_host="$(sed -E 's#^[a-z]+://##; s#^[^@]*@##; s#[:/].*$##' <<<"$TARGET_URI")"
if [[ "$tgt_host" =~ ^(127\.0\.0\.1|localhost|::1)$ ]] && [[ -d "$TGT_DATADIR" ]]; then
    ALL_IN="$(csv_to_sql_in "$(all_target_schemas | paste -sd,)")"
    CUR="$(sh_scalar "$TARGET_URI" \
        "SELECT COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0) FROM information_schema.TABLES WHERE TABLE_SCHEMA IN ($ALL_IN)")"
    FREE_TGT="$(disk_free "$TGT_DATADIR")"
    NEED_TGT="$(awk -v a="$TOTAL_ALL" 'BEGIN{printf "%.0f", a*1.2}')"
    log "대상 데이터 디스크($TGT_DATADIR): 여유 $(human "$FREE_TGT") (+기존 스키마 $(human "$CUR")) / 예상 필요 $(human "$NEED_TGT")"
    (( FREE_TGT + CUR > NEED_TGT )) || fail "대상 데이터 디스크 공간 부족"
else
    warn "대상 datadir를 로컬에서 확인할 수 없어 디스크 점검 생략 ($TGT_DATADIR)"
fi

if (( FAIL )); then
    die "PRECHECK 실패"
fi
log "PRECHECK 통과"
