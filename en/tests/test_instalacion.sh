#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_instalacion.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
source "$(dirname "$0")/common.sh"
load_lab_env || exit 1
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }

check "MariaDB is active" "systemctl is-active --quiet mariadb"
check "Apache is active" "systemctl is-active --quiet apache2"
check "WordPress is installed" "test -f /var/www/wordpress/wp-config.php"
check "Moodle is installed" "test -f /var/www/html/moodle/config.php"
check "WordPress DB_HOST is localhost" "grep -q \"DB_HOST.*localhost\" /var/www/wordpress/wp-config.php"
check "Moodle dbhost is localhost" "grep -Eq 'dbhost[[:space:]]*=.*localhost' /var/www/html/moodle/config.php"
check "MariaDB is accessible to the lab user" "lab_mariadb -e 'SELECT 1' >/dev/null"
check "WordPress responds" "curl -fsS --max-time 10 http://127.0.0.1/ >/dev/null"
check "Moodle responds" "curl -fsS --max-time 10 http://127.0.0.1/moodle/ >/dev/null"
echo "RESULT: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
