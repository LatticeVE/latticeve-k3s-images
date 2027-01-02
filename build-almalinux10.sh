#!/bin/bash
set -euo pipefail

UNAME_M="$(uname -m)"
case "$UNAME_M" in
    x86_64)
        ARCH="amd64"
        K3S_ASSET="k3s"
        ;;
    aarch64)
        ARCH="arm64"
        K3S_ASSET="k3s-arm64"
        ;;
    *)
        echo "build-almalinux10.sh supports x86_64 and aarch64 hosts (got $UNAME_M)" >&2
        exit 1
        ;;
esac

K3S_VERSION="${K3S_VERSION:-v1.37.4+k3s1}"
HELM_VERSION="${HELM_VERSION:-v3.22.2}"
CILIUM_VERSION="${CILIUM_VERSION:-1.20.6}"
EXTRA_PACKAGES="${EXTRA_PACKAGES:-}"
OVERLAY_DIR="${OVERLAY_DIR:-}"
CUSTOM_HOOK="${CUSTOM_HOOK:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$SCRIPT_DIR}"
mkdir -p "$WORK"
R="$WORK/rootfs"
TAG_VERSION="${K3S_VERSION//+/-}"
OUT="${OUT:-$WORK/almalinux10-k3s-${TAG_VERSION}-${ARCH}.ext4}"
K3S_BIN="$WORK/k3s-${K3S_VERSION}-${ARCH}"
HELM_TGZ="$WORK/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
CILIUM_TGZ="$WORK/cilium-${CILIUM_VERSION}.tgz"
CALLBACK_BIN="$WORK/latticeve-k3s-callback-${ARCH}"

download() {
    local url="$1" dest="$2" tmp
    tmp="$(mktemp "${dest}.tmp.XXXXXX")"
    if ! curl -fL --connect-timeout 10 --retry 3 -o "$tmp" "$url"; then
        rm -f "$tmp"
        return 1
    fi
    mv -f "$tmp" "$dest"
}

if [ ! -f "$K3S_BIN" ]; then
    download "https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION/+/%2B}/${K3S_ASSET}" "$K3S_BIN"
    chmod +x "$K3S_BIN"
fi
if [ ! -f "$HELM_TGZ" ]; then
    download "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" "$HELM_TGZ"
fi
if [ ! -f "$CILIUM_TGZ" ]; then
    download "https://helm.cilium.io/cilium-${CILIUM_VERSION}.tgz" "$CILIUM_TGZ"
fi
if [ ! -x "$CALLBACK_BIN" ] || [ "$SCRIPT_DIR/latticeve-k3s-callback.go" -nt "$CALLBACK_BIN" ]; then
    if ! command -v go >/dev/null 2>&1; then
        echo "missing $CALLBACK_BIN; build the callback with Go:" >&2
        echo "  CGO_ENABLED=0 GOOS=linux GOARCH=${ARCH} go build -trimpath -o $CALLBACK_BIN $SCRIPT_DIR/latticeve-k3s-callback.go" >&2
        exit 1
    fi
    CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" go build -trimpath -ldflags="-s -w" -o "$CALLBACK_BIN" "$SCRIPT_DIR/latticeve-k3s-callback.go"
    chmod +x "$CALLBACK_BIN"
fi

rm -rf "$R"
mkdir -p "$R"

BASE_PACKAGES=(
    almalinux-release
    systemd
    iproute
    curl-minimal
    e2fsprogs
    nfs-utils
    iptables-nft
    nftables
    ca-certificates
    util-linux
    findutils
    procps-ng
    grep
    gawk
    sed
    tar
    gzip
    shadow-utils
    coreutils
    hostname
)
if [ -n "$EXTRA_PACKAGES" ]; then
    read -r -a extra_pkg_array <<< "$EXTRA_PACKAGES"
    BASE_PACKAGES+=("${extra_pkg_array[@]}")
fi

dnf --installroot="$R" --releasever=10 --setopt=install_weak_deps=False -y install "${BASE_PACKAGES[@]}"

mkdir -p "$R/usr/local/bin" "$R/usr/local/libexec/latticeve" "$R/usr/local/share/latticeve" "$R/etc/systemd/system/multi-user.target.wants" "$R/sys/fs/bpf"
install -m0755 "$K3S_BIN" "$R/usr/local/bin/k3s"
ln -sf /usr/local/bin/k3s "$R/usr/local/bin/kubectl"
helm_dir="$(mktemp -d)"
trap 'rm -rf "$helm_dir"' EXIT
tar -xzf "$HELM_TGZ" -C "$helm_dir" "linux-${ARCH}/helm"
install -m0755 "$helm_dir/linux-${ARCH}/helm" "$R/usr/local/bin/helm"
install -m0644 "$CILIUM_TGZ" "$R/usr/local/share/latticeve/cilium.tgz"
install -m0755 "$CALLBACK_BIN" "$R/usr/local/bin/latticeve-k3s-callback"
install -m0755 "$SCRIPT_DIR/k3s-bootstrap" "$R/usr/local/libexec/latticeve/k3s-bootstrap"
install -m0755 "$SCRIPT_DIR/cilium-bootstrap" "$R/usr/local/libexec/latticeve/cilium-bootstrap"

