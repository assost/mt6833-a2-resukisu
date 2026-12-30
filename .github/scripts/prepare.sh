#!/bin/bash
set -euo pipefail

ROOT="$(pwd)"
echo "kernel root: ${ROOT}"
MODE="${1:-resukisu}"
case "${MODE}" in
    stock|resukisu) ;;
    *) echo "Usage: $0 [stock|resukisu]" >&2; exit 2 ;;
esac
DEPS="${ROOT}/.build-deps"
mkdir -p "${DEPS}"
export TMPDIR="${DEPS}"

# Preserve the official shared vendor layout and all hardware feature macros.
MODULES_COMMIT="dd93a63de24dec560639b88d8328d4be7100a60d"
MODULES_DIR="$(mktemp -d "${DEPS}/oppo-mt6833-modules.XXXXXX")"
git -C "${MODULES_DIR}" init -q
git -C "${MODULES_DIR}" config core.autocrlf false
git -C "${MODULES_DIR}" remote add origin https://github.com/oppo-source/android_kernel_modules_oppo_mt6833.git
git -C "${MODULES_DIR}" sparse-checkout init --cone
git -C "${MODULES_DIR}" sparse-checkout set vendor/oplus \
    vendor/mediatek/kernel_modules/connectivity/common \
    vendor/mediatek/kernel_modules/connectivity/connfem \
    vendor/mediatek/kernel_modules/connectivity/wlan/adaptor \
    vendor/mediatek/kernel_modules/connectivity/wlan/core/gen4m \
    vendor/mediatek/kernel_modules/connectivity/bt/mt66xx \
    vendor/mediatek/kernel_modules/connectivity/gps \
    vendor/mediatek/kernel_modules/connectivity/fmradio
git -C "${MODULES_DIR}" fetch --depth 1 --filter=blob:none origin "${MODULES_COMMIT}"
git -C "${MODULES_DIR}" checkout --detach FETCH_HEAD
test "$(git -C "${MODULES_DIR}" rev-parse HEAD)" = "${MODULES_COMMIT}"
printf '%s\n' "${MODULES_DIR}" > "${DEPS}/connectivity-source.txt"
python3 "${ROOT}/.github/scripts/restore_vendor_sources.py" "${MODULES_DIR}" all
python3 "${ROOT}/.github/scripts/fix_missing_vendor.py" --restored-vendor
# Use the configuration extracted from the working factory boot, then apply only root integration changes.
cp "${ROOT}/.github/scripts/factory-boot.config" "${ROOT}/arch/arm64/configs/k6833v1_64_k419_defconfig"
if [ "${MODE}" = stock ]; then
    echo "official vendor sources prepared; stock feature configuration preserved"
    exit 0
fi

# Real SUSFS v2.4.0, backported to the pinned A2 4.19 source tree.
RESUKISU_COMMIT="4ccbfff022d30158990098e915066f10dc273534"
SUSFS_COMMIT="10182e277155b9b9f3875f1578711ab87da3c991"
curl -fLSs "https://raw.githubusercontent.com/Baka-SU/BakaSU/${RESUKISU_COMMIT}/kernel/setup.sh" | bash -s -- "${RESUKISU_COMMIT}"
test "$(git -C KernelSU rev-parse HEAD)" = "${RESUKISU_COMMIT}"
SUSFS_DIR="$(mktemp -d "${DEPS}/susfs24.XXXXXX")"
git -C "${SUSFS_DIR}" init -q
git -C "${SUSFS_DIR}" remote add origin https://gitlab.com/simonpunk/susfs4ksu.git
git -C "${SUSFS_DIR}" fetch --depth 1 origin "${SUSFS_COMMIT}"
git -C "${SUSFS_DIR}" checkout --detach FETCH_HEAD
test "$(git -C "${SUSFS_DIR}" rev-parse HEAD)" = "${SUSFS_COMMIT}"
grep -q '#define SUSFS_VERSION "v2.4.0"' "${SUSFS_DIR}/kernel_patches/include/linux/susfs.h"
cp -a "${SUSFS_DIR}/kernel_patches/fs/." fs/
cp -a "${SUSFS_DIR}/kernel_patches/include/linux/." include/linux/
git apply --whitespace=nowarn "${ROOT}/.github/scripts/susfs-2.4-core.patch"
git apply --whitespace=nowarn "${ROOT}/.github/scripts/a2-susfs-2.3.patch"
git apply --whitespace=nowarn "${ROOT}/.github/scripts/priority-uid-hooks-v24.patch"
git apply --whitespace=nowarn "${ROOT}/.github/scripts/selinux_status_late_init.patch"
# BakaSU must use its full auto SELinux-hide path, not the SUSFS 2.3 manual fallback.
if grep -q "ksu_selinux_hide_running" security/selinux/hooks.c; then
    echo "unexpected SELinux manual-hide marker; BakaSU would choose the simplified path" >&2
    exit 1
fi
test -f KernelSU/kernel/feature/selinux_hide/selinux_hide_auto.c
grep -q "fake status will initialize on first status open" KernelSU/kernel/feature/selinux_hide/selinux_hide.c
grep -q "bool is_app = ksu_get_uid_t(current_uid()) >= 10000" KernelSU/kernel/feature/selinux_hide/selinux_hide_auto.c
grep -q "susfs_symbol_is_hidden" kernel/kallsyms.c
python3 "${ROOT}/.github/scripts/fix_missing_vendor.py" --restored-vendor
python3 "${ROOT}/.github/scripts/configure_susfs23.py"
if grep -Eq '^[[:space:]]*select[[:space:]]+IKCONFIG_PROC[[:space:]]*$' drivers/misc/mediatek/Kconfig.default; then
    echo "MTK Kconfig still forces IKCONFIG_PROC" >&2
    exit 1
fi
echo "SUSFS source commit: ${SUSFS_COMMIT}; version v2.4.0; A2 4.19 port"
sha256sum fs/susfs.c include/linux/susfs.h include/linux/susfs_def.h
