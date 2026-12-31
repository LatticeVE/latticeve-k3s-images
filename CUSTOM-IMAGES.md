# Building Custom User K3s Images for LatticeVE

LatticeVE supports both **Official K3s Catalog** images (auto-built and SHA-256 verified by `LatticeVE-k3s-images`) and **user-built custom K3s templates** (global or project-private). Custom images are useful when you need corporate root CAs, private container registry mirrors (`registries.yaml`), air-gapped image tarballs, extra OS packages, or a different base distribution.

---

## 1. Custom Firecracker K3s Image (`firecracker_ext4`) — Recommended

Firecracker microVMs do not run cloud-init at boot; K3s, Helm, Cilium, and the LatticeVE MMDS bootstrap units must be baked into the ext4 rootfs. The easiest standardized approach is to run `build-almalinux10.sh` with the built-in customization hooks.

### Customization hooks

`build-almalinux10.sh` supports three optional environment variables:

| Variable | Purpose | Example |
| --- | --- | --- |
| `EXTRA_PACKAGES` | Space-separated AlmaLinux 10 RPM packages installed via `dnf` | `EXTRA_PACKAGES="jq htop tcpdump open-iscsi"` |
| `OVERLAY_DIR` | Directory tree copied verbatim onto the rootfs (`cp -a`). If `etc/pki/ca-trust/source/anchors/` is present, `update-ca-trust extract` runs automatically. | `OVERLAY_DIR=$PWD/my-overlay` |
| `CUSTOM_HOOK` | Path to a shell script executed as `bash "$CUSTOM_HOOK" "$ROOTFS_DIR"` right before cleanup and `mke2fs`. Receives `ARCH`, `K3S_VERSION`, `HELM_VERSION`, and `CILIUM_VERSION`. | `CUSTOM_HOOK=$PWD/customize.sh` |

### Example: corporate CA + private registry mirror + extra packages

1. Prepare an overlay directory:

```bash
mkdir -p overlay/etc/pki/ca-trust/source/anchors \
         overlay/etc/rancher/k3s

cp /path/to/corp-root-ca.crt overlay/etc/pki/ca-trust/source/anchors/

cat > overlay/etc/rancher/k3s/registries.yaml <<'EOF'
mirrors:
  docker.io:
    endpoint:
      - "https://registry.internal.example.com"
EOF
```

*(For air-gapped clusters, also place K3s/Cilium image tarballs under `overlay/var/lib/rancher/k3s/agent/images/`.)*

2. Optional `customize.sh` hook:

```bash
#!/bin/bash
set -euo pipefail
ROOTFS="$1"
# Example: tune sysctl or enable an extra unit
cat > "$ROOTFS/etc/sysctl.d/99-custom.conf" <<'EOF'
vm.max_map_count = 262144
EOF
```

3. Build the ext4 image inside an AlmaLinux 10 container (run on `x86_64` for `amd64`, or `aarch64` for `arm64`):

```bash
mkdir -p "$PWD/out"
docker run --rm --privileged \
  -v "$PWD:/src:ro" \
  -v "$PWD/out:/work" \
  -e K3S_VERSION="v1.37.4+k3s1" \
  -e EXTRA_PACKAGES="jq htop" \
  -e OVERLAY_DIR="/src/overlay" \
  -e CUSTOM_HOOK="/src/customize.sh" \
  almalinux:10 bash -lc '
    set -euo pipefail
    dnf -y install dnf-plugins-core tar gzip curl e2fsprogs findutils util-linux golang jq shadow-utils
    WORK=/work /src/build-almalinux10.sh
  '
```

The output file is `out/almalinux10-k3s-v1.37.4-k3s1-<arch>.ext4` (512-byte aligned, ready for LatticeVE upload).

### Building from another Linux distribution (MMDS contract)

If you build a `firecracker_ext4` image from a non-AlmaLinux distro (for example Debian or Ubuntu), your rootfs must satisfy the LatticeVE Firecracker contract:

