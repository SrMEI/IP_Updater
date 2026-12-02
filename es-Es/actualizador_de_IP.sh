#!/bin/bash
# Actualizador de IP para WordPress y Moodle
# Versión: V18
# Última actualización: 2026-11-26
# Idea: José Luis Serrano
# Autor: Jorge Torres Cabrera
# Feedback y reportes al correo: jretcg@gmail.com
# Desarrollador: Copilot (asistente de desarrollo)
# IA utilizada:
# Claude Sonet 5.5
# Copilot Fusion Standard
#
# Compatibilidad: Debian con Bash y systemd
# Requisitos: MariaDB/MySQL, cliente SQL, iproute2 y Whiptail
#
# Uso:
#   bash actualizador_de_IP.sh             Menú de instalación y mantenimiento
#   bash actualizador_de_IP.sh --diagnostico
#   bash actualizador_de_IP.sh --actualizar
#   bash actualizador_de_IP.sh --desinstalar
#
# Las credenciales SQL se solicitan mediante Whiptail o se recuperan de una
# instalación anterior. DB_HOST se mantiene en localhost. Ejecutar como root.
# La configuración SQL protegida está en /etc/update-ip-webapp.conf.

grep -q $'\r' "$0" && sed -i 's/\r$//' "$0" && exec bash "$0" "$@" # limpia CRLF (saltos de línea de Windows)
SCRIPT_DEST="/usr/local/bin/update_ip_webapp.sh"
SERVICE_DEST="/etc/systemd/system/update-ip-webapp.service"
SERVICE_NAME="update-ip-webapp.service"
SHOWIP_DEST="/usr/local/bin/mostrar_ip.sh"
AUTOSTART_DIR="/etc/xdg/autostart"

IFACE="auto"
# Las credenciales se obtienen del menú o del archivo protegido.
DB_USER=""
DB_PASS=""
DB_HOST="localhost"
WP_DB_NAME="wordpress"
WP_TABLE_PREFIX="wp_"
WP_CONFIG="/var/www/wordpress/wp-config.php"
MOODLE_DB_NAME="moodle"
MOODLE_SUBDIR="moodle"   # solo se usa si no se puede leer de config.php
MOODLE_CONFIG="/var/www/html/moodle/config.php"
MOODLE_DATA="/var/moodledata"
DHCP_TIMEOUT=120
DB_TIMEOUT=120
BACKUP_DIR="/var/backups/update_ip_webapp"

# --- Opciones adicionales (normalmente no hace falta tocarlas) ---
WP_SUBDIR="auto"                 # carpeta web de WordPress; "auto" = se deduce de la URL guardada en la BD
BACKUPS_TO_KEEP=10               # copias de seguridad que se conservan de cada tipo
FORCE_ANY_HOST="no"              # yes = sustituir también hosts que no sean IP ni localhost
CONF_DEST="/etc/update-ip-webapp.conf"
PROFILE_DEST="/etc/profile.d/mostrar-ip.sh"
ISSUE_DEST="/etc/issue.d/99-update-ip-webapp.issue"
HOOK_NM="/etc/NetworkManager/dispatcher.d/90-update-ip-webapp"
HOOK_IFUPDOWN="/etc/network/if-up.d/update-ip-webapp"
HOOK_NETWORKD="/etc/networkd-dispatcher/routable.d/50-update-ip-webapp"
PROGRAM_DEST="/usr/local/sbin/actualizador_de_IP"   # copia del programa para usar --diagnostico, etc. tras instalar
PROGRAM_VERSION="V18"

# ---- Modos de uso -----------------------------------------------------------------
# Sin opciones se INSTALA (como siempre). Con opciones: diagnóstico, actualizar, desinstalar.
MODE="menu"; VERBOSE=0; FULL=0; BAD=""
for arg in "$@"; do
    case "$arg" in
        -v|--verbose)        VERBOSE=1 ;;
        -c|--completo)       FULL=1 ;;
        -d|--diagnostico)    MODE="diagnostico" ;;
        -a|--actualizar)     MODE="actualizar" ;;
        -u|--desinstalar)    MODE="desinstalar" ;;
        -h|--ayuda|--help)   MODE="ayuda" ;;
        *)                   MODE="ayuda-error"; BAD="$arg" ;;
    esac
done

ERRTAG="instalar_update_ip_webapp"; [[ "$MODE" != "instalar" ]] && ERRTAG="actualizador_de_IP"
err() { echo "[ERROR] $ERRTAG: $1" >&2; exit 1; }
say() { [[ $VERBOSE -eq 1 ]] && echo "$1"; return 0; }

# ======================================================================================
#  MODOS ADICIONALES: ayuda, actualizar, desinstalar y diagnóstico
#  (el modo por defecto, sin opciones, abre el menú interactivo)
# ======================================================================================
modo_ayuda() {
    local f; f=$(basename "$0")
    cat <<EOF
actualizador_de_IP $PROGRAM_VERSION - mantiene WordPress y Moodle funcionando cuando cambia la IP

Uso (como root):
  bash $f                      Abre el menú de instalación, actualización o desinstalación
  bash $f -v                   Instala mostrando los pasos
  bash $f --diagnostico        Comprueba todo y explica por qué algo no funciona (solo lee)
  bash $f --diagnostico -c     Igual, mostrando todas las comprobaciones en pantalla
  bash $f --actualizar         Actualiza la IP ahora mismo
  bash $f --desinstalar        Desinstala el programa

Una vez instalado, los mismos modos están siempre disponibles con:
  $(basename "$PROGRAM_DEST") --diagnostico | --actualizar | --desinstalar
EOF
}

modo_actualizar() {
    [[ $EUID -ne 0 ]] && err "Ejecuta como root: 'su -' y después bash $0 --actualizar"
    [[ -r "$CONF_DEST" ]] || err "No hay ninguna instalación ($CONF_DEST no existe). Instala primero: bash $(basename "$0")"
    . "$CONF_DEST" 2>/dev/null
    DB_HOST="localhost"
    [[ -x "$SCRIPT_DEST" ]] || err "Falta $SCRIPT_DEST: vuelve a instalar."
    "$SCRIPT_DEST"; local rc=$?
    [[ -x "$SHOWIP_DEST" ]] && "$SHOWIP_DEST"
    exit $rc
}

modo_desinstalar() {
    [[ $EUID -ne 0 ]] && err "Ejecuta como root: 'su -' y después bash $0 --desinstalar (o sudo bash $0 --desinstalar)"

    # Si el instalador dejó su configuración, se usan las rutas reales con las que instaló
    # (si no existe, por ejemplo en una instalación antigua, valen las de la cabecera)
    [[ -r "$CONF_DEST" ]] && . "$CONF_DEST" 2>/dev/null

    local KEEP_PROGRAM=0 self_path program_path
    if [[ "${REINSTALL_AFTER_UNINSTALL:-0}" == 1 ]]; then
        self_path=$(readlink -f "$0")
        program_path=$(readlink -f "$PROGRAM_DEST" 2>/dev/null || true)
        [[ -n "$self_path" && "$self_path" == "$program_path" ]] && KEEP_PROGRAM=1
    fi

    # 1) Primero los hooks de red, para que ningún evento relance el servicio a mitad
    rm -f "$HOOK_NM" "$HOOK_IFUPDOWN" "$HOOK_NETWORKD"

    # 2) Parar y deshabilitar mientras el fichero de la unidad todavía existe
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
    systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1
    # Restos de versiones anteriores (con temporizador)
    systemctl disable --now update-ip-webapp.timer >/dev/null 2>&1
    systemctl reset-failed update-ip-webapp.timer >/dev/null 2>&1
    # Por si el enlace de arranque hubiera quedado huérfano
    rm -f "/etc/systemd/system/multi-user.target.wants/$SERVICE_NAME" \
          /etc/systemd/system/multi-user.target.wants/update-ip-webapp.timer \
          /etc/systemd/system/timers.target.wants/update-ip-webapp.timer

    # 3) Ficheros instalados (las copias de seguridad NO se tocan)
    rm -f "$SERVICE_DEST" /etc/systemd/system/update-ip-webapp.service \
          /etc/systemd/system/update-ip-webapp.timer \
          "$SCRIPT_DEST" /usr/local/bin/update_ip_webapp.sh /usr/local/sbin/update_ip_webapp.sh \
          "$SHOWIP_DEST" /usr/local/bin/mostrar_ip.sh \
          "$AUTOSTART_DIR/mostrar-ip.desktop" "$AUTOSTART_DIR/mostrar_ip.desktop" \
          /etc/xdg/autostart/mostrar-ip.desktop /etc/xdg/autostart/mostrar_ip.desktop \
          "$PROFILE_DEST" /etc/profile.d/mostrar-ip.sh /etc/profile.d/show-ip.sh \
          "$ISSUE_DEST" /etc/issue.d/99-update-ip-webapp.issue \
          /run/update-ip-webapp.lock
    if [[ $KEEP_PROGRAM -eq 0 ]]; then
        rm -f "$PROGRAM_DEST" /usr/local/sbin/actualizador_de_IP
    fi
    rm -rf /var/lib/update-ip-webapp
    rm -f "$CONF_DEST"      # contiene la contraseña de la base de datos

    # Carpetas que creó el instalador (no existían antes): se quitan solo si han quedado vacías
    [[ "${CREATED_ISSUE_DIR:-0}" == 1 ]]     && rmdir "$(dirname "$ISSUE_DEST")" 2>/dev/null
    [[ "${CREATED_AUTOSTART_DIR:-0}" == 1 ]] && rmdir "$AUTOSTART_DIR" 2>/dev/null

    systemctl daemon-reload
    agetty --reload 2>/dev/null

    echo "[OK] Desinstalación completada. Las copias de seguridad se conservan en $BACKUP_DIR."
    [[ "${REINSTALL_AFTER_UNINSTALL:-0}" == 1 ]] || exit 0
    return 0
}

