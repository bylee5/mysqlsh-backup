#!/usr/bin/env bash
# iostat/pidstat 결과를 한눈에 보이게 요약한다 (sysstat 필요).
#
#   bin/iosum.sh                 # 5초 간격, Ctrl-C까지 반복
#   bin/iosum.sh 10 3            # 10초 간격, 3회
#   IOPS_LIMIT=3000 MBPS_LIMIT=125 DEVICES="nvme1n1 nvme0n1" bin/iosum.sh
#
# 출력: CPU(사용/iowait/idle), 장치별 IOPS·MB/s와 한도 대비 %, 대기 시간, 큐 길이, I/O 상위 프로세스
# 한도(기본 gp3 기본값 3000 IOPS / 125 MB/s)는 모든 장치에 같게 적용한다.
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

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
n=0
while :; do
    # 같은 구간을 동시에 측정 (-y: 부팅 이후 평균 제외)
    # shellcheck disable=SC2086
    iostat -xm -y "$INTERVAL" 1 $DEVICES > "$TMP/io" 2>&1 &
    $HAS_PIDSTAT && pidstat -d "$INTERVAL" 1 > "$TMP/pid" 2>/dev/null &
    wait

    echo "=== $(date '+%F %T')  (${INTERVAL}초 평균, 한도 ${IOPS_LIMIT} IOPS / ${MBPS_LIMIT} MB/s) ==="
    awk -v il="$IOPS_LIMIT" -v ml="$MBPS_LIMIT" -v mounts="$MOUNTS" '
        BEGIN {
            nm = split(mounts, a, ";")
            for (i = 1; i <= nm; i++) if (a[i] != "") { split(a[i], kv, "="); mp[kv[1]] = kv[2] }
        }
        function col(name) { return (name in h) ? $(h[name]) + 0 : 0 }
        function mark(p)   { return p >= 90 ? " <-LIMIT" : "" }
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
            printf "%-9s %-16s %18s %6s %21s %6s %13s %6s %5s\n",
                   "DEVICE", "MOUNT", "IOPS (read/write)", "IOPS%", "MB/s (read/write)", "MB%", "await ms r/w", "queue", "util"
            dev = 1; next
        }
        dev && NF > 3 {
            r = col("r/s"); w = col("w/s"); rm = col("rMB/s"); wm = col("wMB/s")
            iops = r + w; mb = rm + wm; ip = iops * 100 / il; mpct = mb * 100 / ml
            q = ("aqu-sz" in h) ? col("aqu-sz") : col("avgqu-sz")   # sysstat 12+ / 11 이하
            printf "%-9s %-16s %6.0f (%4.0f/%4.0f) %5.0f%% %7.1f (%5.1f/%5.1f) %5.0f%% %6.1f/%-6.1f %6.1f %4.0f%%%s%s\n",
                   $1, substr(mp[$1] == "" ? "-" : mp[$1], 1, 16), iops, r, w, ip, mb, rm, wm, mpct,
                   col("r_await"), col("w_await"), q, col("%util"), mark(ip), (ip >= 90 ? "" : mark(mpct))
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
