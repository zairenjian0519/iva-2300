#!/usr/bin/env bash

set -Eeuo pipefail

BUNDLE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
STATE_ROOT=/var/lib/rk3588-rk182x-iva-installer
CURRENT_STATE=$STATE_ROOT/current.env

log() { printf '[rk3588-rk182x-iva] %s\n' "$*"; }
warn() { printf '[rk3588-rk182x-iva] WARNING: %s\n' "$*" >&2; }
die() { printf '[rk3588-rk182x-iva] ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "run as root"
}

load_config() {
    local config=${1:-$BUNDLE_DIR/install.env}
    [ -r "$config" ] || die "cannot read config: $config"
    # shellcheck source=/dev/null
    set -a
    . "$config"
    set +a
    : "${DEVICE_IP:=auto}"
    : "${DB_NAME:?DB_NAME is required}"
    : "${DB_USER:?DB_USER is required}"
    : "${DB_PASSWORD:?DB_PASSWORD is required}"
    : "${MODEL_IMAGE:?MODEL_IMAGE is required}"
    : "${INSTALL_ROOT:?INSTALL_ROOT is required}"
    if [ "$DEVICE_IP" != auto ]; then
        [[ "$DEVICE_IP" =~ ^[0-9.]+$ ]] || die "invalid DEVICE_IP"
    fi
    [ "$INSTALL_ROOT" = /userdata/sps_test ] || die "unsupported INSTALL_ROOT"
    [ "${DEVICE_ALGORITHM_CAMERAS:-}" = 20 ] || die "DEVICE_ALGORITHM_CAMERAS must match the validated 20-camera policy"
    [[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "invalid DB_NAME"
    [[ "$DB_USER" =~ ^[A-Za-z0-9_]+$ ]] || die "invalid DB_USER"
}

mysql_admin() {
    if [ -r /etc/mysql/debian.cnf ]; then
        mysql --defaults-extra-file=/etc/mysql/debian.cnf "$@"
    else
        mysql --protocol=socket -uroot "$@"
    fi
}

mysqldump_admin() {
    if [ -r /etc/mysql/debian.cnf ]; then
        mysqldump --defaults-extra-file=/etc/mysql/debian.cnf "$@"
    else
        mysqldump --protocol=socket -uroot "$@"
    fi
}

service_active() {
    systemctl is-active --quiet "$1" 2>/dev/null
}

safe_service_value() {
    systemctl show "$1" -p "$2" --value 2>/dev/null || true
}

sha256_tree() {
    local root=$1
    if [ -d "$root" ]; then
        find "$root" -type f -print0 | sort -z | xargs -0 -r sha256sum
    fi
}

wait_for_http() {
    local url=$1 timeout=${2:-120} deadline
    deadline=$((SECONDS + timeout))
    until curl -fsS --max-time 3 "$url" >/dev/null 2>&1; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 2
    done
}
