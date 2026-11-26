#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_instalacion.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
source "$(dirname "$0")/common.sh"
load_lab_env || exit 1
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }

check "MariaDB activo" "systemctl is-active --quiet mariadb"
check "Apache activo" "systemctl is-active --quiet apache2"
check "WordPress existe" "test -f /var/www/wordpress/wp-config.php"
check "Moodle existe" "test -f /var/www/html/moodle/config.php"
check "DB_HOST WordPress es localhost" "grep -q \"DB_HOST.*localhost\" /var/www/wordpress/wp-config.php"
check "dbhost Moodle es localhost" "grep -Eq 'dbhost[[:space:]]*=.*localhost' /var/www/html/moodle/config.php"
check "MariaDB accesible por usuario laboratorio" "lab_mariadb -e 'SELECT 1' >/dev/null"
check "WordPress responde" "curl -fsS --max-time 10 http://127.0.0.1/ >/dev/null"
check "Moodle responde" "curl -fsS --max-time 10 http://127.0.0.1/moodle/ >/dev/null"
echo "RESULTADO: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
