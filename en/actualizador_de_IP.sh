#!/bin/bash
# IP updater for WordPress and Moodle
# Version: V18
# Last updated: 2026-11-26
# Idea: José Luis Serrano
# Author: Jorge Torres Cabrera
# Feedback & reports to: jretcg@gmail.com
# Developer: Copilot (development assistant)
# AI used:
# Claude Sonet 5.5
# Copilot Fusion Standard
#
# Compatibility: Debian with Bash and systemd
# Requirements: MariaDB/MySQL, SQL client, iproute2, and Whiptail
#
# Usage:
#   bash actualizador_de_IP.sh             Installation and maintenance menu
#   bash actualizador_de_IP.sh --diagnostico
#   bash actualizador_de_IP.sh --actualizar
#   bash actualizador_de_IP.sh --desinstalar
#
# SQL credentials are requested through Whiptail or recovered from a
# previous installation. DB_HOST remains localhost. Run as root.
# Protected SQL configuration is at /etc/update-ip-webapp.conf.

grep -q $'\r' "$0" && sed -i 's/\r$//' "$0" && exec bash "$0" "$@" # removes CRLF (Windows line endings)
SCRIPT_DEST="/usr/local/bin/update_ip_webapp.sh"
SERVICE_DEST="/etc/systemd/system/update-ip-webapp.service"
SERVICE_NAME="update-ip-webapp.service"
SHOWIP_DEST="/usr/local/bin/mostrar_ip.sh"
AUTOSTART_DIR="/etc/xdg/autostart"

IFACE="auto"
# Credentials are obtained from the menu or protected file.
DB_USER=""
DB_PASS=""
DB_HOST="localhost"
WP_DB_NAME="wordpress"
WP_TABLE_PREFIX="wp_"
WP_CONFIG="/var/www/wordpress/wp-config.php"
MOODLE_DB_NAME="moodle"
MOODLE_SUBDIR="moodle"   # used only if config.php cannot be read
MOODLE_CONFIG="/var/www/html/moodle/config.php"
MOODLE_DATA="/var/moodledata"
DHCP_TIMEOUT=120
DB_TIMEOUT=120
BACKUP_DIR="/var/backups/update_ip_webapp"

# --- Additional options (normally do not need to be changed) ---
WP_SUBDIR="auto"                 # WordPress web folder; "auto" = inferred from the URL stored in the DB
BACKUPS_TO_KEEP=10               # backups retained for each type
FORCE_ANY_HOST="no"              # yes = also replace hosts that are neither IP addresses nor localhost
CONF_DEST="/etc/update-ip-webapp.conf"
PROFILE_DEST="/etc/profile.d/mostrar-ip.sh"
ISSUE_DEST="/etc/issue.d/99-update-ip-webapp.issue"
HOOK_NM="/etc/NetworkManager/dispatcher.d/90-update-ip-webapp"
HOOK_IFUPDOWN="/etc/network/if-up.d/update-ip-webapp"
HOOK_NETWORKD="/etc/networkd-dispatcher/routable.d/50-update-ip-webapp"
PROGRAM_DEST="/usr/local/sbin/actualizador_de_IP"   # maintenance copy used after installation for --diagnostico, etc.
PROGRAM_VERSION="V18"

# ---- Usage modes -----------------------------------------------------------------
# With no options, it INSTALLS (as before). With options: diagnosis, update, uninstall.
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
#  ADDITIONAL MODES: help, update, uninstall, and diagnosis
#  (the default mode, with no options, opens the interactive menu)
# ======================================================================================
modo_ayuda() {
    local f; f=$(basename "$0")
    cat <<EOF
actualizador_de_IP $PROGRAM_VERSION - keeps WordPress and Moodle working when the IP changes

Usage (as root):
  bash $f                      Opens the installation, update, or uninstall menu
  bash $f -v                   Installs while displaying the steps
  bash $f --diagnostico        Checks everything and explains why something does not work (read-only)
  bash $f --diagnostico -c     Same, showing all checks on screen
  bash $f --actualizar         Updates the IP immediately
  bash $f --desinstalar        Uninstalls the program

Once installed, the same modes are always available with:
  $(basename "$PROGRAM_DEST") --diagnostico | --actualizar | --desinstalar
EOF
}

modo_actualizar() {
    [[ $EUID -ne 0 ]] && err "Run as root: 'su -' and then bash $0 --actualizar"
    [[ -r "$CONF_DEST" ]] || err "No installation found ($CONF_DEST does not exist). Install first: bash $(basename "$0")"
    . "$CONF_DEST" 2>/dev/null
    DB_HOST="localhost"
    [[ -x "$SCRIPT_DEST" ]] || err "Missing $SCRIPT_DEST: reinstall."
    "$SCRIPT_DEST"; local rc=$?
    [[ -x "$SHOWIP_DEST" ]] && "$SHOWIP_DEST"
    exit $rc
}

modo_desinstalar() {
    [[ $EUID -ne 0 ]] && err "Run as root: 'su -' and then bash $0 --desinstalar (or sudo bash $0 --desinstalar)"

    # If the installer left its configuration, use the actual paths used during installation
    # (if it does not exist, for example in an old installation, use the header defaults)
    [[ -r "$CONF_DEST" ]] && . "$CONF_DEST" 2>/dev/null

    local KEEP_PROGRAM=0 self_path program_path
    if [[ "${REINSTALL_AFTER_UNINSTALL:-0}" == 1 ]]; then
        self_path=$(readlink -f "$0")
        program_path=$(readlink -f "$PROGRAM_DEST" 2>/dev/null || true)
        [[ -n "$self_path" && "$self_path" == "$program_path" ]] && KEEP_PROGRAM=1
    fi

    # 1) Remove network hooks first so no event restarts the service midway
    rm -f "$HOOK_NM" "$HOOK_IFUPDOWN" "$HOOK_NETWORKD"

    # 2) Stop and disable while the unit file still exists
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
    systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1
    # Remnants of previous versions (with a timer)
    systemctl disable --now update-ip-webapp.timer >/dev/null 2>&1
    systemctl reset-failed update-ip-webapp.timer >/dev/null 2>&1
    # In case the boot link was left orphaned
    rm -f "/etc/systemd/system/multi-user.target.wants/$SERVICE_NAME" \
          /etc/systemd/system/multi-user.target.wants/update-ip-webapp.timer \
          /etc/systemd/system/timers.target.wants/update-ip-webapp.timer

    # 3) Installed files (backups are NOT touched)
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
    rm -f "$CONF_DEST"      # contains the database password

    # Folders created by the installer (which did not exist before): remove only if empty
    [[ "${CREATED_ISSUE_DIR:-0}" == 1 ]]     && rmdir "$(dirname "$ISSUE_DEST")" 2>/dev/null
    [[ "${CREATED_AUTOSTART_DIR:-0}" == 1 ]] && rmdir "$AUTOSTART_DIR" 2>/dev/null

    systemctl daemon-reload
    agetty --reload 2>/dev/null

    echo "[OK] Uninstallation completed. Backups are preserved in $BACKUP_DIR."
    [[ "${REINSTALL_AFTER_UNINSTALL:-0}" == 1 ]] || exit 0
    return 0
}

