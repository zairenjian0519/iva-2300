#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
. "$ROOT/lib/common.sh"

config=$ROOT/install.env
if [ "${1:-}" = --config ] && [ "$#" -eq 2 ]; then
    config=$2
elif [ "$#" -ne 0 ]; then
    die "usage: $0 [--config FILE]"
fi
require_root
load_config "$config"
"$ROOT/preflight.sh" --config "$config"
DEVICE_IP=$(python3 "$ROOT/scripts/detect_device_ip.py" "$DEVICE_IP")

APP=$INSTALL_ROOT/iva-kyscene
PYTHON_BASE=$INSTALL_ROOT/iva_python
PYTHON_APP=$PYTHON_BASE/duchun_rk3588_python
VENV=$PYTHON_BASE/python_mpp/.venv
RK182X_APP=$PYTHON_BASE/duchun_rk182x_python
RK182X_VENV=$PYTHON_BASE/rknn3_env
IVA=$INSTALL_ROOT/iva
RK182X_RUNTIME=$IVA/rk182x-runtime
RK182X_MODELS=$IVA/weights/rknn3
MODEL_IMAGE_TAR=$ROOT/model-container/ai_model_service-rk3588-rknn-20261028-153141-arm64.tar
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR=/userdata/rk3588-rk182x-iva-installer/backups/$STAMP
STATE_FILE=$BACKUP_DIR/install-state.env
mkdir -p "$BACKUP_DIR" "$STATE_ROOT"
chmod 0700 "$BACKUP_DIR" "$STATE_ROOT"

save_paths=(
    etc/nginx/sites-enabled/default
    etc/nginx/sites-enabled/iva-kyscene
    etc/nginx/sites-available/iva-kyscene
    etc/nginx/conf.d/duchen-alarm-img.conf
    etc/sudoers.d/kyscene-ai-systemctl
    etc/udev/rules.d/75-rknn3-coprocessor.rules
    home/super/web
    home/super/AI_Service
)
existing=()
for path in "${save_paths[@]}"; do
    if [ -e "/$path" ] || [ -L "/$path" ]; then existing+=("$path"); fi
done
if [ "${#existing[@]}" -gt 0 ]; then
    tar -C / -cpf "$BACKUP_DIR/system.tar" "${existing[@]}"
fi
for unit in mysql mosquitto containerd redis-server nginx; do
    printf '%s\t%s\t%s\n' "$unit" \
        "$(systemctl is-active "$unit" 2>/dev/null || true)" \
        "$(systemctl is-enabled "$unit" 2>/dev/null || true)" \
        >> "$BACKUP_DIR/shared-services.tsv"
done

cat > "$STATE_FILE" <<EOF
BACKUP_DIR=$BACKUP_DIR
INSTALL_ROOT=$INSTALL_ROOT
DB_NAME=$DB_NAME
DB_USER=$DB_USER
MODEL_IMAGE=$MODEL_IMAGE
DEVICE_IP=$DEVICE_IP
DB_CREATED=0
DB_USER_CREATED=0
MODEL_IMAGE_PREEXISTED=0
MODEL_IMAGE_IMPORTED=0
CONTAINER_CREATED=0
MODEL_NAMESPACE_OWNED=0
USER_CREATED=0
MYSQL_VERSION_BEFORE=$(dpkg-query -W -f='${Version}' mysql-server 2>/dev/null || true)
MOSQUITTO_VERSION_BEFORE=$(dpkg-query -W -f='${Version}' mosquitto 2>/dev/null || true)
INSTALL_COMPLETE=0
EOF
ln -s "$STATE_FILE" "$CURRENT_STATE"
rollback_on_error() {
    rc=$?
    trap - EXIT
    [ "$rc" -ne 0 ] || return 0
    warn "installation failed; restoring new application resources"
    "$ROOT/rollback.sh" --internal "$STATE_FILE" || warn "automatic rollback needs inspection"
    exit "$rc"
}
trap rollback_on_error EXIT