# --------------------------------------------------------------------------------------
#  DIAGNÓSTICO (solo lee: no modifica nada del sistema; solo escribe el informe en /root)
# --------------------------------------------------------------------------------------
d_host_of() { grep -oE "https?://[^/:'\" ;?#)]+" <<<"$1" | head -1 | sed -E 's#^https?://##'; }
d_path_of() { sed -E 's|^https?://[^/]+||; s|[?#].*$||; s|/+$||' <<<"$1"; }
d_fetch() { # url -> cuerpo de la página
    if command -v curl >/dev/null 2>&1; then curl -s -m 8 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then wget -q -T 8 -O - "$1" 2>/dev/null; fi
}
d_code() { # url -> código HTTP (000 = sin respuesta)
    if command -v curl >/dev/null 2>&1; then curl -s -o /dev/null -m 8 -w '%{http_code}' "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -S --spider -T 8 -q "$1" 2>&1 | awk '/HTTP\//{c=$2} END{print (c ? c : "000")}'
    else echo "n/d"; fi
}
d_get() { # url -> "código redirección"
    if command -v curl >/dev/null 2>&1; then curl -s -o /dev/null -m 8 -w '%{http_code} %{redirect_url}' "$1" 2>/dev/null
    else echo "$(d_code "$1") "; fi
}
d_probe() { # base_url -> "código_login|url_del_css|código_css"
    local base="$1" c css="" cc="" origin
    c=$(d_code "$base/wp-login.php")
    if [[ "$c" != "000" && "$c" != "n/d" ]]; then
        css=$(d_fetch "$base/wp-login.php" | sed 's/&#038;/\&/g; s/&amp;/\&/g' \
              | grep -oE "href=['\"][^'\"]+\.css[^'\"]*" | head -1 | sed -E "s/^href=['\"]//")
        origin=$(grep -oE '^https?://[^/]+' <<<"$base")
        if [[ -n "$css" ]]; then
            [[ "$css" == /* ]] && css="$origin$css"
            [[ "$css" != http* ]] && css="$base/$css"
            cc=$(d_code "$css")
        fi
    fi
    echo "$c|$css|$cc"
}

D_CLI=""; D_USER=""; D_PASS=""; D_HOST="localhost"
mysql_opt_quote() {
    local v="$1"
    v=${v//\\/\\\\}; v=${v//\"/\\\"}
    v=${v//$'\n'/\\n}; v=${v//$'\r'/\\r}
    printf '"%s"' "$v"
}
write_mysql_defaults() {
    local file="$1" host="$2" user="$3" pass="$4"
    { printf '[client]\n'; printf 'host=%s\n' "$(mysql_opt_quote "$host")";
      printf 'user=%s\n' "$(mysql_opt_quote "$user")"; printf 'password=%s\n' "$(mysql_opt_quote "$pass")"; } > "$file" || return 1
    chmod 600 "$file"
}
d_db() { # base consulta -> resultado (con el usuario del programa; si falla, como root por socket)
    local out cnf
    [[ -n "$D_CLI" ]] || return 1
    if [[ -n "$D_USER" ]]; then
        cnf=$(mktemp "${TMPDIR:-/tmp}/update-ip-diag.XXXXXX") || return 1
        write_mysql_defaults "$cnf" "$D_HOST" "$D_USER" "$D_PASS" || { rm -f "$cnf"; return 1; }
        out=$("$D_CLI" --defaults-extra-file="$cnf" -N -B "$1" -e "$2" 2>/dev/null); local rc=$?
        rm -f "$cnf"
        [[ $rc -eq 0 ]] && { echo "$out"; return 0; }
    fi
    out=$("$D_CLI" -N -B "$1" -e "$2" 2>/dev/null) && { echo "$out"; return 0; }
    return 1
}
d_db_prog() { # igual, pero SOLO con el usuario del programa (el que usa el servicio)
    local cnf rc
    [[ -n "$D_CLI" && -n "$D_USER" ]] || return 1
    cnf=$(mktemp "${TMPDIR:-/tmp}/update-ip-diag.XXXXXX") || return 1
    write_mysql_defaults "$cnf" "$D_HOST" "$D_USER" "$D_PASS" || { rm -f "$cnf"; return 1; }
    "$D_CLI" --defaults-extra-file="$cnf" -N -B "$1" -e "$2" 2>/dev/null; rc=$?
    rm -f "$cnf"
    return $rc
}

# Registro de comprobaciones: sección, nivel (OK/ERR/AVISO/INFO), clave, valor, ¿sale en el resumen?, solución
E_SEC=(); E_LVL=(); E_KEY=(); E_VAL=(); E_SUM=(); E_FIX=(); D_SEC=""
d_sec() { D_SEC="$1"; }
d_add() { E_SEC+=("$D_SEC"); E_LVL+=("$1"); E_KEY+=("$2"); E_VAL+=("$3"); E_SUM+=("${4:-0}"); E_FIX+=("${5:-}"); }

d_render() { # resumen | completo
    local mode="$1" i last="" lvl tag first line
    for i in "${!E_KEY[@]}"; do
        lvl="${E_LVL[$i]}"
        [[ "$mode" == completo || "${E_SUM[$i]}" == 1 || "$lvl" == ERR || "$lvl" == AVISO ]] || continue
        if [[ "${E_SEC[$i]}" != "$last" ]]; then echo "-- ${E_SEC[$i]} --"; last="${E_SEC[$i]}"; fi
        case "$lvl" in OK) tag="[OK]";; ERR) tag="[ERR]";; AVISO) tag="[AVISO]";; *) tag="[i]";; esac
        first=1
        while IFS= read -r line; do
            if [[ $first -eq 1 ]]; then printf ' %-7s %-22s %s\n' "$tag" "${E_KEY[$i]}" "$line"; first=0
            else printf ' %-7s %-22s %s\n' "" "" "$line"; fi
        done < <(printf '%s\n' "${E_VAL[$i]}" | fold -s -w 46)
    done
}

d_verdict() {
    local i n=0 av=0
    echo "=============================================================================="
    for i in "${!E_LVL[@]}"; do
        [[ "${E_LVL[$i]}" == AVISO ]] && av=$((av + 1))
        [[ "${E_LVL[$i]}" == ERR ]] || continue
        n=$((n + 1))
        { echo "$n) ${E_KEY[$i]}: ${E_VAL[$i]}"; [[ -n "${E_FIX[$i]}" ]] && echo "   -> ${E_FIX[$i]}"; } | fold -s -w 78
    done
    if [[ $n -gt 0 ]]; then
        echo "VEREDICTO: $n PROBLEMA(S) y $av aviso(s)."
    else
        echo "VEREDICTO: sin errores desde DENTRO de la máquina ($av aviso(s))."
        echo "Si en Windows sigue en texto plano: abre EXACTAMENTE la IP de siteurl, pulsa"
        echo "Ctrl+F5 y haz ping a esa IP desde CMD (si no responde, es la red, no el script)."
    fi
}

modo_diagnostico() {
    [[ $EUID -ne 0 ]] && err "Ejecuta el diagnóstico como root: 'su -' y después bash $0 --diagnostico"
    local REPORT="/root/diagnostico_ip_webapp.txt" HAS_CONF=0 f i kv ip

    # Valores del programa instalado (si existe); si no, los de la cabecera de este fichero
    if [[ -r "$CONF_DEST" ]]; then
        HAS_CONF=1
        local CONFIG_DB_HOST
        CONFIG_DB_HOST=$(. "$CONF_DEST" 2>/dev/null; printf '%s' "${DB_HOST:-}")
        if [[ -n "$CONFIG_DB_HOST" && "$CONFIG_DB_HOST" != "localhost" ]]; then
            d_sec "Base de datos"
            d_add AVISO "DB_HOST antiguo" "$CONF_DEST usa '$CONFIG_DB_HOST' en vez de localhost" 1 "Crea una copia con 'cp -a $CONF_DEST $CONF_DEST.backup' y cambia DB_HOST=\"localhost\" sin modificar WordPress/Moodle manualmente."
        fi
        . "$CONF_DEST" 2>/dev/null
    fi
    DB_HOST="localhost"
    # Comando que se sugiere para corregir una IP vieja (si aún no está instalado, hay que instalar)
    local ACT_CMD="$(basename "$PROGRAM_DEST") --actualizar"
    [[ $HAS_CONF -eq 0 ]] && ACT_CMD="bash $(basename "$0")   (instala y actualiza)"
    D_CLI=$(command -v mariadb || command -v mysql)
    if [[ -n "$DB_USER" && -n "$DB_PASS" ]]; then
        D_USER="$DB_USER"; D_PASS="$DB_PASS"; D_HOST="$DB_HOST"
    fi
    [[ -f "$WP_CONFIG" ]] || WP_CONFIG=$(find /var/www -maxdepth 3 -name wp-config.php 2>/dev/null | head -1)
    if [[ ! -f "$MOODLE_CONFIG" ]]; then
        MOODLE_CONFIG=""
        for f in /var/www/html/moodle/config.php /var/www/moodle/config.php $(find /var/www -maxdepth 3 -name config.php 2>/dev/null); do
            grep -qF '$CFG->wwwroot' "$f" 2>/dev/null && { MOODLE_CONFIG="$f"; break; }
        done
    fi

    # ---------------------------------------------------------------- PROGRAMA
    d_sec "Programa"
    if [[ $HAS_CONF -eq 1 ]]; then
        local perms; perms=$(stat -c '%a' "$CONF_DEST" 2>/dev/null)
        d_add OK "Configuración" "$CONF_DEST (permisos $perms)" 0
        [[ "$perms" != "600" ]] && d_add AVISO "Permisos del .conf" "$perms (deberían ser 600: contiene la contraseña)" 1 "chmod 600 $CONF_DEST"
        if [[ "${INSTALLED_VERSION:-}" == "$PROGRAM_VERSION" ]]; then
            d_add OK "Versión instalada" "$INSTALLED_VERSION" 1
        elif [[ -n "${INSTALLED_VERSION:-}" ]]; then
            d_add AVISO "Versión instalada" "$INSTALLED_VERSION (este fichero es $PROGRAM_VERSION)" 1 "Desinstala y vuelve a instalar con este fichero para actualizar."
        else
            d_add AVISO "Versión instalada" "anterior a la V12 (sin registro de versión)" 1
        fi
    else
        d_add INFO "Instalación" "no hay $CONF_DEST: el programa NO está instalado" 1
    fi
    local miss=""
    for f in "$SCRIPT_DEST" "$SHOWIP_DEST" "$SERVICE_DEST"; do [[ -e "$f" ]] || miss+="$(basename "$f") "; done
    if [[ -z "$miss" ]]; then d_add OK "Ficheros" "script, ventana de IP y servicio presentes" 0
    elif [[ $HAS_CONF -eq 1 ]]; then d_add ERR "Ficheros" "faltan: $miss" 1 "Reinstala: bash $(basename "$0")"; fi
    [[ $HAS_CONF -eq 1 && ! -x "$PROGRAM_DEST" ]] && d_add AVISO "Comando" "no existe $PROGRAM_DEST (instalación anterior a la V12)" 0
    if command -v systemctl >/dev/null 2>&1; then
        local EN AC RES TS
        EN=$(systemctl is-enabled "$SERVICE_NAME" 2>&1 | head -1); AC=$(systemctl is-active "$SERVICE_NAME" 2>&1 | head -1)
        if [[ $HAS_CONF -eq 1 ]]; then
            if [[ -n "$EN" && "$EN" != "enabled" ]]; then
                d_add ERR "Servicio" "$EN / $AC" 1 "El script no se ejecuta al arrancar. Vuelve a ejecutar el instalador."
            elif [[ "$AC" == "failed" ]]; then
                d_add ERR "Servicio" "$EN / $AC" 1 "El servicio falló al arrancar: mira 'Mensajes recientes' abajo o 'journalctl -u $SERVICE_NAME'."
            else
                d_add OK "Servicio" "${EN:-?} / ${AC:-?}" 1
            fi
            RES=$(systemctl show "$SERVICE_NAME" -p Result --value 2>/dev/null); TS=$(systemctl show "$SERVICE_NAME" -p ExecMainExitTimestamp --value 2>/dev/null)
            [[ -n "$RES" ]] && d_add INFO "Última ejecución" "resultado: $RES ${TS:+($TS)}" 0
        fi
    fi
    local mgr="" hook=""
    if systemctl is-active --quiet NetworkManager 2>/dev/null; then mgr="NetworkManager"; hook="$HOOK_NM"
    elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then mgr="systemd-networkd"; hook="$HOOK_NETWORKD"
    elif grep -qE '^[[:space:]]*iface[[:space:]]+(en|eth|wl)' /etc/network/interfaces 2>/dev/null; then mgr="ifupdown"; hook="$HOOK_IFUPDOWN"; fi
    if [[ -n "$mgr" ]]; then
        if [[ $HAS_CONF -eq 1 && ! -e "$hook" ]]; then
            d_add AVISO "Gestor de red" "$mgr, pero falta su hook ($hook)" 1 "Sin el hook, la IP solo se actualiza al arrancar. Reinstala."
        else
            d_add INFO "Gestor de red" "$mgr${hook:+ (hook: $( [[ -e "$hook" ]] && echo presente || echo no instalado ))}" 0
        fi
    else
        d_add INFO "Gestor de red" "no detectado" 0
    fi
    local nb; nb=$(ls -1 "$BACKUP_DIR" 2>/dev/null | wc -l)
    if [[ "$nb" -gt 0 ]]; then d_add INFO "Copias seguridad" "$nb en $BACKUP_DIR (última: $(ls -1t "$BACKUP_DIR" 2>/dev/null | head -1))" 0
    else d_add INFO "Copias seguridad" "ninguna todavía en $BACKUP_DIR" 0; fi

    # ---------------------------------------------------------------- RED
    d_sec "Red"
    local IPS_LIST CUR_IP="" DEF_IF="" GW N_IPS
    IPS_LIST=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print $2"="a[1]}' | grep -v '^lo=')
    N_IPS=$(grep -c . <<<"$IPS_LIST")
    d_add INFO "IPs de la máquina" "$(tr '\n' ' ' <<<"${IPS_LIST:-ninguna}")" 1
    if [[ -n "$IFACE" && "$IFACE" != "auto" ]] && ip link show dev "$IFACE" >/dev/null 2>&1; then DEF_IF="$IFACE"
    else DEF_IF=$(ip -4 route show default 2>/dev/null | sed -nE 's/.* dev ([^ ]+).*/\1/p' | head -1); fi
    if [[ -z "$DEF_IF" ]]; then
        DEF_IF=$(cut -d= -f1 <<<"$IPS_LIST" | head -1)
        [[ -n "$DEF_IF" ]] && d_add AVISO "Ruta por defecto" "no hay; el programa usaría $DEF_IF pasado el 50% del plazo" 1
    fi
    [[ -n "$DEF_IF" ]] && CUR_IP=$(ip -4 -o addr show dev "$DEF_IF" scope global 2>/dev/null | sed -nE 's/.* inet ([0-9.]+)\/.*/\1/p' | grep -vE '^(127\.|169\.254\.)' | head -1)
    if [[ -n "$CUR_IP" ]]; then d_add OK "IP que usa el programa" "$CUR_IP (interfaz $DEF_IF)" 1
    else d_add ERR "IP que usa el programa" "ninguna: la máquina no tiene IP con salida" 1 "Revisa el adaptador de red de VirtualBox (modo puente) y el DHCP."; fi
    [[ ${N_IPS:-0} -gt 1 ]] && d_add AVISO "Varias tarjetas" "$N_IPS IPs: WordPress solo se verá bien por la de siteurl" 1 "Entra siempre por la IP que usa el programa ($CUR_IP)."
    GW=$(ip -4 route show default 2>/dev/null | awk '{print $3}' | head -1)
    if [[ -n "$GW" ]] && command -v ping >/dev/null 2>&1; then
        if ping -c1 -W2 "$GW" >/dev/null 2>&1; then d_add OK "Puerta de enlace" "$GW responde" 0
        else d_add INFO "Puerta de enlace" "$GW no responde a ping (puede ser normal)" 0; fi
    fi

    # ---------------------------------------------------------------- BASE DE DATOS
    d_sec "Base de datos"
    local DBV GR
    if pgrep -x mariadbd >/dev/null 2>&1 || pgrep -x mysqld >/dev/null 2>&1; then d_add OK "Servidor" "MariaDB/MySQL en marcha" 0
    else d_add ERR "Servidor" "MariaDB/MySQL no está en marcha" 1 "systemctl start mariadb  (y mira: systemctl status mariadb)"; fi
    if [[ -z "$D_USER" ]]; then
        d_add AVISO "Credenciales" "no configuradas; se intenta leer por socket local como root" 1 "Instala desde el menú para guardar una cuenta SQL propia."
    elif [[ -n "$(d_db_prog information_schema 'SELECT 1')" ]]; then
        d_add OK "Credenciales" "el usuario '$D_USER' entra en la base de datos" 1
        DBV=$(d_db_prog information_schema 'SELECT VERSION()'); d_add INFO "Versión SQL" "$DBV" 0
        if [[ -z "$(d_db_prog information_schema "SELECT REGEXP_REPLACE('a','a','b')")" ]]; then
            d_add ERR "REGEXP_REPLACE" "el servidor SQL no la soporta" 1 "Hace falta MariaDB 10.0.5+ o MySQL 8."
        fi
    else
        d_add ERR "Credenciales" "el usuario '$D_USER' NO puede entrar (el servicio fallará con esas credenciales)" 1 "Corrige DB_USER/DB_PASS y reinstala (o cambia la contraseña en MariaDB)."
    fi

    # ---------------------------------------------------------------- WORDPRESS
    local SU="" HO="" SH="" SP="" WPD="" P="" WP_OK=0
    if [[ -f "$WP_CONFIG" ]]; then
        d_sec "WordPress"
        WPD=$(dirname "$WP_CONFIG"); d_add INFO "Carpeta" "$WPD" 0
        local WPDBN; WPDBN=$(sed -nE "s/.*define\([[:space:]]*['\"]DB_NAME['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
        [[ -n "$WPDBN" && "$WPDBN" != "$WP_DB_NAME" ]] && d_add AVISO "Nombre de la BD" "wp-config usa '$WPDBN' y el programa '$WP_DB_NAME'" 1 "Cambia WP_DB_NAME (línea 18) a '$WPDBN' y reinstala."
        local WPDBH; WPDBH=$(sed -nE "s/.*define\([[:space:]]*['\"]DB_HOST['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
        if [[ -n "$WPDBH" && "$WPDBH" != "localhost" ]]; then
            d_add ERR "DB_HOST de WordPress" "wp-config.php usa '$WPDBH' en vez de localhost" 1 "Crea una copia de seguridad y cambia DB_HOST a 'localhost'; no uses la IP LAN como servidor SQL."
        else
            d_add OK "DB_HOST de WordPress" "localhost" 0
        fi
        P="$WP_TABLE_PREFIX"
        SU=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='siteurl'" | head -1)
        if [[ -z "$SU" ]]; then
            local P2; P2=$(sed -nE "s/^\\\$table_prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
            [[ -n "$P2" ]] && P="$P2" && SU=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='siteurl'" | head -1)
        fi
        if [[ -z "$SU" ]]; then
            d_add ERR "Base de datos" "no puedo leer siteurl en '$WP_DB_NAME' (¿nombre, prefijo '$WP_TABLE_PREFIX' o permisos?)" 1 "Revisa WP_DB_NAME/WP_TABLE_PREFIX y los permisos del usuario sobre esa base."
        else
            WP_OK=1
            HO=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='home'" | head -1)
            SH=$(d_host_of "$SU"); SP=$(d_path_of "$SU")
            d_add INFO "siteurl" "$SU" 1; d_add INFO "home" "$HO" 1
            [[ "$(d_host_of "$HO")" != "$SH" ]] && d_add AVISO "home ≠ siteurl" "tienen host distinto" 1 "Deberían apuntar al mismo sitio; ejecuta: $ACT_CMD"
            if [[ -n "$CUR_IP" && "$SH" != "$CUR_IP" ]]; then
                d_add ERR "IP de WordPress" "guarda $SH pero la máquina tiene $CUR_IP" 1 "Todavía no se ha actualizado. Ejecuta: $ACT_CMD  y mira 'Mensajes recientes'."
            else
                d_add OK "IP de WordPress" "coincide con la de la máquina" 0
            fi
            local DEFS DH; DEFS=$(grep -E "define\([[:space:]]*['\"](WP_HOME|WP_SITEURL)['\"]" "$WP_CONFIG" | tr -s ' ' | head -2)
            if [[ -n "$DEFS" ]]; then
                DH=$(d_host_of "$DEFS")
                if [[ -n "$DH" && -n "$CUR_IP" && "$DH" != "$CUR_IP" && "$DH" != "localhost" ]]; then
                    d_add ERR "wp-config.php" "fija otra dirección ($DH) con WP_HOME/WP_SITEURL" 1 "Esa constante manda sobre la base de datos: bórrala o ponla con la IP actual."
                else
                    d_add INFO "wp-config.php" "define WP_HOME/WP_SITEURL ($(tr '\n' ' ' <<<"$DEFS" | cut -c1-50))" 0
                fi
            else
                d_add OK "wp-config.php" "no fija WP_HOME/WP_SITEURL" 0
            fi
            # Qué cambiaría el programa ahora (cuenta filas con otra IP en URLs; no modifica nada)
            if [[ -n "$CUR_IP" ]]; then
                local PAT="//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+(?![0-9])" ANY="//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+" SER="^(a|O|s):[0-9]+:"
                d_pend() { # tabla col [extra] -> "a_actualizar serializadas"
                    local a b
                    a=$(d_db "$WP_DB_NAME" "SELECT COUNT(*) FROM $1 WHERE $2 REGEXP '$ANY' AND $2 NOT REGEXP '$SER' AND REGEXP_REPLACE($2,'$PAT','//$CUR_IP') <> $2 ${3:-}")
                    b=$(d_db "$WP_DB_NAME" "SELECT COUNT(*) FROM $1 WHERE $2 REGEXP '$ANY' AND $2 REGEXP '$SER' AND REGEXP_REPLACE($2,'$PAT','//$CUR_IP') <> $2 ${3:-}")
                    echo "${a:-?} ${b:-?}"
                }
                local r_o r_u r_g r_c r_m tot=0 ser=0 x
                r_o=$(d_pend "${P}options" option_value "AND option_name IN ('siteurl','home')"); r_u=$(d_pend "${P}users" user_url)
                r_g=$(d_pend "${P}posts" guid); r_c=$(d_pend "${P}posts" post_content); r_m=$(d_pend "${P}postmeta" meta_value)
                for x in "$r_o" "$r_u" "$r_g" "$r_c" "$r_m"; do
                    tot=$((tot + $(cut -d' ' -f1 <<<"$x" | grep -E '^[0-9]+$' || echo 0))); ser=$((ser + $(cut -d' ' -f2 <<<"$x" | grep -E '^[0-9]+$' || echo 0)))
                done
                local det="options $(cut -d' ' -f1 <<<"$r_o"), usuarios $(cut -d' ' -f1 <<<"$r_u"), guid $(cut -d' ' -f1 <<<"$r_g"), contenido $(cut -d' ' -f1 <<<"$r_c"), meta $(cut -d' ' -f1 <<<"$r_m")"
                if [[ $tot -gt 0 ]]; then
                    d_add AVISO "Filas con IP vieja" "$tot por actualizar ($det)" 1 "Se corrigen solas en el próximo arranque o con: $ACT_CMD"
                else
                    d_add OK "Filas con IP vieja" "ninguna por actualizar" 0
                fi
                [[ $ser -gt 0 ]] && d_add AVISO "Datos serializados" "$ser fila(s) con IP vieja que el programa no toca" 1 "Son datos de PHP serializados (plugins/temas); cámbialos con wp-cli search-replace."
            fi
        fi
    else
        [[ -z "$MOODLE_CONFIG" ]] && { d_sec "WordPress"; d_add ERR "WordPress" "no encontrado en /var/www ni en la ruta configurada ($WP_CONFIG)" 1 "Búscalo con: find / -name wp-config.php 2>/dev/null  y corrige WP_CONFIG (línea 20)."; }
    fi

    # ---------------------------------------------------------------- SERVIDOR WEB
    d_sec "Servidor web"
    local APACHE=0
    if pgrep -x apache2 >/dev/null 2>&1 || systemctl is-active --quiet apache2 2>/dev/null; then APACHE=1; d_add OK "Apache" "en marcha" 0
    elif command -v apache2ctl >/dev/null 2>&1; then d_add ERR "Apache" "instalado pero parado" 1 "systemctl start apache2  (y mira: systemctl status apache2)"
    else d_add INFO "Apache" "no instalado (¿otro servidor web?)" 0; fi
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | grep -qE ':80[[:space:]]' && d_add OK "Puerto 80" "a la escucha" 0 || d_add AVISO "Puerto 80" "nada escucha en el 80" 1 "Comprueba Apache (systemctl status apache2)."
    fi
    local ROOTS=""
    ROOTS=$(cat /etc/apache2/sites-enabled/*.conf 2>/dev/null | grep -E '^[[:space:]]*DocumentRoot' | awk '{print $2}' | tr -d '"' | sed 's#/$##' | sort -u | tr '\n' ' ')
    [[ -n "$ROOTS" ]] && d_add INFO "DocumentRoot" "$ROOTS" 1
    if [[ -n "$WPD" && -n "$ROOTS" ]]; then
        local EXP="" D FOUND=0
        for D in $ROOTS; do
            if [[ "$WPD" == "$D" ]]; then EXP=""; FOUND=1; break
            elif [[ "$WPD" == "$D"/* ]]; then EXP="/${WPD#$D/}"; FOUND=1; break; fi
        done
        if [[ $FOUND -eq 0 ]]; then
            d_add ERR "Carpeta de WordPress" "$WPD está FUERA de los DocumentRoot de Apache" 1 "Apache no sirve esa carpeta: revisa el DocumentRoot en /etc/apache2/sites-enabled/."
        elif [[ $WP_OK -eq 1 ]]; then
            if [[ "$EXP" != "$SP" ]]; then
                d_add ERR "Ruta de la URL" "Apache sirve WordPress en '${EXP:-/}' pero siteurl tiene '${SP:-/}'" 1 "Ajusta siteurl/home (o el DocumentRoot) para que la ruta coincida."
            else
                d_add OK "Ruta de la URL" "coincide con el DocumentRoot de Apache (${EXP:-/})" 0
            fi
        fi
    fi
    if command -v apache2ctl >/dev/null 2>&1; then
        if apache2ctl -M 2>/dev/null | grep -q rewrite_module; then d_add OK "mod_rewrite" "activado" 0
        else d_add AVISO "mod_rewrite" "desactivado" 1 "Enlaces permanentes y API REST pueden fallar: a2enmod rewrite && systemctl restart apache2"; fi
        if [[ -n "$WPD" && -f "$WPD/.htaccess" ]] && ! cat /etc/apache2/sites-enabled/*.conf /etc/apache2/conf-enabled/*.conf /etc/apache2/apache2.conf 2>/dev/null | grep -qiE 'AllowOverride[[:space:]]+All'; then
            d_add AVISO "AllowOverride" "hay .htaccess pero ninguna regla 'AllowOverride All'" 1 "Añade AllowOverride All al <Directory> de WordPress en sites-enabled."
        fi
    fi
    if command -v php >/dev/null 2>&1; then
        d_add INFO "PHP" "$(php -r 'echo PHP_VERSION;' 2>/dev/null)" 0
        php -m 2>/dev/null | grep -qiE '^mysqli$' || d_add AVISO "PHP mysqli" "falta la extensión (WordPress no podría conectar a la BD)" 1 "apt install php-mysql && systemctl restart apache2"
    else
        d_add AVISO "PHP" "no se encuentra el comando php" 0
    fi
    if [[ -n "$WPD" && -d "$WPD" ]]; then
        local CSSF="$WPD/wp-admin/css/login.min.css"
        if [[ ! -f "$CSSF" ]]; then d_add ERR "Fichero de estilos" "no existe $CSSF" 1 "La instalación de WordPress está incompleta: reinstala los ficheros de WordPress."
        elif id -u www-data >/dev/null 2>&1 && ! runuser -u www-data -- test -r "$CSSF" 2>/dev/null; then
            d_add ERR "Permisos" "www-data no puede leer $CSSF" 1 "chown -R www-data:www-data $WPD  (y permisos 755/644)"
        else d_add OK "Estilos del login" "el fichero existe y Apache puede leerlo" 0; fi
    fi

    # Lo que vería el navegador, probando cada IP de la máquina
    if [[ -n "$CUR_IP" && $WP_OK -eq 1 ]]; then
        local PR C CSS CC CH
        PR=$(d_probe "http://$CUR_IP$SP"); C=${PR%%|*}; CSS=$(cut -d'|' -f2 <<<"$PR"); CC=${PR##*|}
        if [[ "$C" == "000" ]]; then
            d_add ERR "Login por $CUR_IP" "el servidor no responde" 1 "Comprueba Apache y el cortafuegos (systemctl status apache2)."
        elif [[ "$C" == "n/d" ]]; then
            d_add AVISO "Pruebas HTTP" "faltan curl y wget" 1 "apt install curl"
        else
            d_add INFO "Login por $CUR_IP" "HTTP $C" 1
            if [[ -z "$CSS" ]]; then d_add AVISO "CSS del login" "no encontré hoja de estilos en la página" 1
            else
                CH=$(d_host_of "$CSS")
                d_add INFO "CSS que pide" "${CSS%%\?*} -> HTTP $CC" 1
                if [[ "$CH" != "$CUR_IP" ]]; then
                    d_add ERR "CSS del login" "se pide a $CH, que NO es la IP de la máquina ($CUR_IP) (HTTP $CC)" 1 "Es el síntoma típico de texto plano: WordPress guarda otra IP. Ejecuta: $ACT_CMD"
                elif [[ "$CC" == "000" ]]; then d_add ERR "CSS del login" "no responde" 1 "Comprueba Apache."
                elif [[ "$CC" != "200" ]]; then
                    d_add ERR "CSS del login" "Apache devuelve HTTP $CC" 1 "No es un problema de IP: revisa permisos, mod_rewrite y AllowOverride."
                else d_add OK "CSS del login" "se entrega correctamente (HTTP 200)" 0; fi
            fi
            local JS; JS=$(d_fetch "http://$CUR_IP$SP/?rest_route=/" | head -c 1)
            if [[ "$JS" == "{" ]]; then d_add OK "API REST" "devuelve JSON" 0
            else d_add AVISO "API REST" "no devuelve JSON (el editor de bloques/imágenes puede fallar)" 1 "Activa mod_rewrite y AllowOverride All (ver arriba)."; fi
        fi
        local RP RC RR; RP=$(d_get "http://$CUR_IP$SP/"); RC=${RP%% *}; RR=${RP#* }
        d_add INFO "Portada" "HTTP $RC${RR:+ -> $RR}" 0
        for kv in $IPS_LIST; do
            ip="${kv#*=}"; [[ "$ip" == "$CUR_IP" ]] && continue
            PR=$(d_probe "http://$ip$SP"); C=${PR%%|*}; CSS=$(cut -d'|' -f2 <<<"$PR")
            d_add INFO "Entrando por ${kv%%=*}" "$ip -> login HTTP $C; CSS en $(d_host_of "$CSS" | grep . || echo '?')" 1
        done
    fi

    # ---------------------------------------------------------------- MOODLE
    if [[ -n "$MOODLE_CONFIG" && -f "$MOODLE_CONFIG" ]]; then
        d_sec "Moodle"
        local MW MD MH MP MPFX MDR
        MW=$(grep -E '^\$CFG->wwwroot' "$MOODLE_CONFIG" | head -1 | grep -oE "https?://[^'\" ;]+" | head -1)
        MD=$(sed -nE "s/^\\\$CFG->dbhost[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1)
        MPFX=$(sed -nE "s/^\\\$CFG->prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1); MPFX=${MPFX:-mdl_}
        MDR=$(sed -nE "s/^\\\$CFG->dataroot[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1)
        MH=$(d_host_of "$MW"); MP=$(d_path_of "$MW")
        d_add INFO "wwwroot" "${MW:--}" 1; d_add INFO "dbhost" "${MD:--}" 0
        if [[ -n "$CUR_IP" && -n "$MH" && "$MH" != "$CUR_IP" ]]; then
            d_add ERR "IP de Moodle" "guarda $MH pero la máquina tiene $CUR_IP" 1 "Ejecuta: $ACT_CMD"
        elif [[ -n "$MH" ]]; then d_add OK "IP de Moodle" "coincide con la de la máquina" 0; fi
        if [[ -n "$MD" && "$MD" != "$D_HOST" && "$MD" != "localhost" ]] && grep -qE '^[0-9.]+$' <<<"$MD"; then
            d_add AVISO "dbhost de Moodle" "usa una IP ($MD) en vez de localhost" 1 "Si esa IP cambia, Moodle no conecta a la BD. El programa lo corrige al ejecutarse."
        fi
        if [[ -n "$MDR" ]]; then
            if [[ ! -d "$MDR" ]]; then d_add ERR "moodledata" "no existe $MDR" 1 "Crea la carpeta o corrige \$CFG->dataroot."
            elif id -u www-data >/dev/null 2>&1 && ! runuser -u www-data -- test -w "$MDR" 2>/dev/null; then
                d_add ERR "moodledata" "www-data no puede escribir en $MDR" 1 "chown -R www-data:www-data $MDR"
            else d_add OK "moodledata" "existe y Apache puede escribir" 0; fi
        fi
        local MDBN; MDBN=$(sed -nE "s/^\\\$CFG->dbname[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1); MDBN=${MDBN:-$MOODLE_DB_NAME}
        if [[ -n "$(d_db_prog "$MDBN" 'SELECT 1')" ]]; then
            local MWDB; MWDB=$(d_db_prog "$MDBN" "SELECT value FROM ${MPFX}config WHERE name='wwwroot'" | head -1)
            [[ -n "$MWDB" ]] && d_add INFO "wwwroot en la BD" "$MWDB" 0
            [[ -n "$MWDB" && -n "$CUR_IP" && "$(d_host_of "$MWDB")" != "$CUR_IP" ]] && d_add ERR "wwwroot en la BD" "tiene otra IP ($(d_host_of "$MWDB"))" 1 "Ejecuta: $ACT_CMD"
        else
            d_add AVISO "BD de Moodle" "el usuario del programa no accede a '$MDBN': solo se actualiza config.php" 1 "Dale permisos sobre esa base si quieres que también actualice la tabla."
        fi
        if [[ -n "$CUR_IP" ]]; then
            local MR MC MRR; MR=$(d_get "http://$CUR_IP$MP/"); MC=${MR%% *}; MRR=${MR#* }
            d_add INFO "Moodle por $CUR_IP" "HTTP $MC${MRR:+ -> $MRR}" 1
        fi
    fi

    # ---------------------------------------------------------------- SISTEMA
    d_sec "Sistema"
    local USE; USE=$(df -P / /var 2>/dev/null | awk 'NR>1 {gsub("%","",$5); if ($5+0>m) m=$5+0} END{print m+0}')
    if [[ "${USE:-0}" -ge 90 ]]; then d_add AVISO "Disco" "${USE}% usado (MariaDB puede fallar si se llena)" 1 "Libera espacio en / o /var."
    else d_add OK "Disco" "${USE:-?}% usado" 0; fi
    if command -v systemctl >/dev/null 2>&1; then
        local NF; NF=$(systemctl --failed --no-legend 2>/dev/null | grep -c .)
        [[ "${NF:-0}" -gt 0 ]] && d_add AVISO "Servicios fallidos" "$NF unidad(es) en estado failed" 0 "systemctl --failed"
    fi
    if command -v journalctl >/dev/null 2>&1; then
        local MSG; MSG=$(journalctl -t update-ip-webapp -n 4 --no-pager -o cat 2>/dev/null)
        if [[ -n "$MSG" ]]; then
            while IFS= read -r f; do d_add INFO "Mensajes recientes" "$(cut -c1-52 <<<"$f")" 1; done <<<"$MSG"
        elif [[ $HAS_CONF -eq 1 ]]; then
            d_add INFO "Mensajes recientes" "ninguno (el programa no ha cambiado nada, o no se ha ejecutado)" 0
        fi
        MSG=$(journalctl -u "$SERVICE_NAME" -p err -n 3 --no-pager -o cat 2>/dev/null)
        [[ -n "$MSG" ]] && while IFS= read -r f; do d_add AVISO "Errores del servicio" "$(cut -c1-52 <<<"$f")" 1; done <<<"$MSG"
    fi

    # ---------------------------------------------------------------- SALIDA
    local HDR="== DIAGNÓSTICO actualizador_de_IP $PROGRAM_VERSION | $(hostname) | $(date '+%d/%m/%Y %H:%M') =="
    { echo "$HDR"; d_render completo; d_verdict; } > "$REPORT" 2>/dev/null
    chmod 600 "$REPORT" 2>/dev/null
    if [[ $FULL -eq 1 ]]; then
        { echo "$HDR"; d_render completo; d_verdict; }
    else
        { echo "$HDR"; d_render resumen; d_verdict; echo "Informe completo: less $REPORT"; }
    fi
    exit 0
}

# Comprueba las credenciales SQL antes de iniciar la instalación. Si fallan,
# explica el motivo y permite corregirlas sin reiniciar todo el proceso.
validar_credenciales_menu() {
    local intento=1 max_intentos=5 cnf rc user pass
    DB_HOST="localhost"
    DBCLI=$(command -v mariadb || command -v mysql)
    if [[ -z "$DBCLI" ]]; then
        whiptail --title "Falta el cliente SQL" --msgbox "No se encuentra mariadb ni mysql. Instala el cliente con:\n\napt install mariadb-client\n\nDespués vuelve a ejecutar el instalador." 12 72
        return 1
    fi
    while (( intento <= max_intentos )); do
        cnf=$(mktemp /run/update-ip-webapp-check.XXXXXX) || {
            whiptail --title "Error del sistema" --msgbox "No se pudo crear el fichero temporal para comprobar las credenciales SQL." 9 72
            return 1
        }
        write_mysql_defaults "$cnf" "$DB_HOST" "$DB_USER" "$DB_PASS"
        chmod 600 "$cnf"
        "$DBCLI" --defaults-extra-file="$cnf" -e "SELECT 1" >/dev/null 2>&1
        rc=$?
        rm -f "$cnf"
        if [[ $rc -eq 0 ]]; then return 0; fi

        if (( intento >= max_intentos )); then
            whiptail --title "No se pudo validar la conexión" --msgbox "Se han agotado los $max_intentos intentos. No se ha modificado la instalación.\n\nRevisa el servidor, el usuario, la contraseña y el estado de MariaDB/MySQL; después vuelve a ejecutar el programa." 12 76
            return 1
        fi
        if ! whiptail --title "Credenciales SQL erróneas" --yesno \
            "No se ha podido conectar con MariaDB local.\n\nComprueba:\n- Servidor: localhost\n- Usuario: $DB_USER\n- Contraseña: puede ser incorrecta.\n- Que MariaDB/MySQL esté iniciado y permita conexiones locales.\n\nIntento $intento de $max_intentos.\n\n¿Quieres volver a introducir las credenciales?" 17 76; then
            return 1
        fi
        user=$(whiptail --title "Credenciales SQL" --inputbox "Usuario SQL:" 10 72 "${DB_USER:-}" 3>&1 1>&2 2>&3) || return 1
        pass=$(whiptail --title "Credenciales SQL" --passwordbox "Contraseña SQL (no se mostrará):" 10 72 3>&1 1>&2 2>&3) || return 1
        if [[ -z "$user" || -z "$pass" ]]; then
            whiptail --title "Datos incompletos" --msgbox "El usuario y la contraseña son obligatorios. Vuelve a introducirlos." 9 72
            continue
        fi
        DB_HOST="localhost"; DB_USER="$user"; DB_PASS="$pass"
        intento=$((intento + 1))
    done
    return 1
}

leer_asignacion_legacy() {
    local file="$1" key="$2" line value
    line=$(grep -m1 -E "^[[:space:]]*${key}=" "$file" 2>/dev/null) || return 1
    value=${line#*=}
    value=${value%$'\r'}
    if [[ ${value:0:1} == '"' && ${value: -1} == '"' ]]; then
        value=${value:1:${#value}-2}
    elif [[ ${value:0:1} == "'" && ${value: -1} == "'" ]]; then
        value=${value:1:${#value}-2}
    else
        return 1
    fi
    printf '%s' "$value"
}

recuperar_credenciales_legacy() {
    local legacy_user legacy_pass
    [[ -r "$SCRIPT_DEST" ]] || return 1
    legacy_user=$(leer_asignacion_legacy "$SCRIPT_DEST" DB_USER) || return 1
    legacy_pass=$(leer_asignacion_legacy "$SCRIPT_DEST" DB_PASS) || return 1
    [[ -n "$legacy_user" && -n "$legacy_pass" ]] || return 1
    DB_USER="$legacy_user"
    DB_PASS="$legacy_pass"
    DB_HOST="localhost"
    return 0
}

pedir_credenciales_menu() {
    local user pass
    user=$(whiptail --title "Credenciales SQL" --inputbox "Usuario SQL:" 10 72 "${DB_USER:-}" 3>&1 1>&2 2>&3) || return 1
    pass=$(whiptail --title "Credenciales SQL" --passwordbox "Contraseña SQL (no se mostrará):" 10 72 3>&1 1>&2 2>&3) || return 1
    if [[ -z "$user" || -z "$pass" ]]; then
        whiptail --title "Datos incompletos" --msgbox "El usuario y la contraseña son obligatorios." 8 72
        return 1
    fi
    DB_USER="$user"
    DB_PASS="$pass"
    DB_HOST="localhost"
    return 0
}

modo_menu() {
    [[ $EUID -ne 0 ]] && err "Permisos insuficientes. Ejecuta el instalador como administrador: sudo bash $0."
    command -v whiptail >/dev/null 2>&1 || err "Falta Whiptail. Instálalo con: apt install whiptail."

    local choice accion had_install=0 needs_credentials=1
    # Cargar configuración anterior solo para recuperar las credenciales y rutas.
    if [[ -r "$CONF_DEST" ]]; then
        . "$CONF_DEST" 2>/dev/null
        had_install=1
    elif [[ -e "$SERVICE_DEST" || -e "$SCRIPT_DEST" || -e "$PROGRAM_DEST" ]]; then
        had_install=1
    fi

    choice=$(whiptail --title "Actualizador de IP $PROGRAM_VERSION" --menu "Selecciona la operación que deseas realizar:" 17 78 3 \
        "instalar" "Instalar" \
        "borrar" "Borrar la instalación existente (sin reinstalar)" \
        "salir" "Salir sin realizar cambios" 3>&1 1>&2 2>&3) || exit 0

    case "$choice" in
        salir) exit 0 ;;
        borrar)
            if [[ $had_install -eq 0 ]]; then
                whiptail --title "No hay instalación" --msgbox "No se ha detectado una instalación del actualizador que se pueda borrar." 8 72
                exit 0
            fi
            whiptail --title "Confirmar eliminación" --yesno "Se eliminará el actualizador y su configuración. Las copias de seguridad de WordPress y Moodle se conservarán.\n\n¿Quieres continuar?" 12 76 || exit 0
            modo_desinstalar
            exit 0
            ;;
        instalar)
            if [[ $had_install -eq 1 ]]; then
                accion=$(whiptail --title "Instalación existente detectada" --menu "Elige cómo continuar:" 14 78 3 \
                    "actualizar" "Actualizar conservando las credenciales y copias de seguridad" \
                    "reinstalar" "Eliminar el actualizador e instalarlo desde cero" \
                    "cancelar" "Cancelar sin realizar cambios" 3>&1 1>&2 2>&3) || exit 0
                case "$accion" in
                    cancelar) exit 0 ;;
                    actualizar)
                        if [[ ! -r "$CONF_DEST" || -z "$DB_USER" || -z "$DB_PASS" ]]; then
                            if recuperar_credenciales_legacy; then
                                whiptail --title "Credenciales recuperadas" --msgbox "Se recuperaron las credenciales del servicio de la versión anterior. Se validarán contra MariaDB local antes de retirar la instalación existente." 10 76
                            else
                                whiptail --title "Credenciales no recuperables" --msgbox "No se encontraron credenciales SQL completas. Introduce las credenciales actuales de MariaDB para continuar." 10 76
                                pedir_credenciales_menu || exit 1
                            fi
                        fi
                        if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
                            whiptail --title "Credenciales no disponibles" --msgbox "No se pudieron obtener credenciales SQL. No se modificará la instalación existente." 9 72
                            exit 1
                        fi
                        if [[ "${DB_HOST:-localhost}" != "localhost" ]]; then
                            whiptail --title "Configuración SQL corregida" --msgbox "La configuración anterior indicaba '${DB_HOST}' como servidor SQL. Se requiere localhost. Se conservará una copia del archivo anterior antes de continuar." 12 76
                            cp -a "$CONF_DEST" "$CONF_DEST.pre-v18.$(date +%Y%m%d%H%M%S)" || exit 1
                            chmod 600 "$CONF_DEST.pre-v18."* 2>/dev/null
                            DB_HOST="localhost"
                            sed -i 's/^DB_HOST=.*/DB_HOST="localhost"/' "$CONF_DEST"
                            chmod 600 "$CONF_DEST"
                        else
                            DB_HOST="localhost"
                        fi
                        validar_credenciales_menu || exit 1
                        whiptail --title "Confirmar actualización" --yesno "Se sustituirá el actualizador y se conservarán la configuración SQL validada y las copias de seguridad.\n\n¿Continuar?" 12 76 || exit 0
                        REINSTALL_AFTER_UNINSTALL=1
                        modo_desinstalar
                        REINSTALL_AFTER_UNINSTALL=0
                        needs_credentials=0
                        ;;
                    reinstalar)
                        whiptail --title "Confirmar reinstalación desde cero" --yesno "Se eliminarán el actualizador y su configuración. Se conservarán las aplicaciones WordPress/Moodle, sus bases de datos y las copias de seguridad. Después se solicitarán credenciales SQL nuevas.\n\n¿Continuar?" 13 76 || exit 0
                        REINSTALL_AFTER_UNINSTALL=1
                        modo_desinstalar
                        REINSTALL_AFTER_UNINSTALL=0
                        DB_USER=""; DB_PASS=""; DB_HOST="localhost"
                        ;;
                    *) err "La opción seleccionada en el menú no es válida." ;;
                esac
            fi
            if [[ $needs_credentials -eq 1 ]]; then
                pedir_credenciales_menu || exit 0
                validar_credenciales_menu || exit 1
            fi
            ;;
        *) err "La opción seleccionada en el menú no es válida." ;;
    esac
    MODE="instalar"
    ERRTAG="instalar_update_ip_webapp"
}
case "$MODE" in
    menu)         modo_menu ;;
    ayuda)        modo_ayuda; exit 0 ;;
    ayuda-error)  echo "Opción no reconocida: $BAD" >&2; echo >&2; modo_ayuda >&2; exit 1 ;;
    diagnostico)  modo_diagnostico ;;
    actualizar)   modo_actualizar ;;
    desinstalar)  modo_desinstalar ;;
