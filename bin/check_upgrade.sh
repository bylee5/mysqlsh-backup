#!/usr/bin/env bash
# (1회성) 각 Aurora 소스가 MySQL 8.4로 옮겨도 문제없는지 점검
#   사용법: check_upgrade.sh [설정파일] [대상버전=8.4]
set -uo pipefail
source "$(dirname "$0")/../lib/common.sh"
load_config "${1:-}"
TV="${2:-8.4}"

RC=0
for s in "${SOURCES[@]}"; do
    log "===== [$s] checkForServerUpgrade -> $TV ====="
    MSB_TARGET_VERSION="$TV" sh_script "$(src_uri "$s")" "$LIB_DIR/upgrade_check.js" || RC=1
done
exit "$RC"