# --------------------------------------------------------------------------------------
#  DIAGNOSTICS (read-only: does not modify the system; only writes the report under /root)
# --------------------------------------------------------------------------------------
d_host_of() { grep -oE "https?://[^/:'\" ;?#)]+" <<<"$1" | head -1 | sed -E 's#^https?://##'; }
d_path_of() { sed -E 's|^https?://[^/]+||; s|[?#].*$||; s|/+$||' <<<"$1"; }
d_fetch() { # url -> page body
    if command -v curl >/dev/null 2>&1; then curl -s -m 8 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then wget -q -T 8 -O - "$1" 2>/dev/null; fi
}
d_code() { # url -> HTTP code (000 = no response)
    if command -v curl >/dev/null 2>&1; then curl -s -o /dev/null -m 8 -w '%{http_code}' "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -S --spider -T 8 -q "$1" 2>&1 | awk '/HTTP\//{c=$2} END{print (c ? c : "000")}'
    else echo "n/d"; fi
}
d_get() { # url -> "redirect code"
    if command -v curl >/dev/null 2>&1; then curl -s -o /dev/null -m 8 -w '%{http_code} %{redirect_url}' "$1" 2>/dev/null
    else echo "$(d_code "$1") "; fi
}
d_probe() { # base_url -> "login_code|css_url|css_code"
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
d_db() { # database query -> result (using the program user; if it fails, as root through the socket)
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
d_db_prog() { # same, but ONLY with the program user (used by the service)
    local cnf rc
    [[ -n "$D_CLI" && -n "$D_USER" ]] || return 1
    cnf=$(mktemp "${TMPDIR:-/tmp}/update-ip-diag.XXXXXX") || return 1
    write_mysql_defaults "$cnf" "$D_HOST" "$D_USER" "$D_PASS" || { rm -f "$cnf"; return 1; }
    "$D_CLI" --defaults-extra-file="$cnf" -N -B "$1" -e "$2" 2>/dev/null; rc=$?
    rm -f "$cnf"
    return $rc
}

# Check registry: section, level (OK/ERR/WARNING/INFO), key, value, show in summary?, fix
E_SEC=(); E_LVL=(); E_KEY=(); E_VAL=(); E_SUM=(); E_FIX=(); D_SEC=""
d_sec() { D_SEC="$1"; }
d_add() { E_SEC+=("$D_SEC"); E_LVL+=("$1"); E_KEY+=("$2"); E_VAL+=("$3"); E_SUM+=("${4:-0}"); E_FIX+=("${5:-}"); }

d_render() { # summary | full
    local mode="$1" i last="" lvl tag first line
    for i in "${!E_KEY[@]}"; do
        lvl="${E_LVL[$i]}"
        [[ "$mode" == completo || "${E_SUM[$i]}" == 1 || "$lvl" == ERR || "$lvl" == AVISO ]] || continue
        if [[ "${E_SEC[$i]}" != "$last" ]]; then echo "-- ${E_SEC[$i]} --"; last="${E_SEC[$i]}"; fi
        case "$lvl" in OK) tag="[OK]";; ERR) tag="[ERR]";; AVISO) tag="[WARNING]";; *) tag="[i]";; esac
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
        echo "VERDICT: $n PROBLEM(S) and $av warning(s)."
    else
        echo "VERDICT: no errors from INSIDE the machine ($av warning(s))."
        echo "If Windows still shows plain text: open EXACTLY the siteurl IP, press"
        echo "Ctrl+F5 and ping that IP from CMD (if it does not respond, the network is the issue, not the script)."
    fi
}

