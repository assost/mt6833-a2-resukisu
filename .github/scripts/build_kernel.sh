#!/bin/bash
set -euo pipefail

MODE="${1:-resukisu}"
case "${MODE}" in
    stock|resukisu) ;;
    *) echo "Usage: $0 [stock|resukisu]" >&2; exit 2 ;;
esac
export ARCH=arm64 SUBARCH=arm64 LLVM=1 LLVM_IAS=1
export CROSS_COMPILE=aarch64-linux-gnu-
export CC=clang LD=ld.lld AR=llvm-ar NM=llvm-nm
export OBJCOPY=llvm-objcopy OBJDUMP=llvm-objdump READELF=llvm-readelf
export STRIP=llvm-strip HOSTCC=clang HOSTLD=ld.lld
export PATH="${GITHUB_WORKSPACE:-$(pwd)}/clang/bin:${PATH}"
# Keep known legacy diagnostics visible; real compile/link errors remain fatal.
export KCFLAGS="-Wno-error=strict-prototypes -Wno-error=unused-variable -Wno-error=unused-function"
# Match the factory A2 banner so uname and /proc/version do not expose a custom build.
export KBUILD_BUILD_USER=root
export KBUILD_BUILD_HOST=dg02-pool06-kvm35
export KBUILD_BUILD_TIMESTAMP='Wed Jan 10 19:57:24 CST 2024'
export KBUILD_BUILD_VERSION=1
export TMPDIR="$(pwd)/.build-deps"
mkdir -p "${TMPDIR}" out

if [ "${MODE}" = resukisu ] && grep -Eq '^[[:space:]]*select[[:space:]]+IKCONFIG_PROC[[:space:]]*$' drivers/misc/mediatek/Kconfig.default; then
    echo "MTK Kconfig still forces IKCONFIG_PROC; rooted build would expose /proc/config.gz" >&2
    exit 1
fi

# Bind the seven drivers into this Image before compilation.
python3 .github/scripts/integrate_builtin_connectivity.py
# Patch the restored vendor alias without changing the pinned vendor cache.
python3 .github/scripts/fix_process_reclaim.py --root . --out out

make O=out k6833v1_64_k419_defconfig
# Trust the factory public module certificate while preserving forced verification.
cp .github/certs/factory-modules.pem certs/factory-modules.pem
scripts/config --file out/.config --set-str SYSTEM_TRUSTED_KEYS certs/factory-modules.pem
make O=out olddefconfig
cp out/.config out/kernel.config
python3 .github/scripts/verify_factory_config.py "${MODE}"
python3 - "${MODE}" <<'PY'
import json
import sys
from pathlib import Path

mode = sys.argv[1]
config = set(Path("out/.config").read_text().splitlines())
required = ["CONFIG_LTO_CLANG=y", "CONFIG_CFI_CLANG=y"]
if mode == "resukisu":
    required += ['CONFIG_KSU=y', 'CONFIG_KSU_SUSFS=y', 'CONFIG_KSU_SUSFS_SUS_PATH=y', 'CONFIG_KSU_SUSFS_SUS_MOUNT=y', 'CONFIG_KSU_SUSFS_SUS_KSTAT=y', 'CONFIG_KSU_SUSFS_SPOOF_UNAME=y', 'CONFIG_KSU_SUSFS_ENABLE_LOG=y', 'CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS=y', 'CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG=y', 'CONFIG_KSU_SUSFS_OPEN_REDIRECT=y', 'CONFIG_KSU_SUSFS_SUS_MAP=y']
    if "CONFIG_IKCONFIG_PROC=y" in config:
        raise SystemExit("CONFIG_IKCONFIG_PROC must stay disabled in rooted builds")
    if "# CONFIG_IKCONFIG_PROC is not set" not in config:
        raise SystemExit("CONFIG_IKCONFIG_PROC disable marker missing")
elif "CONFIG_KSU=y" in config:
    raise SystemExit("stock baseline unexpectedly enables KSU")
missing = [value for value in required if value not in config]
if missing:
    raise SystemExit("missing required configuration: " + ", ".join(missing))
for rejected in ("CONFIG_KSU_SUSFS_SUS_SU=y",):
    if rejected in config:
        raise SystemExit("SUSFS option is outside this phase: " + rejected)
