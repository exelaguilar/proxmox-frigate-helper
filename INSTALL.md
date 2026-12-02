# Installation and operation

A normal run creates a **new** Debian 13 LXC and does not modify existing guests. `--check`, `--update` and `--repair` act only on the container ID you give them, and only on containers this helper created.

## Requirements

- Proxmox VE 8.4+ (8.x) or 9.x on amd64.
- An Intel GPU with a host render node (`/dev/dri/renderD*`). The helper picks the render node whose PCI vendor is Intel. An Intel NPU (`/dev/accel/accel*`, Core Ultra) is optional; when present it is used for detection by default.
- Storage with `rootdir` content (for example `local-lvm`) with room for the root and recordings disks, plus storage with `vztmpl` content for the Debian template.
- An interactive root shell on the host. `--check` also works non-interactively.

## Install

```bash
curl -fL https://raw.githubusercontent.com/exelaguilar/proxmox-frigate-helper/v1.3.0/frigate-lxc-helper.sh -o /root/frigate-lxc-helper.sh
less /root/frigate-lxc-helper.sh
bash /root/frigate-lxc-helper.sh
```

**Default Settings** uses the next free CTID with 6 cores, 8 GiB RAM, 2 GiB swap, a 32 GiB root disk, a 256 GiB recordings disk, DHCP on `vmbr0`, and port 5000 kept inside the container. **Advanced** lets you change each of these, plus static IPv4, VLAN, storage, and whether port 5000 is exposed.

The installer starts with an options menu (Default Install or Advanced Install), lists the chosen settings, and creates nothing until you confirm them. Progress is one line per step with a spinner. Command output goes to `/tmp/frigate-helper-<time>.log`; when a step fails, the end of that log is printed. Run `VERBOSE=yes bash /root/frigate-lxc-helper.sh` to see all output live. It then:

1. Creates the unprivileged LXC with the recordings disk as `mp0` (`backup=0`) and sets a random root password over stdin.
2. Installs Debian's `docker.io`, `python3-yaml` and the helper scripts, and upgrades Debian.
3. Maps the Intel render node (and NPU, if any) to the container's `render` group, restarting the container once.
4. Pulls `ghcr.io/blakeblackshear/frigate:stable` (about 3 GB).
5. Writes a starter `/opt/frigate/config/config.yml` if there isn't one. The config `version:` is read from the pulled image, so Frigate doesn't run a migration on first start.
6. Starts Frigate and runs the GPU health check. On failure the container is kept for diagnosis. Use `--repair` instead of rerunning the installer.

## No-CPU detection

`frigate.service` runs `/usr/local/sbin/frigate-validate-config` before every start. It reads `config.yml` and refuses to start Frigate unless:

- every entry under `detectors:` is `type: openvino` with `device: GPU` (or `GPU.<n>`), or `NPU` when the NPU is mapped; or every device under the newer `models:` syntax is `openvino:GPU` / `openvino:NPU`, and
- at least one detector is defined. Frigate falls back to a CPU detector when `detectors:` is missing.

If you change detectors in the web UI and the result would run on the CPU, Frigate won't start again until it is. The error is in `journalctl -u frigate`.

`frigate-healthcheck` (used by install, update, repair and `--check`) then confirms that:

- the container reports `healthy` and the API answers;
- the running config (`/api/config`) has no CPU detectors;
- every detector process listed in `/api/stats` has its device open (`/dev/accel/accel*` for NPU, `/dev/dri/renderD*` for GPU), which shows OpenVINO really runs there;
- `vainfo` inside the container lists H.264 decode on the render node, so VAAPI decoding works.

## Check, update and repair

```bash
bash /root/frigate-lxc-helper.sh --check <CTID>     # read-only; exits 1 if anything needs attention
bash /root/frigate-lxc-helper.sh --update <CTID>    # snapshot, then update + health check
bash /root/frigate-lxc-helper.sh --repair <CTID>    # snapshot, then reinstall Docker + helper scripts
```

- **`--update`** takes a snapshot named `frigate-update-<timestamp>`, then runs the in-container `update`. That upgrades Debian and Docker and pulls the newest `stable` image. If the image changed, it backs up `/opt/frigate/config` (without `model_cache`) to `/var/backups/frigate-helper/`. It then restarts Frigate, runs the health check, and removes unused images. A new major Frigate release can change its config format. Frigate migrates the config and database on first start, and the snapshot and config backup are your way back.
- **`--repair`** takes a snapshot, backs up each helper file it replaces, reinstalls Docker and the scripts, and keeps your port-5000 choice and your Frigate config, database and recordings. It offers to map the Intel NPU if the container does not have it yet. The container restarts only if its device mappings or features need to change.