esac

# ======================================================================================
#  INSTALACIÓN (modo por defecto)
# ======================================================================================
[[ $EUID -ne 0 ]] && err "Ejecuta el instalador como root: 'su -' y después bash $0 (o sudo bash $0)"

# ---- Comprobaciones previas -------------------------------------------------
DB_HOST="localhost"
if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
    err "Faltan las credenciales SQL. Ejecuta el instalador desde el menú interactivo."
fi

DBCLI=$(command -v mariadb || command -v mysql)
[[ -n "$DBCLI" ]] || err "No se encuentra el cliente de base de datos (apt install mariadb-client)."
command -v ip >/dev/null 2>&1 || err "Falta el comando 'ip' (apt install iproute2)."
command -v systemctl >/dev/null 2>&1 || err "Este instalador necesita systemd."

DB_CNF=$(mktemp /run/update-ip-webapp-installer.XXXXXX) || err "No se pudo crear el fichero temporal de credenciales SQL."
trap 'rm -f "$DB_CNF"' EXIT
write_mysql_defaults "$DB_CNF" "$DB_HOST" "$DB_USER" "$DB_PASS" || err "No se pudo proteger el fichero temporal de credenciales SQL."
dbq() { "$DBCLI" --defaults-extra-file="$DB_CNF" "$@"; }

