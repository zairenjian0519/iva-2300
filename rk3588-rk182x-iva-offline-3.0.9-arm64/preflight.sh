#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

config=$SCRIPT_DIR/install.env
while [ "$#" -gt 0 ]; do
    case "$1" in
        --config) config=${2:?missing config path}; shift 2 ;;
        *) die "usage: $0 [--config FILE]" ;;
    esac
done

require_root
load_config "$config"
if [ -n "$(find /etc/sudoers.d -maxdepth 0 -perm /022 -print -quit)" ]; then
    die "/etc/sudoers.d is writable by non-root users; repair its permissions before installing"
fi

[ "$(uname -m)" = "${EXPECTED_ARCH:-aarch64}" ] || die "unsupported architecture: $(uname -m)"
. /etc/os-release
[[ "${VERSION_ID:-}" == "${EXPECTED_OS_VERSION:-22.04}"* ]] || die "unsupported OS: ${PRETTY_NAME:-unknown}"
[[ "$(uname -r)" == "${EXPECTED_KERNEL_PREFIX:-5.10.209}"* ]] || die "unsupported kernel: $(uname -r)"

for command in bash systemctl apt-get dpkg-query python3 tar gzip sha256sum cmp ldconfig openssl ss ffmpeg getent ip udevadm; do
    command -v "$command" >/dev/null || die "missing command: $command"
done
resolved_device_ip=$(python3 "$SCRIPT_DIR/scripts/detect_device_ip.py" "$DEVICE_IP") ||
    die "cannot determine this board's device IP"

python3 -c 'import sys; raise SystemExit(sys.version_info[:2] != (3, 10))' || die "Python 3.10 is required"
mysql_existing=$(dpkg-query -W -f='${Version}' mysql-server 2>/dev/null || true)
mosquitto_existing=$(dpkg-query -W -f='${Version}' mosquitto 2>/dev/null || true)
if [ -n "$mysql_existing" ]; then
    [[ "$mysql_existing" == 8.0.* ]] || die "existing MySQL version is unsupported: $mysql_existing"
fi
if [ -n "$mosquitto_existing" ]; then
    [[ "$mosquitto_existing" == 2.0.* ]] || die "existing Mosquitto version is unsupported: $mosquitto_existing"
fi
getent group video >/dev/null || die "BSP video group is missing"
if id forlinx >/dev/null 2>&1; then
    id -nG forlinx | tr ' ' '\n' | grep -Fx video >/dev/null ||
        die "existing forlinx user must have BSP video group access"
fi

[ ! -e "$CURRENT_STATE" ] || die "installer state already exists"
for path in "$INSTALL_ROOT/iva-kyscene" "$INSTALL_ROOT/iva_python" "$INSTALL_ROOT/iva"; do
    [ ! -e "$path" ] || die "existing application detected: $path"
done
for unit in ai_engine ai_engine_rk182x_python ai_server ai-model-service ai-model-monitor ai-engine-config-restart kyscene kyscene-zlmediakit; do
    [ ! -e "/etc/systemd/system/$unit.service" ] || die "existing unit detected: $unit.service"
done
[ ! -e /etc/systemd/system/ai-engine-config-restart.timer ] || die "existing restart timer detected"
[ ! -e /usr/local/sbin/ai-engine-rk182x-on-failure ] || die "existing RK182X restart helper detected"
for path in /home/super/web /home/super/AI_Service; do
    if [ -d "$path" ] && [ ! -L "$path" ]; then
        die "existing application directory detected: $path"
    fi
done
if command -v ctr >/dev/null && service_active containerd.service; then
    [ -z "$(ctr -n ai-model images list -q)" ] || die "ai-model namespace already contains images"
    [ -z "$(ctr -n ai-model containers list -q)" ] || die "ai-model namespace already contains containers"
    [ -z "$(ctr -n ai-model content list -q)" ] || die "ai-model namespace already contains content"
    [ -z "$(ctr -n ai-model snapshots list | awk 'NR > 1 { print $1 }')" ] || die "ai-model namespace already contains snapshots"
    [ -z "$(ctr -n ai-model leases list | awk 'NR > 1 { print $1 }')" ] || die "ai-model namespace already contains leases"
fi
if command -v mysql >/dev/null && service_active mysql.service; then
    existing=$(mysql_admin -N -e "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='$DB_NAME'")
    [ -z "$existing" ] || die "existing database detected: $DB_NAME"
fi

for soname in librockchip_mpp.so.1 librga.so.2 libavformat.so.58 libavcodec.so.58 libavutil.so.56; do
    ldconfig -p | grep -F "$soname" >/dev/null || die "missing BSP library: $soname"
done

[ -e /dev/mpp_service ] || die "MPP device is missing"
[ -e /dev/rga ] || die "RGA device is missing"
[ -d /sys/class/devfreq/fdab0000.npu ] || die "RK3588 NPU is missing"
ffmpeg -hide_banner -encoders 2>/dev/null | grep -F h264_rkmpp >/dev/null || die "FFmpeg lacks h264_rkmpp encoder"
ffmpeg -hide_banner -decoders 2>/dev/null | grep -F h264_rkmpp >/dev/null || die "FFmpeg lacks h264_rkmpp decoder"
ffmpeg -hide_banner -decoders 2>/dev/null | grep -F hevc_rkmpp >/dev/null || die "FFmpeg lacks hevc_rkmpp decoder"

[ -r "$SCRIPT_DIR/SHA256SUMS" ] || die "missing SHA256SUMS"
(cd "$SCRIPT_DIR" && sha256sum -c SHA256SUMS --quiet) || die "bundle checksum verification failed"

userdata_free=$(df -Pk /userdata | awk 'NR == 2 {print $4}')
root_free=$(df -Pk / | awk 'NR == 2 {print $4}')
[ "${userdata_free:-0}" -ge 6291456 ] || die "less than 6 GiB free on /userdata"
[ "${root_free:-0}" -ge 1048576 ] || die "less than 1 GiB free on /"

for port in 80 8038 8080 8088 8899; do
    if ss -ltnH "sport = :$port" 2>/dev/null | grep -q .; then
        case "$port" in
            80|8038) service_active nginx.service || die "port $port is occupied by an unmanaged service" ;;
            8080) service_active kyscene-zlmediakit.service || die "port $port is occupied by an unmanaged service" ;;
            8088) service_active kyscene.service || die "port $port is occupied by an unmanaged service" ;;
            8899) service_active ai_server.service || die "port $port is occupied by an unmanaged service" ;;
        esac
    fi
done

log "preflight passed"
log "target=$(hostname) device_ip=$resolved_device_ip kernel=$(uname -r)"
