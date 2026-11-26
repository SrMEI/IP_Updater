#!/bin/bash

SCRIPT_DEST="/usr/local/bin/update_ip_webapp.sh"
SERVICE_DEST="/etc/systemd/system/update-ip-webapp.service"
SERVICE_NAME="update-ip-webapp.service"
SHOWIP_DEST="/usr/local/bin/mostrar_ip.sh"
AUTOSTART_DIR="/etc/xdg/autostart"

IFACE="auto"
DB_HOST="localhost"
WP_DB_NAME="wordpress"
WP_TABLE_PREFIX="wp_"
WP_CONFIG="/var/www/wordpress/wp-config.php"
MOODLE_DB_NAME="moodle"
MOODLE_SUBDIR="moodle"
MOODLE_CONFIG="/var/www/html/moodle/config.php"
MOODLE_DATA="/var/moodledata"
DHCP_TIMEOUT=120
DB_TIMEOUT=120
BACKUP_DIR="/var/backups/update_ip_webapp"

err() { echo "[ERROR] instalar_update_ip_webapp: $1" >&2; exit 1; }

[[ $EUID -ne 0 ]] && err "Ejecuta el instalador como root: sudo bash $0"

[[ -r /vagrant/.env ]] || err "Falta /vagrant/.env; configura las credenciales del laboratorio."
set -a
. <(sed 's/\r$//' /vagrant/.env)
set +a
DB_USER="${LAB_SQL_USER:?Falta LAB_SQL_USER en .env}"
DB_PASS="${LAB_SQL_PASSWORD:?Falta LAB_SQL_PASSWORD en .env}"

mkdir -p "${BACKUP_DIR}" || err "No se pudo crear el directorio de backups ${BACKUP_DIR}"

cat > "${SCRIPT_DEST}" << INNERSCRIPT
#!/bin/bash
IFACE="${IFACE}"
DB_USER="${DB_USER}"
DB_PASS="${DB_PASS}"
DB_HOST="${DB_HOST}"
WP_DB_NAME="${WP_DB_NAME}"
WP_TABLE_PREFIX="${WP_TABLE_PREFIX}"
WP_CONFIG="${WP_CONFIG}"
MOODLE_DB_NAME="${MOODLE_DB_NAME}"
MOODLE_SUBDIR="${MOODLE_SUBDIR}"
MOODLE_CONFIG="${MOODLE_CONFIG}"
MOODLE_DATA="${MOODLE_DATA}"
DHCP_TIMEOUT="${DHCP_TIMEOUT}"
DB_TIMEOUT="${DB_TIMEOUT}"
BACKUP_DIR="${BACKUP_DIR}"
error() {
    echo "[ERROR] update_ip_webapp: \$1" >&2
    exit 1
}
sql_query() {
    mysql -u"\${DB_USER}" -p"\${DB_PASS}" -h"\${DB_HOST}" --batch --silent -e "\$1" 2>/dev/null
}
sql_query_db() {
    local db="\$1"
    local query="\$2"
    mysql -u"\${DB_USER}" -p"\${DB_PASS}" -h"\${DB_HOST}" --batch --silent "\${db}" -e "\${query}" 2>/dev/null
}
backup_file() {
    local file="\$1"
    if [[ -f "\${file}" ]]; then
        cp "\${file}" "\${BACKUP_DIR}/\$(basename \${file}).\$(date +%Y%m%d_%H%M%S).bak" 2>/dev/null
    fi
}
if [[ \$EUID -ne 0 ]]; then
    error "Este script debe ejecutarse como root"
fi
if ! command -v mysql &>/dev/null; then
    error "No se encontró el cliente 'mysql'. Instálalo con: apt install mysql-client"
fi
if [[ "\${IFACE}" == "auto" ]]; then
    IFACE=\$(ip -4 route show default 2>/dev/null | awk '{print \$5}' | head -1)
    if [[ -z "\${IFACE}" ]]; then
        error "No se pudo detectar la interfaz de red automáticamente."
    fi
