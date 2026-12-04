#!/usr/bin/env bash
# 검증: 소스(reader) vs 대상 객체 목록 비교 (+ 선택: 테이블별 행 수 비교)
#   사용법: 40_verify.sh <RUN_DIR> [설정파일]
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
RUN_DIR="${1:?RUN_DIR 필요}"
load_config "${2:-}"

VDIR="$RUN_DIR/verify"
mkdir -p "$VDIR"
export LC_ALL=C
T0=$(date +%s)
log "===== VERIFY ====="

objects_sql() {
    local in="$1"
    cat <<SQL
SELECT TABLE_SCHEMA, IF(TABLE_TYPE='VIEW','VIEW','TABLE'), TABLE_NAME
  FROM information_schema.TABLES   WHERE TABLE_SCHEMA   IN ($in)
UNION ALL
SELECT ROUTINE_SCHEMA, ROUTINE_TYPE, ROUTINE_NAME
  FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA IN ($in)
UNION ALL
SELECT TRIGGER_SCHEMA, 'TRIGGER', TRIGGER_NAME
  FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA IN ($in)
UNION ALL
SELECT EVENT_SCHEMA, 'EVENT', EVENT_NAME
  FROM information_schema.EVENTS   WHERE EVENT_SCHEMA   IN ($in)
SQL
}

# ---- 1) 객체 목록 비교 -------------------------------------------------------
: > "$VDIR/source_objects.tsv"
for s in "${SOURCES[@]}"; do
    sh_query "$(src_uri "$s")" "$(objects_sql "$(csv_to_sql_in "$(src_schemas "$s")")")" \
        >> "$VDIR/source_objects.tsv" || die "[$s] 소스 객체 조회 실패"
done
sort -o "$VDIR/source_objects.tsv" "$VDIR/source_objects.tsv"

ALL_IN="$(csv_to_sql_in "$(all_schemas | paste -sd,)")"
sh_query "$TARGET_URI" "$(objects_sql "$ALL_IN")" | sort > "$VDIR/target_objects.tsv" \
    || die "대상 객체 조회 실패"

RESULT=0
log "객체 수 (스키마/유형별, 소스 | 대상):"
join -a1 -a2 -e0 -o 0,1.2,2.2 \
    <(awk -F'\t' '{print $1"/"$2}' "$VDIR/source_objects.tsv" | sort | uniq -c | awk '{print $2, $1}') \
    <(awk -F'\t' '{print $1"/"$2}' "$VDIR/target_objects.tsv" | sort | uniq -c | awk '{print $2, $1}') \
  | while read -r k a b; do
        printf '    %-40s %8s | %-8s %s\n' "$k" "$a" "$b" "$([[ $a == "$b" ]] || echo '<-- 불일치')"
    done

{ comm -23 "$VDIR/source_objects.tsv" "$VDIR/target_objects.tsv" | sed 's/^/소스에만\t/'
  comm -13 "$VDIR/source_objects.tsv" "$VDIR/target_objects.tsv" | sed 's/^/대상에만\t/'
} > "$VDIR/objects.diff"
if [[ -s "$VDIR/objects.diff" ]]; then
    err "객체 목록 불일치 (덤프 이후 DDL이 있었을 수도 있음). 상세: $VDIR/objects.diff"
    head -n 50 "$VDIR/objects.diff" >&2
    RESULT=1
else
    log "객체 목록 일치 ($(wc -l < "$VDIR/source_objects.tsv")개)"
fi

# ---- 2) 행 수 비교 (선택) ----------------------------------------------------
if [[ "${VERIFY_ROWCOUNT:-false}" == "true" ]]; then
    log "행 수 비교 시작 (허용 오차 ${VERIFY_ROWCOUNT_TOLERANCE_PCT:-1}%)"
    tables_json() {  # <스키마/유형/이름 tsv> -> [["s","t"],...]  (TABLE만)
        awk -F'\t' 'BEGIN{printf "["} $2=="TABLE"{printf "%s[\"%s\",\"%s\"]", (n++?",":""), $1, $3} END{printf "]"}' "$1"
    }

    declare -a PIDS=()
    for s in "${SOURCES[@]}"; do
        # 이 소스 소속 스키마의 객체만 추림
        awk -F'\t' -v l="$(src_schemas "$s")" \
            'BEGIN{n=split(l,a,","); for(i=1;i<=n;i++){gsub(/ /,"",a[i]); ok[a[i]]=1}} ok[$1]' \
            "$VDIR/source_objects.tsv" > "$VDIR/src_$s.obj"
        (
            out="$(MSB_TABLES="$(tables_json "$VDIR/src_$s.obj")" \
                sh_script "$(src_uri "$s")" "$LIB_DIR/rowcount.js")" || exit 1
            grep '^ROW	' <<<"$out" | cut -f2- > "$VDIR/src_$s.rows"
        ) &
        PIDS+=($!)
    done
    (
        out="$(MSB_TABLES="$(tables_json "$VDIR/target_objects.tsv")" \
            sh_script "$TARGET_URI" "$LIB_DIR/rowcount.js")" || exit 1
        grep '^ROW	' <<<"$out" | cut -f2- | sort > "$VDIR/target_rows.tsv"
    ) &
    PIDS+=($!)

    RC_RC=0
    for p in "${PIDS[@]}"; do wait "$p" || RC_RC=1; done
    if (( RC_RC )); then
        err "행 수 조회 실패"
        RESULT=1
    else
        cat "$VDIR"/src_*.rows | sort > "$VDIR/source_rows.tsv"
        join -t $'\t' -a1 -a2 -e MISSING -o 0,1.2,2.2 \
            <(awk -F'\t' '{print $1"."$2"\t"$3}' "$VDIR/source_rows.tsv" | sort) \
            <(awk -F'\t' '{print $1"."$2"\t"$3}' "$VDIR/target_rows.tsv" | sort) \
          | awk -F'\t' -v tol="${VERIFY_ROWCOUNT_TOLERANCE_PCT:-1}" '
                { s=$2; t=$3
                  if (s=="MISSING" || t=="MISSING") { print "MISSING\t"$0; bad++; next }
                  d = (s>t ? s-t : t-s); base = (s>0 ? s : 1)
                  if (d*100/base > tol) { print "OVER_TOL\t"$0; bad++ } }
                END { exit (bad>0) }' > "$VDIR/rowcount_mismatch.tsv"
        if (( $? != 0 )); then
            err "행 수 허용 오차 초과 $(wc -l < "$VDIR/rowcount_mismatch.tsv")건. 상세: $VDIR/rowcount_mismatch.tsv"
            head -n 20 "$VDIR/rowcount_mismatch.tsv" >&2
            RESULT=1
        else
            log "행 수 비교 통과 ($(wc -l < "$VDIR/target_rows.tsv")개 테이블)"
        fi
    fi
fi

(( RESULT == 0 )) || die "VERIFY 실패 ($(elapsed "$T0"))"
log "VERIFY 통과 ($(elapsed "$T0"))"
