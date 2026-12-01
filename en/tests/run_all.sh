#!/bin/bash
set -u
mkdir -p /vagrant/logs
FAIL=0
for test in \
  test_instalacion.sh \
  test_credenciales.sh \
  test_actualizacion.sh \
  test_retencion_backups.sh \
  test_clipboard_guest_additions.sh \
  test_cambio_ip.sh
do
  echo "===== Running $test ====="
  "/vagrant/tests/$test" "/vagrant/logs/$test.log" || FAIL=$((FAIL+1))
done
echo "OVERALL RESULT: $FAIL test(s) failed"
exit "$FAIL"
