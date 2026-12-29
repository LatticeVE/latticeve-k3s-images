# LatticeVE-k3s-images

Build tooling for Firecracker-compatible Linux kernels and AlmaLinux 10 rootfs images that run LatticeVE managed K3s clusters with Cilium.

The image tooling is designed for the LatticeVE controller and host agent: Firecracker microVMs boot an ext4 rootfs, read cluster configuration from MMDS, start K3s, install Cilium, and return the kubeconfig to the controller.

## Contents

- `build-kernel.sh` — Downloads a Linux kernel source and Firecracker CI config, enables K3s/Cilium networking and BTF options, and builds `vmlinux-<version>-k8s`.
- `build-almalinux10.sh` — Builds an AlmaLinux 10 ext4 rootfs with K3s, Helm, the Cilium chart, and LatticeVE bootstrap services.
- `k3s-bootstrap` — First-boot service that reads the K3s role, version, token, server URL, CNI, and node metadata from Firecracker MMDS and configures the K3s run command.
- `cilium-bootstrap` — Installs the embedded Cilium Helm chart on the initial K3s server when `cni = "cilium"` in MMDS.
- `latticeve-k3s-callback.go` — Posts the server kubeconfig to the controller callback URL; uses `controller_ca` from MMDS when present and falls back to the system CA bundle.

## Requirements

Both build scripts generate `x86_64`/`amd64` artifacts and must run on an `x86_64` Linux host.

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

The script defaults to `KVER=6.1.155` and writes `vmlinux-${KVER}-k8s` under `WORK` (default `/tmp/fc-kernel`). Override `KVER` or `WORK` as needed:

```sh
WORK=/var/tmp/latticeve-images KVER=6.1.155 ./build-kernel.sh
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

The output is `almalinux10-k3s-${K3S_VERSION}-amd64.ext4` in `WORK`. The image includes systemd units for `k3s-bootstrap`, `k3s`, `latticeve-k3s-callback`, and `cilium-bootstrap`.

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
- Build artifacts are intentionally local and are not committed to this repository.

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE).