modo_diagnostico() {
    [[ $EUID -ne 0 ]] && err "Run the diagnosis as root: 'su -' and then bash $0 --diagnostico"
    local REPORT="/root/diagnostico_ip_webapp.txt" HAS_CONF=0 f i kv ip

    # Values from the installed program (if present); otherwise, values from this file header
    if [[ -r "$CONF_DEST" ]]; then
        HAS_CONF=1
        local CONFIG_DB_HOST
        CONFIG_DB_HOST=$(. "$CONF_DEST" 2>/dev/null; printf '%s' "${DB_HOST:-}")
        if [[ -n "$CONFIG_DB_HOST" && "$CONFIG_DB_HOST" != "localhost" ]]; then
            d_sec "Database"
            d_add AVISO "Old DB_HOST" "$CONF_DEST uses '$CONFIG_DB_HOST' instead of localhost" 1 "Create a backup with 'cp -a $CONF_DEST $CONF_DEST.backup' and change DB_HOST=\"localhost\" without modifying WordPress/Moodle manually."
        fi
        . "$CONF_DEST" 2>/dev/null
    fi
    DB_HOST="localhost"
    # Suggested command to correct an old IP (if not yet installed, install first)
    local ACT_CMD="$(basename "$PROGRAM_DEST") --actualizar"
    [[ $HAS_CONF -eq 0 ]] && ACT_CMD="bash $(basename "$0")   (install and update)"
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

    # ---------------------------------------------------------------- PROGRAM
    d_sec "Program"
    if [[ $HAS_CONF -eq 1 ]]; then
        local perms; perms=$(stat -c '%a' "$CONF_DEST" 2>/dev/null)
        d_add OK "Configuration" "$CONF_DEST (permissions $perms)" 0
        [[ "$perms" != "600" ]] && d_add AVISO ".conf permissions" "$perms (should be 600: it contains the password)" 1 "chmod 600 $CONF_DEST"
        if [[ "${INSTALLED_VERSION:-}" == "$PROGRAM_VERSION" ]]; then
            d_add OK "Installed version" "$INSTALLED_VERSION" 1
        elif [[ -n "${INSTALLED_VERSION:-}" ]]; then
            d_add AVISO "Installed version" "$INSTALLED_VERSION (this file is $PROGRAM_VERSION)" 1 "Uninstall and reinstall with this file to update."
        else
            d_add AVISO "Installed version" "older than V12 (no version record)" 1
        fi
    else
        d_add INFO "Installation" "$CONF_DEST not found: the program is NOT installed" 1
    fi
    local miss=""
    for f in "$SCRIPT_DEST" "$SHOWIP_DEST" "$SERVICE_DEST"; do [[ -e "$f" ]] || miss+="$(basename "$f") "; done
    if [[ -z "$miss" ]]; then d_add OK "Files" "script, IP window, and service present" 0
    elif [[ $HAS_CONF -eq 1 ]]; then d_add ERR "Files" "missing: $miss" 1 "Reinstall: bash $(basename "$0")"; fi
    [[ $HAS_CONF -eq 1 && ! -x "$PROGRAM_DEST" ]] && d_add AVISO "Command" "$PROGRAM_DEST does not exist (installation older than V12)" 0
    if command -v systemctl >/dev/null 2>&1; then
        local EN AC RES TS
        EN=$(systemctl is-enabled "$SERVICE_NAME" 2>&1 | head -1); AC=$(systemctl is-active "$SERVICE_NAME" 2>&1 | head -1)
        if [[ $HAS_CONF -eq 1 ]]; then
            if [[ -n "$EN" && "$EN" != "enabled" ]]; then
                d_add ERR "Service" "$EN / $AC" 1 "The script does not run at boot. Run the installer again."
            elif [[ "$AC" == "failed" ]]; then
                d_add ERR "Service" "$EN / $AC" 1 "The service failed at boot: see 'Recent messages' below or run 'journalctl -u $SERVICE_NAME'."
            else
                d_add OK "Service" "${EN:-?} / ${AC:-?}" 1
            fi
            RES=$(systemctl show "$SERVICE_NAME" -p Result --value 2>/dev/null); TS=$(systemctl show "$SERVICE_NAME" -p ExecMainExitTimestamp --value 2>/dev/null)
            [[ -n "$RES" ]] && d_add INFO "Last execution" "result: $RES ${TS:+($TS)}" 0
        fi
    fi
    local mgr="" hook=""
    if systemctl is-active --quiet NetworkManager 2>/dev/null; then mgr="NetworkManager"; hook="$HOOK_NM"
    elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then mgr="systemd-networkd"; hook="$HOOK_NETWORKD"
    elif grep -qE '^[[:space:]]*iface[[:space:]]+(en|eth|wl)' /etc/network/interfaces 2>/dev/null; then mgr="ifupdown"; hook="$HOOK_IFUPDOWN"; fi
    if [[ -n "$mgr" ]]; then
        if [[ $HAS_CONF -eq 1 && ! -e "$hook" ]]; then
            d_add AVISO "Network manager" "$mgr, but its hook is missing ($hook)" 1 "Without the hook, the IP is updated only at boot. Reinstall."
        else
            d_add INFO "Network manager" "$mgr${hook:+ (hook: $( [[ -e "$hook" ]] && echo present || echo not installed ))}" 0
        fi
    else
        d_add INFO "Network manager" "not detected" 0
    fi
    local nb; nb=$(ls -1 "$BACKUP_DIR" 2>/dev/null | wc -l)
    if [[ "$nb" -gt 0 ]]; then d_add INFO "Backups" "$nb in $BACKUP_DIR (latest: $(ls -1t "$BACKUP_DIR" 2>/dev/null | head -1))" 0
    else d_add INFO "Backups" "none yet in $BACKUP_DIR" 0; fi

    # ---------------------------------------------------------------- NETWORK
    d_sec "Network"
    local IPS_LIST CUR_IP="" DEF_IF="" GW N_IPS
    IPS_LIST=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print $2"="a[1]}' | grep -v '^lo=')
    N_IPS=$(grep -c . <<<"$IPS_LIST")
    d_add INFO "Machine IPs" "$(tr '\n' ' ' <<<"${IPS_LIST:-none}")" 1
    if [[ -n "$IFACE" && "$IFACE" != "auto" ]] && ip link show dev "$IFACE" >/dev/null 2>&1; then DEF_IF="$IFACE"
    else DEF_IF=$(ip -4 route show default 2>/dev/null | sed -nE 's/.* dev ([^ ]+).*/\1/p' | head -1); fi
    if [[ -z "$DEF_IF" ]]; then
        DEF_IF=$(cut -d= -f1 <<<"$IPS_LIST" | head -1)
        [[ -n "$DEF_IF" ]] && d_add AVISO "Default route" "none; the program would use $DEF_IF after 50% of the timeout" 1
    fi
    [[ -n "$DEF_IF" ]] && CUR_IP=$(ip -4 -o addr show dev "$DEF_IF" scope global 2>/dev/null | sed -nE 's/.* inet ([0-9.]+)\/.*/\1/p' | grep -vE '^(127\.|169\.254\.)' | head -1)
    if [[ -n "$CUR_IP" ]]; then d_add OK "IP used by the program" "$CUR_IP (interface $DEF_IF)" 1
    else d_add ERR "IP used by the program" "none: the machine has no outbound IP" 1 "Check the VirtualBox network adapter (bridged mode) and DHCP."; fi
    [[ ${N_IPS:-0} -gt 1 ]] && d_add AVISO "Multiple adapters" "$N_IPS IPs: WordPress will display correctly only through the siteurl IP" 1 "Always connect through the IP used by the program ($CUR_IP)."
    GW=$(ip -4 route show default 2>/dev/null | awk '{print $3}' | head -1)
    if [[ -n "$GW" ]] && command -v ping >/dev/null 2>&1; then
        if ping -c1 -W2 "$GW" >/dev/null 2>&1; then d_add OK "Gateway" "$GW responds" 0
        else d_add INFO "Gateway" "$GW does not respond to ping (this may be normal)" 0; fi
    fi

    # ---------------------------------------------------------------- DATABASE
    d_sec "Database"
    local DBV GR
    if pgrep -x mariadbd >/dev/null 2>&1 || pgrep -x mysqld >/dev/null 2>&1; then d_add OK "Server" "MariaDB/MySQL is running" 0
    else d_add ERR "Server" "MariaDB/MySQL is not running" 1 "systemctl start mariadb  (and check: systemctl status mariadb)"; fi
    if [[ -z "$D_USER" ]]; then
        d_add AVISO "Credentials" "not configured; attempting to read through the local socket as root" 1 "Install through the menu to save a dedicated SQL account."
    elif [[ -n "$(d_db_prog information_schema 'SELECT 1')" ]]; then
        d_add OK "Credentials" "user '$D_USER' can access the database" 1
        DBV=$(d_db_prog information_schema 'SELECT VERSION()'); d_add INFO "SQL version" "$DBV" 0
        if [[ -z "$(d_db_prog information_schema "SELECT REGEXP_REPLACE('a','a','b')")" ]]; then
            d_add ERR "REGEXP_REPLACE" "the SQL server does not support it" 1 "MariaDB 10.0.5+ or MySQL 8 is required."
        fi
    else
        d_add ERR "Credentials" "user '$D_USER' cannot access the database (the service will fail with these credentials)" 1 "Correct DB_USER/DB_PASS and reinstall (or change the password in MariaDB)."
    fi

    # ---------------------------------------------------------------- WORDPRESS
    local SU="" HO="" SH="" SP="" WPD="" P="" WP_OK=0
    if [[ -f "$WP_CONFIG" ]]; then
        d_sec "WordPress"
        WPD=$(dirname "$WP_CONFIG"); d_add INFO "Folder" "$WPD" 0
        local WPDBN; WPDBN=$(sed -nE "s/.*define\([[:space:]]*['\"]DB_NAME['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
        [[ -n "$WPDBN" && "$WPDBN" != "$WP_DB_NAME" ]] && d_add AVISO "Database name" "wp-config uses '$WPDBN' while the program uses '$WP_DB_NAME'" 1 "Change WP_DB_NAME (line 18) to '$WPDBN' and reinstall."
        local WPDBH; WPDBH=$(sed -nE "s/.*define\([[:space:]]*['\"]DB_HOST['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
        if [[ -n "$WPDBH" && "$WPDBH" != "localhost" ]]; then
            d_add ERR "WordPress DB_HOST" "wp-config.php uses '$WPDBH' instead of localhost" 1 "Create a backup and change DB_HOST to 'localhost'; do not use the LAN IP as the SQL server."
        else
            d_add OK "WordPress DB_HOST" "localhost" 0
        fi
        P="$WP_TABLE_PREFIX"
        SU=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='siteurl'" | head -1)
        if [[ -z "$SU" ]]; then
            local P2; P2=$(sed -nE "s/^\\\$table_prefix[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$WP_CONFIG" | head -1)
            [[ -n "$P2" ]] && P="$P2" && SU=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='siteurl'" | head -1)
        fi
        if [[ -z "$SU" ]]; then
            d_add ERR "Database" "cannot read siteurl in '$WP_DB_NAME' (name, prefix '$WP_TABLE_PREFIX', or permissions?)" 1 "Check WP_DB_NAME/WP_TABLE_PREFIX and the user's permissions on that database."
        else
            WP_OK=1
            HO=$(d_db "$WP_DB_NAME" "SELECT option_value FROM ${P}options WHERE option_name='home'" | head -1)
            SH=$(d_host_of "$SU"); SP=$(d_path_of "$SU")
            d_add INFO "siteurl" "$SU" 1; d_add INFO "home" "$HO" 1
            [[ "$(d_host_of "$HO")" != "$SH" ]] && d_add AVISO "home ≠ siteurl" "they use different hosts" 1 "They should point to the same site; run: $ACT_CMD"
            if [[ -n "$CUR_IP" && "$SH" != "$CUR_IP" ]]; then
                d_add ERR "WordPress IP" "stores $SH but the machine has $CUR_IP" 1 "The value has not been updated yet. Run: $ACT_CMD and see 'Recent messages'."
            else
                d_add OK "WordPress IP" "matches the machine IP" 0
            fi
            local DEFS DH; DEFS=$(grep -E "define\([[:space:]]*['\"](WP_HOME|WP_SITEURL)['\"]" "$WP_CONFIG" | tr -s ' ' | head -2)
            if [[ -n "$DEFS" ]]; then
                DH=$(d_host_of "$DEFS")
                if [[ -n "$DH" && -n "$CUR_IP" && "$DH" != "$CUR_IP" && "$DH" != "localhost" ]]; then
                    d_add ERR "wp-config.php" "forces another address ($DH) through WP_HOME/WP_SITEURL" 1 "That constant overrides the database: remove it or set it to the current IP."
                else
                    d_add INFO "wp-config.php" "define WP_HOME/WP_SITEURL ($(tr '\n' ' ' <<<"$DEFS" | cut -c1-50))" 0
                fi
            else
                d_add OK "wp-config.php" "does not define WP_HOME/WP_SITEURL" 0
            fi
            # What the program would change now (counts rows with another IP in URLs; makes no changes)
            if [[ -n "$CUR_IP" ]]; then
                local PAT="//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+(?![0-9])" ANY="//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+" SER="^(a|O|s):[0-9]+:"
                d_pend() { # table col [extra] -> "to_update serialized"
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
                local det="options $(cut -d' ' -f1 <<<"$r_o"), users $(cut -d' ' -f1 <<<"$r_u"), guid $(cut -d' ' -f1 <<<"$r_g"), content $(cut -d' ' -f1 <<<"$r_c"), meta $(cut -d' ' -f1 <<<"$r_m")"
                if [[ $tot -gt 0 ]]; then
                    d_add AVISO "Rows with old IP" "$tot to update ($det)" 1 "They are corrected automatically at the next boot or with: $ACT_CMD"
                else
                    d_add OK "Rows with old IP" "none to update" 0
                fi
                [[ $ser -gt 0 ]] && d_add AVISO "Serialized data" "$ser row(s) with an old IP that the program does not touch" 1 "These are serialized PHP data (plugins/themes); change them with wp-cli search-replace."
            fi
        fi
    else
        [[ -z "$MOODLE_CONFIG" ]] && { d_sec "WordPress"; d_add ERR "WordPress" "not found in /var/www or at the configured path ($WP_CONFIG)" 1 "Find it with: find / -name wp-config.php 2>/dev/null and correct WP_CONFIG (line 20)."; }
    fi

    # ---------------------------------------------------------------- WEB SERVER
    d_sec "Web server"
    local APACHE=0
    if pgrep -x apache2 >/dev/null 2>&1 || systemctl is-active --quiet apache2 2>/dev/null; then APACHE=1; d_add OK "Apache" "running" 0
    elif command -v apache2ctl >/dev/null 2>&1; then d_add ERR "Apache" "installed but stopped" 1 "systemctl start apache2  (and check: systemctl status apache2)"
    else d_add INFO "Apache" "not installed (another web server?)" 0; fi
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | grep -qE ':80[[:space:]]' && d_add OK "Port 80" "listening" 0 || d_add AVISO "Port 80" "nothing is listening on port 80" 1 "Check Apache (systemctl status apache2)."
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
            d_add ERR "WordPress folder" "$WPD is OUTSIDE Apache's DocumentRoot" 1 "Apache does not serve that folder: check DocumentRoot in /etc/apache2/sites-enabled/."
        elif [[ $WP_OK -eq 1 ]]; then
            if [[ "$EXP" != "$SP" ]]; then
                d_add ERR "URL path" "Apache serves WordPress at '${EXP:-/}' but siteurl has '${SP:-/}'" 1 "Adjust siteurl/home (or DocumentRoot) so the paths match."
            else
                d_add OK "URL path" "matches Apache's DocumentRoot (${EXP:-/})" 0
            fi
        fi
    fi
    if command -v apache2ctl >/dev/null 2>&1; then
        if apache2ctl -M 2>/dev/null | grep -q rewrite_module; then d_add OK "mod_rewrite" "enabled" 0
        else d_add AVISO "mod_rewrite" "disabled" 1 "Permalinks and the REST API may fail: a2enmod rewrite && systemctl restart apache2"; fi
        if [[ -n "$WPD" && -f "$WPD/.htaccess" ]] && ! cat /etc/apache2/sites-enabled/*.conf /etc/apache2/conf-enabled/*.conf /etc/apache2/apache2.conf 2>/dev/null | grep -qiE 'AllowOverride[[:space:]]+All'; then
            d_add AVISO "AllowOverride" ".htaccess exists, but no 'AllowOverride All' rule is present" 1 "Add AllowOverride All to the WordPress <Directory> block in sites-enabled."
        fi
    fi
    if command -v php >/dev/null 2>&1; then
        d_add INFO "PHP" "$(php -r 'echo PHP_VERSION;' 2>/dev/null)" 0
        php -m 2>/dev/null | grep -qiE '^mysqli$' || d_add AVISO "PHP mysqli" "extension missing (WordPress could not connect to the database)" 1 "apt install php-mysql && systemctl restart apache2"
    else
        d_add AVISO "PHP" "the php command was not found" 0
    fi
    if [[ -n "$WPD" && -d "$WPD" ]]; then
        local CSSF="$WPD/wp-admin/css/login.min.css"
        if [[ ! -f "$CSSF" ]]; then d_add ERR "Stylesheet file" "$CSSF does not exist" 1 "The WordPress installation is incomplete: reinstall the WordPress files."
        elif id -u www-data >/dev/null 2>&1 && ! runuser -u www-data -- test -r "$CSSF" 2>/dev/null; then
            d_add ERR "Permissions" "www-data cannot read $CSSF" 1 "chown -R www-data:www-data $WPD  (and set permissions 755/644)"
        else d_add OK "Login styles" "the file exists and Apache can read it" 0; fi
    fi

    # What the browser would see, testing every machine IP
    if [[ -n "$CUR_IP" && $WP_OK -eq 1 ]]; then
        local PR C CSS CC CH
        PR=$(d_probe "http://$CUR_IP$SP"); C=${PR%%|*}; CSS=$(cut -d'|' -f2 <<<"$PR"); CC=${PR##*|}
        if [[ "$C" == "000" ]]; then
            d_add ERR "Login via $CUR_IP" "the server does not respond" 1 "Check Apache and the firewall (systemctl status apache2)."
        elif [[ "$C" == "n/d" ]]; then
            d_add AVISO "HTTP tests" "curl and wget are missing" 1 "apt install curl"
        else
            d_add INFO "Login via $CUR_IP" "HTTP $C" 1
            if [[ -z "$CSS" ]]; then d_add AVISO "Login CSS" "no stylesheet found on the page" 1
            else
                CH=$(d_host_of "$CSS")
                d_add INFO "Requested CSS" "${CSS%%\?*} -> HTTP $CC" 1
                if [[ "$CH" != "$CUR_IP" ]]; then
                    d_add ERR "Login CSS" "requested from $CH, which is NOT the machine IP ($CUR_IP) (HTTP $CC)" 1 "This is a typical plain-text symptom: WordPress stores another IP. Run: $ACT_CMD"
                elif [[ "$CC" == "000" ]]; then d_add ERR "Login CSS" "no response" 1 "Check Apache."
                elif [[ "$CC" != "200" ]]; then
                    d_add ERR "Login CSS" "Apache returns HTTP $CC" 1 "This is not an IP issue: check permissions, mod_rewrite, and AllowOverride."
                else d_add OK "Login CSS" "served correctly (HTTP 200)" 0; fi
            fi
            local JS; JS=$(d_fetch "http://$CUR_IP$SP/?rest_route=/" | head -c 1)
            if [[ "$JS" == "{" ]]; then d_add OK "REST API" "returns JSON" 0
            else d_add AVISO "REST API" "does not return JSON (the block/image editor may fail)" 1 "Enable mod_rewrite and AllowOverride All (see above)."; fi
        fi
        local RP RC RR; RP=$(d_get "http://$CUR_IP$SP/"); RC=${RP%% *}; RR=${RP#* }
        d_add INFO "Front page" "HTTP $RC${RR:+ -> $RR}" 0
        for kv in $IPS_LIST; do
            ip="${kv#*=}"; [[ "$ip" == "$CUR_IP" ]] && continue
            PR=$(d_probe "http://$ip$SP"); C=${PR%%|*}; CSS=$(cut -d'|' -f2 <<<"$PR")
            d_add INFO "Connecting via ${kv%%=*}" "$ip -> login HTTP $C; CSS from $(d_host_of "$CSS" | grep . || echo '?')" 1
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
            d_add ERR "Moodle IP" "stores $MH but the machine has $CUR_IP" 1 "Run: $ACT_CMD"
        elif [[ -n "$MH" ]]; then d_add OK "Moodle IP" "matches the machine IP" 0; fi
        if [[ -n "$MD" && "$MD" != "$D_HOST" && "$MD" != "localhost" ]] && grep -qE '^[0-9.]+$' <<<"$MD"; then
            d_add AVISO "Moodle dbhost" "uses an IP ($MD) instead of localhost" 1 "If that IP changes, Moodle cannot connect to the database. The program corrects it when run."
        fi
        if [[ -n "$MDR" ]]; then
            if [[ ! -d "$MDR" ]]; then d_add ERR "moodledata" "$MDR does not exist" 1 "Create the folder or correct \$CFG->dataroot."
            elif id -u www-data >/dev/null 2>&1 && ! runuser -u www-data -- test -w "$MDR" 2>/dev/null; then
                d_add ERR "moodledata" "www-data cannot write to $MDR" 1 "chown -R www-data:www-data $MDR"
            else d_add OK "moodledata" "exists and Apache can write to it" 0; fi
        fi
        local MDBN; MDBN=$(sed -nE "s/^\\\$CFG->dbname[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$MOODLE_CONFIG" | head -1); MDBN=${MDBN:-$MOODLE_DB_NAME}
        if [[ -n "$(d_db_prog "$MDBN" 'SELECT 1')" ]]; then
            local MWDB; MWDB=$(d_db_prog "$MDBN" "SELECT value FROM ${MPFX}config WHERE name='wwwroot'" | head -1)
            [[ -n "$MWDB" ]] && d_add INFO "wwwroot in database" "$MWDB" 0
            [[ -n "$MWDB" && -n "$CUR_IP" && "$(d_host_of "$MWDB")" != "$CUR_IP" ]] && d_add ERR "wwwroot in database" "has another IP ($(d_host_of "$MWDB"))" 1 "Run: $ACT_CMD"
        else
            d_add AVISO "Moodle database" "the program user cannot access '$MDBN': only config.php will be updated" 1 "Grant permissions on that database if you also want the table updated."
        fi
        if [[ -n "$CUR_IP" ]]; then
            local MR MC MRR; MR=$(d_get "http://$CUR_IP$MP/"); MC=${MR%% *}; MRR=${MR#* }
            d_add INFO "Moodle via $CUR_IP" "HTTP $MC${MRR:+ -> $MRR}" 1
        fi
    fi

    # ---------------------------------------------------------------- SYSTEM
    d_sec "System"
    local USE; USE=$(df -P / /var 2>/dev/null | awk 'NR>1 {gsub("%","",$5); if ($5+0>m) m=$5+0} END{print m+0}')
    if [[ "${USE:-0}" -ge 90 ]]; then d_add AVISO "Disk" "${USE}% used (MariaDB may fail if it fills up)" 1 "Free space on / or /var."
    else d_add OK "Disk" "${USE:-?}% used" 0; fi
    if command -v systemctl >/dev/null 2>&1; then
        local NF; NF=$(systemctl --failed --no-legend 2>/dev/null | grep -c .)
        [[ "${NF:-0}" -gt 0 ]] && d_add AVISO "Failed services" "$NF unit(s) in failed state" 0 "systemctl --failed"
    fi
    if command -v journalctl >/dev/null 2>&1; then
        local MSG; MSG=$(journalctl -t update-ip-webapp -n 4 --no-pager -o cat 2>/dev/null)
        if [[ -n "$MSG" ]]; then
            while IFS= read -r f; do d_add INFO "Recent messages" "$(cut -c1-52 <<<"$f")" 1; done <<<"$MSG"
        elif [[ $HAS_CONF -eq 1 ]]; then
            d_add INFO "Recent messages" "none (the program changed nothing, or has not run)" 0
        fi
        MSG=$(journalctl -u "$SERVICE_NAME" -p err -n 3 --no-pager -o cat 2>/dev/null)
        [[ -n "$MSG" ]] && while IFS= read -r f; do d_add AVISO "Service errors" "$(cut -c1-52 <<<"$f")" 1; done <<<"$MSG"
    fi

    # ---------------------------------------------------------------- OUTPUT
    local HDR="== DIAGNOSTICS actualizador_de_IP $PROGRAM_VERSION | $(hostname) | $(date '+%d/%m/%Y %H:%M') =="
    { echo "$HDR"; d_render completo; d_verdict; } > "$REPORT" 2>/dev/null
    chmod 600 "$REPORT" 2>/dev/null
    if [[ $FULL -eq 1 ]]; then
        { echo "$HDR"; d_render completo; d_verdict; }
    else
        { echo "$HDR"; d_render resumen; d_verdict; echo "Full report: less $REPORT"; }
    fi
    exit 0
}

# Checks SQL credentials before starting the installation. If they fail,
# explains why and allows correction without restarting the whole process.
validar_credenciales_menu() {
    local intento=1 max_intentos=5 cnf rc user pass
    DB_HOST="localhost"
    DBCLI=$(command -v mariadb || command -v mysql)
    if [[ -z "$DBCLI" ]]; then
        whiptail --title "Missing SQL client" --msgbox "Neither mariadb nor mysql was found. Install the client with:\n\napt install mariadb-client\n\nThen run the installer again." 12 72
        return 1
    fi
    while (( intento <= max_intentos )); do
        cnf=$(mktemp /run/update-ip-webapp-check.XXXXXX) || {
            whiptail --title "System error" --msgbox "Could not create the temporary file used to verify SQL credentials." 9 72
            return 1
        }
        write_mysql_defaults "$cnf" "$DB_HOST" "$DB_USER" "$DB_PASS"
        chmod 600 "$cnf"
        "$DBCLI" --defaults-extra-file="$cnf" -e "SELECT 1" >/dev/null 2>&1
        rc=$?
        rm -f "$cnf"
        if [[ $rc -eq 0 ]]; then return 0; fi

        if (( intento >= max_intentos )); then
            whiptail --title "Could not validate connection" --msgbox "All $max_intentos attempts have been exhausted. The installation was not modified.\n\nCheck the server, user, password, and MariaDB/MySQL status; then run the program again." 12 76
            return 1
        fi
        if ! whiptail --title "Invalid SQL credentials" --yesno \
            "Could not connect to local MariaDB.\n\nCheck:\n- Server: localhost\n- User: $DB_USER\n- Password: it may be incorrect.\n- That MariaDB/MySQL is running and allows local connections.\n\nAttempt $intento of $max_intentos.\n\nDo you want to enter the credentials again?" 17 76; then
            return 1
        fi
        user=$(whiptail --title "SQL credentials" --inputbox "SQL user:" 10 72 "${DB_USER:-}" 3>&1 1>&2 2>&3) || return 1
        pass=$(whiptail --title "SQL credentials" --passwordbox "SQL password (will not be displayed):" 10 72 3>&1 1>&2 2>&3) || return 1
        if [[ -z "$user" || -z "$pass" ]]; then
            whiptail --title "Incomplete information" --msgbox "The user and password are required. Enter them again." 9 72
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
    user=$(whiptail --title "SQL credentials" --inputbox "SQL user:" 10 72 "${DB_USER:-}" 3>&1 1>&2 2>&3) || return 1
    pass=$(whiptail --title "SQL credentials" --passwordbox "SQL password (will not be displayed):" 10 72 3>&1 1>&2 2>&3) || return 1
    if [[ -z "$user" || -z "$pass" ]]; then
        whiptail --title "Incomplete information" --msgbox "The user and password are required." 8 72
        return 1
    fi
    DB_USER="$user"
    DB_PASS="$pass"
    DB_HOST="localhost"
    return 0
}

modo_menu() {
    [[ $EUID -ne 0 ]] && err "Insufficient permissions. Run the installer as administrator: sudo bash $0."
    command -v whiptail >/dev/null 2>&1 || err "Whiptail is missing. Install it with: apt install whiptail."

    local choice action had_install=0 needs_credentials=1
    # Load previous configuration only to recover credentials and paths.
    if [[ -r "$CONF_DEST" ]]; then
        . "$CONF_DEST" 2>/dev/null
        had_install=1
    elif [[ -e "$SERVICE_DEST" || -e "$SCRIPT_DEST" || -e "$PROGRAM_DEST" ]]; then
        had_install=1
    fi

    choice=$(whiptail --title "IP updater $PROGRAM_VERSION" --menu "Select the operation you want to perform:" 17 78 3 \
        "install" "Install" \
        "remove" "Remove the existing installation (do not reinstall)" \
        "exit" "Exit without making changes" 3>&1 1>&2 2>&3) || exit 0

    case "$choice" in
        exit) exit 0 ;;
        remove)
            if [[ $had_install -eq 0 ]]; then
                whiptail --title "No installation found" --msgbox "No updater installation was detected that can be removed." 8 72
                exit 0
            fi
            whiptail --title "Confirm removal" --yesno "The updater and its configuration will be removed. WordPress and Moodle backups will be preserved.\n\nDo you want to continue?" 12 76 || exit 0
            modo_desinstalar
            exit 0
            ;;
        install)
            if [[ $had_install -eq 1 ]]; then
                action=$(whiptail --title "Existing installation detected" --menu "Choose how to continue:" 14 78 3 \
                    "update" "Update, keeping credentials and backups" \
                    "reinstall" "Remove the updater and perform a clean install" \
                    "cancel" "Cancel without making changes" 3>&1 1>&2 2>&3) || exit 0
                case "$action" in
                    cancel) exit 0 ;;
                    update)
                        if [[ ! -r "$CONF_DEST" || -z "$DB_USER" || -z "$DB_PASS" ]]; then
                            if recuperar_credenciales_legacy; then
                                whiptail --title "Credentials recovered" --msgbox "Credentials were recovered from the previous version's service. They will be validated against local MariaDB before removing the existing installation." 10 76
                            else
                                whiptail --title "Credentials could not be recovered" --msgbox "Complete SQL credentials were not found. Enter the current MariaDB credentials to continue." 10 76
                                pedir_credenciales_menu || exit 1
                            fi
                        fi
                        if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
                            whiptail --title "Credentials unavailable" --msgbox "Could not obtain SQL credentials. The existing installation will not be modified." 9 72
                            exit 1
                        fi
                        if [[ "${DB_HOST:-localhost}" != "localhost" ]]; then
                            whiptail --title "SQL configuration corrected" --msgbox "The previous configuration specified '${DB_HOST}' as the SQL server. This lab requires localhost. A copy of the previous file will be retained before continuing." 12 76
                            cp -a "$CONF_DEST" "$CONF_DEST.pre-v18.$(date +%Y%m%d%H%M%S)" || exit 1
                            chmod 600 "$CONF_DEST.pre-v18."* 2>/dev/null
                            DB_HOST="localhost"
                            sed -i 's/^DB_HOST=.*/DB_HOST="localhost"/' "$CONF_DEST"
                            chmod 600 "$CONF_DEST"
                        else
                            DB_HOST="localhost"
                        fi
                        validar_credenciales_menu || exit 1
                        whiptail --title "Confirm updater update" --yesno "The updater will be replaced, keeping the validated SQL credentials and backups.\n\nContinue?" 12 76 || exit 0
                        REINSTALL_AFTER_UNINSTALL=1
                        modo_desinstalar
                        REINSTALL_AFTER_UNINSTALL=0
                        needs_credentials=0
                        ;;
                    reinstall)
                        whiptail --title "Confirm clean installation" --yesno "The updater and its configuration will be removed. WordPress/Moodle, their databases, and backups will be preserved. You will then be asked for fresh SQL credentials.\n\nContinue?" 13 76 || exit 0
                        REINSTALL_AFTER_UNINSTALL=1
                        modo_desinstalar
                        REINSTALL_AFTER_UNINSTALL=0
                        DB_USER=""; DB_PASS=""; DB_HOST="localhost"
                        ;;
                    *) err "The selected menu option is invalid." ;;
                esac
            fi
            if [[ $needs_credentials -eq 1 ]]; then
                pedir_credenciales_menu || exit 0
                validar_credenciales_menu || exit 1
            fi
            ;;
        *) err "The option selected in the menu is invalid." ;;
    esac
    MODE="instalar"
    ERRTAG="instalar_update_ip_webapp"
}
case "$MODE" in
    menu)         modo_menu ;;
    ayuda)        modo_ayuda; exit 0 ;;
    ayuda-error)  echo "Unrecognized option: $BAD" >&2; echo >&2; modo_ayuda >&2; exit 1 ;;
    diagnostico)  modo_diagnostico ;;
    actualizar)   modo_actualizar ;;
    desinstalar)  modo_desinstalar ;;
