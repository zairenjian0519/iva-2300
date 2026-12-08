#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
. "$ROOT/lib/common.sh"

state=$CURRENT_STATE
if [ "${1:-}" = --internal ] && [ "$#" -eq 2 ]; then
    state=$2
elif [ "$#" -ne 0 ]; then
    die "usage: $0"
fi
require_root
[ -r "$state" ] || die "missing rollback state"
. "$state"
[ "$INSTALL_ROOT" = /userdata/sps_test ] || die "unsafe rollback target"
[[ "$DB_NAME" =~ ^[A-Za-z0-9_]+$ ]] || die "invalid database name in rollback state"
[[ "$DB_USER" =~ ^[A-Za-z0-9_]+$ ]] || die "invalid database user in rollback state"

for unit in ai-engine-config-restart.timer ai_engine_rk182x_python ai_engine ai_server ai-model-monitor ai-model-service kyscene kyscene-zlmediakit; do
    systemctl stop "$unit" >/dev/null 2>&1 || true
    systemctl disable "$unit" >/dev/null 2>&1 || true
done
monitor_pid=$(systemctl show ai-model-monitor.service -p MainPID --value 2>/dev/null || true)
if [[ "$monitor_pid" =~ ^[1-9][0-9]*$ ]]; then
    warn "model monitor did not stop; killing it before removing its unit"
    systemctl kill --signal=SIGKILL ai-model-monitor.service >/dev/null 2>&1 || true
    systemctl stop ai-model-monitor.service >/dev/null 2>&1 || true
fi
systemctl reset-failed ai-model-monitor.service ai_server.service ai_engine.service \
    ai_engine_rk182x_python.service >/dev/null 2>&1 || true
for mount in "$INSTALL_ROOT/iva/weights/rknn" "$INSTALL_ROOT/iva/model-container/container-rootfs"; do
    if mountpoint -q "$mount"; then umount "$mount"; fi
done
if command -v ctr >/dev/null && systemctl is-active --quiet containerd; then
    if [ "${CONTAINER_CREATED:-0}" = 1 ]; then
        ctr -n ai-model tasks delete --force ai_model_service >/dev/null 2>&1 || true
        ctr -n ai-model containers delete ai_model_service >/dev/null 2>&1 || true
    fi
    if [ "${MODEL_IMAGE_IMPORTED:-0}" = 1 ] && [ "${MODEL_IMAGE_PREEXISTED:-0}" = 0 ]; then
        ctr -n ai-model images remove "$MODEL_IMAGE" >/dev/null 2>&1 || true
    fi
    if [ "${MODEL_NAMESPACE_OWNED:-0}" = 1 ]; then
        for attempt in $(seq 1 10); do
            mapfile -t snapshots < <(ctr -n ai-model snapshots list | awk 'NR > 1 { print $1 }')
            [ "${#snapshots[@]}" -gt 0 ] || break
            for snapshot in "${snapshots[@]}"; do
                ctr -n ai-model snapshots remove "$snapshot" >/dev/null 2>&1 || true
            done
        done
        mapfile -t blobs < <(ctr -n ai-model content list -q)
        if [ "${#blobs[@]}" -gt 0 ]; then
            ctr -n ai-model content remove "${blobs[@]}" >/dev/null 2>&1 || true
        fi
        [ -z "$(ctr -n ai-model snapshots list | awk 'NR > 1 { print $1 }')" ] ||
            warn "ai-model snapshots remain after rollback"
        [ -z "$(ctr -n ai-model content list -q)" ] ||
            warn "ai-model content remains after rollback"
    fi
fi

for path in "$INSTALL_ROOT/iva-kyscene" "$INSTALL_ROOT/iva_python" "$INSTALL_ROOT/iva"; do
    if [ -e "$path" ]; then rm -rf --one-file-system -- "$path"; fi
done
if command -v mysql >/dev/null && systemctl is-active --quiet mysql; then
    if [ "${DB_CREATED:-0}" = 1 ]; then
        mysql_admin -e "DROP DATABASE IF EXISTS \`$DB_NAME\`"
    fi
    if [ "${DB_USER_CREATED:-0}" = 1 ]; then
        mysql_admin -e "DROP USER IF EXISTS '$DB_USER'@'127.0.0.1'"
    fi
fi

for path in \
    /etc/duchun-rk3588-python.env /etc/duchun-rk182x-python.env /etc/ai-model-monitor.conf \
    /etc/udev/rules.d/75-rknn3-coprocessor.rules \
    /etc/systemd/system/ai_engine.service /etc/systemd/system/ai_server.service \
    /etc/systemd/system/ai_engine_rk182x_python.service \
    /etc/systemd/system/ai-engine-config-restart.service \
    /etc/systemd/system/ai-engine-config-restart.timer \
    /etc/systemd/system/ai-model-service.service /etc/systemd/system/ai-model-monitor.service \
    /etc/systemd/system/kyscene.service /etc/systemd/system/kyscene-zlmediakit.service \
    /etc/nginx/sites-available/iva-kyscene /etc/nginx/sites-enabled/iva-kyscene \
    /etc/nginx/conf.d/duchen-alarm-img.conf /etc/sudoers.d/kyscene-ai-systemctl \
    /usr/local/sbin/iva-wait-ready /usr/local/sbin/ai-model-monitor \
    /usr/local/sbin/ai-model-container /usr/local/sbin/ai-engine-rk182x-on-failure \
    /home/super/web /home/super/AI_Service; do
    rm -f -- "$path"
done
if [ -s "$BACKUP_DIR/system.tar" ]; then tar -C / -xpf "$BACKUP_DIR/system.tar"; fi
udevadm control --reload-rules
if [ "${USER_CREATED:-0}" = 1 ]; then userdel forlinx >/dev/null 2>&1 || true; fi
rm -f -- "$STATE_ROOT/secrets.env" "$CURRENT_STATE"
systemctl daemon-reload

while IFS=$'\t' read -r unit active enabled; do
    if [ "$enabled" = enabled ]; then
        systemctl enable "$unit" >/dev/null 2>&1 || true
    else
        systemctl disable "$unit" >/dev/null 2>&1 || true
    fi
    if [ "$active" = active ]; then
        systemctl start "$unit" >/dev/null 2>&1 || true
    else
        systemctl stop "$unit" >/dev/null 2>&1 || true
    fi
done < "$BACKUP_DIR/shared-services.tsv"
log "rollback completed; backup remains at $BACKUP_DIR"