fi
WAITED=0
NEW_IP=""
while [[ \${WAITED} -lt \${DHCP_TIMEOUT} ]]; do
    CANDIDATE=\$(ip -4 addr show "\${IFACE}" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
    if [[ -n "\${CANDIDATE}" ]] && [[ "\${CANDIDATE}" != 169.254.* ]] && [[ "\${CANDIDATE}" != 127.* ]]; then
        NEW_IP="\${CANDIDATE}"
        break
    fi
    sleep 1
    WAITED=\$((WAITED + 1))
done
if [[ -z "\${NEW_IP}" ]]; then
    error "No se obtuvo IP DHCP valida en '\${IFACE}' tras \${DHCP_TIMEOUT}s."
fi
WAITED=0
while [[ \${WAITED} -lt \${DB_TIMEOUT} ]]; do
    if sql_query "SELECT 1;" > /dev/null 2>&1; then
        break
    fi
    sleep 1
    WAITED=\$((WAITED + 1))
done
if ! sql_query "SELECT 1;" > /dev/null 2>&1; then
    error "MySQL/MariaDB no disponible tras \${DB_TIMEOUT}s."
fi
if sql_query "SHOW DATABASES LIKE '\${WP_DB_NAME}';" | grep -q "\${WP_DB_NAME}"; then
    OLD_WP_URL=\$(sql_query_db "\${WP_DB_NAME}" \
        "SELECT option_value FROM \${WP_TABLE_PREFIX}options WHERE option_name='siteurl' LIMIT 1;")
    if [[ -n "\${OLD_WP_URL}" ]]; then
        OLD_WP_HOST=\$(echo "\${OLD_WP_URL}" | sed 's|https\?://||' | cut -d'/' -f1)
        if [[ "\${OLD_WP_HOST}" != "\${NEW_IP}" ]]; then
            backup_file "\${WP_CONFIG}"
            sql_query_db "\${WP_DB_NAME}" \
                "UPDATE \${WP_TABLE_PREFIX}options
                 SET option_value = REPLACE(option_value, '\${OLD_WP_HOST}', '\${NEW_IP}')
                 WHERE option_name IN ('siteurl','home');" \
                || error "Fallo al actualizar wp_options (siteurl, home)."
            sql_query_db "\${WP_DB_NAME}" \
                "UPDATE \${WP_TABLE_PREFIX}users
                 SET user_url = REPLACE(user_url, '\${OLD_WP_HOST}', '\${NEW_IP}')
                 WHERE user_url LIKE '%\${OLD_WP_HOST}%';" \
                || error "Fallo al actualizar wp_users (user_url)."
            sql_query_db "\${WP_DB_NAME}" \
                "UPDATE \${WP_TABLE_PREFIX}posts
                 SET guid = REPLACE(guid, '\${OLD_WP_HOST}', '\${NEW_IP}')
                 WHERE guid LIKE '%\${OLD_WP_HOST}%';" \
                || error "Fallo al actualizar wp_posts (guid)."
            if [[ -f "\${WP_CONFIG}" ]]; then
                if grep -q "WP_HOME\|WP_SITEURL" "\${WP_CONFIG}"; then
                    sed -i "s|\${OLD_WP_HOST}|\${NEW_IP}|g" "\${WP_CONFIG}" \
                        || error "Fallo al actualizar wp-config.php."
                fi
            fi
        fi
    fi
    WP_CONTENT_IPS=\$(sql_query_db "\${WP_DB_NAME}" \
        "SELECT DISTINCT REGEXP_SUBSTR(post_content, '[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+')
         FROM \${WP_TABLE_PREFIX}posts
         WHERE post_content LIKE '%wp-content/uploads%'" \
        | grep -v '^\s*$' | grep -v '^NULL$' | grep -v "^\${NEW_IP}$" | sort -u)
    for OLD_CONTENT_IP in \${WP_CONTENT_IPS}; do
        [[ -z "\${OLD_CONTENT_IP}" ]] && continue
        [[ "\${OLD_CONTENT_IP}" == "NULL" ]] && continue
        [[ "\${OLD_CONTENT_IP}" == "\${NEW_IP}" ]] && continue
        sql_query_db "\${WP_DB_NAME}" \
            "UPDATE \${WP_TABLE_PREFIX}posts
             SET post_content = REPLACE(post_content, '\${OLD_CONTENT_IP}', '\${NEW_IP}')
             WHERE post_content LIKE '%\${OLD_CONTENT_IP}%';" 2>/dev/null
        sql_query_db "\${WP_DB_NAME}" \
            "UPDATE \${WP_TABLE_PREFIX}postmeta
             SET meta_value = REPLACE(CAST(meta_value AS CHAR), '\${OLD_CONTENT_IP}', '\${NEW_IP}')
             WHERE meta_value LIKE '%\${OLD_CONTENT_IP}%';" 2>/dev/null
        sql_query_db "\${WP_DB_NAME}" \
            "UPDATE \${WP_TABLE_PREFIX}posts
             SET guid = REPLACE(guid, '\${OLD_CONTENT_IP}', '\${NEW_IP}')
             WHERE guid LIKE '%\${OLD_CONTENT_IP}%';" 2>/dev/null
    done
fi
if sql_query "SHOW DATABASES LIKE '\${MOODLE_DB_NAME}';" | grep -q "\${MOODLE_DB_NAME}"; then
    OLD_MOODLE_URL=\$(sql_query_db "\${MOODLE_DB_NAME}" \
        "SELECT value FROM mdl_config WHERE name='wwwroot' LIMIT 1;")
    if [[ -z "\${OLD_MOODLE_URL}" ]] && [[ -f "\${MOODLE_CONFIG}" ]]; then
        OLD_MOODLE_URL=\$(grep -oP "(?<=wwwroot\s{0,10}=\s{0,10}')[^']+" "\${MOODLE_CONFIG}" | head -1)
    fi
    if [[ -n "\${OLD_MOODLE_URL}" ]]; then
        OLD_MOODLE_HOST=\$(echo "\${OLD_MOODLE_URL}" | sed 's|https\?://||' | cut -d'/' -f1)
        NEW_MOODLE_URL="http://\${NEW_IP}/\${MOODLE_SUBDIR}"
        if [[ "\${OLD_MOODLE_HOST}" != "\${NEW_IP}" ]]; then
            backup_file "\${MOODLE_CONFIG}"
            sql_query_db "\${MOODLE_DB_NAME}" \
                "UPDATE mdl_config SET value='\${NEW_MOODLE_URL}' WHERE name='wwwroot';" 2>/dev/null
            sql_query_db "\${MOODLE_DB_NAME}" \
                "UPDATE mdl_config_plugins
                 SET value = REPLACE(value, '\${OLD_MOODLE_HOST}', '\${NEW_IP}')
                 WHERE value LIKE '%\${OLD_MOODLE_HOST}%';" 2>/dev/null
            sql_query_db "\${MOODLE_DB_NAME}" \
                "UPDATE mdl_course
                 SET summary = REPLACE(summary, '\${OLD_MOODLE_HOST}', '\${NEW_IP}')
                 WHERE summary LIKE '%\${OLD_MOODLE_HOST}%';" 2>/dev/null
            if [[ -f "\${MOODLE_CONFIG}" ]]; then
                sed -i "s|\${OLD_MOODLE_HOST}|\${NEW_IP}|g" "\${MOODLE_CONFIG}" \
                    || error "Fallo al actualizar wwwroot en config.php de Moodle."
                sed -i "s|\(\\\$CFG->dbhost\s*=\s*\)'[^']*'|\1'localhost'|g" "\${MOODLE_CONFIG}" \
                    || error "Fallo al actualizar dbhost en config.php de Moodle."
            fi
            rm -rf "\${MOODLE_DATA}/cache/"* 2>/dev/null
            rm -rf "\${MOODLE_DATA}/localcache/"* 2>/dev/null
        fi
    fi
fi
exit 0
INNERSCRIPT

chmod +x "${SCRIPT_DEST}" || err "No se pudo dar permisos de ejecución a ${SCRIPT_DEST}"
chmod 700 "${SCRIPT_DEST}" || err "No se pudieron proteger las credenciales de ${SCRIPT_DEST}"
sed -i 's/\r//' "${SCRIPT_DEST}"
[[ "$(head -1 "${SCRIPT_DEST}")" == "#!/bin/bash" ]] \
    || err "El shebang no es correcto en ${SCRIPT_DEST}"

cat > "${SERVICE_DEST}" << EOF
[Unit]
Description=Actualiza IP de WordPress y Moodle en la BD al arranque
After=network-online.target mariadb.service mysql.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 15
ExecStart=${SCRIPT_DEST}
StandardError=journal
RemainAfterExit=yes
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload > /dev/null 2>&1 || err "Fallo al recargar systemd"
systemctl enable "${SERVICE_NAME}" > /dev/null 2>&1 || err "Fallo al habilitar el servicio"
systemctl start "${SERVICE_NAME}" > /dev/null 2>&1 \
    || err "El servicio falló al iniciarse. Revisa: journalctl -u ${SERVICE_NAME}"

cat > "${SHOWIP_DEST}" << SHOWSCRIPT
#!/bin/bash
IFACE="${IFACE}"
MOODLE_SUBDIR="${MOODLE_SUBDIR}"
SERVICE_NAME="${SERVICE_NAME}"
WAITED=0
while [[ \${WAITED} -lt 120 ]]; do
    STATUS=\$(systemctl is-active "\${SERVICE_NAME}" 2>/dev/null)
    if [[ "\${STATUS}" == "active" ]] || [[ "\${STATUS}" == "failed" ]]; then
        break
    fi
    sleep 1
    WAITED=\$((WAITED + 1))
done
if [[ "\${IFACE}" == "auto" ]]; then
    IFACE=\$(ip -4 route show default 2>/dev/null | awk '{print \$5}' | head -1)
fi
IP=\$(ip -4 addr show "\${IFACE}" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
echo ""
echo "  +-------------------------------------+"
echo "  |        Direccion IP de la VM        |"
echo "  |                                     |"
printf "  |   %-35s |\n" "Interfaz : \${IFACE}"
printf "  |   %-35s |\n" "IP       : \${IP:-No disponible}"
echo "  |                                     |"
printf "  |   %-35s |\n" "WordPress: http://\${IP:-?}/"
printf "  |   %-35s |\n" "Moodle   : http://\${IP:-?}/\${MOODLE_SUBDIR}/"
echo "  |                                     |"
echo "  +-------------------------------------+"
echo ""
read -rp "  Pulsa Enter para cerrar..."
SHOWSCRIPT

chmod +x "${SHOWIP_DEST}" || err "No se pudo dar permisos de ejecución a ${SHOWIP_DEST}"
sed -i 's/\r//' "${SHOWIP_DEST}"

if ! command -v xterm &>/dev/null; then
    apt-get install -y xterm > /dev/null 2>&1 \
        || err "No se pudo instalar xterm. Instálalo manualmente: apt install xterm"
fi

mkdir -p "${AUTOSTART_DIR}"
cat > "${AUTOSTART_DIR}/mostrar-ip.desktop" << DESKTOP
[Desktop Entry]
Type=Application
Name=Mostrar IP
Exec=bash -c 'xterm -fa "Monospace" -fs 12 -title "IP de la VM" -e /usr/local/bin/mostrar_ip.sh'
Terminal=false
X-GNOME-Autostart-enabled=true
DESKTOP

exit 0
