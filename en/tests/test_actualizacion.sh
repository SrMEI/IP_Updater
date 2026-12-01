#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_actualizacion.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }
check "Protected configuration file" "test -f /etc/update-ip-webapp.conf && test \"$(stat -c %a /etc/update-ip-webapp.conf)\" = 600"
check "Protected DB_HOST is localhost" "grep -Eq '^DB_HOST=(localhost|\"localhost\")$' /etc/update-ip-webapp.conf"
check "Service enabled" "systemctl is-enabled --quiet update-ip-webapp.service"
check "Updater responds" "/usr/local/sbin/actualizador_de_IP --diagnostico >/dev/null"
check "Diagnostic report created" "test -s /root/diagnostico_ip_webapp.txt"
echo "RESULT: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