log "installing bundled ARM64 packages"
apt_source=$(mktemp)
printf 'deb [trusted=yes] file:%s/dependencies/apt-repository ./\n' "$ROOT" > "$apt_source"
install -d -m 0700 "$BACKUP_DIR/apt-archives" "$BACKUP_DIR/apt-archives/partial"
apt_opts=(-o "Dir::Etc::sourcelist=$apt_source" -o 'Dir::Etc::sourceparts=-' \
    -o 'APT::Get::List-Cleanup=0' -o 'APT::Sandbox::User=root' \
    -o "Dir::Cache::archives=$BACKUP_DIR/apt-archives" \
    -o "Dir::Cache::pkgcache=$BACKUP_DIR/pkgcache.bin" \
    -o "Dir::Cache::srcpkgcache=$BACKUP_DIR/srcpkgcache.bin")
apt-get "${apt_opts[@]}" update
mapfile -t packages < "$ROOT/dependencies/apt-packages.txt"
mysql_existing=$(dpkg-query -W -f='${Version}' mysql-server 2>/dev/null || true)
mosquitto_existing=$(dpkg-query -W -f='${Version}' mosquitto 2>/dev/null || true)
selected=()
for package in "${packages[@]}"; do
    case "$package" in
        mysql-server=*) [ -n "$mysql_existing" ] && continue ;;
        mosquitto=*) [ -n "$mosquitto_existing" ] && continue ;;
    esac
    selected+=("$package")
done
packages=("${selected[@]}")
apt-get "${apt_opts[@]}" -s --no-install-recommends install "${packages[@]}" \
    > "$BACKUP_DIR/apt-plan.txt"
if [ -n "$mysql_existing" ] && grep -Eq '^Inst (mysql-server|mysql-server-8\.0|mysql-client-8\.0) ' "$BACKUP_DIR/apt-plan.txt"; then
    die "APT would upgrade an existing MySQL installation"
fi
if [ -n "$mosquitto_existing" ] && grep -Eq '^Inst (mosquitto|mosquitto-clients|mosquitto-dev) ' "$BACKUP_DIR/apt-plan.txt"; then
    die "APT would upgrade an existing Mosquitto installation"
fi
DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y --no-install-recommends "${packages[@]}"
rm -f -- "$apt_source"
for unit in mysql mosquitto containerd redis-server; do systemctl start "$unit"; done
for kind in images containers content; do
    [ -z "$(ctr -n ai-model "$kind" list -q)" ] || die "ai-model namespace contains $kind"
done
[ -z "$(ctr -n ai-model snapshots list | awk 'NR > 1 { print $1 }')" ] || die "ai-model namespace contains snapshots"
[ -z "$(ctr -n ai-model leases list | awk 'NR > 1 { print $1 }')" ] || die "ai-model namespace contains leases"
sed -i 's/^MODEL_NAMESPACE_OWNED=.*/MODEL_NAMESPACE_OWNED=1/' "$STATE_FILE"
mysql_admin -N -e 'SELECT VERSION()' >/dev/null
if ! id forlinx >/dev/null 2>&1; then
    useradd --system --groups video --home-dir /home/forlinx \
        --create-home --shell /usr/sbin/nologin forlinx
    sed -i 's/^USER_CREATED=.*/USER_CREATED=1/' "$STATE_FILE"
fi

log "installing application and model runtime"
install -d -m 0755 "$APP" "$PYTHON_APP" "$RK182X_APP" "$PYTHON_BASE/python_mpp" \
    "$IVA" "$IVA/weights/rknn" "$RK182X_MODELS" \
    "$RK182X_RUNTIME/bin" "$RK182X_RUNTIME/lib"
cp -a "$ROOT/payload/kyscene/." "$APP/"
cp -a "$ROOT/payload/rk3588-python/." "$PYTHON_APP/"
cp -a "$ROOT/payload/rk182x-python/." "$RK182X_APP/"
install -m 0644 "$ROOT/payload/shared/camera_deployment.py" "$PYTHON_BASE/camera_deployment.py"
cp -a "$ROOT/payload/iva/." "$IVA/"
cp -a "$ROOT/payload/rk182x-models/." "$RK182X_MODELS/"
install -m 0755 "$ROOT/dependencies/rk182x-runtime/rknn3_transfer_proxy" \
    "$RK182X_RUNTIME/bin/rknn3_transfer_proxy"
install -m 0644 "$ROOT/dependencies/rk182x-runtime/librknn3_api.so" \
    "$RK182X_RUNTIME/lib/librknn3_api.so"
