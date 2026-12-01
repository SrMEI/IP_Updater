#!/bin/bash

load_lab_env() {
    local env_file
    env_file="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/.env"
    if [[ ! -r "$env_file" ]]; then
        echo "Missing .env. Copy .env.example to .env and set test credentials." >&2
        return 1
    fi
    set -a
    . <(sed 's/\r$//' "$env_file")
    set +a
    : "${LAB_SQL_USER:?Set LAB_SQL_USER in .env}"
    : "${LAB_SQL_PASSWORD:?Set LAB_SQL_PASSWORD in .env}"
    : "${LAB_APP_USER:?Set LAB_APP_USER in .env}"
    : "${LAB_APP_PASSWORD:?Set LAB_APP_PASSWORD in .env}"
}

mysql_defaults_quote() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\n'/\\n}
    value=${value//$'\r'/\\r}
    printf '"%s"' "$value"
}

lab_mariadb_with_password() {
    local password="$1" cnf rc
    shift
    cnf=$(mktemp "${TMPDIR:-/tmp}/lab-mariadb.XXXXXX") || return 1
    {
        printf '[client]\n'
        printf 'host=localhost\n'
        printf 'user=%s\n' "$LAB_SQL_USER"
        printf 'password=%s\n' "$(mysql_defaults_quote "$password")"
    } > "$cnf" || { rm -f "$cnf"; return 1; }
    chmod 600 "$cnf"
    mariadb --defaults-extra-file="$cnf" "$@"
    rc=$?
    rm -f "$cnf"
    return "$rc"
}

lab_mariadb() {
    lab_mariadb_with_password "$LAB_SQL_PASSWORD" "$@"
}
