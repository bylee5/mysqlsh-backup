#!/usr/bin/env bash
# 공통 함수: 로깅, 설정 로드, mysqlsh 실행, 알림
# shellcheck disable=SC2034

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(dirname "$LIB_DIR")"

# ---------------------------------------------------------------------------
# 로깅
# ---------------------------------------------------------------------------
_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
log()  { echo "[$(_ts)] [INFO ] $*"; }
warn() { echo "[$(_ts)] [WARN ] $*" >&2; }
err()  { echo "[$(_ts)] [ERROR] $*" >&2; }
die()  { err "$*"; exit 1; }

# 경과 시간 표시: elapsed <시작 epoch>
elapsed() {
    local s=$(( $(date +%s) - $1 ))
    printf '%02dh%02dm%02ds' $((s/3600)) $((s%3600/60)) $((s%60))
}

# ---------------------------------------------------------------------------
# 설정
# ---------------------------------------------------------------------------
load_config() {
    local conf="${1:-$BASE_DIR/conf/backup.env}"
    [[ -f "$conf" ]] || die "설정 파일 없음: $conf"
    # shellcheck source=/dev/null
    source "$conf"

    local v
    for v in MYSQLSH_BIN TARGET_URI BACKUP_ROOT KEEP_DUMPS LOG_DIR LOCK_FILE; do
        [[ -n "${!v:-}" ]] || die "설정 누락: $v"
    done
    # 끝의 '/' 제거 ("/data/backup/" -> "/data/backup"): 경로 비교가 어긋나지 않도록
    while [[ "$BACKUP_ROOT" == */ && "$BACKUP_ROOT" != "/" ]]; do BACKUP_ROOT="${BACKUP_ROOT%/}"; done
    [[ "$BACKUP_ROOT" == /?* ]] || die "BACKUP_ROOT는 '/'가 아닌 절대 경로여야 함: $BACKUP_ROOT"
    (( ${#SOURCES[@]} > 0 )) || die "설정 누락: SOURCES"
    local s
    for s in "${SOURCES[@]}"; do
        [[ -n "$(src_uri "$s")" ]]     || die "설정 누락: SOURCE_${s}_URI"
        [[ -n "$(src_schemas "$s")" ]] || die "설정 누락: SOURCE_${s}_SCHEMAS"
    done

    # 덤프 속도 제한: "0"(제한 없음) 또는 숫자+단위(k/K/M/G). 예) 50M, 512k
    #  - mysqlsh는 소문자 m, g를 거부한다 (mysqlsh 8.4.10에서 확인)
    #  - 단위 없는 숫자는 바이트로 해석되어 극단적으로 느려지므로("50" = 초당 50바이트) 막는다
    [[ -z "${DUMP_MAX_RATE:-}" || "$DUMP_MAX_RATE" == "0" || "$DUMP_MAX_RATE" =~ ^[1-9][0-9]*[kKMG]$ ]] || \
        die "DUMP_MAX_RATE 형식 오류: '$DUMP_MAX_RATE' (예: 50M, 512k, 1G, 0. 단위 필수, m/g는 대문자 M/G로)"

    # 대상 스키마명 프리픽스: 식별자에 안전한 문자만 허용 (따옴표/백틱 처리 불필요하게)
    TARGET_SCHEMA_PREFIX="${TARGET_SCHEMA_PREFIX:-}"
    [[ "$TARGET_SCHEMA_PREFIX" =~ ^[A-Za-z0-9_]*$ ]] || \
        die "TARGET_SCHEMA_PREFIX는 영문/숫자/_ 만 허용: '$TARGET_SCHEMA_PREFIX'"
    local t
    while read -r s; do
        t="$(tgt_schema "$s")"
        (( ${#t} <= 64 )) || die "대상 스키마명이 64자를 넘음: $t"
    done < <(all_schemas)
    [[ "$KEEP_DUMPS" =~ ^[0-9]+$ ]] || die "KEEP_DUMPS는 0 이상의 정수여야 함: $KEEP_DUMPS"
    LOAD_INDEXES="${LOAD_INDEXES:-true}"
    [[ "$LOAD_INDEXES" == "true" || "$LOAD_INDEXES" == "false" ]] || die "LOAD_INDEXES는 true 또는 false: $LOAD_INDEXES"
    [[ "$LOAD_INDEXES" == "true" || "${LOAD_DEFER_INDEXES:-all}" != "off" ]] || \
        die "LOAD_INDEXES=false는 LOAD_DEFER_INDEXES가 all 또는 fulltext일 때만 사용 가능 (현재 off)"

    # 진행률: 줄 끝 종류(\r / \n)를 구분해야 해서 GNU awk(RT 변수)가 있어야 켠다
    PROGRESS_DIR="$LOG_DIR/progress"
    PROGRESS_ON=false
    if [[ "${SHOW_PROGRESS:-true}" == "true" ]] && awk --version 2>/dev/null | grep -q 'GNU Awk'; then
        PROGRESS_ON=true
    fi
    [[ "${PROGRESS_LOG_INTERVAL:-600}" =~ ^[0-9]+$ ]] || die "PROGRESS_LOG_INTERVAL은 0 이상의 정수(초): $PROGRESS_LOG_INTERVAL"
}

src_uri()     { local v="SOURCE_${1}_URI";     echo "${!v:-}"; }
src_schemas() { local v="SOURCE_${1}_SCHEMAS"; echo "${!v:-}"; }

# 모든 소스의 스키마를 한 줄에 하나씩
all_schemas() {
    local s
    for s in "${SOURCES[@]}"; do
        tr ',' '\n' <<<"$(src_schemas "$s")" | sed 's/^ *//; s/ *$//' | grep -v '^$'
    done
}

# 소스 스키마명 -> 대상 스키마명 (TARGET_SCHEMA_PREFIX 적용)
tgt_schema() { echo "${TARGET_SCHEMA_PREFIX:-}$1"; }

# 모든 대상 스키마명을 한 줄에 하나씩
all_target_schemas() {
    local s
    while read -r s; do tgt_schema "$s"; done < <(all_schemas)
}

# "a, b,c" -> ["a","b","c"]
csv_to_json_array() {
    local out="" x
    IFS=',' read -ra parts <<<"$1"
    for x in "${parts[@]}"; do
        x="$(sed 's/^ *//; s/ *$//' <<<"$x")"
        [[ -z "$x" ]] && continue
        out+="${out:+,}\"${x}\""
    done
    echo "[${out}]"
}

# "a, b" -> 'a','b'  (SQL IN 절용)
csv_to_sql_in() {
    local out="" x
    IFS=',' read -ra parts <<<"$1"
    for x in "${parts[@]}"; do
        x="$(sed 's/^ *//; s/ *$//' <<<"$x")"
        [[ -z "$x" ]] && continue
        out+="${out:+,}'${x}'"
    done
    echo "$out"
}

# ---------------------------------------------------------------------------
# mysqlsh 실행
# ---------------------------------------------------------------------------
_mysqlsh_base_args() {
    local args=(--mysql --js --no-wizard)
    [[ -n "${MYSQLSH_CREDENTIAL_HELPER:-}" ]] && \
        args+=("--credential-store-helper=${MYSQLSH_CREDENTIAL_HELPER}")
    [[ -n "${MYSQLSH_LOG_LEVEL:-}" ]] && args+=("--log-level=${MYSQLSH_LOG_LEVEL}")
    # run_backup.sh가 실행별 파일(LOG_DIR/mysqlsh_<RUN_ID>.log)로 지정. 없으면 mysqlsh 기본(~/.mysqlsh/mysqlsh.log)
    [[ -n "${MYSQLSH_LOG_FILE:-}" ]] && args+=("--log-file=${MYSQLSH_LOG_FILE}")
    printf '%s\n' "${args[@]}"
}

# sh_script <uri> <js 파일>   (입력은 호출 전에 MSB_* 환경변수로 export)
# stdin은 /dev/null: 비밀번호가 credential store에 없으면 프롬프트 대기 대신 즉시 실패
sh_script() {
    local uri="$1" js="$2"
    local -a base; mapfile -t base < <(_mysqlsh_base_args)
    "$MYSQLSH_BIN" "${base[@]}" --uri "$uri" -f "$js" </dev/null
}

# ---------------------------------------------------------------------------
# 진행률
# ---------------------------------------------------------------------------
# mysqlsh의 showProgress 출력은 "\r"로 같은 줄을 계속 덮어쓴다 (파일로 보내도 동일).
# progress_filter <진행 파일> <라벨>
#   - "\r"로 끝나는 조각(진행률)  -> <진행 파일>에 최신 1줄만 덮어씀 (status.sh가 읽음)
#                                   + PROGRESS_LOG_INTERVAL초마다 로그에 "[progress]" 한 줄
#   - "\n"로 끝나는 줄(일반 출력) -> 그대로 stdout (로그)
progress_filter() {
    local pf="$1" label="$2"
    awk -v pf="$pf" -v label="$label" -v every="${PROGRESS_LOG_INTERVAL:-600}" '
        BEGIN { RS = "\r|\n"; last = 0 }
        {
            if (RT == "\r") {
                line = $0; gsub(/^[ \t]+|[ \t]+$/, "", line)
                if (line == "") next
                printf "%s\t%s\t%s\n", strftime("%Y-%m-%d %H:%M:%S"), label, line > pf
                close(pf)
                if (every > 0 && systime() - last >= every) {
                    print "[progress] " label ": " line; fflush(); last = systime()
                }
                next
            }
            print; fflush()
        }'
}

# 진행 파일에 최종 상태 기록:  progress_mark <진행 파일> <라벨> <메시지>
progress_mark() {
    [[ "$PROGRESS_ON" == "true" ]] || return 0
    printf '%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$2" "$3" > "$1"
}

# sh_script와 같지만, 진행률이 켜져 있으면 출력을 progress_filter로 거른다
#   sh_script_progress <uri> <js> <진행 파일> <라벨>
sh_script_progress() {
    local uri="$1" js="$2" pf="$3" label="$4"
    if [[ "$PROGRESS_ON" == "true" ]]; then
        sh_script "$uri" "$js" 2>&1 | progress_filter "$pf" "$label"
        return "${PIPESTATUS[0]}"
    fi
    sh_script "$uri" "$js"
}

# sh_query <uri> <sql>  -> 탭 구분 행 (헤더 없음)
sh_query() {
    local uri="$1" sql="$2" out rc
    local -a base; mapfile -t base < <(_mysqlsh_base_args)
    out="$(MSB_SQL="$sql" "$MYSQLSH_BIN" "${base[@]}" --uri "$uri" \
            -f "$LIB_DIR/query.js" </dev/null 2>&1)"
    rc=$?
    if (( rc != 0 )); then
        err "쿼리 실패 ($uri): $out"
        return "$rc"
    fi
    grep '^ROW	' <<<"$out" | cut -f2- || true
}

# 단일 값 조회
sh_scalar() { sh_query "$1" "$2" | head -n1; }

# ---------------------------------------------------------------------------
# 알림
# ---------------------------------------------------------------------------
notify() {
    local level="$1" msg="$2"
    [[ -z "${SLACK_WEBHOOK_URL:-}" ]] && return 0
    local icon=":white_check_mark:"
    [[ "$level" == "ERROR" ]] && icon=":rotating_light:"
    [[ "$level" == "WARN"  ]] && icon=":warning:"
    local text="${icon} [mysqlsh-backup $(hostname -s)] ${msg}"
    text="${text//\\/\\\\}"; text="${text//\"/\\\"}"
    curl -sS -m 10 -X POST -H 'Content-Type: application/json' \
        --data "{\"text\":\"${text}\"}" "$SLACK_WEBHOOK_URL" >/dev/null \
        || warn "Slack 알림 전송 실패"
}
