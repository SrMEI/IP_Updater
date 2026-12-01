#!/bin/bash
set -u
OUT=${1:-/vagrant/logs/test_portapapeles_guest_additions.log}
mkdir -p "$(dirname "$OUT")"
exec > >(tee "$OUT") 2>&1

SHOWIP="/usr/local/bin/mostrar_ip.sh"
if [[ ! -x "$SHOWIP" ]]; then
  echo "[FAIL] No se encontró la ventana de URLs del actualizador"
  exit 1
fi
fake_bin=$(mktemp -d "${TMPDIR:-/tmp}/test-vboxcontrol.XXXXXX") || exit 1
trap 'rm -rf "$fake_bin"' EXIT

cat > "$fake_bin/VBoxControl" <<'EOF'
#!/bin/sh
exit "${VBOXCONTROL_STATUS:-0}"
EOF
chmod 755 "$fake_bin/VBoxControl"

output=$(printf '\n' | PATH="$fake_bin:$PATH" "$SHOWIP" --pausa 2>&1) || {
  echo "[FAIL] No se pudo abrir la ventana de URLs"
  exit 1
}
if grep -Fq "Activa el portapapeles bidireccional y copia este enlace." <<<"$output"; then
  echo "[PASS] Guest Additions detected: clipboard instructions are shown"
else
  echo "[FAIL] Clipboard instructions were not shown when Guest Additions were detected"
  exit 1
fi

output=$(printf '\n' | PATH="$fake_bin:$PATH" VBOXCONTROL_STATUS=1 "$SHOWIP" --pausa 2>&1) || {
  echo "[FAIL] No se pudo probar la ventana sin Guest Additions activas"
  exit 1
}
if grep -Fq "Activa el portapapeles bidireccional" <<<"$output"; then
  echo "[FAIL] Clipboard instructions were shown when Guest Additions were unavailable"
  exit 1
fi
echo "[PASS] Clipboard instructions are hidden when Guest Additions are unavailable"
