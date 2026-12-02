# Changelog

## 1.1.1

- Fix the install/repair summary line, which printed the NPU device path instead of the detector device, and list the new `frigate-helper` commands in it.

## 1.1.0

- Intel NPU support (Core Ultra). The helper finds the NPU by PCI vendor (`/dev/accel/accel*`) and maps it into the container. New installs run detection on the NPU by default (Frigate's recommendation on Core Ultra), and video decoding stays on the GPU. `--repair` offers to map the NPU into existing containers.
- The pre-start check allows `device: NPU` when the NPU is mapped. It still refuses CPU detection and configs without detectors.
- The health check verifies that each detector process holds the device its config names: `/dev/accel/accel*` for NPU, `/dev/dri/renderD*` for GPU.
- `frigate-helper set-detector GPU|NPU`: switches the detector device, then validates, restarts and runs the health check.
- `frigate-helper set-camera-login NAME`: prompts for a camera's username and password and stores them, URL-encoded, in `/etc/frigate-helper/secrets.env` (mode 0600) as `FRIGATE_<NAME>_USER` / `FRIGATE_<NAME>_PASSWORD`, for use as `{FRIGATE_<NAME>_USER}` in `config.yml`. The values never appear in the config or the shell history.
- `frigate-helper expose-api on|off`: exposes port 5000 for Home Assistant, or takes it back off the LAN.
- `--check` reports the NPU mapping.

## 1.0.0

First release.

- Creates an unprivileged Debian 13 LXC that runs Frigate's official `stable` Docker image under systemd. There's no version pin; `update` pulls the newest stable image.
- Maps the Intel render node (detected by PCI vendor) to the container's `render` group.
- GPU-only detection: a pre-start check refuses configs whose detectors aren't OpenVINO on GPU, including configs with no detectors, which Frigate would run on CPU.
- Health check: container healthy, running config GPU-only, every detector process holds the render node, and VAAPI H.264 decoding works.
- Separate recordings disk at `/media/frigate`, excluded from vzdump backups.
- Port 8971 (login) on the LAN; port 5000 (no login) stays inside the container unless exposed in Advanced Setup.
- `--check`, `--update` (snapshot first) and `--repair` (snapshot first, keeps config and recordings) from the host. In the container: `update` and `frigate-helper`.
- Tested on Proxmox VE 9.1.9 (kernel 6.17.2-1-pve) with an Intel Core Ultra 9 285H (Arc graphics, `8086:7d51`): Frigate 0.18.3 loaded SSDLite MobileNet v2 on `GPU`, and VAAPI used the iHD 25.2.6 driver. No cameras were attached, so detection speed under load is not measured yet.
