#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
. "$ROOT/lib/common.sh"

state=$CURRENT_STATE
if [ "${1:-}" = --state ] && [ "$#" -eq 2 ]; then
    state=$2
elif [ "$#" -ne 0 ]; then
    die "usage: $0 [--state FILE]"
fi
require_root
[ -r "$state" ] || die "missing installation state"
. "$state"

report=$BACKUP_DIR/verify-report.txt
{
    printf 'device_ip=%s\n' "$DEVICE_IP"
    printf 'database=%s\n' "$DB_NAME"
    printf 'model_image=%s\n' "$MODEL_IMAGE"
    printf 'kernel=%s\n' "$(uname -r)"
} > "$report"

for unit in mysql mosquitto containerd redis-server nginx kyscene-zlmediakit \
            kyscene ai-model-service ai-model-monitor ai_server ai_engine; do
    for attempt in $(seq 1 30); do
        status=$(systemctl is-active "$unit" 2>/dev/null || true)
        [ "$status" = active ] && break
        sleep 1
    done
    printf 'service.%s=%s\n' "$unit" "$status" >> "$report"
    [ "$status" = active ] || die "$unit is not active: $status"
done
for attempt in $(seq 1 15); do
    rk182x_status=$(systemctl is-active ai_engine_rk182x_python.service || true)
    [ "$rk182x_status" != active ] && break
    sleep 1
done
[ "$rk182x_status" = inactive ] || die "RK182X engine should have no camera jobs: $rk182x_status"
printf 'service.ai_engine_rk182x_python=%s\n' "$rk182x_status" >> "$report"

nginx -t
cmp -s "$ROOT/payload/kyscene/platform/kyscene-system-3.4.0.jar" \
    /userdata/sps_test/iva-kyscene/platform/kyscene-system-3.4.0.jar ||
    die "installed Kyscene JAR differs from package"
cmp -s "$ROOT/payload/kyscene/web/index.html" \
    /userdata/sps_test/iva-kyscene/web/index.html ||
    die "installed frontend differs from package"
cmp -s "$ROOT/dependencies/rk182x-runtime/rknn3_transfer_proxy" \
    /userdata/sps_test/iva/rk182x-runtime/bin/rknn3_transfer_proxy ||
    die "installed RK182X proxy differs from package"
cmp -s "$ROOT/dependencies/rk182x-runtime/librknn3_api.so" \
    /userdata/sps_test/iva/rk182x-runtime/lib/librknn3_api.so ||
    die "installed RK182X API library differs from package"
systemctl cat ai-engine-config-restart.timer >/dev/null
[ -L /userdata/sps_test/iva/alarm_picture ] || die "legacy alarm image path is missing"
nginx -T > "$BACKUP_DIR/nginx-effective.conf" 2> "$BACKUP_DIR/nginx-test.log"
nginx -T 2>&1 | grep -F 'location ^~ /kyscene/cameraImg/' >/dev/null ||
    die "camera image route is missing"
nginx -T 2>&1 | grep -F 'location /kyscene/' >/dev/null ||
    die "Kyscene API route is missing"
wait_for_http http://127.0.0.1/healthz "${WAIT_READY_SECONDS:-180}" || die "Nginx health check timed out"
wait_for_http http://127.0.0.1:8899/healthcheck "${WAIT_READY_SECONDS:-180}" || die "RK3588 API health check timed out"
wait_for_http http://127.0.0.1:8088/kyscene/sys/randomImage/0 "${WAIT_READY_SECONDS:-180}" || die "Kyscene health check timed out"
grep -F 'window.location.hostname' /userdata/sps_test/iva-kyscene/web/_app.config.js >/dev/null ||
    die "frontend URL is tied to one board address"
mapfile -t browser_ips < <(ip -j -4 address show scope global | python3 -c \
    'import json,sys; virtual=("docker","veth","br-","virbr","cni","flannel","kube","tun","tailscale"); print("\n".join(info["local"] for device in json.load(sys.stdin) if not device["ifname"].startswith(virtual) for info in device.get("addr_info", []) if info.get("family") == "inet"))')
for address in "${browser_ips[@]}"; do
    curl -fsS --max-time 5 "http://$address/healthz" >/dev/null ||
        die "frontend is not reachable via $address"
    curl -fsS --max-time 5 "http://$address/_app.config.js" >/dev/null ||
        die "frontend configuration is not reachable via $address"
    curl -fsS --max-time 5 "http://$address:8088/kyscene/sys/randomImage/0" >/dev/null ||
        die "backend is not reachable via $address"
    printf 'browser.%s=ok\n' "$address" >> "$report"
done

