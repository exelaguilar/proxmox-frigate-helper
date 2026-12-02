# Changelog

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
