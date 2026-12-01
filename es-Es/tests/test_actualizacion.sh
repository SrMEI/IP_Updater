#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_actualizacion.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }
check "Configuración protegida" "test -f /etc/update-ip-webapp.conf && test \"$(stat -c %a /etc/update-ip-webapp.conf)\" = 600"
check "DB_HOST protegido es localhost" "grep -Eq '^DB_HOST=(localhost|\"localhost\")$' /etc/update-ip-webapp.conf"
check "Servicio habilitado" "systemctl is-enabled --quiet update-ip-webapp.service"
check "Actualizador responde" "/usr/local/sbin/actualizador_de_IP --diagnostico >/dev/null"
check "Informe creado" "test -s /root/diagnostico_ip_webapp.txt"
echo "RESULTADO: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