Snapshots include the recordings disk and are not removed automatically. Delete them with `pct delsnapshot <CTID> <snapshot>` once you're happy with the result.

## Settings file

`/etc/frigate-helper/frigate.env` inside the container:

| Setting | Default | Meaning |
| --- | --- | --- |
| `FRIGATE_IMAGE` | `ghcr.io/blakeblackshear/frigate:stable` | Image to run. Set a version tag here only if you want to hold back. |
| `FRIGATE_API_BIND` | `127.0.0.1` | `0.0.0.0` exposes port 5000 (no login) on the LAN. |
| `FRIGATE_SHM_SIZE` | `512m` | Shared memory for decoded frames. Raise it for many or high-resolution cameras (see Frigate's shm calculator). |
| `FRIGATE_TMPFS_BYTES` | `1000000000` | Size of the in-memory `/tmp/cache` for recording segments. |
| `FRIGATE_EXTRA_DOCKER_ARGS` | empty | Extra `docker run` arguments, for example another `--device`. |

`FRIGATE_GPU_NODE`, `FRIGATE_NPU_NODE` and `FRIGATE_RENDER_GID` are managed by the helper. Camera logins live in `/etc/frigate-helper/secrets.env` (mode 0600); set them with `frigate-helper set-camera-login`. After editing, run `systemctl restart frigate`.

## Console and commands

The tty1 console logs in as root automatically. Inside the LXC:

```bash
update                        # Debian + Docker + newest Frigate stable image, then health check
frigate-helper status
frigate-helper restart
frigate-helper logs
frigate-helper healthcheck
frigate-helper backup         # tar.gz of /opt/frigate/config into /var/backups/frigate-helper/
frigate-helper password       # last generated admin password from the journal
frigate-helper pull           # pull the configured image without restarting
frigate-helper set-detector NPU          # or GPU; validates, restarts and runs the health check
frigate-helper set-camera-login FRONT_DOOR  # prompts for the camera login; use {FRIGATE_FRONT_DOOR_USER} / {FRIGATE_FRONT_DOOR_PASSWORD} in config.yml
frigate-helper set-camera-login MQTT --raw  # same, stored as typed (not URL-encoded), e.g. for mqtt: user/password
frigate-helper import-faces-immich      # copy faces of people named in Immich into Frigate's Face Library
frigate-helper expose-api on|off        # port 5000 (no login) for Home Assistant
```

## Face recognition

Enable it in `config.yml` (the large model runs on the Intel GPU through OpenVINO), then restart:

```yaml
face_recognition:
  enabled: true
  model_size: large
```

Frigate downloads the face models on that first start. The health check notices and restarts Frigate once so the models load; until then, recognition returns nothing.

To seed the Face Library from Immich, create an Immich API key (Account Settings → API Keys, with `person.read`, `asset.read`, `asset.view` and `face.read`) and run `frigate-helper import-faces-immich`. It lists the people you've named in Immich, takes up to 8 faces each by default, and crops each face out before uploading it. Phone photos look different from a doorbell's view, so keep training from Frigate's **Train** tab afterwards; camera faces improve matches the most. Google Photos can't be read by scripts anymore. Download a few photos and upload them in the Face Library, or move them into Immich first.

The service restarts on failure every 30 seconds. After 10 failed starts in 15 minutes it stays failed. Fix the cause, then run `systemctl reset-failed frigate && systemctl restart frigate`.

## Paths

| Path in the CT | Contents |
| --- | --- |
| `/opt/frigate/config` | `config.yml`, `frigate.db`, model cache (mounted as `/config`) |
| `/media/frigate` | Recordings, clips and exports, on the separate `mp0` disk |
| `/etc/frigate-helper` | Helper settings and ownership marker |
| `/var/backups/frigate-helper` | Config backups and replaced helper files |

## Host-side diagnostics

```bash
bash /root/frigate-lxc-helper.sh --check <CTID>
pct exec <CTID> -- /usr/local/bin/frigate-helper status
pct exec <CTID> -- journalctl -u frigate -n 100 --no-pager
pct exec <CTID> -- docker exec frigate vainfo --display drm --device /dev/dri/renderD128
pct exec <CTID> -- /usr/local/sbin/frigate-healthcheck
```