if "CONFIG_KSU_TRACEPOINT_HOOK=y" in config:
    raise SystemExit("unexpected tracepoint hook configuration")
manifest = Path(".build-deps/vendor-restore-manifest.json")
vendor = json.loads(manifest.read_text())
Path("out/vendor-restore-manifest.json").write_text(json.dumps(vendor, indent=2))
Path("out/build-validation.json").write_text(json.dumps({"mode": mode, "required": required, "config_passed": True}, indent=2))
print("configuration validated:", mode, ", ".join(required))
PY
{
    git rev-parse HEAD
    if [ "${MODE}" = resukisu ]; then
        git -C KernelSU rev-parse HEAD
        grep 'SUSFS_VERSION "v2.4.0"' include/linux/susfs.h
        grep -F "BakaSU" KernelSU/kernel/Kbuild
        test ! -f fs/susfs_api_compat.c
        sha256sum fs/susfs.c include/linux/susfs.h include/linux/susfs_def.h
        grep -n 'susfs_start_sdcard_monitor_fn\|susfs_run_extra_works\|susfs_set_hide_sus_mnts_for_non_su_procs' fs/susfs.c
        for source in mm/memory.c fs/proc/task_mmu.c; do
            grep -n "SUSFS_IS_INODE_SUS_MAP" "${source}"
        done
        grep -n "susfs_is_avc_log_spoofing_enabled" security/selinux/avc.c
        ! grep -q "ksu_selinux_hide_running" security/selinux/hooks.c
        grep -n "susfs_symbol_is_hidden" kernel/kallsyms.c
        grep -n "^# CONFIG_IKCONFIG_PROC is not set$" out/kernel.config
    fi
} > out/integration-evidence.txt

# Reject loader-incompatible vDSO metadata before the full kernel build.
make O=out -j2 V=1 vdso_prepare 2>&1 | tee out/vdso-build.log
python3 .github/scripts/verify_vdso.py --elf out/arch/arm64/kernel/vdso/vdso.so.dbg --output out/vdso-early-validation.json

# Android.mk / kenv.mk select Image.gz. Stock DTBO is retained on the device;
# building all OEM overlays would additionally require external DWS generation.
make O=out -k -j2 Image.gz 2>&1 | tee out/build.log
cp out/.config out/kernel.config
test "$(stat -c %s out/arch/arm64/boot/Image.gz)" -gt 1048576
sha256sum out/arch/arm64/boot/Image.gz > out/kernel.sha256
python3 .github/scripts/verify_vdso.py --elf out/arch/arm64/kernel/vdso/vdso.so --image-gz out/arch/arm64/boot/Image.gz --output out/vdso-validation.json
ls -lh out/arch/arm64/boot/Image.gz

# Preserve evidence that the drivers are linked into this exact Image.
make O=out modules.builtin
llvm-objcopy --strip-debug out/vmlinux out/vmlinux.symbols
python3 .github/scripts/verify_builtin_connectivity.py --mode "${MODE}" --nm llvm-nm

if [ "${MODE}" = resukisu ]; then
    # The factory banner must be byte-for-byte compatible with the stock uname/version strings.
    grep -Fq '#define LINUX_COMPILE_BY "root"' out/include/generated/compile.h
    grep -Fq '#define LINUX_COMPILE_HOST "dg02-pool06-kvm35"' out/include/generated/compile.h
    grep -Fq '#define UTS_VERSION "#1 SMP PREEMPT Wed Jan 10 19:57:24 CST 2024"' out/include/generated/compile.h
    # Full SELinux hide path must be selected, not the SUSFS 2.3 simplified fallback.
    ! grep -q 'selinux_hide manual hook found' out/build.log
    grep -q 'my_write_context' out/vmlinux.symbols
    grep -q 'my_sel_open_handle_status' out/vmlinux.symbols
    grep -q 'my_write_access' out/vmlinux.symbols
    grep -q 'will initialize on first status open' KernelSU/kernel/feature/selinux_hide/selinux_hide.c
    grep -q 'bool is_app = ksu_get_uid_t(current_uid()) >= 10000' KernelSU/kernel/feature/selinux_hide/selinux_hide_auto.c
    ! grep -q '^CONFIG_IKCONFIG_PROC=y' out/kernel.config
fi

# Recheck the exact source overlay after compilation before publishing evidence.
python3 .github/scripts/fix_process_reclaim.py --root . --out out