esac

# ======================================================================================
#  INSTALLATION (default mode)
# ======================================================================================
[[ $EUID -ne 0 ]] && err "Run the installer as root: 'su -' and then bash $0 (or sudo bash $0)"

# ---- Preflight checks -------------------------------------------------
DB_HOST="localhost"
if [[ -z "$DB_USER" || -z "$DB_PASS" ]]; then
    err "SQL credentials are missing. Run the installer through the interactive menu."
fi

DBCLI=$(command -v mariadb || command -v mysql)
[[ -n "$DBCLI" ]] || err "The database client was not found (apt install mariadb-client)."
command -v ip >/dev/null 2>&1 || err "The 'ip' command is missing (apt install iproute2)."
command -v systemctl >/dev/null 2>&1 || err "This installer requires systemd."

DB_CNF=$(mktemp /run/update-ip-webapp-installer.XXXXXX) || err "Could not create the temporary SQL credentials file."
trap 'rm -f "$DB_CNF"' EXIT
write_mysql_defaults "$DB_CNF" "$DB_HOST" "$DB_USER" "$DB_PASS" || err "Could not secure the temporary SQL credentials file."
dbq() { "$DBCLI" --defaults-extra-file="$DB_CNF" "$@"; }

dbq -e "SELECT 1" >/dev/null 2>&1 \
    || err "SQL credentials are invalid or the server is unreachable. Check server '$DB_HOST', user '$DB_USER', password, and whether MariaDB/MySQL is running. Return to the menu and retry."
