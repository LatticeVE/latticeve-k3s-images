#!/bin/bash
set -euo pipefail

# Generate the LatticeVE K3s image catalog manifest for one architecture release.
#
# Required:
#   K3S_VERSION      K3s release (for example v1.37.4+k3s1)
#   ROOTFS_PATH      Path to the built ext4 rootfs image
#   ROOTFS_URL       Public HTTPS URL where the rootfs image will be published
#   KERNEL_VERSION   Kernel version (for example 6.18.71)
#   KERNEL_PATH      Path to the built Firecracker kernel (vmlinux or Image)
#   KERNEL_URL       Public HTTPS URL where the kernel will be published
# Optional:
#   ARCH             CPU architecture: amd64 or arm64 (default: amd64)
#   TEMPLATE_NAME    Template name (default: almalinux10-k3s-<version>-<arch>)
#   TEMPLATE_OS_TYPE Template OS type (default: linux)
#   MINIMUM_CPUS     Minimum vCPUs (default: 1)
#   MINIMUM_MEMORY_BYTES Minimum memory in bytes (default: 536870912)
#   CILIUM_VERSION   Embedded Cilium version (default: 1.20.6)
#   HELM_VERSION     Embedded Helm version (default: v3.22.2)

for required in K3S_VERSION ROOTFS_PATH ROOTFS_URL KERNEL_VERSION KERNEL_PATH KERNEL_URL; do
    if [ -z "${!required:-}" ]; then
        echo "missing required environment variable: $required" >&2
        exit 1
    fi
done

for required_file in ROOTFS_PATH KERNEL_PATH; do
    if [ ! -f "${!required_file}" ]; then
        echo "${required_file} does not exist: ${!required_file}" >&2
        exit 1
    fi
done

ARCH="${ARCH:-amd64}"
case "$ARCH" in
    amd64|arm64) ;;
    *)
        echo "unsupported ARCH: $ARCH (must be amd64 or arm64)" >&2
        exit 1
        ;;
esac

if ! command -v jq >/dev/null 2>&1; then
    echo "generate-manifest.sh requires jq" >&2
    exit 1
fi

TAG_VERSION="${K3S_VERSION//+/-}"
TEMPLATE_NAME="${TEMPLATE_NAME:-almalinux10-k3s-${TAG_VERSION}-${ARCH}}"
TEMPLATE_OS_TYPE="${TEMPLATE_OS_TYPE:-linux}"
MINIMUM_CPUS="${MINIMUM_CPUS:-1}"
MINIMUM_MEMORY_BYTES="${MINIMUM_MEMORY_BYTES:-536870912}"
CILIUM_VERSION="${CILIUM_VERSION:-1.20.6}"
HELM_VERSION="${HELM_VERSION:-v3.22.2}"

file_size() {
    stat -c%s "$1" 2>/dev/null || stat -f%z "$1"
}

rootfs_size=$(file_size "$ROOTFS_PATH")
if [ "$rootfs_size" -le 0 ] || [ $((rootfs_size % 512)) -ne 0 ]; then
    echo "rootfs size must be a positive multiple of 512 bytes: $rootfs_size" >&2
    exit 1
fi

rootfs_sha256=$(sha256sum "$ROOTFS_PATH" | awk '{print $1}')
kernel_sha256=$(sha256sum "$KERNEL_PATH" | awk '{print $1}')
kernel_size=$(file_size "$KERNEL_PATH")

jq -n \
    --arg k3s_version "$K3S_VERSION" \
    --arg format "firecracker_ext4" \
    --arg arch "$ARCH" \
    --arg name "$TEMPLATE_NAME" \
    --arg os_type "$TEMPLATE_OS_TYPE" \
    --argjson minimum_cpus "$MINIMUM_CPUS" \
    --argjson minimum_memory_bytes "$MINIMUM_MEMORY_BYTES" \
    --arg rootfs_url "$ROOTFS_URL" \
    --arg rootfs_sha256 "$rootfs_sha256" \
    --argjson rootfs_size "$rootfs_size" \
    --arg kernel_version "$KERNEL_VERSION" \
    --arg kernel_url "$KERNEL_URL" \
    --arg kernel_sha256 "$kernel_sha256" \
    --argjson kernel_size "$kernel_size" \
    --arg cilium_version "$CILIUM_VERSION" \
    --arg helm_version "$HELM_VERSION" \
    '{
        schema: 1,
        images: [
            {
                k3s_version: $k3s_version,
                arch: $arch,
                format: $format,
                name: $name,
                os_type: $os_type,
                minimum_cpus: $minimum_cpus,
                minimum_memory_bytes: $minimum_memory_bytes,
                rootfs: {
                    url: $rootfs_url,
                    sha256: $rootfs_sha256,
                    size_bytes: $rootfs_size
                },
                kernel: {
                    version: $kernel_version,
                    url: $kernel_url,
                    sha256: $kernel_sha256,
                    size_bytes: $kernel_size
                },
                cilium_version: $cilium_version,
                helm_version: $helm_version
            }
        ]
    }'
