#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_cambio_ip.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
source "$(dirname "$0")/common.sh"
load_lab_env || exit 1
NEW_IP=$(ip -4 route get 1.1.1.1 | sed -nE 's/.* src ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+).*/\1/p')
if [[ -z "$NEW_IP" ]]; then
  echo "[FAIL] Could not detect the VM's IPv4 address"
  exit 1
fi
lab_mariadb wordpress -e "UPDATE wp_options SET option_value='http://198.51.100.77/' WHERE option_name IN ('siteurl','home')"
sed -i "s|http://[^']*/moodle|http://198.51.100.77/moodle|" /var/www/html/moodle/config.php
if ! /usr/local/sbin/actualizador_de_IP --actualizar >/dev/null 2>&1; then
  echo "[FAIL] The updater returned an error"
  exit 1
fi
PASS=0; FAIL=0
check() { if eval "$2"; then echo "[PASS] $1"; PASS=$((PASS+1)); else echo "[FAIL] $1"; FAIL=$((FAIL+1)); fi; }
check "Current IP detected" "test -n '$NEW_IP'"
check "WordPress replaces the old URL" "lab_mariadb wordpress -N -e \"SELECT option_value FROM wp_options WHERE option_name='siteurl'\" | grep -Fxq \"http://$NEW_IP/\""
check "Moodle config.php points to the current IP" "grep -F \"http://$NEW_IP/moodle\" /var/www/html/moodle/config.php >/dev/null"
check "wp-config still uses localhost" "grep -q \"DB_HOST.*localhost\" /var/www/wordpress/wp-config.php"
check "Moodle still uses localhost" "grep -Eq 'dbhost[[:space:]]*=.*localhost' /var/www/html/moodle/config.php"
check "Protected configuration still uses localhost" "grep -Eq '^DB_HOST=(localhost|\"localhost\")$' /etc/update-ip-webapp.conf"
echo "RESULT: $PASS PASS, $FAIL FAIL"
exit "$FAIL"