dbq -N -B -e "SELECT REGEXP_REPLACE('a','a','b')" >/dev/null 2>&1 \
    || err "The SQL server does not support REGEXP_REPLACE (MariaDB 10.0.5+ or MySQL 8 is required)."

# ---- WordPress and Moodle discovery --------------------------------------
# If they are not in the path shown above, search standard locations
# and, as a final resort, within /var/www.
find_app() { # $1 = configured file, $2 = text it must contain, rest = candidates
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
if [[ -n "$FOUND" && "$FOUND" != "$WP_CONFIG" ]]; then say "WordPress found at $FOUND"; WP_CONFIG="$FOUND"; fi
FOUND=$(find_app "$MOODLE_CONFIG" '$CFG->wwwroot' /var/www/html/moodle/config.php \
        /var/www/moodle/config.php /var/www/html/config.php "${EXTRA_MO[@]}")
if [[ -n "$FOUND" && "$FOUND" != "$MOODLE_CONFIG" ]]; then say "Moodle found at $FOUND"; MOODLE_CONFIG="$FOUND"; fi

# WordPress and Moodle are optional: skip any one that does not exist
HAS_WP=0;     [[ -f "$WP_CONFIG" ]]     && HAS_WP=1
HAS_MOODLE=0; [[ -f "$MOODLE_CONFIG" ]] && HAS_MOODLE=1
if [[ $HAS_WP -eq 1 ]] && ! dbq "$WP_DB_NAME" -e "SELECT 1" >/dev/null 2>&1; then
    say "Warning: cannot access database '$WP_DB_NAME'; skipping WordPress."
    HAS_WP=0
fi
if [[ $HAS_MOODLE -eq 1 ]] && ! dbq "$MOODLE_DB_NAME" -e "SELECT 1" >/dev/null 2>&1; then
    say "Warning: the SQL user cannot access '$MOODLE_DB_NAME'; only Moodle config.php will be updated."
fi
if [[ $HAS_WP -eq 0 && $HAS_MOODLE -eq 0 ]]; then
    err "Neither WordPress nor Moodle was found (searched in /var/www). Locate them with: find /var/www -name wp-config.php -o -name config.php   and correct WP_CONFIG / MOODLE_CONFIG (lines 20 and 23)."
fi

# IFACE="auto" detects the active interface at each boot. If you set a name
# that does not exist, it falls back to "auto".
if [[ "$IFACE" != "auto" && -n "$IFACE" ]] && ! ip link show dev "$IFACE" >/dev/null 2>&1; then
    say "Interface $IFACE does not exist; automatic detection will be used"
    IFACE="auto"
fi
[[ -z "$IFACE" ]] && IFACE="auto"

mkdir -p "${BACKUP_DIR}" || err "Could not create the backup directory ${BACKUP_DIR}"
chmod 700 "${BACKUP_DIR}"

# ---- Folders that the installer will create ------------------------------------
# Record them in the .conf file so the uninstaller removes them only if they remain
# empty and the system returns to its previous state. If an earlier installation
# existed, preserve what it recorded (those folders already existed because of it).
CREATED_ISSUE_DIR=0;     [[ -d "$(dirname "$ISSUE_DEST")" ]] || CREATED_ISSUE_DIR=1
CREATED_AUTOSTART_DIR=0; [[ -d "$AUTOSTART_DIR" ]]          || CREATED_AUTOSTART_DIR=1
INSTALLED_VERSION="$PROGRAM_VERSION"
if [[ -r "$CONF_DEST" ]]; then
    [[ "$(. "$CONF_DEST" 2>/dev/null; echo "${CREATED_ISSUE_DIR:-0}")" == 1 ]]     && CREATED_ISSUE_DIR=1
    [[ "$(. "$CONF_DEST" 2>/dev/null; echo "${CREATED_AUTOSTART_DIR:-0}")" == 1 ]] && CREATED_AUTOSTART_DIR=1
fi

# ---- Configuration (contains the password: root only) ----------------------
say "Writing $CONF_DEST"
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
) || err "Could not write $CONF_DEST"
chmod 600 "$CONF_DEST"