dbq -e "SELECT 1" >/dev/null 2>&1 \
    || err "Credenciales SQL erróneas o servidor inaccesible. Revisa el servidor '$DB_HOST', el usuario '$DB_USER', la contraseña y que MariaDB/MySQL esté iniciado. Vuelve al menú y reintenta."
dbq -N -B -e "SELECT REGEXP_REPLACE('a','a','b')" >/dev/null 2>&1 \
    || err "El servidor SQL no soporta REGEXP_REPLACE (hace falta MariaDB 10.0.5+ o MySQL 8)."

# ---- Localización de WordPress y Moodle --------------------------------------
# Si no están en la ruta indicada arriba, se buscan en las ubicaciones habituales
# y, como último recurso, dentro de /var/www.
find_app() { # $1 = fichero configurado, $2 = texto que debe contener, resto = candidatos
    local want="$1" pat="$2" c; shift 2
    for c in "$want" "$@"; do
        [[ -f "$c" ]] && grep -qF -- "$pat" "$c" && { echo "$c"; return 0; }
    done
    return 1
}
mapfile -t EXTRA_WP < <(find /var/www -maxdepth 3 -name wp-config.php 2>/dev/null)
mapfile -t EXTRA_MO < <(find /var/www -maxdepth 3 -name config.php 2>/dev/null)
FOUND=$(find_app "$WP_CONFIG" 'DB_NAME' /var/www/wordpress/wp-config.php \
        /var/www/html/wordpress/wp-config.php /var/www/html/wp-config.php "${EXTRA_WP[@]}")