table_count=$(mysql_admin -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$DB_NAME'")
[ "$table_count" = 102 ] || die "expected 102 tables, got $table_count"
printf 'database.tables=%s\n' "$table_count" >> "$report"
printf 'database.version=%s\n' "$(mysql_admin -N -e 'SELECT VERSION()')" >> "$report"
if [ -n "${MYSQL_VERSION_BEFORE:-}" ]; then
    installed_mysql=$(dpkg-query -W -f='${Version}' mysql-server)
    [ "$installed_mysql" = "$MYSQL_VERSION_BEFORE" ] || die "existing MySQL version changed"
    printf 'database.mysql_version_preserved=%s\n' "$installed_mysql" >> "$report"
fi
if [ -n "${MOSQUITTO_VERSION_BEFORE:-}" ]; then
    installed_mosquitto=$(dpkg-query -W -f='${Version}' mosquitto)
    [ "$installed_mosquitto" = "$MOSQUITTO_VERSION_BEFORE" ] || die "existing Mosquitto version changed"
    printf 'service.mosquitto_version_preserved=%s\n' "$installed_mosquitto" >> "$report"
fi
printf 'database.character_set_server=%s\n' \
    "$(mysql_admin -N -e 'SELECT @@character_set_server')" >> "$report"
for table in camera_manager algorithm_manager alarm alarm_detail; do
    rows=$(mysql_admin -N "$DB_NAME" -e "SELECT COUNT(*) FROM \`$table\`")
    printf 'database.%s=%s\n' "$table" "$rows" >> "$report"
    [ "$rows" = 0 ] || die "$table contains source-board records"
done
factory_count=$(mysql_admin -N "$DB_NAME" -e 'SELECT COUNT(*) FROM camera_factory')
factory_complete=$(mysql_admin -N "$DB_NAME" -e \
    'SELECT COUNT(*) FROM camera_factory WHERE COALESCE(LENGTH(username),0)>0 AND COALESCE(LENGTH(password),0)>0 AND COALESCE(LENGTH(ip),0)>0 AND port IS NOT NULL AND COALESCE(LENGTH(protocol),0)>0')
[ "$factory_count" = 9 ] && [ "$factory_complete" = 9 ] ||
    die "reference camera factory records are incomplete: $factory_complete/$factory_count"
other_label=$(mysql_admin -N "$DB_NAME" -e \
    "SELECT HEX(camera_type) FROM camera_factory WHERE id='1808500611394772993'")
[ "$other_label" = E585B6E4BB96 ] || die "reference camera factory label mismatch"
printf 'database.camera_factory=9_complete_reference_rows\n' >> "$report"
device=$(mysql_admin -N "$DB_NAME" -e \
    'SELECT CONCAT(COUNT(*), ":", MIN(algorithm_camera_num), ":", MIN(license_status)) FROM device_management')
[ "$device" = '1:20:1' ] || die "target device policy mismatch: $device"
printf 'database.device_policy=%s\n' "$device" >> "$report"
device_addresses=$(mysql_admin -N "$DB_NAME" -e \
    'SELECT CONCAT(MIN(device_ip), ":", MIN(network_ip)) FROM device_management')
[ "$device_addresses" = "127.0.0.1:$DEVICE_IP" ] ||
    die "local MQTT/public device address mismatch: $device_addresses"
printf 'database.device_addresses=%s\n' "$device_addresses" >> "$report"
device_category=$(mysql_admin -N "$DB_NAME" -e \
    "SELECT param_val FROM sys_parameter WHERE param_code='DeviceCategory'")
[ "$device_category" = N150 ] || die "DeviceCategory seed mismatch: $device_category"
printf 'database.device_category=%s\n' "$device_category" >> "$report"
admin_count=$(mysql_admin -N "$DB_NAME" -e "SELECT COUNT(*) FROM sys_user WHERE username='admin'")
[ "$admin_count" = 1 ] || die "administrator account is missing"
admin_roles=$(mysql_admin -N "$DB_NAME" -e \
    "SELECT CONCAT(COUNT(*), ':', MIN(user_role.role_id)) FROM sys_user_role AS user_role JOIN sys_user AS account ON user_role.user_id=account.id WHERE account.username='admin'")
[ "$admin_roles" = '1:f6817f48af4fb3af11b9e8bf182f618b' ] ||
    die "administrator role mismatch: $admin_roles"
printf 'database.admin_role=system-administrator\n' >> "$report"
. "$STATE_ROOT/secrets.env"
admin_salt=$(mysql_admin -N "$DB_NAME" -e "SELECT salt FROM sys_user WHERE username='admin'")
admin_hash=$(mysql_admin -N "$DB_NAME" -e "SELECT password FROM sys_user WHERE username='admin'")
expected_admin_hash=$(printf 'admin\n%s\n%s\n' "$ADMIN_PASSWORD" "$admin_salt" |
    java -cp "$ROOT/bootstrap" PasswordHash)
[ "$admin_hash" = "$expected_admin_hash" ] || die "administrator password hash mismatch"
printf 'database.admin_login=verified\n' >> "$report"

for key in system_list_info camera_list_info algorithm_list_info; do
    exists=$(redis-cli -n 1 EXISTS "$key")
    [ "$exists" = 1 ] || die "Redis key $key is missing"
done
/usr/local/sbin/ai-model-monitor check-ready engine
mountpoint -q /userdata/sps_test/iva/weights/rknn || die "model mount is missing"
findmnt -no OPTIONS -M /userdata/sps_test/iva/weights/rknn | tr ',' '\n' | grep -qx ro ||
    die "model mount is not read-only"
(cd /userdata/sps_test/iva/weights/rknn && sha256sum -c .ai-model-bundle/manifest.sha256 --quiet)
PYTHONPATH=/userdata/sps_test/iva_python/duchun_rk3588_python python3 - <<'PY'
from pathlib import Path
from app.model_specs import load_specs

manifest = Path('/userdata/sps_test/iva_python/duchun_rk3588_python/models/initial_models.json')
specs = load_specs(manifest)
assert len(specs) == 11, len(specs)
for role, spec in specs.items():
    if not spec.model_path.is_file() or not spec.labels_path.is_file():
        raise SystemExit(f"missing model or labels for {role}: {spec.model_path}")
PY
printf 'models.roles=11\n' >> "$report"
rk182x_cards=$(PYTHONPATH="$ROOT/scripts" \
    RK182X_CONFIG=/userdata/sps_test/iva/config/camera_deployment.json \
    RK182X_REPORT="$BACKUP_DIR/rk182x-cards.json" \
    RK182X_PROXY=/userdata/sps_test/iva/rk182x-runtime/bin/rknn3_transfer_proxy \
    RK182X_PACKAGE_MODELS="$ROOT/payload/rk182x-models" \
    python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import subprocess
from rk182x_cards import parse_devices

config = json.loads(Path(os.environ['RK182X_CONFIG']).read_text(encoding='utf-8'))
report = json.loads(Path(os.environ['RK182X_REPORT']).read_text(encoding='utf-8'))
assert config['default'] == 0 and config['cameras'] == {}
ready = {str(card['slot']): card['device_id'] for card in report['cards']
         if card['status'] == 'ready'}
configured = {slot: card['device_id'] for slot, card in config['rk182x_cards'].items()}
assert configured == ready, (configured, ready)
for card in config['rk182x_cards'].values():
    assert card['target'] == 'rk1820'
    assert card['model_manifest'] == '/userdata/sps_test/iva_python/duchun_rk182x_python/models/initial_models.rk182x.json'
result = subprocess.run([os.environ['RK182X_PROXY'], 'devices'],
                        capture_output=True, text=True, timeout=15)
if result.returncode == 0:
    available = set(parse_devices(result.stdout))
    assert set(configured.values()) <= available
else:
    assert not configured and report['proxy_error']
manifest = json.loads(Path('/userdata/sps_test/iva_python/duchun_rk182x_python/models/initial_models.rk182x.json').read_text(encoding='utf-8'))
assert len(manifest['models']) == 11
def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            value.update(block)
    return value.digest()
for spec in manifest['models']:
    directory = Path(manifest['model_root']) / spec['directory']
    for name in (spec.get('model', 'model.rknn'), spec.get('weight', 'model.weight'),
                 spec.get('labels', 'labels.txt')):
        installed = directory / name
        packaged = Path(os.environ['RK182X_PACKAGE_MODELS']) / spec['directory'] / name
        assert installed.is_file() and packaged.is_file(), installed
        assert digest(installed) == digest(packaged), installed
print(len(configured))
PY
) || die "RK182X card mapping or model verification failed"
printf 'rk182x.cards=%s\nrk182x.model_roles=11\nrk182x.model_files_verified=33\n' "$rk182x_cards" >> "$report"
LD_LIBRARY_PATH=/userdata/sps_test/iva/rk182x-runtime/lib \
    PYTHONPATH=/userdata/sps_test/iva_python:/userdata/sps_test/iva_python/duchun_rk182x_python:/userdata/sps_test/iva_python/duchun_rk182x_python/python \
    /userdata/sps_test/iva_python/rknn3_env/bin/python - <<'PY'
import app.active_engine, app.inference, cv2, numpy, rk_mpp_pipeline
from rknn3lite.api import RKNN3Lite
PY

PYTHONPATH=/userdata/sps_test/iva_python:/userdata/sps_test/iva_python/duchun_rk3588_python:/userdata/sps_test/iva_python/duchun_rk3588_python/python \
    /userdata/sps_test/iva_python/python_mpp/.venv/bin/python - <<'PY'
import app.active_engine, app.active_server, cv2, numpy, shapely, turbojpeg
from rknnlite.api import RKNNLite
import rk_mpp_pipeline
PY

while IFS= read -r package; do
    name=${package%%=*}
    version=$(dpkg-query -W -f='${Version}' "$name")
    printf 'package.%s=%s\n' "$name" "$version" >> "$report"
done < "$ROOT/dependencies/apt-packages.txt"
printf 'bsp.ffmpeg=%s\n' "$(ffmpeg -version | sed -n '1p')" >> "$report"
printf 'bsp.kernel_npu=%s\n' "$(test -d /sys/class/devfreq/fdab0000.npu && echo available || echo missing)" >> "$report"
log "verification passed; report=$report"
