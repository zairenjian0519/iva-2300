# RK3588 and RK182X IVA offline installer 3.0.9

This archive targets the FCU3501 RK3588 Ubuntu 22.04 BSP with kernel 5.10.209.
It installs the Vue frontend, Kyscene Java backend, RK3588 and RK182X Python
engines, media server, model container, 22 model roles, MySQL schema, and all
non-BSP runtime dependencies without target-board network access. Source code
is included under `source/`; prebuilt ARM64 artifacts run on the board.

## New board installation

1. Verify the archive using `sha256sum -c rk3588-rk182x-iva-offline-3.0.9-arm64.tar.gz.sha256`.
2. Extract it on the target board under `/userdata`. Run `sudo ./preflight.sh`,
   then `sudo ./install.sh`, then `sudo ./verify.sh` from the extracted folder.
3. Log in with `admin` / `123456` (System Administrator role) and change the
   password after first login.
   The frontend uses the address in the browser, so no public IP is required;
   `DEVICE_IP=auto` chooses a local address for the device record. The Java
   device MQTT client uses `127.0.0.1`; the selected address stays in
   `network_ip`. The `DeviceCategory` system parameter is seeded as `N150`.

The installer refuses an existing IVA application or database. A new board
starts with one local device record, a 20-camera algorithm quota, and no
cameras or alarms. Add cameras and algorithms in the UI. All cameras initially
run on RK3588, even if an RK1820 card is present.
The archive contains the reference board's nine `camera_factory` rows, including
camera usernames, passwords, IP addresses, and RTSP URLs. Keep the archive and
extracted `database/camera_factory_reference.sql` restricted to trusted users.
If MySQL 8.0 or Mosquitto 2.0 is already installed, the installer keeps its
installed version and checks the offline APT plan before changing packages.
APT archives are cached under `/userdata` to reduce root-partition pressure.

## RK182X cards

The installer sorts discovered PCI device IDs and labels them card 1 and card
2. It tests each card with a bundled RK1820 model before recording a binding
in `/userdata/sps_test/iva/config/camera_deployment.json`. The mapping and
probe results are written to the installation report. No card is required;
unvalidated cards are not assigned. RK1828 models are not included.

To move a camera to a validated card, back up the JSON file, set
`cameras["<camera ID>"]` to `1` or `2` while preserving the `rk182x_cards`
section, validate it with `python3 -m json.tool`, and run
`sudo systemctl restart ai_engine.service`. Remove that camera key to return
it to RK3588. The Java backend removes stale mappings when a camera is
deleted. Check `journalctl -u ai_engine_rk182x_python.service` and
`runtime/logs/inference_metrics.jsonl` in the RK182X project after routing.

The RK182X service starts with `ai_engine.service` and exits successfully
when no cameras are assigned to a card. An unavailable card or unsupported
model produces a clear RK182X startup error; RK3588 remains available for
its assigned cameras. There is no automatic fallback for a camera explicitly
assigned to a failed card.

## Verification and rollback

`verify.sh` checks 102 database tables, clean operational tables, the 20-camera
quota, all local IPv4 HTTP routes, media and model mounts, both Python
environments, 11 RK3588 and 11 RK182X model groups, and card bindings. The
dependency versions, sources, architectures, and hashes are in
`DEPENDENCIES.md` and `dependencies/*-manifest.tsv`.

Run `sudo ./rollback.sh` to remove this new business installation and restore
Nginx, the previous udev rule, and legacy path entries. Shared APT packages
remain installed. The source board was read-only during packaging. No blank
target board was available for this release, so login, RTSP preview, and
inference on another board still require first-board acceptance testing.