if [[ -n "$FOUND" && "$FOUND" != "$WP_CONFIG" ]]; then say "WordPress encontrado en $FOUND"; WP_CONFIG="$FOUND"; fi
FOUND=$(find_app "$MOODLE_CONFIG" '$CFG->wwwroot' /var/www/html/moodle/config.php \
        /var/www/moodle/config.php /var/www/html/config.php "${EXTRA_MO[@]}")
if [[ -n "$FOUND" && "$FOUND" != "$MOODLE_CONFIG" ]]; then say "Moodle encontrado en $FOUND"; MOODLE_CONFIG="$FOUND"; fi

# WordPress y Moodle son opcionales: se omite el que no exista
HAS_WP=0;     [[ -f "$WP_CONFIG" ]]     && HAS_WP=1
HAS_MOODLE=0; [[ -f "$MOODLE_CONFIG" ]] && HAS_MOODLE=1
if [[ $HAS_WP -eq 1 ]] && ! dbq "$WP_DB_NAME" -e "SELECT 1" >/dev/null 2>&1; then
    say "Aviso: no se puede acceder a la base de datos '$WP_DB_NAME'; se omite WordPress."
    HAS_WP=0
fi
if [[ $HAS_MOODLE -eq 1 ]] && ! dbq "$MOODLE_DB_NAME" -e "SELECT 1" >/dev/null 2>&1; then
    say "Aviso: el usuario SQL no accede a '$MOODLE_DB_NAME'; de Moodle solo se actualizará config.php."