# ---- Program run at each boot / network change ---------------
say "Writing $SCRIPT_DEST"
cat > "$SCRIPT_DEST" <<'RUNTIME_EOF'
#!/bin/bash
# update_ip_webapp.sh - updates the IP in WordPress and Moodle (generated by the installer)
CONF="/etc/update-ip-webapp.conf"
STATE_DIR="/var/lib/update-ip-webapp"
WP_OK=0; MOODLE_OK=0; WPP=""
IPV4_RE='^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$'

[ -r "$CONF" ] || { echo "[ERROR] update_ip_webapp: missing $CONF" >&2; exit 1; }
. "$CONF"

# Silent mode: warnings go only to the journal; errors go to stderr
log() { logger -t update-ip-webapp -- "$*" 2>/dev/null; return 0; }
err() { logger -t update-ip-webapp -p user.err -- "$*" 2>/dev/null; echo "[ERROR] update_ip_webapp: $*" >&2; exit 1; }
prune_expired_backups() {
    [[ -d "$BACKUP_DIR" ]] || return 0
    find "$BACKUP_DIR" -type f -regextype posix-extended \
        -regex '.*/[^/]+_[0-9]{8}-[0-9]{6}\.(bak|sql|php)' \
        -mmin +20160 -delete || err "Could not remove expired backups from $BACKUP_DIR"
}

exec 9>/run/update-ip-webapp.lock
flock -n 9 || exit 0
prune_expired_backups

