# Frigate NVR for Proxmox

### Intel NPU/GPU object detection for your cameras, in an unprivileged Proxmox LXC.

This personal helper creates a Debian 13 LXC that runs [Frigate](https://frigate.video)'s **official Docker image** under systemd. Object detection (OpenVINO) runs on the host's Intel NPU or GPU, video decoding (VAAPI) runs on the Intel GPU, and nothing silently switches to CPU.

> This is an independent personal project, not an official Proxmox, Frigate, or Proxmox Community Scripts helper. Review it before running it as root.

## Why not the Community Scripts Frigate helper?

The [community script](https://community-scripts.org/scripts/frigate) rebuilds Frigate's Docker image by hand inside the LXC. It compiles nginx, the Intel media driver, Python wheels, and the web UI. That takes 30–60 minutes and breaks whenever Frigate changes its build. Because of that it pins a Frigate version, runs as a privileged container, and has no update path ("create a new container").

Community Scripts' rules forbid Docker in app scripts. Frigate only ships as a Docker image, so this helper takes the other route: run the image Frigate tests and publishes. As a result:

- Install takes minutes, not an hour, and nothing is compiled.
- It tracks `ghcr.io/blakeblackshear/frigate:stable`, so there is no version pin. `update` pulls the newest stable image.
- The container is **unprivileged**, like [proxmox-ovms-helper](https://github.com/exelaguilar/proxmox-ovms-helper).
- **Never CPU.** Frigate uses a CPU detector whenever `detectors:` is missing. Here the service refuses to start unless every detector is `openvino` on `GPU` or `NPU`, and the health check proves the detector process holds that device.

The trade-off: this helper can't be submitted to Community Scripts, and Frigate doesn't officially support LXC installs (it recommends a VM).

## What it sets up

- An unprivileged Debian 13 LXC (`nesting=1,keyctl=1`) with Debian's `docker.io`.
- The Intel render node and, on Core Ultra chips, the Intel NPU from the host (detected by PCI vendor, not assumed), mapped to the LXC's `render` group.
- Frigate on systemd (`frigate.service`) via `docker run`. A pre-start check refuses CPU detection.
- A separate recordings disk at `/media/frigate`, excluded from vzdump backups.
- A starter config: OpenVINO SSDLite MobileNet v2 on the `NPU` (or `GPU` when there is no NPU), `preset-vaapi` decoding, MQTT off, no cameras yet.
- Port 8971 (login required) on the LAN. Port 5000 (no login) stays inside the container unless you expose it for Home Assistant.
- The same `--check`, `--update`, `--repair`, tty1 autologin and in-container `update` as the OVMS helper.

Default sizing: 6 cores, 8 GiB RAM, 2 GiB swap, 32 GiB root disk, 256 GiB recordings disk (thin-provisioned on LVM-thin), DHCP.

## Quick start

Run on the Proxmox VE host as root. Inspect the script before executing it. Download a tagged release rather than `main` so you know exactly which version you reviewed:

```bash
curl -fL https://raw.githubusercontent.com/exelaguilar/proxmox-frigate-helper/v1.2.0/frigate-lxc-helper.sh -o /root/frigate-lxc-helper.sh
less /root/frigate-lxc-helper.sh
bash /root/frigate-lxc-helper.sh
```

When it finishes it prints the web UI address (`https://<CT-IP>:8971`) and the generated `admin` password. Add cameras from the web UI.

| Command | What it does |
| --- | --- |
| `bash frigate-lxc-helper.sh --check <CTID>` | Read-only report: helper version, no-CPU detector config, service and container health, running version, GPU and NPU mappings, health check, disk use. |
| `bash frigate-lxc-helper.sh --update <CTID>` | Snapshots the LXC, then updates Debian/Docker, pulls the newest `stable` image, backs up the config if the image changed, and re-runs the health check. |
| `bash frigate-lxc-helper.sh --repair <CTID>` | Snapshots the LXC, then reinstalls Docker and the helper scripts. Config, database and recordings are kept. |

More detail is in [Installation and operation](INSTALL.md).

## Home Assistant

Install the [Frigate integration](https://docs.frigate.video/integrations/home-assistant) through HACS. Either:

- use `https://<CT-IP>:8971` with a Frigate username and password, or
- run `frigate-helper expose-api on` in the container (or choose **Yes** in Advanced Setup), then use `http://<CT-IP>:5000`. Only do that on a trusted LAN.

For face recognition, `frigate-helper import-faces-immich` seeds Frigate's Face Library from the people you've named in [Immich](https://immich.app). See [Face recognition](INSTALL.md#face-recognition).

Frigate pairs well with the [OVMS vision model](https://github.com/exelaguilar/proxmox-ovms-helper): Frigate decides *when* a person or car shows up, and LLM Vision with OVMS describes *what* happened.

## Project notes

- [Installation and operation](INSTALL.md)
- [Changelog](CHANGELOG.md)
- [Helper script](frigate-lxc-helper.sh)