install -d -m 0755 "$APP/data/alarm_picture/download/show_image" \
    "$APP/data/alarm_picture/download/image" "$APP/data/alarm_picture/download/ori_image" \
    "$APP/data/logs" "$APP/data/tmp" "$APP/data/uploads" \
    "$APP/data/face" "$APP/data/face_features" "$APP/data/ai" \
    "$APP/data/model" "$APP/data/update" \
    "$IVA/model-container/state" "$IVA/model-container/container-rootfs"
ln -s "$APP/data/alarm_picture" "$IVA/alarm_picture"
chown -R forlinx:forlinx "$APP"
install -d -m 0755 /home/super
ln -sfn "$APP/legacy-web" /home/super/web
ln -sfn "$IVA" /home/super/AI_Service

python3 -m venv --system-site-packages "$VENV"
"$VENV/bin/python" -m pip install --no-index --no-deps \
    --find-links "$ROOT/dependencies/python-wheelhouse" -r "$ROOT/requirements-private.txt"
"$VENV/bin/python" -m pip install --no-index --no-deps \
    "$ROOT/dependencies/python-wheelhouse/rknn_toolkit_lite2-1.6.0-cp310-cp310-linux_aarch64.whl"
python3 -m venv --system-site-packages "$RK182X_VENV"
"$RK182X_VENV/bin/python" -m pip install --no-index --no-deps \
    --find-links "$ROOT/dependencies/rknn3-wheelhouse" -r "$ROOT/requirements-rknn3.txt"
"$RK182X_VENV/bin/python" -m pip install --no-index --no-deps \
    "$ROOT/dependencies/rknn3-wheelhouse/rknn3_toolkit_lite-1.0.0-cp310-cp310-linux_aarch64.whl"
"$RK182X_VENV/bin/python" -m pip install --no-index --no-deps \
    --find-links "$ROOT/dependencies/python-wheelhouse" -r "$ROOT/requirements-private.txt"
"$RK182X_VENV/bin/python" "$ROOT/scripts/patch_rknn3_library.py" \
    "$RK182X_RUNTIME/lib/librknn3_api.so"
install -d -m 0755 "$PYTHON_BASE/python_mpp/vendor"
cp -a "$ROOT/dependencies/rknn/." "$PYTHON_BASE/python_mpp/vendor/"
ldd "$PYTHON_APP/rk_mpp_pipeline.cpython-310-aarch64-linux-gnu.so" |
    grep -q 'not found' && die "MPP extension has unresolved libraries"
ldd "$RK182X_APP/rk_mpp_pipeline.cpython-310-aarch64-linux-gnu.so" |
    grep -q 'not found' && die "RK182X MPP extension has unresolved libraries"
LD_LIBRARY_PATH="$RK182X_RUNTIME/lib:$IVA/lib:$IVA/lib/gstreamer-1.0" \
    PYTHONPATH="$PYTHON_BASE:$RK182X_APP:$RK182X_APP/python" \
    "$RK182X_VENV/bin/python" - <<'PY'
import app.active_engine, app.inference, cv2, numpy, rk_mpp_pipeline
from rknn3lite.api import RKNN3Lite
PY
LD_LIBRARY_PATH="$IVA/lib:$IVA/lib/gstreamer-1.0" \
    PYTHONPATH="$PYTHON_BASE:$PYTHON_APP:$PYTHON_APP/python" \
    "$VENV/bin/python" - <<'PY'
import app.active_engine, rk_mpp_pipeline
PY

log "creating clean MySQL database"
DB_PASSWORD=$(openssl rand -hex 24)
ADMIN_PASSWORD=${IVA_ADMIN_PASSWORD:-123456}
ADMIN_SALT=$(openssl rand -hex 4)
ADMIN_HASH=$(printf 'admin\n%s\n%s\n' "$ADMIN_PASSWORD" "$ADMIN_SALT" |
    java -cp "$ROOT/bootstrap" PasswordHash)
install -D -m 0600 /dev/null "$STATE_ROOT/secrets.env"
printf 'DB_PASSWORD=%s\nADMIN_PASSWORD=%s\n' "$DB_PASSWORD" "$ADMIN_PASSWORD" \
    > "$STATE_ROOT/secrets.env"