cat > "$R/etc/fstab" <<'EOF'
/dev/vda / ext4 defaults 0 1
bpffs /sys/fs/bpf bpf defaults 0 0
EOF

cat > "$R/etc/systemd/system/k3s-bootstrap.service" <<'EOF'
[Unit]
Description=LatticeVE k3s Firecracker MMDS Bootstrap
After=network.target
Before=k3s.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=360s
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/libexec/latticeve/k3s-bootstrap

[Install]
WantedBy=multi-user.target
EOF

cat > "$R/etc/systemd/system/k3s.service" <<'EOF'
[Unit]
Description=Lightweight Kubernetes (k3s)
After=k3s-bootstrap.service
Requires=k3s-bootstrap.service

[Service]
Type=exec
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/run/k3s/run
Restart=always
RestartSec=3
KillMode=process
Delegate=yes
TasksMax=infinity
LimitNOFILE=1048576
LimitNPROC=infinity
LimitCORE=infinity

[Install]
WantedBy=multi-user.target
EOF

cat > "$R/etc/systemd/system/latticeve-k3s-callback.service" <<'EOF'
[Unit]
Description=LatticeVE k3s Kubeconfig Callback
After=k3s.service

[Service]
Type=simple
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/bin/latticeve-k3s-callback
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

cat > "$R/etc/systemd/system/cilium-bootstrap.service" <<'EOF'
[Unit]
Description=LatticeVE Cilium CNI Bootstrap
After=k3s.service
Wants=k3s.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=900s
StandardOutput=journal+console
StandardError=journal+console
ExecStart=/usr/local/libexec/latticeve/cilium-bootstrap

[Install]
WantedBy=multi-user.target
EOF

ln -sf /etc/systemd/system/k3s-bootstrap.service "$R/etc/systemd/system/multi-user.target.wants/k3s-bootstrap.service"
ln -sf /etc/systemd/system/k3s.service "$R/etc/systemd/system/multi-user.target.wants/k3s.service"
ln -sf /etc/systemd/system/latticeve-k3s-callback.service "$R/etc/systemd/system/multi-user.target.wants/latticeve-k3s-callback.service"
ln -sf /etc/systemd/system/cilium-bootstrap.service "$R/etc/systemd/system/multi-user.target.wants/cilium-bootstrap.service"
ln -sf /dev/null "$R/etc/systemd/system/serial-getty@ttyS0.service"
ln -sf /dev/null "$R/etc/systemd/system/serial-getty@ttyAMA0.service"
ln -sf /dev/null "$R/etc/systemd/system/getty@tty1.service"

mkdir -p "$R/etc/sysctl.d"
cat > "$R/etc/sysctl.d/99-k3s.conf" <<'EOF'
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 512
net.ipv4.ip_forward = 1
net.bridge.bridge-nf-call-iptables = 1
EOF

if [ -n "$OVERLAY_DIR" ]; then
    if [ ! -d "$OVERLAY_DIR" ]; then
        echo "OVERLAY_DIR does not exist or is not a directory: $OVERLAY_DIR" >&2
        exit 1
    fi
    cp -a "$OVERLAY_DIR/." "$R/"
    if [ -d "$OVERLAY_DIR/etc/pki/ca-trust/source/anchors" ]; then
        chroot "$R" update-ca-trust extract >/dev/null 2>&1 || true
    fi
fi

if [ -n "$CUSTOM_HOOK" ]; then
    if [ ! -f "$CUSTOM_HOOK" ]; then
        echo "CUSTOM_HOOK does not exist: $CUSTOM_HOOK" >&2
        exit 1
    fi
    ARCH="$ARCH" K3S_VERSION="$K3S_VERSION" HELM_VERSION="$HELM_VERSION" CILIUM_VERSION="$CILIUM_VERSION" \
        bash "$CUSTOM_HOOK" "$R"
fi

chroot "$R" passwd -l root >/dev/null 2>&1 || true
: > "$R/etc/machine-id"
rm -rf "$R/var/cache/dnf" "$R/var/log/"* "$R/tmp/"*
dnf --installroot="$R" clean all >/dev/null 2>&1 || true

content_kb=$(du -sk "$R" | cut -f1)
rootfs_kb=$(( (content_kb * 125 / 100 + 65536 + 3) / 4 * 4 ))
rm -f "$OUT"
mke2fs -q -t ext4 -b 4096 -O ^orphan_file,^metadata_csum_seed -d "$R" "$OUT" "${rootfs_kb}K"
block_size=$(dumpe2fs -h "$OUT" 2>/dev/null | awk -F: '/^Block size:/ {gsub(/[[:space:]]/, "", $2); print $2}')
if [ "$block_size" != "4096" ]; then
    echo "expected 4096-byte ext4 block size in $OUT, got '${block_size:-unknown}'" >&2
    exit 1
fi
ls -lh "$OUT"
