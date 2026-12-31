# LatticeVE-k3s-images

Build tooling for Firecracker-compatible Linux kernels and AlmaLinux 10 rootfs images that run LatticeVE managed K3s clusters with Cilium.

The image tooling is designed for the LatticeVE controller and host agent: Firecracker microVMs boot an ext4 rootfs, read cluster configuration from MMDS, start K3s, install Cilium, and return the kubeconfig to the controller.

## Contents

- `build-kernel.sh` — Downloads a Linux kernel source and Firecracker guest config, enables K3s/Cilium networking and BTF options, and builds `vmlinux-<version>-k8s-amd64` (`x86_64`) or `Image-<version>-k8s-arm64` (`aarch64`).
- `build-almalinux10.sh` — Builds an AlmaLinux 10 ext4 rootfs with K3s, Helm, the Cilium chart, LatticeVE bootstrap services, and optional user customization hooks (`EXTRA_PACKAGES`, `OVERLAY_DIR`, `CUSTOM_HOOK`).
- `CUSTOM-IMAGES.md` — Standardized guide for building and uploading custom user K3s images (both Firecracker `firecracker_ext4` and KVM `raw`).
- `generate-manifest.sh` — Emits the catalog manifest for one image and its paired Firecracker kernel, including SHA-256 checksums.
- `.github/workflows/release.yml` — Scheduled/manual release pipeline that auto-detects new K3s, Firecracker, and Linux kernel releases and publishes versioned rootfs, kernel, `manifest.json`, and `index.json` assets.
- `k3s-bootstrap` — First-boot service that reads the K3s role, version, token, server URL, CNI, and node metadata from Firecracker MMDS and configures the K3s run command.
- `cilium-bootstrap` — Installs the embedded Cilium Helm chart on the initial K3s server when `cni = "cilium"` in MMDS.
- `latticeve-k3s-callback.go` — Posts the server kubeconfig to the controller callback URL; uses `controller_ca` from MMDS when present and falls back to the system CA bundle.

## Requirements

Both build scripts support native `x86_64` (`amd64`) and `aarch64` (`arm64`) Linux hosts.

For `build-kernel.sh`:

- `curl`, `tar`, `make`, `gcc`, `flex`, `bison`, `bc`, `libssl-dev`, `libelf-dev`, `dwarves`, `xz`
- Enough disk space and time to compile a Linux kernel

For `build-almalinux10.sh`:

- AlmaLinux/RHEL-family host with `dnf`, `mke2fs` (`e2fsprogs`), `curl`, `tar`, and `chroot`
- Go when `latticeve-k3s-callback` needs to be built
- Root privileges for the `dnf` installroot/chroot operations
- Network access to download K3s, Helm, and Cilium release artifacts

## Build

### Kernel

```sh
./build-kernel.sh
```

The script defaults to `KVER=6.18.71` and `FIRECRACKER_VERSION=v1.19.0`, writing `vmlinux-${KVER}-k8s-amd64` on `x86_64` or `Image-${KVER}-k8s-arm64` on `aarch64` under `WORK` (default `/tmp/fc-kernel`). Override `KVER`, `FIRECRACKER_VERSION`, or `WORK` as needed:

```sh
WORK=/var/tmp/latticeve-images KVER=6.18.71 ./build-kernel.sh
```

### AlmaLinux 10 rootfs

Run as root with a writable work directory:

```sh
sudo WORK=/var/tmp/latticeve-images ./build-almalinux10.sh
```

The script downloads and embeds:

- K3s (`K3S_VERSION`, default `v1.37.4+k3s1`)
- Helm (`HELM_VERSION`, default `v3.22.2`)
- Cilium chart (`CILIUM_VERSION`, default `1.20.6`)
- `latticeve-k3s-callback` (compiled from source when Go is available)

The output is `almalinux10-k3s-${K3S_VERSION//+/-}-${ARCH}.ext4` in `WORK` (for example `almalinux10-k3s-v1.37.4-k3s1-amd64.ext4` or `almalinux10-k3s-v1.37.4-k3s1-arm64.ext4`). The image includes systemd units for `k3s-bootstrap`, `k3s`, `latticeve-k3s-callback`, and `cilium-bootstrap`.

### Custom user K3s images