mysql_admin -e "CREATE DATABASE \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
sed -i 's/^DB_CREATED=.*/DB_CREATED=1/' "$STATE_FILE"
mysql_admin -e "CREATE USER '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASSWORD'"
sed -i 's/^DB_USER_CREATED=.*/DB_USER_CREATED=1/' "$STATE_FILE"
mysql_admin -e "GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1'; FLUSH PRIVILEGES"
mysql_admin "$DB_NAME" < "$ROOT/database/schema.sql"
mysql_admin "$DB_NAME" < "$ROOT/database/seed.sql"
mysql_admin "$DB_NAME" < "$ROOT/database/camera_factory_reference.sql"
mysql_admin "$DB_NAME" <<SQL
SET @admin_id = REPLACE(UUID(), '-', '');
INSERT INTO sys_user (id, username, realname, password, salt, status, del_flag, create_time)
VALUES (@admin_id, 'admin', 'Administrator', '$ADMIN_HASH', '$ADMIN_SALT', 1, 0, NOW());
INSERT INTO sys_user_role (id, user_id, role_id)
VALUES (REPLACE(UUID(), '-', ''), @admin_id, 'f6817f48af4fb3af11b9e8bf182f618b');
INSERT INTO device_management
    (id, device_name, category, status, device_ip, network_ip, camera_num,
     algorithm_num, algorithm_camera_num, device_code, license_status, create_time)
VALUES
    (REPLACE(UUID(), '-', ''), 'RK3588-$DEVICE_IP', 'KYAIBox-8', '1',
     '127.0.0.1', '$DEVICE_IP', 999, 9999, $DEVICE_ALGORITHM_CAMERAS,
     '0000000000000', '1', NOW());
SQL

log "rendering target-specific configuration"
grep -F 'window.location.hostname' "$APP/web/_app.config.js" >/dev/null ||
    die "frontend does not use the browser hostname"
MEDIA_SECRET=$(openssl rand -hex 24)
sed -i -E "s/^secret=.*/secret=$MEDIA_SECRET/" "$APP/zlmediakit/config.ini"
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
    -subj "/CN=$DEVICE_IP" \
    -keyout "$BACKUP_DIR/media.key" -out "$BACKUP_DIR/media.crt" >/dev/null 2>&1
