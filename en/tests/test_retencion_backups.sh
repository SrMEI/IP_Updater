#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_retencion_backups.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1

if [[ ! -r /etc/update-ip-webapp.conf ]]; then
  echo "[FAIL] Updater configuration was not found"
  exit 1
fi
. /etc/update-ip-webapp.conf
if [[ ! -d "$BACKUP_DIR" ]]; then
  echo "[FAIL] Backup directory does not exist"
  exit 1
fi

stamp=$(date +%Y%m%d-%H%M%S)
expired="$BACKUP_DIR/test_expired_${stamp}.bak"
recent="$BACKUP_DIR/test_recent_${stamp}.bak"
cleanup() { rm -f "$expired" "$recent"; }
trap cleanup EXIT
printf 'expired test fixture\n' > "$expired"
printf 'recent test fixture\n' > "$recent"
touch -d '15 days ago' "$expired"
touch -d '13 days ago' "$recent"

if ! /usr/local/bin/update_ip_webapp.sh; then
  echo "[FAIL] Could not run the update service"
  exit 1
fi

PASS=0; FAIL=0
check() {
  if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi
}
check "Backups older than 14 days are removed" "test ! -e '$expired'"
check "Backups newer than 14 days are kept" "test -f '$recent'"
echo "RESULT: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