fi
if [[ $HAS_WP -eq 0 && $HAS_MOODLE -eq 0 ]]; then
    err "No se encontró WordPress ni Moodle (busqué en /var/www). Mira dónde están con: find /var/www -name wp-config.php -o -name config.php   y corrige WP_CONFIG / MOODLE_CONFIG (líneas 20 y 23)."
fi

# IFACE="auto" detecta la interfaz activa en cada arranque. Si pones un nombre
# que no existe, se vuelve a "auto".
if [[ "$IFACE" != "auto" && -n "$IFACE" ]] && ! ip link show dev "$IFACE" >/dev/null 2>&1; then
    say "La interfaz $IFACE no existe; se usará detección automática"
    IFACE="auto"
fi
[[ -z "$IFACE" ]] && IFACE="auto"

mkdir -p "${BACKUP_DIR}" || err "No se pudo crear el directorio de backups ${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"

# ---- Carpetas que va a crear el instalador ------------------------------------
# Se anotan en el .conf para que el desinstalador las quite si quedan vacías y el
# sistema quede exactamente como estaba. Si ya había una instalación previa, se
# conserva lo que ella anotó (las carpetas ya existirían por su culpa).
CREATED_ISSUE_DIR=0;     [[ -d "$(dirname "$ISSUE_DEST")" ]] || CREATED_ISSUE_DIR=1
CREATED_AUTOSTART_DIR=0; [[ -d "$AUTOSTART_DIR" ]]          || CREATED_AUTOSTART_DIR=1
INSTALLED_VERSION="$PROGRAM_VERSION"
if [[ -r "$CONF_DEST" ]]; then
    [[ "$(. "$CONF_DEST" 2>/dev/null; echo "${CREATED_ISSUE_DIR:-0}")" == 1 ]]     && CREATED_ISSUE_DIR=1
    [[ "$(. "$CONF_DEST" 2>/dev/null; echo "${CREATED_AUTOSTART_DIR:-0}")" == 1 ]] && CREATED_AUTOSTART_DIR=1
fi

# ---- Configuración (contiene la contraseña: solo root) ----------------------
say "Escribiendo $CONF_DEST"
(
    umask 077
    : > "$CONF_DEST"
    for v in IFACE DB_USER DB_PASS DB_HOST WP_DB_NAME WP_TABLE_PREFIX WP_CONFIG WP_SUBDIR \
             MOODLE_DB_NAME MOODLE_SUBDIR MOODLE_CONFIG MOODLE_DATA DHCP_TIMEOUT DB_TIMEOUT \
             BACKUP_DIR BACKUPS_TO_KEEP FORCE_ANY_HOST ISSUE_DEST \
             SCRIPT_DEST SERVICE_DEST SERVICE_NAME SHOWIP_DEST AUTOSTART_DIR PROFILE_DEST \
             HOOK_NM HOOK_IFUPDOWN HOOK_NETWORKD CREATED_ISSUE_DIR CREATED_AUTOSTART_DIR \
             PROGRAM_DEST INSTALLED_VERSION; do
        printf '%s=%q\n' "$v" "${!v}" >> "$CONF_DEST"
    done
) || err "No se pudo escribir $CONF_DEST"
chmod 600 "$CONF_DEST"

# ---- Programa que se ejecuta en cada arranque / cambio de red ---------------
say "Escribiendo $SCRIPT_DEST"
cat > "$SCRIPT_DEST" <<'RUNTIME_EOF'
#!/bin/bash
# update_ip_webapp.sh - actualiza la IP en WordPress y Moodle (generado por el instalador)
CONF="/etc/update-ip-webapp.conf"
STATE_DIR="/var/lib/update-ip-webapp"
WP_OK=0; MOODLE_OK=0; WPP=""
IPV4_RE='^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$'

[ -r "$CONF" ] || { echo "[ERROR] update_ip_webapp: falta $CONF" >&2; exit 1; }
. "$CONF"

# Modo silencioso: los avisos van solo al journal; los errores, a stderr
log() { logger -t update-ip-webapp -- "$*" 2>/dev/null; return 0; }
err() { logger -t update-ip-webapp -p user.err -- "$*" 2>/dev/null; echo "[ERROR] update_ip_webapp: $*" >&2; exit 1; }
prune_expired_backups() {
    [[ -d "$BACKUP_DIR" ]] || return 0
    find "$BACKUP_DIR" -type f -regextype posix-extended \
        -regex '.*/[^/]+_[0-9]{8}-[0-9]{6}\.(bak|sql|php)' \
        -mmin +20160 -delete || err "No se pudieron eliminar las copias de seguridad antiguas de $BACKUP_DIR"
}

exec 9>/run/update-ip-webapp.lock
flock -n 9 || exit 0
prune_expired_backups

