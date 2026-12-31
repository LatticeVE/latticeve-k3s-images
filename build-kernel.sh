#!/bin/bash
set -euo pipefail

UNAME_M="$(uname -m)"
case "$UNAME_M" in
    x86_64)
        ARCH="amd64"
        MAKE_TARGET="vmlinux"
        ;;
    aarch64)
        ARCH="arm64"
        MAKE_TARGET="Image"
        ;;
    *)
        echo "build-kernel.sh supports x86_64 and aarch64 hosts (got $UNAME_M)" >&2
        exit 1
        ;;
esac

WORK="${WORK:-/tmp/fc-kernel}"
KVER="${KVER:-6.18.71}"
FIRECRACKER_VERSION="${FIRECRACKER_VERSION:-v1.19.0}"
KMAJOR="${KVER%%.*}"
KSERIES="${KVER%.*}"
mkdir -p "$WORK"
cd "$WORK"

download() {
    local url="$1" dest="$2" tmp
    tmp="$(mktemp "${dest}.tmp.XXXXXX")"
    if ! curl -fL --connect-timeout 10 --retry 3 -o "$tmp" "$url"; then
        rm -f "$tmp"
        return 1
    fi
    mv -f "$tmp" "$dest"
}

if [ ! -f "linux-${KVER}.tar.xz" ]; then
    download "https://cdn.kernel.org/pub/linux/kernel/v${KMAJOR}.x/linux-${KVER}.tar.xz" "linux-${KVER}.tar.xz"
fi
CONFIG_FILE="microvm-kernel-ci-${UNAME_M}-${KSERIES}.config"
if [ ! -f "$CONFIG_FILE" ]; then
    download "https://raw.githubusercontent.com/firecracker-microvm/firecracker/${FIRECRACKER_VERSION}/resources/guest_configs/${CONFIG_FILE}" "$CONFIG_FILE"
fi

if [ ! -d "linux-${KVER}" ]; then
    tar -xf "linux-${KVER}.tar.xz"
fi

cd "linux-${KVER}"
cp "$WORK/$CONFIG_FILE" .config

./scripts/config --disable DEBUG_INFO_NONE

for cfg in \
    MODULES DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT DEBUG_INFO_BTF \
    NF_TABLES NF_TABLES_INET NF_TABLES_IPV4 NF_TABLES_IPV6 NF_TABLES_NETDEV \
    NFT_CT NFT_NAT NFT_MASQ NFT_REDIR NFT_REJECT NFT_REJECT_IPV4 NFT_REJECT_IPV6 NFT_REJECT_INET \
    NFT_COMPAT NFT_NUMGEN NFT_HASH NFT_LIMIT NFT_LOG NFT_COUNTER \
    NFT_FIB NFT_FIB_IPV4 NFT_FIB_IPV6 NFT_FIB_INET NFT_SOCKET NFT_TPROXY NFT_TUNNEL NFT_QUEUE \
    NF_CONNTRACK_NETLINK NETFILTER_NETLINK NETFILTER_NETLINK_HOOK \
    NETFILTER_XT_MARK NETFILTER_XT_MATCH_MARK NETFILTER_XT_TARGET_MARK \
    NETFILTER_XT_CONNMARK NETFILTER_XT_TARGET_CONNMARK NETFILTER_XT_MATCH_CONNMARK \
    NETFILTER_XT_TARGET_CT NETFILTER_XT_TARGET_NOTRACK \
    NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_STATISTIC NETFILTER_XT_MATCH_MULTIPORT \
    NETFILTER_XT_MATCH_RECENT NETFILTER_XT_MATCH_STATE NETFILTER_XT_MATCH_LIMIT \
    NETFILTER_XT_MATCH_PHYSDEV NETFILTER_XT_MATCH_CGROUP NETFILTER_XT_MATCH_IPVS \
    NETFILTER_XT_MATCH_SET NETFILTER_XT_MATCH_TCPMSS NETFILTER_XT_MATCH_SCTP \
    NETFILTER_XT_MATCH_OWNER NETFILTER_XT_TARGET_CHECKSUM \
    IP_SET IP_SET_HASH_IP IP_SET_HASH_NET IP_SET_HASH_IPPORT IP_SET_HASH_IPPORTIP IP_SET_HASH_IPPORTNET IP_SET_LIST_SET \
    VXLAN DUMMY GENEVE NET_CLS_BPF NET_ACT_BPF NET_SCH_INGRESS \
    BPF_JIT BPF_JIT_ALWAYS_ON BPF_EVENTS \
    NET_ACT_MIRRED NET_SCH_FQ NET_SCH_FQ_CODEL \
    IP_NF_RAW IP6_NF_RAW NETLINK_DIAG UNIX_DIAG \
    NETFILTER_XT_TARGET_TPROXY NETFILTER_XT_MATCH_SOCKET CRYPTO_USER_API_HASH
do
    ./scripts/config --enable "$cfg"
done

make olddefconfig
for req in MODULES BPF_JIT DEBUG_INFO_BTF BPF_SYSCALL CGROUP_BPF NET_CLS_ACT NET_CLS_BPF NET_ACT_BPF NET_ACT_MIRRED NET_SCH_INGRESS NET_SCH_FQ VXLAN NF_TABLES IP_NF_RAW IP6_NF_RAW NETFILTER_XT_TARGET_CT NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MARK NETFILTER_XT_MATCH_STATISTIC IP_SET; do
    grep -q "^CONFIG_${req}=y$" .config || { echo "MISSING CONFIG_${req}=y" >&2; exit 1; }
done

# Newer glibc (C23 const-preserving strchr) can trigger -Werror=discarded-qualifiers
# inside older kernel host tools builds.
sed -i 's/-Werror/-Wno-error/g' tools/lib/bpf/Makefile tools/bpf/resolve_btfids/Makefile 2>/dev/null || true
make -j"$(nproc)" HOSTCFLAGS="-Wno-error=discarded-qualifiers" "$MAKE_TARGET"

readelf -SW vmlinux | grep '\.BTF'

if [ "$ARCH" = "amd64" ]; then
    OUT_FILE="$WORK/vmlinux-${KVER}-k8s-amd64"
    cp vmlinux "$OUT_FILE"
    strip --strip-debug "$OUT_FILE"
    readelf -SW "$OUT_FILE" | grep '\.BTF'
else
    OUT_FILE="$WORK/Image-${KVER}-k8s-arm64"
    cp arch/arm64/boot/Image "$OUT_FILE"
fi

ls -lh "$OUT_FILE"
