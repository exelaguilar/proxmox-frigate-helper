# Changelog

## 1.3.0

Looks and interaction now follow the Community Scripts style more closely. How Frigate is installed and checked is unchanged.

- ASCII-art banner, with the helper version, OS and image underneath.
- One line per step. A spinner runs while the step works, and a ✔️ line replaces it when it's done; failures show ✖️ in red and warnings 💡. Command output (apt, Docker, the image pull, `pct`) goes to `/tmp/frigate-helper-<time>.log`. When a step fails, the last 25 lines of that log are printed, along with the log's path. `VERBOSE=yes` shows everything live instead. The health check's result line, which names the detector device, is still shown.
- The first dialog is an options menu (Default Install / Advanced Install / Exit Script) instead of a yes/no question.
- The chosen settings are listed with an icon per line before the "CONFIRM SETTINGS" dialog, whose buttons are now Create LXC and Cancel.
- The update and repair dialogs have Update/Repair and Cancel buttons. Cancelling prints "User exited script".
- The closing summary now leads with 🚀 and the web UI URL, then the Frigate login, the Home Assistant port, the container and the useful commands.
- `--check` uses the same ✔️/💡 lines, plus 🔹 for information.

## 1.2.0

- `frigate-helper import-faces-immich`: imports faces from the people you've named in [Immich](https://immich.app) into Frigate's Face Library. It asks for the Immich address and an API key (typed hidden, never stored), picks the largest, clearest faces of each chosen person, crops each face out of the photo (so group photos don't add the wrong person), and uploads them through Frigate's face API.
- Face recognition fix: on the first start with `face_recognition` enabled, Frigate downloads the face models in the background but builds the recognizer before they arrive, and recognition then silently returns nothing until the next restart. The health check (run by install, update, repair and `frigate-helper healthcheck`) now detects models that are newer than the running container and restarts Frigate once. The host's read-only `--check` reports it instead of restarting.
- `frigate-helper set-camera-login NAME --raw` stores the username and password as typed instead of URL-encoded, for logins that aren't used inside stream URLs (MQTT, for example). `set-login` is an alias.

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
