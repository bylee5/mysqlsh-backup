#!/usr/bin/env bash
# iostat/pidstat 결과를 한눈에 보이게 요약한다 (sysstat 필요).
#
#   bin/iosum.sh                 # 5초 간격, Ctrl-C까지 반복
#   bin/iosum.sh 10 3            # 10초 간격, 3회
#   IOPS_LIMIT="nvme1n1=6000,nvme0n1=3000" bin/iosum.sh
#   IOPS_LIMIT=6000 MBPS_LIMIT="125,nvme1n1=250" DEVICES="nvme1n1 nvme0n1" bin/iosum.sh
#
# 출력: CPU(사용/iowait/idle), 장치별 IOPS·MB/s와 한도 대비 %, 대기 시간, 큐 길이,
#       디스크 사용량(마운트된 파일시스템 합계), I/O 상위 프로세스
#
# 한도(IOPS_LIMIT, MBPS_LIMIT) 형식: 쉼표로 구분한 "장치=값" 목록. '=' 없는 값은 나머지 장치의 기본값.
#   예) "6000"  "nvme1n1=6000,nvme0n1=3000"  "3000,nvme1n1=6000"
#   지정하지 않은 장치는 gp3 기본값(3000 IOPS / 125 MB/s)을 쓴다.
set -uo pipefail
export LC_ALL=C

INTERVAL="${1:-5}"
COUNT="${2:-0}"                   # 0 = 무한 반복
IOPS_LIMIT="${IOPS_LIMIT:-3000}"
MBPS_LIMIT="${MBPS_LIMIT:-125}"
TOP_N="${TOP_N:-5}"

command -v iostat >/dev/null || { echo "iostat 없음: yum install -y sysstat" >&2; exit 1; }
[[ "$INTERVAL" =~ ^[1-9][0-9]*$ && "$COUNT" =~ ^[0-9]+$ ]] || { echo "사용법: $0 [간격초] [횟수]" >&2; exit 1; }
HAS_PIDSTAT=false; command -v pidstat >/dev/null && HAS_PIDSTAT=true

# "3000,nvme1n1=6000" -> "default=3000;nvme1n1=6000;"  (형식 오류면 종료)
parse_limits() {
    local name="$1" spec="$2" def="$3" out="" tok
    IFS=',' read -ra toks <<<"$spec"
    for tok in "${toks[@]}"; do
        tok="${tok// /}"; [[ -z "$tok" ]] && continue
        if [[ "$tok" =~ ^[1-9][0-9]*$ ]]; then
            def="$tok"
        elif [[ "$tok" =~ ^[A-Za-z0-9_-]+=[1-9][0-9]*$ ]]; then
            out+="$tok;"
        else
            echo "$name 형식 오류: '$tok' (예: 6000 또는 nvme1n1=6000,nvme0n1=3000)" >&2; exit 1
        fi
    done
    echo "default=$def;$out"
}
IOPS_MAP=$(parse_limits IOPS_LIMIT "$IOPS_LIMIT" 3000) || exit 1
MBPS_MAP=$(parse_limits MBPS_LIMIT "$MBPS_LIMIT" 125) || exit 1

# 장치 목록: 지정이 없으면 마운트된 파티션이 있는 디스크 전부
if [[ -z "${DEVICES:-}" ]]; then
    DEVICES=$(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}' | while read -r d; do
        lsblk -nro MOUNTPOINT "/dev/$d" | grep -q . && echo "$d"; done | xargs)
fi
[[ -n "$DEVICES" ]] || { echo "장치를 찾지 못함 (DEVICES 지정)" >&2; exit 1; }

# 장치 -> 마운트 지점 (예: nvme1n1=/data;nvme0n1=/,/boot)
MOUNTS=""
for d in $DEVICES; do
    m=$(lsblk -nro MOUNTPOINT "/dev/$d" 2>/dev/null | grep . | grep -v '^\[SWAP\]' | paste -sd, -)
    lsblk -nro MOUNTPOINT "/dev/$d" 2>/dev/null | grep -q '^\[SWAP\]' && m="${m:+$m,}swap"
    MOUNTS+="$d=${m:--};"
done