cat "$BACKUP_DIR/media.key" "$BACKUP_DIR/media.crt" > "$APP/zlmediakit/default.pem"
chmod 0600 "$APP/zlmediakit/default.pem"
chown forlinx:forlinx "$APP/zlmediakit/default.pem"
cat > "$APP/config/platform.env" <<EOF
KYSCENE_DB_URL=jdbc:mysql://127.0.0.1:3306/$DB_NAME?characterEncoding=UTF-8&useUnicode=true&useSSL=false&allowPublicKeyRetrieval=true&serverTimezone=Asia/Shanghai
KYSCENE_DB_USER=$DB_USER
KYSCENE_DB_PASSWORD=$DB_PASSWORD
KYSCENE_REDIS_HOST=127.0.0.1
KYSCENE_REDIS_PORT=6379
KYSCENE_REDIS_DATABASE=1
KYSCENE_REDIS_PASSWORD=
KYSCENE_MQTT_HOST=127.0.0.1
KYSCENE_MQTT_PORT=1883
KYSCENE_MQTT_USERNAME=
KYSCENE_MQTT_PASSWORD=
KYSCENE_UPLOAD_PATH=$APP/data/uploads
KYSCENE_LOG_HOME=$APP/data/logs
LOG_HOME=$APP/data/logs
SPRING_QUARTZ_PROPERTIES_ORG_QUARTZ_JOBSTORE_TABLEPREFIX=qrtz_
KYSCENE_MEDIA_SERVER_HOST=127.0.0.1
KYSCENE_MEDIA_SERVER_PORT=8080
KYSCENE_MEDIA_SERVER_SECRET=$MEDIA_SECRET
EOF
chmod 0600 "$APP/config/platform.env"
chown forlinx:forlinx "$APP/config/platform.env"
cat > /etc/duchun-rk3588-python.env <<EOF
DUCHUN_REDIS_HOST=127.0.0.1
DUCHUN_REDIS_PORT=6379
DUCHUN_REDIS_DB=1
DUCHUN_RESULT_ENDPOINT=http://127.0.0.1:8899/analyresult
DUCHUN_HTTP_TIMEOUT=5
DUCHUN_ALARM_ROOT=$APP/data/alarm_picture/download
DUCHEN_ALARM_IMAGE_URL_PREFIX=/
DUCHUN_CAMERA_IMAGE_ROOT=$APP/data/alarm_picture/download/show_image
DUCHUN_CAMERA_REFRESH_SECONDS=300
DUCHUN_MQTT_HOST=127.0.0.1
DUCHUN_MQTT_PORT=1883
DUCHUN_PREVIEW_TOPIC=web_picrefresh
DUCHUN_LEGACY_FRONTEND_API_ENABLED=1
DUCHUN_KYSCENE_BASE_URL=http://127.0.0.1:8088/kyscene
DUCHUN_ZLM_CONFIG=$APP/zlmediakit/config.ini
DUCHUN_INFERENCE_RUNTIME_CONFIG=$PYTHON_APP/config/inference_runtime.json
DUCHUN_INFERENCE_METRICS_PATH=$PYTHON_APP/runtime/logs/inference_metrics.jsonl
TZ=Asia/Shanghai
RKNNRT_REDIRECT=$PYTHON_BASE/python_mpp/vendor/lib/librknnrt.so
LD_PRELOAD=$PYTHON_BASE/python_mpp/vendor/lib/librknnrt_redirect.so
EOF
chmod 0600 /etc/duchun-rk3588-python.env
cat > /etc/duchun-rk182x-python.env <<EOF
DUCHUN_REDIS_HOST=127.0.0.1
DUCHUN_REDIS_PORT=6379
DUCHUN_REDIS_DB=1
DUCHUN_RESULT_ENDPOINT=http://127.0.0.1:8899/analyresult
DUCHUN_HTTP_TIMEOUT=5
DUCHUN_ALARM_ROOT=$APP/data/alarm_picture/download
DUCHEN_ALARM_IMAGE_URL_PREFIX=/
DUCHUN_CAMERA_IMAGE_ROOT=$APP/data/alarm_picture/download/show_image
DUCHUN_CAMERA_REFRESH_SECONDS=300
DUCHUN_MQTT_HOST=127.0.0.1
DUCHUN_MQTT_PORT=1883
DUCHUN_PREVIEW_TOPIC=web_picrefresh
DUCHUN_RK182X_MODEL_ROOT=$RK182X_MODELS
DUCHUN_INFERENCE_RUNTIME_CONFIG=$RK182X_APP/config/inference_runtime.json
DUCHUN_INFERENCE_METRICS_PATH=$RK182X_APP/runtime/logs/inference_metrics.jsonl
TZ=Asia/Shanghai
EOF
chmod 0600 /etc/duchun-rk182x-python.env
install -d -o forlinx -g forlinx -m 0755 "$IVA/config"
LD_LIBRARY_PATH="$RK182X_RUNTIME/lib" PATH="$RK182X_RUNTIME/bin:$PATH" \
    "$RK182X_VENV/bin/python" "$ROOT/scripts/rk182x_cards.py" \
    --proxy "$RK182X_RUNTIME/bin/rknn3_transfer_proxy" \
    --model-manifest "$RK182X_APP/models/initial_models.rk182x.json" \
    --output "$IVA/config/camera_deployment.json" \
    --report "$BACKUP_DIR/rk182x-cards.json"
chown forlinx:forlinx "$IVA/config/camera_deployment.json"

log "installing systemd, Nginx and model image"
install -D -m 0755 "$ROOT/scripts/iva-wait-ready" /usr/local/sbin/iva-wait-ready
install -D -m 0755 "$ROOT/model-container/scripts/ai-model-monitor" /usr/local/sbin/ai-model-monitor
install -D -m 0755 "$ROOT/model-container/scripts/ai-model-container" /usr/local/sbin/ai-model-container
install -D -m 0644 "$ROOT/model-container/config/ai-model-monitor.conf" /etc/ai-model-monitor.conf
install -D -m 0755 "$ROOT/dependencies/rk182x-runtime/ai-engine-rk182x-on-failure" \
    /usr/local/sbin/ai-engine-rk182x-on-failure