DBCLI=$(command -v mariadb || command -v mysql)
DBDUMP=$(command -v mariadb-dump || command -v mysqldump)
[ -n "$DBCLI" ] || err "no se encuentra el cliente de base de datos"
mysql_opt_quote() {
    local v="$1"
    v=${v//\\/\\\\}; v=${v//\"/\\\"}
    v=${v//$'\n'/\\n}; v=${v//$'\r'/\\r}
    printf '"%s"' "$v"
}
DB_CNF=$(mktemp /run/update-ip-webapp-db.XXXXXX) || err "no se pudo crear el fichero temporal de credenciales SQL"
trap 'rm -f "$DB_CNF"' EXIT
{ printf '[client]\n'; printf 'host=%s\n' "$(mysql_opt_quote "$DB_HOST")";
  printf 'user=%s\n' "$(mysql_opt_quote "$DB_USER")"; printf 'password=%s\n' "$(mysql_opt_quote "$DB_PASS")"; } > "$DB_CNF" || err "no se pudo escribir el fichero temporal SQL"
chmod 600 "$DB_CNF" || err "no se pudieron proteger las credenciales SQL"

sql() { "$DBCLI" --defaults-extra-file="$DB_CNF" -N -B "$@"; }

# ---- Red: IP real por DHCP (descarta APIPA 169.254.x.x y loopback) ----------
iface_ip() {
    ip -4 -o addr show dev "$1" scope global 2>/dev/null \
        | sed -nE 's/.* inet ([0-9.]+)\/.*/\1/p' | grep -vE '^(127\.|169\.254\.)' | head -1
}
route_iface() { ip -4 route show default 2>/dev/null | sed -nE 's/.* dev ([^ ]+).*/\1/p' | head -1; }
any_iface()   { ip -4 -o addr show scope global 2>/dev/null | awk '{print $2}' | grep -v '^lo$' | head -1; }
wait_ip() {
    local t=0 dev grace=$((DHCP_TIMEOUT / 2))
    NEW_IP=""
    while [ "$t" -lt "$DHCP_TIMEOUT" ]; do
        if [ -n "$IFACE" ] && [ "$IFACE" != "auto" ] && ip link show dev "$IFACE" >/dev/null 2>&1; then
            dev="$IFACE"
        else
            # Con varias tarjetas (p. ej. puente + "solo anfitrión" de VirtualBox) se espera
            # a la que tiene salida (ruta por defecto). Solo pasada la mitad del plazo se
            # acepta cualquier otra con IP, por si la red no tiene puerta de enlace.
            dev=$(route_iface)
            if [ -z "$dev" ] && [ "$t" -ge "$grace" ]; then dev=$(any_iface); fi
        fi
        if [ -n "$dev" ]; then
            NEW_IP=$(iface_ip "$dev")
            [ -n "$NEW_IP" ] && return 0
        fi
        sleep 2; t=$((t + 2))
    done
    return 1
}

# ---- Base de datos ----------------------------------------------------------
wait_db() {
    local t=0
    while [ "$t" -lt "$DB_TIMEOUT" ]; do
        sql -e "SELECT 1" >/dev/null 2>&1 && return 0
        sleep 3; t=$((t + 3))
    done
    return 1
}
db_exists()    { sql -e "SELECT 1 FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$1'" 2>/dev/null | grep -q 1; }
table_exists() { sql "$1" -e "SELECT 1 FROM $2 LIMIT 1" >/dev/null 2>&1; }

# ---- Utilidades de hosts / URLs ---------------------------------------------
url_host() { grep -oE "https?://[^/:'\" ;?#)]+" <<<"$1" | head -1 | sed -E 's#^https?://##'; }
host_re()  { local h="$1"; echo "${h//./[.]}"; }
# Devuelve (por stdout) el host si se puede sustituir por la IP actual: una IP válida
# o localhost (o cualquiera con FORCE_ANY_HOST=yes). Con "warn" avisa en el journal
# cuando el host principal del sitio no es sustituible.
consider_host() { # $1 = host, $2 = "warn" (opcional)
    local h="$1"
    { [ -n "$h" ] && [ "$h" != "$NEW_IP" ]; } || return 0
    if [ "$h" = "localhost" ] || grep -qE "$IPV4_RE" <<<"$h" || [ "$FORCE_ANY_HOST" = "yes" ]; then
        echo "$h"
    elif [ "$2" = "warn" ]; then
        log "host '$h' no es una IP ni localhost; no se toca (FORCE_ANY_HOST=yes para forzarlo)"
    fi
    return 0
}

# Reemplaza //HOST_VIEJO por //IP_NUEVA en tabla.columna (respeta fronteras de IP y
# no toca datos serializados de PHP, cuya longitud de cadenas se rompería).
# Imprime el número de filas modificadas.
replace_col() { # db tabla columna host_viejo [condicion_extra]
    local db="$1" tbl="$2" col="$3" old="$4" extra="${5:-}" hre
    hre=$(host_re "$old")
    sql "$db" -e "UPDATE $tbl SET $col = REGEXP_REPLACE($col, '//${hre}(?![0-9A-Za-z-])', '//${NEW_IP}')
                  WHERE $col LIKE '%//${old}%' AND $col NOT REGEXP '^(a|O|s):[0-9]+:' $extra;
                  SELECT ROW_COUNT();"
}
warn_serialized() { # db tabla columna host_viejo
    local n
    n=$(sql "$1" -e "SELECT COUNT(*) FROM $2 WHERE $3 LIKE '%//$4%' AND $3 REGEXP '^(a|O|s):[0-9]+:'" 2>/dev/null)
    [ -n "$n" ] && [ "$n" != "0" ] && log "$1.$2.$3: $n fila(s) con datos serializados contienen $4 y no se tocaron"
    return 0
}
# IPs que aparecen en URLs (//a.b.c.d) dentro de una columna
scan_ips() { # db tabla columna
    sql "$1" -e "SELECT DISTINCT REGEXP_SUBSTR($3, '//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+') FROM $2
                 WHERE $3 REGEXP '//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+'" 2>/dev/null \
        | grep -E '^//[0-9]' | sed 's#^//##'
}

# ---- Copias de seguridad ----------------------------------------------------
TS=$(date +%Y%m%d-%H%M%S)
prune_backups() { ls -1t $BACKUP_DIR/$1 2>/dev/null | tail -n +$((BACKUPS_TO_KEEP + 1)) | xargs -r rm -f; }
backup_file() { # fichero etiqueta extensión
    cp -a "$1" "$BACKUP_DIR/${2}_$TS.$3" 2>/dev/null && prune_backups "${2}_*.$3"
}
rewrite_file() { # reescribe $1 con el contenido de $2 conservando propietario y permisos
    cat "$2" > "$1"; rm -f "$2"
}

# ---- WordPress --------------------------------------------------------------
wp_old_hosts() { # $1 = prefijo de tablas, $2 = nº de pasada (solo avisa en la 1ª)
    local p="$1" v h w=warn
    [ "$2" = 1 ] || w=""
    {
        sql "$WP_DB_NAME" -e "SELECT option_value FROM ${p}options WHERE option_name IN ('siteurl','home')" 2>/dev/null \
            | while read -r v; do consider_host "$(url_host "$v")" $w; done
        { scan_ips "$WP_DB_NAME" "${p}posts" post_content; scan_ips "$WP_DB_NAME" "${p}posts" guid; } \
            | while read -r h; do consider_host "$h"; done
    } | sort -u
}

update_wordpress() {
    [ -f "$WP_CONFIG" ] || return 0
    db_exists "$WP_DB_NAME" || return 0
    local p="$WP_TABLE_PREFIX" pass olds old n total backed=0 rc=0 hre cur tmp
    if ! table_exists "$WP_DB_NAME" "${p}options"; then
        p=$(sed -nE "s/^\\\$table_prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
        { [ -n "$p" ] && table_exists "$WP_DB_NAME" "${p}options"; } || return 0
    fi
    WPP="$p"; WP_OK=1

    # Se repite hasta 5 veces por si una misma fila contiene varias IPs distintas
    for pass in 1 2 3 4 5; do
        olds=$(wp_old_hosts "$p" "$pass")
        [ -n "$olds" ] || break
        total=0
        for old in $olds; do
            if [ "$backed" = 0 ]; then
                [ -n "$DBDUMP" ] && "$DBDUMP" --defaults-extra-file="$DB_CNF" \
                    "$WP_DB_NAME" "${p}options" > "$BACKUP_DIR/wp_options_$TS.sql" 2>/dev/null \
                    && prune_backups 'wp_options_*.sql'
                backed=1
            fi
            log "WordPress: $old -> $NEW_IP"
            for spec in "${p}options option_value AND option_name IN ('siteurl','home')" \
                        "${p}users user_url" \
                        "${p}posts guid" \
                        "${p}posts post_content" \
                        "${p}postmeta meta_value"; do
                set -- $spec
                tbl=$1; col=$2; shift 2
                n=$(replace_col "$WP_DB_NAME" "$tbl" "$col" "$old" "$*") || { rc=1; log "WordPress: falló la actualización de $tbl.$col"; n=0; }
                total=$((total + ${n:-0}))
                warn_serialized "$WP_DB_NAME" "$tbl" "$col" "$old"
            done
        done
        [ "$total" -eq 0 ] && break
    done

    # wp-config.php: solo si WP_HOME / WP_SITEURL están definidas
    if grep -qE "define\([[:space:]]*['\"](WP_HOME|WP_SITEURL)['\"]" "$WP_CONFIG"; then
        for old in $(grep -E "define\([[:space:]]*['\"](WP_HOME|WP_SITEURL)['\"]" "$WP_CONFIG" \
                     | grep -oE "https?://[^/:'\" ;?#)]+" | sed -E 's#^https?://##' | sort -u); do
            [ -n "$(consider_host "$old" warn)" ] || continue
            log "WordPress (wp-config.php): $old -> $NEW_IP"
            backup_file "$WP_CONFIG" wp-config php
            hre=$(host_re "$old"); tmp=$(mktemp)
            sed -E "/define\([[:space:]]*['\"](WP_HOME|WP_SITEURL)['\"]/ s#//${hre}([^0-9A-Za-z-])#//${NEW_IP}\1#g" \
                "$WP_CONFIG" > "$tmp" && rewrite_file "$WP_CONFIG" "$tmp"
            rm -f "$tmp"
        done
    fi
    return $rc
}

# ---- Moodle -----------------------------------------------------------------
moodle_old_hosts() { # $1 = prefijo de tablas, $2 = 1 si la BD es usable, $3 = nº de pasada
    local mp="$1" line v h w=warn
    [ "$3" = 1 ] || w=""
    {
        line=$(grep -E '^\$CFG->wwwroot' "$MOODLE_CONFIG" | head -1)
        consider_host "$(url_host "$line")" $w
        if [ "$2" = 1 ]; then
            sql "$MOODLE_DB_NAME" -e "SELECT value FROM ${mp}config WHERE name='wwwroot'" 2>/dev/null \
                | while read -r v; do consider_host "$(url_host "$v")" $w; done
            scan_ips "$MOODLE_DB_NAME" "${mp}course" summary | while read -r h; do consider_host "$h"; done
        fi
    } | sort -u
}

update_moodle() {
    [ -f "$MOODLE_CONFIG" ] || return 0
    MOODLE_OK=1
    local mp dbok=0 olds old hre tmp n total backed=0 changed=0 rc=0 dbh pass mdir
    mp=$(sed -nE "s/^\\\$CFG->prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1)
    mp=${mp:-mdl_}
    if db_exists "$MOODLE_DB_NAME" && table_exists "$MOODLE_DB_NAME" "${mp}config"; then dbok=1; fi

    for pass in 1 2 3 4 5; do
        olds=$(moodle_old_hosts "$mp" "$dbok" "$pass")
        [ -n "$olds" ] || break
        total=0
        for old in $olds; do
            if [ "$backed" = 0 ]; then backup_file "$MOODLE_CONFIG" moodle_config php; backed=1; fi
            log "Moodle: $old -> $NEW_IP"
            # config.php: $CFG->wwwroot (aunque en la BD no exista wwwroot)
            if grep -E '^\$CFG->wwwroot' "$MOODLE_CONFIG" | grep -qE "//$(host_re "$old")([^0-9A-Za-z-])"; then
                hre=$(host_re "$old"); tmp=$(mktemp)
                sed -E "/^\\\$CFG->wwwroot/ s#//${hre}([^0-9A-Za-z-])#//${NEW_IP}\1#" "$MOODLE_CONFIG" > "$tmp" \
                    && rewrite_file "$MOODLE_CONFIG" "$tmp"
                rm -f "$tmp"
                total=$((total + 1))
            fi
            # Base de datos
            if [ "$dbok" = 1 ]; then
                for spec in "${mp}config value AND name='wwwroot'" \
                            "${mp}config_plugins value" \
                            "${mp}course summary"; do
                    set -- $spec
                    tbl=$1; col=$2; shift 2
                    table_exists "$MOODLE_DB_NAME" "$tbl" || continue
                    n=$(replace_col "$MOODLE_DB_NAME" "$tbl" "$col" "$old" "$*") || { rc=1; log "Moodle: falló la actualización de $tbl.$col"; n=0; }
                    total=$((total + ${n:-0}))
                    warn_serialized "$MOODLE_DB_NAME" "$tbl" "$col" "$old"
                done
            fi
            # Si dbhost apuntaba a la IP antigua, vuelve a DB_HOST
            dbh=$(sed -nE "s/^\\\$CFG->dbhost[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1)
            if [ -n "$dbh" ] && [ "$dbh" != "$DB_HOST" ] && { [ "$dbh" = "$old" ] || grep -qE "$IPV4_RE" <<<"$dbh"; }; then
                [ "$backed" = 0 ] && { backup_file "$MOODLE_CONFIG" moodle_config php; backed=1; }
                tmp=$(mktemp)
                sed -E "s#^(\\\$CFG->dbhost[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]#\1'${DB_HOST}'#" "$MOODLE_CONFIG" > "$tmp" \
                    && rewrite_file "$MOODLE_CONFIG" "$tmp"
                rm -f "$tmp"
                log "Moodle: \$CFG->dbhost $dbh -> $DB_HOST"
                total=$((total + 1))
            fi
        done
        changed=$((changed + total))
        [ "$total" -eq 0 ] && break
    done

    # Aunque la IP no cambie, un dbhost con una IP vieja rompería la conexión
    dbh=$(sed -nE "s/^\\\$CFG->dbhost[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1)
    if [ -n "$dbh" ] && [ "$dbh" != "$DB_HOST" ] && grep -qE "$IPV4_RE" <<<"$dbh"; then
        backup_file "$MOODLE_CONFIG" moodle_config php
        tmp=$(mktemp)
        sed -E "s#^(\\\$CFG->dbhost[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]#\1'${DB_HOST}'#" "$MOODLE_CONFIG" > "$tmp" \
            && rewrite_file "$MOODLE_CONFIG" "$tmp"
        rm -f "$tmp"
        log "Moodle: \$CFG->dbhost $dbh -> $DB_HOST"
        changed=$((changed + 1))
    fi

    # Limpieza de caché solo si se modificó algo
    if [ "$changed" -gt 0 ]; then
        if [ -n "$MOODLE_DATA" ] && [ -d "$MOODLE_DATA" ]; then
            rm -rf "$MOODLE_DATA"/cache/* "$MOODLE_DATA"/localcache/* 2>/dev/null
        fi
        mdir=$(dirname "$MOODLE_CONFIG")
        if command -v php >/dev/null 2>&1 && [ -f "$mdir/admin/cli/purge_caches.php" ] \
           && id -u www-data >/dev/null 2>&1; then
            runuser -u www-data -- php "$mdir/admin/cli/purge_caches.php" >/dev/null 2>&1 \
                || log "Moodle: no se pudo purgar la caché con php (se limpió moodledata)."
        fi
    fi
    return $rc
}

# Deduce las subrutas reales de las URLs (WordPress puede estar en la raíz o en una
# carpeta) y las deja en un fichero que lee mostrar_ip.sh
subdir_of() { sed -E 's|^https?://[^/]+/?||; s|[?#].*$||; s|/+$||' <<<"$1"; }
write_state() {
    local u line
    WP_SUBDIR_NOW="$WP_SUBDIR"
    if [ "$WP_OK" = 1 ] && [ "$WP_SUBDIR" = "auto" ]; then
        u=$(sql "$WP_DB_NAME" -e "SELECT option_value FROM ${WPP}options WHERE option_name='siteurl'" 2>/dev/null | head -1)
        WP_SUBDIR_NOW=$(subdir_of "$u")
    fi
    [ "$WP_SUBDIR_NOW" = "auto" ] && WP_SUBDIR_NOW=""
    MOODLE_SUBDIR_NOW="$MOODLE_SUBDIR"
    if [ "$MOODLE_OK" = 1 ]; then
        line=$(grep -E '^\$CFG->wwwroot' "$MOODLE_CONFIG" | head -1)
        u=$(grep -oE "https?://[^'\" ;]+" <<<"$line" | head -1)
        [ -n "$u" ] && MOODLE_SUBDIR_NOW=$(subdir_of "$u")
    fi
    mkdir -p "$STATE_DIR"
    {
        echo "HAS_WP=$WP_OK"
        echo "HAS_MOODLE=$MOODLE_OK"
        printf 'WP_SUBDIR=%q\nMOODLE_SUBDIR=%q\n' "$WP_SUBDIR_NOW" "$MOODLE_SUBDIR_NOW"
    } > "$STATE_DIR/paths"
    chmod 644 "$STATE_DIR/paths"
}

write_issue() {
    mkdir -p "$(dirname "$ISSUE_DEST")"
    {
        echo "IP de la VM: $NEW_IP"
        [ "$WP_OK" = 1 ]     && echo "WordPress: http://$NEW_IP/${WP_SUBDIR_NOW:+$WP_SUBDIR_NOW/}"
        [ "$MOODLE_OK" = 1 ] && echo "Moodle:    http://$NEW_IP/${MOODLE_SUBDIR_NOW:+$MOODLE_SUBDIR_NOW/}"
        echo
    } > "$ISSUE_DEST"
    agetty --reload 2>/dev/null
    return 0
}

wait_ip || err "no se obtuvo una IP válida en ${DHCP_TIMEOUT}s (interfaz: ${IFACE})"
wait_db || err "no se pudo conectar a la base de datos en ${DB_TIMEOUT}s; revisa DB_USER y DB_PASS en $CONF"
sql -e "SELECT REGEXP_REPLACE('a','a','b')" >/dev/null 2>&1 \
    || err "el servidor SQL no soporta REGEXP_REPLACE (hace falta MariaDB 10.0.5+ o MySQL 8)"

rc=0
update_wordpress || rc=1
update_moodle || rc=1
write_state
write_issue
exit $rc
RUNTIME_EOF
chmod 755 "$SCRIPT_DEST"

# ---- Programa que muestra la IP (ventana en escritorio, texto en consola/SSH)
say "Escribiendo $SHOWIP_DEST"
BAKE_WP_SUBDIR="$WP_SUBDIR"; [[ "$BAKE_WP_SUBDIR" == "auto" ]] && BAKE_WP_SUBDIR=""
{
    echo '#!/bin/bash'
    printf 'IFACE=%q\nWP_SUBDIR=%q\nMOODLE_SUBDIR=%q\nHAS_WP=%q\nHAS_MOODLE=%q\nSERVICE_NAME=%q\n' \
        "$IFACE" "$BAKE_WP_SUBDIR" "$MOODLE_SUBDIR" "$HAS_WP" "$HAS_MOODLE" "$SERVICE_NAME"
    # Los valores reales (URL guardada en la BD / config.php) los deja el servicio aquí:
    echo '[ -r /var/lib/update-ip-webapp/paths ] && . /var/lib/update-ip-webapp/paths'
    cat <<'SHOWIP_EOF'
# mostrar_ip.sh - muestra la IP de la VM y las URLs de WordPress/Moodle
#   mostrar_ip.sh            imprime el recuadro (consola / SSH)
#   mostrar_ip.sh --pausa    espera al servicio, lo imprime y espera Enter (ventana)
#   mostrar_ip.sh --ventana  lo abre en una ventana de terminal (escritorio)

find_ip() {
    local dev="$IFACE"
    SHOW_IP=""
    if [ -z "$dev" ] || [ "$dev" = "auto" ] || ! ip link show dev "$dev" >/dev/null 2>&1; then
        dev=$(ip -4 route show default 2>/dev/null | sed -nE 's/.* dev ([^ ]+).*/\1/p' | head -1)
        [ -n "$dev" ] || dev=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2}' | grep -v '^lo$' | head -1)
    fi
    SHOW_IFACE="$dev"
    [ -n "$dev" ] && SHOW_IP=$(ip -4 -o addr show dev "$dev" scope global 2>/dev/null \
        | sed -nE 's/.* inet ([0-9.]+)\/.*/\1/p' | grep -vE '^(127\.|169\.254\.)' | head -1)
}

# Sincroniza con el servicio: espera mientras sigue actualizando la IP
espera_servicio() {
    local t=0 shown=0
    SERVICE_STATE=""
    command -v systemctl >/dev/null 2>&1 || return 0
    while [ "$t" -lt 300 ]; do
        SERVICE_STATE=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null)
        [ "$SERVICE_STATE" = "activating" ] || break
        if [ "$shown" = 0 ]; then echo "Actualizando la IP en WordPress y Moodle..."; shown=1; fi
        sleep 2; t=$((t + 2))
    done
    [ "$shown" = 1 ] && clear 2>/dev/null
    return 0
}

mostrar() {
    local espera=${1:-3} t=0 lines=() l w=0 sep
    while [ "$t" -lt "$espera" ]; do
        find_ip
        [ -n "$SHOW_IP" ] && break
        sleep 1; t=$((t + 1))
    done
    find_ip

    lines+=("        Direccion IP de la VM" "")
    lines+=("  Interfaz : ${SHOW_IFACE:-?}")
    lines+=("  IP       : ${SHOW_IP:-sin IP}")
    if [ -n "$SHOW_IP" ]; then
        lines+=("")
        [ "$HAS_WP" = 1 ]     && lines+=("  WordPress: http://$SHOW_IP/${WP_SUBDIR:+$WP_SUBDIR/}")
        [ "$HAS_MOODLE" = 1 ] && lines+=("  Moodle   : http://$SHOW_IP/${MOODLE_SUBDIR:+$MOODLE_SUBDIR/}")
        if [[ "${SHOW_CLIPBOARD_HINT:-0}" == 1 ]] && command -v VBoxControl >/dev/null 2>&1 \
           && VBoxControl --version >/dev/null 2>&1; then
            lines+=("")
            lines+=("Activa el portapapeles bidireccional y copia este enlace.")
        fi
    fi
    for l in "${lines[@]}"; do [ "${#l}" -gt "$w" ] && w=${#l}; done
    w=$((w + 3))
    sep=$(printf '%*s' "$w" '' | tr ' ' '-')
    echo "+${sep}+"
    for l in "${lines[@]}"; do printf '|%-*s|\n' "$w" "$l"; done
    echo "+${sep}+"
}

case "${1:-}" in
    --pausa)
        SHOW_CLIPBOARD_HINT=1
        espera_servicio
        mostrar 60
        if [ "$SERVICE_STATE" = "failed" ]; then
            echo
            echo "AVISO: el servicio de actualizacion ha fallado. Como root, ejecuta:"
            echo "  journalctl -u $SERVICE_NAME --no-pager"
        fi
        echo
        read -r -p "Pulsa Enter para cerrar..." _
        ;;
    --ventana)
        if command -v xterm >/dev/null 2>&1; then
            exec xterm -T "IP de la VM" -geometry 66x16 -e "$0" --pausa
        elif command -v gnome-terminal >/dev/null 2>&1; then
            exec gnome-terminal --title="IP de la VM" -- "$0" --pausa
        elif command -v x-terminal-emulator >/dev/null 2>&1; then
            exec x-terminal-emulator -e "$0" --pausa
        fi
        ;;
    *)
        mostrar 3
        ;;
esac
SHOWIP_EOF
} > "$SHOWIP_DEST"
chmod 755 "$SHOWIP_DEST"

# Comprueba el shebang y limpia CRLF en los scripts generados
for f in "$SCRIPT_DEST" "$SHOWIP_DEST"; do
    sed -i 's/\r$//' "$f"
    [[ "$(head -1 "$f")" == "#!/bin/bash" ]] || err "$f no tiene el shebang #!/bin/bash"
done

# ---- Copia de mantenimiento (sin credenciales SQL) -----------------------------
# Permite usar después:  actualizador_de_IP --diagnostico | --actualizar | --desinstalar
say "Instalando el programa en $PROGRAM_DEST"
SELF=$(readlink -f "$0")
if [[ "$SELF" != "$(readlink -f "$PROGRAM_DEST" 2>/dev/null)" ]]; then
    mkdir -p "$(dirname "$PROGRAM_DEST")"
    cp "$SELF" "$PROGRAM_DEST" \
        && chmod 755 "$PROGRAM_DEST" || err "No se pudo instalar $PROGRAM_DEST"
fi

# ---- Aviso al iniciar sesión por SSH / consola ------------------------------
cat > "$PROFILE_DEST" <<EOF
# Muestra la IP de la VM al iniciar sesión (shell interactivo con login)
case "\$-" in *i*) [ -x "$SHOWIP_DEST" ] && "$SHOWIP_DEST" ;; esac
EOF
chmod 644 "$PROFILE_DEST"