# 장치별 디스크 사용량: 마운트된 파일시스템의 used/size 합계 (바이트) -> "nvme1n1=used size;"
disk_usage() {
    local d m mp used size out=""
    for d in $DEVICES; do
        used=0; size=0
        m=$(lsblk -nro MOUNTPOINT "/dev/$d" 2>/dev/null | grep '^/')
        for mp in $m; do
            read -r u s < <(df -B1 --output=used,size "$mp" 2>/dev/null | tail -1)
            [[ "${u:-}" =~ ^[0-9]+$ ]] && { used=$((used + u)); size=$((size + s)); }
        done
        out+="$d=$used $size;"
    done
    echo "$out"
}

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
n=0
while :; do
    # 같은 구간을 동시에 측정 (-y: 부팅 이후 평균 제외)
    # shellcheck disable=SC2086
    iostat -xm -y "$INTERVAL" 1 $DEVICES > "$TMP/io" 2>&1 &
    $HAS_PIDSTAT && pidstat -d "$INTERVAL" 1 > "$TMP/pid" 2>/dev/null &
    wait

    echo "=== $(date '+%F %T')  (${INTERVAL}초 평균) ==="
    awk -v imap="$IOPS_MAP" -v mmap="$MBPS_MAP" -v mounts="$MOUNTS" -v usage="$(disk_usage)" '
        function load(s, arr,   n, a, i, kv) {
            n = split(s, a, ";")
            for (i = 1; i <= n; i++) if (a[i] != "") { split(a[i], kv, "="); arr[kv[1]] = kv[2] }
        }
        function lim(arr, d) { return (d in arr) ? arr[d] + 0 : arr["default"] + 0 }
        function gb(b) {
            if (b >= 1099511627776) return sprintf("%.1fT", b / 1099511627776)
            return sprintf(b < 10737418240 ? "%.1fG" : "%.0fG", b / 1073741824)
        }
        BEGIN { load(imap, il); load(mmap, ml); load(mounts, mp); load(usage, us) }
        function col(name) { return (name in h) ? $(h[name]) + 0 : 0 }
        /^avg-cpu:/ {
            for (i = 2; i <= NF; i++) ch[$i] = i - 1
            getline
            usr = $(ch["%user"]) + $(ch["%nice"]); sys = $(ch["%system"])
            iow = $(ch["%iowait"]); st = $(ch["%steal"]); idl = $(ch["%idle"])
            printf "CPU  used %5.1f%% (user %.1f / sys %.1f)   iowait %5.1f%%   idle %5.1f%%   steal %.1f%%\n",
                   usr + sys, usr, sys, iow, idl, st
            next
        }
        /^Device:?[ \t]/ {
            delete h; for (i = 1; i <= NF; i++) h[$i] = i
            printf "%-9s %-16s %11s %18s %6s %21s %6s %13s %6s  %s\n",
                   "DEVICE", "MOUNT", "LIMIT IO/MB", "IOPS (read/write)", "IOPS%", "MB/s (read/write)", "MB%",
                   "await ms r/w", "queue", "DISK used/size"
            dev = 1; next
        }
        dev && NF > 3 {
            d = $1; li = lim(il, d); lm = lim(ml, d)
            r = col("r/s"); w = col("w/s"); rm = col("rMB/s"); wm = col("wMB/s")
            iops = r + w; mb = rm + wm
            q = ("aqu-sz" in h) ? col("aqu-sz") : col("avgqu-sz")   # sysstat 12+ / 11 이하
            disk = "-"
            if ((d in us)) { split(us[d], uz, " "); if (uz[2] > 0) disk = sprintf("%s/%s (%.0f%%)", gb(uz[1]), gb(uz[2]), uz[1] * 100 / uz[2]) }
            printf "%-9s %-16s %11s %6.0f (%4.0f/%4.0f) %5.0f%% %7.1f (%5.1f/%5.1f) %5.0f%% %6.1f/%-6.1f %6.1f  %s\n",
                   d, substr(mp[d] == "" ? "-" : mp[d], 1, 16), li "/" lm, iops, r, w, iops * 100 / li,
                   mb, rm, wm, mb * 100 / lm, col("r_await"), col("w_await"), q, disk
        }
    ' "$TMP/io"

    if $HAS_PIDSTAT; then
        awk -v top="$TOP_N" '
            /^Average:/ && /PID/ { for (i = 1; i <= NF; i++) h[$i] = i; hdr = 1; next }
            hdr && /^Average:/ {
                rd = $(h["kB_rd/s"]) / 1024; wr = $(h["kB_wr/s"]) / 1024
                if (rd + wr >= 0.1) printf "%.3f\t%s\t%.1f\t%.1f\t%s\n", rd + wr, $(h["PID"]), rd, wr, $(h["Command"])
            }
        ' "$TMP/pid" | sort -t$'\t' -k1,1 -rn | head -n "$TOP_N" |
        awk -F'\t' 'NR == 1 { printf "I/O 상위 프로세스 (MB/s)\n  %-8s %8s %8s  %s\n", "PID", "read", "write", "command" }
                    { printf "  %-8s %8.1f %8.1f  %s\n", $2, $3, $4, $5 }
                    END { if (NR == 0) print "I/O 상위 프로세스: 0.1 MB/s 이상 없음" }'
    fi
    echo

    n=$((n + 1))
    (( COUNT > 0 && n >= COUNT )) && break
done
