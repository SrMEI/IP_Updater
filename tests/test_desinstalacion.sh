#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_desinstalacion.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
echo "[INFO] Prueba destructiva: ejecútala solo después de crear snapshot."
/usr/local/sbin/actualizador_de_IP --desinstalar >/dev/null
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }
check "Servicio eliminado" "test ! -e /etc/systemd/system/update-ip-webapp.service"
check "Configuración eliminada" "test ! -e /etc/update-ip-webapp.conf"
check "WordPress intacto" "test -f /var/www/wordpress/wp-config.php"
check "Moodle intacto" "test -f /var/www/html/moodle/config.php"
check "Bases intactas" "mariadb -e 'SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME IN (\"wordpress\",\"moodle\")' | grep -q wordpress"
check "Backups conservados" "test -d /var/backups/update_ip_webapp"
echo "RESULTADO: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