1. **Filesystem**: ext4 formatted without `orphan_file` / `metadata_csum_seed` if targeting older host `e2fsprogs`, size aligned to 512-byte sectors, mounted at `/` (`/dev/vda`).
2. **Pre-installed binaries**:
   - `/usr/local/bin/k3s` (exact version matching `k3s_version` in MMDS) and `kubectl` symlink
   - `/usr/local/bin/helm` and `/usr/local/share/latticeve/cilium.tgz` (when using Cilium CNI)
   - `/usr/local/bin/latticeve-k3s-callback` (compiled from `latticeve-k3s-callback.go`)
   - `/usr/local/libexec/latticeve/k3s-bootstrap` and `cilium-bootstrap`
3. **Systemd units enabled under `multi-user.target.wants`**:
   - `k3s-bootstrap.service` (reads `role`, `k3s_version`, `token`, `server`, `cni`, `node_name`, `init`, `tls_san`, `node_ip` from Firecracker MMDS at `http://169.254.169.254`, writes `/run/k3s/token` and `/run/k3s/run`)
   - `k3s.service` (`Requires=k3s-bootstrap.service`, executes `/run/k3s/run`)
   - `latticeve-k3s-callback.service` (posts kubeconfig to the HTTPS `callback` URL in MMDS using `callback_token` and optional `controller_ca`)
   - `cilium-bootstrap.service` (installs Cilium from `/usr/local/share/latticeve/cilium.tgz` on the initial server when `cni == "cilium"`)
4. **Kernel & sysctl**: Mount `bpffs` at `/sys/fs/bpf` and enable `net.ipv4.ip_forward = 1`. Host agents automatically supply the paired Firecracker guest kernel (or host default Firecracker kernel for custom templates).

---

## 2. Custom KVM K3s Image (`raw`)

For **KVM (`libvirt`)** K3s clusters, LatticeVE configures nodes via **cloud-init** at first boot, so any standard cloud-init Linux `raw` image (AlmaLinux, Rocky, Ubuntu, Debian) works out of the box as long as it includes:

- `cloud-init`, `systemd`, `curl`, `ca-certificates`, `iptables` / `nftables`, and `tar`
- A raw disk image whose size is a multiple of 512 bytes (convert qcow2 with `qemu-img convert -f qcow2 -O raw source.qcow2 target.raw`)

If you want faster boots or air-gapped KVM clusters, pre-bake `/usr/local/bin/k3s`, `/etc/rancher/k3s/registries.yaml`, and your CA certificates into the VM, shut it down cleanly, and use **Instances → Create template from VM** (or upload the `.raw` image directly).

---

## 3. Registering & Using Your Custom K3s Template in LatticeVE

Register the template globally (system admin) or inside a project, setting **`k3s_version`** so LatticeVE recognizes it as a K3s upgrade target:

```bash
# 1. Register template metadata (project-scoped example)
TPL_ID=$(curl -fsS -X POST \
  -H "Authorization: Bearer $LATTICEVE_API_KEY" \
  -H "Content-Type: application/json" \
  "$LATTICEVE_URL/api/v1/projects/$PROJECT_ID/templates" \
  -d '{
    "name": "corp-k3s-v1.37.4-amd64",
    "image_ref": "custom://corp-k3s-v1.37.4-amd64",
    "os_type": "linux",
    "format": "firecracker_ext4",
    "architecture": "amd64",
    "k3s_version": "v1.37.4+k3s1",
    "minimum_cpus": 2,
    "minimum_memory_bytes": 2147483648
  }' | jq -r '.template.id')

# 2. Upload the built ext4 (or raw) image into Secondary Storage
curl -fsS -X POST \
  -H "Authorization: Bearer $LATTICEVE_API_KEY" \
  -H "Content-Type: application/octet-stream" \
  --data-binary @out/almalinux10-k3s-v1.37.4-k3s1-amd64.ext4 \
  "$LATTICEVE_URL/api/v1/projects/$PROJECT_ID/templates/$TPL_ID/import"
```

Alternatively, pass `source_url` (and optional `source_sha256`) during step 1 to let the controller download and verify the image asynchronously.

Once the template reaches **`ready`**:
- **Create cluster**: Select it under **Compute → Kubernetes → Create cluster** (filtered automatically to matching runtime format and CPU architecture).
- **Guided Upgrade**: Templates tagged with `k3s_version` appear in the **Target version** dropdown as `(Custom)`, or can be selected explicitly under **Template override**.
- **Scale or upgrade**: Leave **Template** on **Auto** to use official K3s catalog images, or pick your custom template when changing `k3s_version`.