install -D -m 0644 "$ROOT/dependencies/rk182x-runtime/75-rknn3-coprocessor.rules" \
    /etc/udev/rules.d/75-rknn3-coprocessor.rules
udevadm control --reload-rules
for unit in kyscene kyscene-zlmediakit ai_server ai_engine ai_engine_rk182x_python ai-model-service ai-model-monitor ai-engine-config-restart; do
    install -D -m 0644 "$ROOT/systemd/$unit.service" "/etc/systemd/system/$unit.service"
done
install -D -m 0644 "$ROOT/systemd/ai-engine-config-restart.timer" \
    /etc/systemd/system/ai-engine-config-restart.timer
install -D -m 0644 "$ROOT/systemd/iva-kyscene.nginx" /etc/nginx/sites-available/iva-kyscene
install -D -m 0644 "$ROOT/systemd/duchen-alarm-img.conf" /etc/nginx/conf.d/duchen-alarm-img.conf
ln -sfn /etc/nginx/sites-available/iva-kyscene /etc/nginx/sites-enabled/iva-kyscene
rm -f /etc/nginx/sites-enabled/default
install -D -m 0440 "$ROOT/systemd/kyscene-ai-systemctl.sudoers" /etc/sudoers.d/kyscene-ai-systemctl
visudo -cf /etc/sudoers.d/kyscene-ai-systemctl >/dev/null
nginx -t
if ctr -n ai-model images list -q | grep -Fx "$MODEL_IMAGE" >/dev/null; then
    die "model image tag already exists in containerd"
fi
if ctr -n ai-model containers info ai_model_service >/dev/null 2>&1; then
    die "ai_model_service container already exists"
fi
ctr -n ai-model images import "$MODEL_IMAGE_TAR" >/dev/null
sed -i 's/^MODEL_IMAGE_IMPORTED=.*/MODEL_IMAGE_IMPORTED=1/' "$STATE_FILE"
ctr -n ai-model containers create --snapshotter overlayfs --read-only --user 65532:65532 \
    --memory-limit 16777216 --label com.sps.platform=rk3588 \
    "$MODEL_IMAGE" ai_model_service
sed -i 's/^CONTAINER_CREATED=.*/CONTAINER_CREATED=1/' "$STATE_FILE"

systemctl daemon-reload
systemctl reset-failed ai-model-monitor.service ai_server.service ai_engine.service \
    ai_engine_rk182x_python.service >/dev/null 2>&1 || true
systemctl enable mysql mosquitto containerd redis-server nginx kyscene-zlmediakit \
    kyscene ai-model-service ai-model-monitor ai_server ai_engine >/dev/null
systemctl start kyscene-zlmediakit.service
systemctl start ai-model-service.service
systemctl start kyscene.service
"$ROOT/scripts/iva-wait-ready" server "${WAIT_READY_SECONDS:-180}"
log "waiting for Kyscene startup tasks to complete"
kyscene_pid=$(systemctl show kyscene.service -p MainPID --value)
[ "${kyscene_pid:-0}" -gt 0 ]
kyscene_deadline=$((SECONDS + ${WAIT_READY_SECONDS:-180}))
until journalctl -b _PID="$kyscene_pid" -o cat --no-pager 2>/dev/null |
    grep -F 'Application kyscene is running!' >/dev/null; do
    systemctl is-active --quiet kyscene.service
    [ "$SECONDS" -lt "$kyscene_deadline" ]
    sleep 2
done
systemctl start ai-model-monitor.service
"$ROOT/scripts/iva-wait-ready" model "${WAIT_READY_SECONDS:-180}"
systemctl start ai_server.service
systemctl start ai_engine.service
systemctl restart nginx
log "waiting for RK3588 API HTTP readiness"
wait_for_http http://127.0.0.1:8899/healthcheck "${WAIT_READY_SECONDS:-180}"
"$ROOT/verify.sh" --state "$STATE_FILE"
sed -i 's/^INSTALL_COMPLETE=.*/INSTALL_COMPLETE=1/' "$STATE_FILE"
trap - EXIT
log "installation complete; administrator password is stored in $STATE_ROOT/secrets.env"
