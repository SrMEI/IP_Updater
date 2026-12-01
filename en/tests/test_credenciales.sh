#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_credenciales.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1
source "$(dirname "$0")/common.sh"
load_lab_env || exit 1
if lab_mariadb_with_password 'intentionally-wrong-lab-password' -e 'SELECT 1' >/dev/null 2>&1; then
  echo "[FAIL] Incorrect password was accepted"
  exit 1
else
  echo "[PASS] Incorrect password rejected"
fi
if lab_mariadb -e 'SELECT 1' >/dev/null 2>&1; then
  echo "[PASS] Correct password accepted"
  exit 0
else
  echo "[FAIL] Correct password was rejected"
  exit 1
fi