# ---- Servicio systemd -------------------------------------------------------
say "Escribiendo $SERVICE_DEST"
cat > "$SERVICE_DEST" <<EOF
[Unit]
Description=Actualiza la IP de WordPress y Moodle
After=network-online.target mariadb.service mysql.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 15
ExecStart=$SCRIPT_DEST
StandardError=journal
RemainAfterExit=yes
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

# ---- Hooks de red: relanzan el servicio cuando cambia la red -----------------
# (con RemainAfterExit=yes hay que usar 'restart'; 'start' no haría nada)
TRIGGER="systemctl restart --no-block $SERVICE_NAME >/dev/null 2>&1 || true"
write_hook() { mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1" && chmod 755 "$1"; }

if [[ -d /etc/NetworkManager/dispatcher.d ]]; then
    write_hook "$HOOK_NM" "#!/bin/sh
case \"\$2\" in up|dhcp4-change) $TRIGGER ;; esac
exit 0"
    say "Hook de NetworkManager instalado"
fi
if [[ -d /etc/network/if-up.d ]]; then
    write_hook "$HOOK_IFUPDOWN" "#!/bin/sh
[ \"\$IFACE\" = \"lo\" ] && exit 0
$TRIGGER
exit 0"
    say "Hook de ifupdown instalado"
fi
if [[ -d /etc/networkd-dispatcher ]]; then
    write_hook "$HOOK_NETWORKD" "#!/bin/sh
$TRIGGER
exit 0"
    say "Hook de networkd-dispatcher instalado"
fi

# ---- Ventana con la IP al iniciar sesión gráfica (solo si hay escritorio) ----
if compgen -G "/usr/share/xsessions/*.desktop" >/dev/null 2>&1 \
   || compgen -G "/usr/share/wayland-sessions/*.desktop" >/dev/null 2>&1; then
    say "Entorno de escritorio detectado: se instala la ventana de inicio"
    mkdir -p "$AUTOSTART_DIR"
    cat > "$AUTOSTART_DIR/mostrar-ip.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=IP de la VM
Comment=Muestra la dirección IP de la máquina virtual
Exec=$SHOWIP_DEST --ventana
Terminal=false
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=3
EOF
    chmod 644 "$AUTOSTART_DIR/mostrar-ip.desktop"
    if ! command -v xterm >/dev/null 2>&1 && ! command -v gnome-terminal >/dev/null 2>&1 \
       && ! command -v x-terminal-emulator >/dev/null 2>&1; then
        say "Aviso: no hay xterm ni otro terminal para la ventana de inicio (opcional: apt install xterm)."
    fi
else
    say "Sin entorno de escritorio: la IP se mostrará en la consola y por SSH"
fi

# ---- Activar y ejecutar una vez ---------------------------------------------
systemctl daemon-reload || err "systemctl daemon-reload falló"
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || err "No se pudo habilitar $SERVICE_NAME"
"$SCRIPT_DEST" >/dev/null 2>&1 || err "La primera ejecución del actualizador falló. Revisa las credenciales y el registro: journalctl -t update-ip-webapp"
# El diagnóstico se ejecuta siempre, pero su salida detallada queda únicamente en el informe privado.
(modo_diagnostico) >/dev/null 2>&1
DIAG_REPORT="/root/diagnostico_ip_webapp.txt"
[[ -s "$DIAG_REPORT" ]] || err "La instalación terminó, pero no se pudo generar el informe de diagnóstico."
if grep -Eq '^VEREDICTO: [1-9][0-9]* PROBLEMA' "$DIAG_REPORT"; then
    FIRST_ISSUE=$(grep -m1 -E '^[0-9]+\)' "$DIAG_REPORT" | sed -E 's/^[0-9]+\) //')
    err "Diagnóstico completado: se detectaron problemas. Primer hallazgo: ${FIRST_ISSUE:-consulta $DIAG_REPORT}. Informe: $DIAG_REPORT"
fi
echo "[OK] Instalación completada correctamente. El actualizador está instalado y habilitado para el arranque. Reinicia el equipo para completar la puesta en marcha. Informe de diagnóstico: $DIAG_REPORT"
exit 0