DBCLI=$(command -v mariadb || command -v mysql)
DBDUMP=$(command -v mariadb-dump || command -v mysqldump)
[ -n "$DBCLI" ] || err "database client not found"
mysql_opt_quote() {
    local v="$1"
    v=${v//\\/\\\\}; v=${v//\"/\\\"}
    v=${v//$'\n'/\\n}; v=${v//$'\r'/\\r}
    printf '"%s"' "$v"
}
DB_CNF=$(mktemp /run/update-ip-webapp-db.XXXXXX) || err "could not create temporary SQL credentials file"
trap 'rm -f "$DB_CNF"' EXIT
{ printf '[client]\n'; printf 'host=%s\n' "$(mysql_opt_quote "$DB_HOST")";
  printf 'user=%s\n' "$(mysql_opt_quote "$DB_USER")"; printf 'password=%s\n' "$(mysql_opt_quote "$DB_PASS")"; } > "$DB_CNF" || err "could not write temporary SQL file"
chmod 600 "$DB_CNF" || err "could not secure the SQL credentials"

sql() { "$DBCLI" --defaults-extra-file="$DB_CNF" -N -B "$@"; }

# ---- Network: actual DHCP IP (excludes APIPA 169.254.x.x and loopback) ----------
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
            # With multiple adapters (for example, bridged and VirtualBox host-only), wait
            # for the one with outbound access (default route). Only after half the timeout
            # does it accept any other adapter with an IP, in case the network has no gateway.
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

# ---- Database ----------------------------------------------------------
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

# ---- Host / URL utilities ---------------------------------------------
url_host() { grep -oE "https?://[^/:'\" ;?#)]+" <<<"$1" | head -1 | sed -E 's#^https?://##'; }
host_re()  { local h="$1"; echo "${h//./[.]}"; }
# Returns (via stdout) the host if it can be replaced with the current IP: a valid IP
# or localhost (or any host with FORCE_ANY_HOST=yes). With "warn", it writes to the
# journal when the site's main host cannot be replaced.
consider_host() { # $1 = host, $2 = "warn" (optional)
    local h="$1"
    { [ -n "$h" ] && [ "$h" != "$NEW_IP" ]; } || return 0
    if [ "$h" = "localhost" ] || grep -qE "$IPV4_RE" <<<"$h" || [ "$FORCE_ANY_HOST" = "yes" ]; then
        echo "$h"
    elif [ "$2" = "warn" ]; then
        log "host '$h' is neither an IP nor localhost; leaving it unchanged (set FORCE_ANY_HOST=yes to force it)"
    fi
    return 0
}

# Replaces //OLD_HOST with //NEW_IP in table.column (respects IP boundaries and
# does not touch serialized PHP data, whose string lengths would be corrupted).
# Prints the number of modified rows.
replace_col() { # db table column old_host [extra_condition]
    local db="$1" tbl="$2" col="$3" old="$4" extra="${5:-}" hre
    hre=$(host_re "$old")
    sql "$db" -e "UPDATE $tbl SET $col = REGEXP_REPLACE($col, '//${hre}(?![0-9A-Za-z-])', '//${NEW_IP}')
                  WHERE $col LIKE '%//${old}%' AND $col NOT REGEXP '^(a|O|s):[0-9]+:' $extra;
                  SELECT ROW_COUNT();"
}
warn_serialized() { # db table column old_host
    local n
    n=$(sql "$1" -e "SELECT COUNT(*) FROM $2 WHERE $3 LIKE '%//$4%' AND $3 REGEXP '^(a|O|s):[0-9]+:'" 2>/dev/null)
    [ -n "$n" ] && [ "$n" != "0" ] && log "$1.$2.$3: $n row(s) with serialized data contain $4 and were not touched"
    return 0
}
# IPs that appear in URLs (//a.b.c.d) within a column
scan_ips() { # db table column
    sql "$1" -e "SELECT DISTINCT REGEXP_SUBSTR($3, '//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+') FROM $2
                 WHERE $3 REGEXP '//[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+'" 2>/dev/null \
        | grep -E '^//[0-9]' | sed 's#^//##'
}

# ---- Backups ----------------------------------------------------
TS=$(date +%Y%m%d-%H%M%S)
prune_backups() { ls -1t $BACKUP_DIR/$1 2>/dev/null | tail -n +$((BACKUPS_TO_KEEP + 1)) | xargs -r rm -f; }
backup_file() { # file label extension
    cp -a "$1" "$BACKUP_DIR/${2}_$TS.$3" 2>/dev/null && prune_backups "${2}_*.$3"
}
rewrite_file() { # rewrites $1 with $2's contents while preserving owner and permissions
    cat "$2" > "$1"; rm -f "$2"
}

# ---- WordPress --------------------------------------------------------------
wp_old_hosts() { # $1 = table prefix, $2 = pass number (warn only on the 1st)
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

    # Repeat up to 5 times in case one row contains multiple different IPs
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
                n=$(replace_col "$WP_DB_NAME" "$tbl" "$col" "$old" "$*") || { rc=1; log "WordPress: failed to update $tbl.$col"; n=0; }
                total=$((total + ${n:-0}))
                warn_serialized "$WP_DB_NAME" "$tbl" "$col" "$old"
            done
        done
        [ "$total" -eq 0 ] && break
    done

    # wp-config.php: only if WP_HOME / WP_SITEURL are defined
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
moodle_old_hosts() { # $1 = table prefix, $2 = 1 if DB is usable, $3 = pass number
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
            # config.php: $CFG->wwwroot (even if wwwroot does not exist in the DB)
            if grep -E '^\$CFG->wwwroot' "$MOODLE_CONFIG" | grep -qE "//$(host_re "$old")([^0-9A-Za-z-])"; then
                hre=$(host_re "$old"); tmp=$(mktemp)
                sed -E "/^\\\$CFG->wwwroot/ s#//${hre}([^0-9A-Za-z-])#//${NEW_IP}\1#" "$MOODLE_CONFIG" > "$tmp" \
                    && rewrite_file "$MOODLE_CONFIG" "$tmp"
                rm -f "$tmp"
                total=$((total + 1))
            fi
            # Database
            if [ "$dbok" = 1 ]; then
                for spec in "${mp}config value AND name='wwwroot'" \
                            "${mp}config_plugins value" \
                            "${mp}course summary"; do
                    set -- $spec
                    tbl=$1; col=$2; shift 2
                    table_exists "$MOODLE_DB_NAME" "$tbl" || continue
                    n=$(replace_col "$MOODLE_DB_NAME" "$tbl" "$col" "$old" "$*") || { rc=1; log "Moodle: failed to update $tbl.$col"; n=0; }
                    total=$((total + ${n:-0}))
                    warn_serialized "$MOODLE_DB_NAME" "$tbl" "$col" "$old"
                done
            fi
            # If dbhost pointed to the old IP, restore DB_HOST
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

    # Even if the IP does not change, dbhost with an old IP would break the connection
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

    # Cache cleanup only if something changed
    if [ "$changed" -gt 0 ]; then
        if [ -n "$MOODLE_DATA" ] && [ -d "$MOODLE_DATA" ]; then
            rm -rf "$MOODLE_DATA"/cache/* "$MOODLE_DATA"/localcache/* 2>/dev/null
        fi
        mdir=$(dirname "$MOODLE_CONFIG")
        if command -v php >/dev/null 2>&1 && [ -f "$mdir/admin/cli/purge_caches.php" ] \
           && id -u www-data >/dev/null 2>&1; then
            runuser -u www-data -- php "$mdir/admin/cli/purge_caches.php" >/dev/null 2>&1 \
                || log "Moodle: could not purge the cache with php (moodledata was cleared)."
        fi
    fi
    return $rc
}

# Infers the actual URL subpaths (WordPress may be at the root or in a folder)
# and stores them in a file read by mostrar_ip.sh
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
        echo "VM IP: $NEW_IP"
        [ "$WP_OK" = 1 ]     && echo "WordPress: http://$NEW_IP/${WP_SUBDIR_NOW:+$WP_SUBDIR_NOW/}"
        [ "$MOODLE_OK" = 1 ] && echo "Moodle:    http://$NEW_IP/${MOODLE_SUBDIR_NOW:+$MOODLE_SUBDIR_NOW/}"
        echo
    } > "$ISSUE_DEST"
    agetty --reload 2>/dev/null
    return 0
}

wait_ip || err "no valid IP was obtained within ${DHCP_TIMEOUT}s (interface: ${IFACE})"
wait_db || err "could not connect to the database within ${DB_TIMEOUT}s; check DB_USER and DB_PASS in $CONF"
sql -e "SELECT REGEXP_REPLACE('a','a','b')" >/dev/null 2>&1 \
    || err "the SQL server does not support REGEXP_REPLACE (MariaDB 10.0.5+ or MySQL 8 is required)"

rc=0
update_wordpress || rc=1
update_moodle || rc=1
write_state
write_issue
exit $rc
RUNTIME_EOF
chmod 755 "$SCRIPT_DEST"

# ---- Program that displays the IP (desktop window, console/SSH text)
say "Writing $SHOWIP_DEST"
BAKE_WP_SUBDIR="$WP_SUBDIR"; [[ "$BAKE_WP_SUBDIR" == "auto" ]] && BAKE_WP_SUBDIR=""
{
    echo '#!/bin/bash'
    printf 'IFACE=%q\nWP_SUBDIR=%q\nMOODLE_SUBDIR=%q\nHAS_WP=%q\nHAS_MOODLE=%q\nSERVICE_NAME=%q\n' \
        "$IFACE" "$BAKE_WP_SUBDIR" "$MOODLE_SUBDIR" "$HAS_WP" "$HAS_MOODLE" "$SERVICE_NAME"
    # The service stores the actual values (URL saved in DB / config.php) here:
    echo '[ -r /var/lib/update-ip-webapp/paths ] && . /var/lib/update-ip-webapp/paths'
    cat <<'SHOWIP_EOF'
# mostrar_ip.sh - displays the VM IP and WordPress/Moodle URLs
#   mostrar_ip.sh            prints the box (console / SSH)
#   mostrar_ip.sh --pausa    waits for the service, prints it, and waits for Enter (window)
#   mostrar_ip.sh --ventana  opens it in a terminal window (desktop)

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

# Synchronize with the service: wait while it is still updating the IP
espera_servicio() {
    local t=0 shown=0
    SERVICE_STATE=""
    command -v systemctl >/dev/null 2>&1 || return 0
    while [ "$t" -lt 300 ]; do
        SERVICE_STATE=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null)
        [ "$SERVICE_STATE" = "activating" ] || break
        if [ "$shown" = 0 ]; then echo "Updating the IP in WordPress and Moodle..."; shown=1; fi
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

    lines+=("        VM IP Address" "")
    lines+=("  Interface: ${SHOW_IFACE:-?}")
    lines+=("  IP       : ${SHOW_IP:-no IP}")
    if [ -n "$SHOW_IP" ]; then
        lines+=("")
        [ "$HAS_WP" = 1 ]     && lines+=("  WordPress: http://$SHOW_IP/${WP_SUBDIR:+$WP_SUBDIR/}")
        [ "$HAS_MOODLE" = 1 ] && lines+=("  Moodle   : http://$SHOW_IP/${MOODLE_SUBDIR:+$MOODLE_SUBDIR/}")
        if [[ "${SHOW_CLIPBOARD_HINT:-0}" == 1 ]] && command -v VBoxControl >/dev/null 2>&1 \
           && VBoxControl --version >/dev/null 2>&1; then
            lines+=("")
            lines+=("Enable bidirectional clipboard and copy this link.")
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
            echo "WARNING: the update service failed. As root, run:"
            echo "  journalctl -u $SERVICE_NAME --no-pager"
        fi
        echo
        read -r -p "Press Enter to close..." _
        ;;
    --ventana)
        if command -v xterm >/dev/null 2>&1; then
            exec xterm -T "VM IP" -geometry 66x16 -e "$0" --pausa
        elif command -v gnome-terminal >/dev/null 2>&1; then
            exec gnome-terminal --title="VM IP" -- "$0" --pausa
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

# Checks the shebang and removes CRLF from generated scripts
for f in "$SCRIPT_DEST" "$SHOWIP_DEST"; do
    sed -i 's/\r$//' "$f"
    [[ "$(head -1 "$f")" == "#!/bin/bash" ]] || err "$f does not have the #!/bin/bash shebang"
done

# ---- Maintenance copy (without SQL credentials) -----------------------------
# Available later:  actualizador_de_IP --diagnostico | --actualizar | --desinstalar
say "Installing the program at $PROGRAM_DEST"
SELF=$(readlink -f "$0")
if [[ "$SELF" != "$(readlink -f "$PROGRAM_DEST" 2>/dev/null)" ]]; then
    mkdir -p "$(dirname "$PROGRAM_DEST")"
    cp "$SELF" "$PROGRAM_DEST" \
        && chmod 755 "$PROGRAM_DEST" || err "Could not install $PROGRAM_DEST"
fi

# ---- Notice when starting an SSH or console session ------------------------------
cat > "$PROFILE_DEST" <<EOF
# Displays the VM IP at login (interactive login shell)
case "\$-" in *i*) [ -x "$SHOWIP_DEST" ] && "$SHOWIP_DEST" ;; esac
EOF
chmod 644 "$PROFILE_DEST"

# ---- systemd service -------------------------------------------------------
say "Escribiendo $SERVICE_DEST"
cat > "$SERVICE_DEST" <<EOF
[Unit]
Description=Updates the IP for WordPress and Moodle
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

# ---- Network hooks: restart the service when the network changes -----------------
# (with RemainAfterExit=yes, use 'restart'; 'start' would do nothing)
TRIGGER="systemctl restart --no-block $SERVICE_NAME >/dev/null 2>&1 || true"
write_hook() { mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1" && chmod 755 "$1"; }

if [[ -d /etc/NetworkManager/dispatcher.d ]]; then
    write_hook "$HOOK_NM" "#!/bin/sh
case \"\$2\" in up|dhcp4-change) $TRIGGER ;; esac
exit 0"
    say "NetworkManager hook installed"
fi
if [[ -d /etc/network/if-up.d ]]; then
    write_hook "$HOOK_IFUPDOWN" "#!/bin/sh
[ \"\$IFACE\" = \"lo\" ] && exit 0
$TRIGGER
exit 0"
    say "ifupdown hook installed"
fi
if [[ -d /etc/networkd-dispatcher ]]; then
    write_hook "$HOOK_NETWORKD" "#!/bin/sh
$TRIGGER
exit 0"
    say "networkd-dispatcher hook installed"
fi

# ---- Window with the IP at graphical login (desktop environments only) ----
if compgen -G "/usr/share/xsessions/*.desktop" >/dev/null 2>&1 \
   || compgen -G "/usr/share/wayland-sessions/*.desktop" >/dev/null 2>&1; then
    say "Desktop environment detected: installing startup window"
    mkdir -p "$AUTOSTART_DIR"
    cat > "$AUTOSTART_DIR/mostrar-ip.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=VM IP
Comment=Displays the virtual machine IP address
Exec=$SHOWIP_DEST --ventana
Terminal=false
X-GNOME-Autostart-enabled=true
X-GNOME-Autostart-Delay=3
EOF
    chmod 644 "$AUTOSTART_DIR/mostrar-ip.desktop"
    if ! command -v xterm >/dev/null 2>&1 && ! command -v gnome-terminal >/dev/null 2>&1 \
       && ! command -v x-terminal-emulator >/dev/null 2>&1; then
        say "Warning: xterm or another terminal is missing for the startup window (optional: apt install xterm)."
    fi
else
    say "No desktop environment: the IP will be shown in the console and via SSH"
fi

# ---- Enable and run once ---------------------------------------------
systemctl daemon-reload || err "systemctl daemon-reload failed"
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || err "Could not enable $SERVICE_NAME"
"$SCRIPT_DEST" >/dev/null 2>&1 || err "The updater's first run failed. Check the credentials and log: journalctl -t update-ip-webapp"
# Diagnostics always run, but detailed output remains only in the private report.
(modo_diagnostico) >/dev/null 2>&1
DIAG_REPORT="/root/diagnostico_ip_webapp.txt"
[[ -s "$DIAG_REPORT" ]] || err "Installation finished, but the diagnostic report could not be generated."
if grep -Eq '^VERDICT: [1-9][0-9]* PROBLEM' "$DIAG_REPORT"; then
    FIRST_ISSUE=$(grep -m1 -E '^[0-9]+\)' "$DIAG_REPORT" | sed -E 's/^[0-9]+\) //')
    err "Diagnostics completed: problems were detected. First finding: ${FIRST_ISSUE:-see $DIAG_REPORT}. Report: $DIAG_REPORT"
fi
echo "[OK] Installation completed successfully. The updater is installed and enabled at boot. Restart the machine to complete setup. Diagnostic report: $DIAG_REPORT"
exit 0