To bake extra packages, corporate CA certificates, private `registries.yaml` mirrors, or air-gapped image bundles into a custom K3s template, pass `EXTRA_PACKAGES`, `OVERLAY_DIR`, and/or `CUSTOM_HOOK` to `build-almalinux10.sh`. See [CUSTOM-IMAGES.md](CUSTOM-IMAGES.md) for the complete Firecracker and KVM custom image guide and LatticeVE registration steps.

## Runtime configuration

At boot, the image reads JSON values from Firecracker MMDS at `http://169.254.169.254`:

- `role` — `server` or `agent`
- `k3s_version` — must match the installed K3s binary
- `token` — K3s cluster token
- `server` — server URL for agents and joining servers
- `cni` — `cilium` or `flannel`
- `node_name`, `init`, `tls_san`, and `node_ip` — optional bootstrap metadata
- `callback`, `callback_token`, and optional `controller_ca` — kubeconfig callback settings for server nodes

`k3s-bootstrap` creates `/run/k3s/token` and `/run/k3s/run`, then `k3s.service` starts K3s. For Cilium clusters, `cilium-bootstrap` waits for the K3s API and installs Cilium from the embedded chart. `latticeve-k3s-callback` runs on servers and retries posting the kubeconfig until the callback succeeds or times out.

## Notes

- Images are tailored for LatticeVE Firecracker microVMs and are not a general-purpose AlmaLinux distribution.
- Root login and serial/getty console services are disabled in the generated rootfs.
- The callback URL must use HTTPS. If `controller_ca` is omitted from MMDS, the callback uses the system CA bundle.
- Build artifacts are not committed to this repository; publish them through the release workflow.

## Releases and the LatticeVE image catalog

The `release` workflow runs daily (`cron: "23 4 * * *"`) and automatically checks upstream releases for:

- **K3s (multi-channel)** — the `stable` channel plus the previous 2 supported minor channels from `https://update.k3s.io/v1-release/channels` (configurable via `k3s_minor_channels`, default `3`), so clusters on older supported minors always have a step-by-step upgrade path.
- **Firecracker** — latest release tag from `firecracker-microvm/firecracker` (`resources/guest_configs/`).
- **Linux kernel** — latest `longterm`/`stable` patch on `kernel.org` matching the highest dual-arch (`x86_64` + `aarch64`) guest kernel config shipped by that Firecracker release.
- **Cilium & Helm** — latest upstream releases from `cilium/cilium` and `helm/helm` (with safe fallback defaults and manual override inputs).

It can also be triggered manually with explicit overrides:

```bash
gh workflow run release.yml \
  -f k3s_version=v1.37.4+k3s1 \
  -f firecracker_version=v1.19.0 \
  -f kernel_version=6.18.71 \
  -f cilium_version=1.20.6 \
  -f helm_version=v3.22.2
```

The workflow:

- Builds `amd64` and `arm64` rootfs images in AlmaLinux 10 containers and publishes
  `almalinux10-k3s-<version>-amd64.ext4` and `almalinux10-k3s-<version>-arm64.ext4`
  under a `k3s-<version>` release.
- Builds and publishes the paired kernels (`vmlinux-<kernel>-k8s-amd64` and
  `Image-<kernel>-k8s-arm64`) once under the `kernel-v<kernel>` prerelease;
  later image releases reuse those assets.
- Uploads `manifest.json` (one image), `index.json` (all published versions),
  and `SHA256SUMS`.
- Marks the newest K3s release as GitHub's latest release, which keeps the
  LatticeVE controller's default catalog URL current:
  `https://github.com/LatticeVE/LatticeVE-k3s-images/releases/latest/download/index.json`.

The LatticeVE controller reads `index.json`, upserts global official templates
with the rootfs URL/SHA-256 and kernel metadata, and uses those templates
automatically when a cluster requests a matching K3s version. No manual
template upload is required.

To generate a manifest locally for a manually built pair:

```bash
K3S_VERSION=v1.37.4+k3s1 \
ROOTFS_PATH=/tmp/fc-build/almalinux10-k3s-v1.37.4-k3s1-amd64.ext4 \
ROOTFS_URL=https://downloads.example.net/k3s/almalinux10-k3s-v1.37.4-k3s1-amd64.ext4 \
KERNEL_VERSION=6.1.155 \
KERNEL_PATH=/tmp/fc-kernel/vmlinux-6.1.155-k8s \
KERNEL_URL=https://downloads.example.net/k3s/vmlinux-6.1.155-k8s \
  ./generate-manifest.sh > manifest.json
```

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).
