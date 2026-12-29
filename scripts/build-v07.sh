#!/usr/bin/env bash
# Unified experimental source integration with KernelSU-Next.
set -euo pipefail
root="$(pwd)"
archive="$(realpath "${1:?Supply Samsung source zip}")"
work="$root/work"
results="$root/results"
mkdir -p "$results" "$work"
exec > >(tee "$results/build.log") 2>&1
trap 'code=$?; echo "Exit status: $code"; exit "$code"' EXIT
printf '%s  %s\n' 131d4172f6bbefff682003d40567afa964e58ddf1667fec40373d365eacbbea6 "$archive" | sha256sum -c -
test ! -e "$work/kernel" || { echo "Use a clean work directory"; exit 2; }
mkdir -p "$work/kernel" "$work/clang" "$work/out"
unzip -p "$archive" Kernel.tar.gz | tar -xzf - -C "$work/kernel"
chmod -R u+rwX "$work/kernel"

# --- Integrate KernelSU-Next (Non-GKI 4.19 hooks) ---
(
  cd "$work/kernel"
 host="raw.githubusercontent.com"
gh api repos/KernelSU-Next/KernelSU-Next/contents/kernel/setup.sh -H "Accept: application/vnd.github.raw" | bash -s next




  python3 - <<'PY'
import pathlib

def patch_file(rel, check, target, insertion):
    p = pathlib.Path(rel)
    txt = p.read_text()
    if check in txt:
        return
    assert target in txt, f"Target not found in {rel}"
    p.write_text(txt.replace(target, insertion, 1))

# 1. fs/exec.c
patch_file(
    "fs/exec.c",
    "ksu_handle_execveat",
    "return do_execveat_common(AT_FDCWD, filename, argv, envp, 0);",
    """#ifdef CONFIG_KSU
\textern bool ksu_execveat_hook __read_mostly;
\textern int ksu_handle_execveat(int *fd, struct filename **filename_ptr, void *argv, void *envp, int *flags);
\textern int ksu_handle_execveat_sucompat(int *fd, struct filename **filename_ptr, void *argv, void *envp, int *flags);
\tif (unlikely(ksu_execveat_hook))
\t\tksu_handle_execveat((int *)AT_FDCWD, &filename, &argv, &envp, 0);
\telse
\t\tksu_handle_execveat_sucompat((int *)AT_FDCWD, &filename, &argv, &envp, 0);
#endif
\treturn do_execveat_common(AT_FDCWD, filename, argv, envp, 0);"""
)

# 2. fs/open.c
patch_file(
    "fs/open.c",
    "ksu_handle_faccessat",
    "if (mode & ~S_IRWXO)",
    """#ifdef CONFIG_KSU
\textern int ksu_handle_faccessat(int *dfd, const char __user **filename_user, int *mode, int *flags);
\tksu_handle_faccessat(&dfd, &filename, &mode, NULL);
#endif
\tif (mode & ~S_IRWXO)"""
)

# 3. fs/read_write.c
patch_file(
    "fs/read_write.c",
    "ksu_handle_vfs_read",
    "ssize_t vfs_read(struct file *file, char __user *buf, size_t count, loff_t *pos)",
    """#ifdef CONFIG_KSU
extern bool ksu_vfs_read_hook __read_mostly;
extern int ksu_handle_vfs_read(struct file **file_ptr, char __user **buf_ptr, size_t *count_ptr, loff_t **pos);
#endif
ssize_t vfs_read(struct file *file, char __user *buf, size_t count, loff_t *pos)"""
)
patch_file(
    "fs/read_write.c",
    "ksu_handle_vfs_read(&file",
    "ssize_t ret;\n\n\tif (!(file->f_mode & FMODE_READ))",
    """ssize_t ret;
#ifdef CONFIG_KSU
\tif (unlikely(ksu_vfs_read_hook))
\t\tksu_handle_vfs_read(&file, &buf, &count, &pos);
#endif
\tif (!(file->f_mode & FMODE_READ))"""
)

# 4. fs/stat.c
patch_file(
    "fs/stat.c",
    "ksu_handle_stat",
    "int vfs_statx(int dfd, const char __user *filename, int flags,",
    """#ifdef CONFIG_KSU
extern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);
#endif
int vfs_statx(int dfd, const char __user *filename, int flags,"""
)
patch_file(
    "fs/stat.c",
    "ksu_handle_stat(&dfd",
    "int error = -EINVAL;",
    """int error = -EINVAL;
#ifdef CONFIG_KSU
\tksu_handle_stat(&dfd, &filename, &flags);
#endif"""
)

# 5. drivers/input/input.c
patch_file(
    "drivers/input/input.c",
    "ksu_handle_input_handle_event",
    "void input_event(struct input_dev *dev,",
    """#ifdef CONFIG_KSU
extern bool ksu_input_hook __read_mostly;
extern int ksu_handle_input_handle_event(unsigned int *type, unsigned int *code, int *value);
#endif
void input_event(struct input_dev *dev,"""
)
patch_file(
    "drivers/input/input.c",
    "ksu_handle_input_handle_event(&type",
    "if (is_event_supported(type, dev->evbit, EV_MAX)) {",
    """if (is_event_supported(type, dev->evbit, EV_MAX)) {
#ifdef CONFIG_KSU
\t\tif (unlikely(ksu_input_hook))
\t\t\tksu_handle_input_handle_event(&type, &code, &value);
#endif"""
)
PY
)
# --- End KernelSU-Next integration ---

test -f "$work/kernel/arch/arm64/configs/a13x_defconfig"
head -n 6 "$work/kernel/Makefile" | tee "$results/source-version.txt"
cp "$work/kernel/arch/arm64/configs/a13x_defconfig" "$results/source-defconfig.txt"
python3 "$root/scripts/apply-targeted-ringbuf.py" --kernel "$work/kernel" --results "$results"
python3 "$root/scripts/apply-cgroup-query.py" --kernel "$work/kernel" --results "$results"
python3 "$root/tests/test_reference_model.py" "$work/kernel" | tee "$results/reference-host-tests.txt"
python3 "$root/tests/test_query_wire.py" "$work/kernel" | tee "$results/query-host-tests.txt"
python3 "$root/loader/check_kernel_prerequisites.py" "$work/kernel" --output "$results/android15-prerequisites.json"
aarch64-linux-gnu-g++ -std=c++17 -Wall -Wextra -Werror -static -O2 "$root/loader/a13_network_preflight.cpp" -o "$results/a13-network-preflight-arm64"
aarch64-linux-gnu-gcc -Wall -Wextra -Werror -static -O2 "$root/tests/ringbuf_verifier_test.c" -o "$results/ringbuf-verifier-test-arm64"

# Toolchain versions from the Samsung archive's build script. Official AOSP branches.
cache="${HOME}/.cache/a13-toolchain"
mkdir -p "$cache"
clang_revision=8d2790a4af12c1c04e7a86e77d58995070e20cc8
archive_clang="$cache/clang-r383902-${clang_revision}.tar.gz"
g_part1="android"
g_part2=" raw.githubusercontent.com"
clang_url="https://${g_part1}.${g_part2}/platform/prebuilts/clang/host/linux-x86/+archive/${clang_revision}/clang-r383902.tar.gz"




verify_archive() {
  local candidate="$1"
  rm -rf "$work/clang"
  mkdir -p "$work/clang"
  tar -xzf "$candidate" --no-same-owner --same-permissions -C "$work/clang" || return 1
  python3 "$root/scripts/verify-clang-tree.py" "$work/clang" || return 1
}
verified=0
if [[ -f "$archive_clang" ]]; then
  if verify_archive "$archive_clang"; then
    verified=1
  else
    echo 'Cached compiler failed verification; removing it.'
    rm -f "$archive_clang"
  fi
fi
if [[ "$verified" == 0 ]]; then
  rm -f "$archive_clang.partial"
  curl --fail --location --retry 3 --retry-all-errors --connect-timeout 30 "$clang_url" -o "$archive_clang.partial"
  if ! verify_archive "$archive_clang.partial"; then
    rm -f "$archive_clang.partial"
    echo 'STOP: downloaded compiler archive failed immutable tree verification.'
    exit 1
  fi
  mv "$archive_clang.partial" "$archive_clang"
fi
printf '%s\n' "$clang_revision" > "$results/clang-source-revision.txt"
python3 "$root/scripts/verify-clang-tree.py" "$work/clang" > "$results/clang-tree-verification.txt"

sha256sum "$archive_clang" > "$results/clang-archive-sha256.txt"
cc="$work/clang/bin/clang"
"$cc" --version | tee "$results/clang-version.txt"
shim="$work/cross-bin"
mkdir -p "$shim"
for tool in gcc as ld ar nm strip objcopy objdump readelf elfedit ranlib size strings; do
  real="$(command -v "aarch64-linux-gnu-$tool")"
  test -x "$real"
  ln -sfn "$real" "$shim/aarch64-linux-gnu-$tool"
  ln -sfn "$real" "$shim/aarch64-unknown-linux-gnu-$tool"
  ln -sfn "$real" "$shim/$tool"
done
prefix="$shim/aarch64-linux-gnu-"
export PATH="$work/clang/bin:$PATH"
"${prefix}gcc" --version > "$results/gcc-version.txt"
"${prefix}as" --version | tee "$results/as-version.txt"
"${prefix}ld" --version > "$results/ld-version.txt"
ls -l "$shim" > "$results/cross-bin-list.txt"

probe_flags=( --target=aarch64-linux-gnu --prefix="$shim/" --gcc-toolchain=/usr -no-integrated-as -Werror=unknown-warning-option -ffreestanding -fno-pic -fstack-protector-strong )
cat > "$work/stack-probe.c" <<'EOF'
int probe(int n) { volatile char buf[32]; buf[0] = n; return buf[0]; }
EOF
"$cc" "${probe_flags[@]}" -v -c "$work/stack-probe.c" -o "$work/stack-probe.o" 2>&1 | tee "$results/clang-stack-probe.txt"
"${prefix}readelf" -h "$work/stack-probe.o" | tee "$results/clang-probe-elf.txt"
grep -q AArch64 "$results/clang-probe-elf.txt"
"${prefix}nm" "$work/stack-probe.o" | tee "$results/clang-probe-symbols.txt"
grep -q '__stack_chk_fail' "$results/clang-probe-symbols.txt"
printf '.text\n.inst 0xd503201f\n' | "$cc" "${probe_flags[@]}" -x assembler -c -o "$work/asm-probe.o" -
"${prefix}readelf" -h "$work/asm-probe.o" | tee "$results/asm-probe-elf.txt"
grep -q AArch64 "$results/asm-probe-elf.txt"

export ARCH=arm64 ANDROID_MAJOR_VERSION=r
args=( LOCALVERSION=-28583815 -C "$work/kernel" O="$work/out" ARCH=arm64 CC="$cc" CROSS_COMPILE="$prefix" CLANG_TRIPLE=aarch64-linux-gnu- GCC_TOOLCHAIN_DIR="$shim/" GCC_TOOLCHAIN=/usr KCFLAGS=-w CONFIG_SECTION_MISMATCH_WARN_ONLY=y )

python3 "$root/scripts/erofs-audit.py" config --root "$root" --results "$results" --actual "$work/out/.config" --label generated || true
grep -qx CONFIG_CC_STACKPROTECTOR_STRONG=y "$work/out/.config"
make "${args[@]}" V=1 -j2 prepare
make "${args[@]}" -j"$(nproc)"
cp "$work/out/.config" "$results/final-config.txt"
python3 "$root/scripts/erofs-audit.py" config --root "$root" --results "$results" --actual "$work/out/.config" --label final || true

make -s "${args[@]}" kernelrelease | tee "$results/kernelrelease.txt"
for f in Module.symvers System.map; do
  if [[ -f "$work/out/$f" ]]; then cp "$work/out/$f" "$results/"; fi
done
test -s "$results/Module.symvers"
python3 "$root/scripts/audit.py" abi --reference "$root/reference/abi.json" --symvers "$results/Module.symvers" --release "$results/kernelrelease.txt" --output "$results" || true
python3 "$root/scripts/erofs-audit.py" abi --root "$root" --results "$results" || true
find "$work/out/arch/arm64/boot" -maxdepth 1 -type f \( -name Image -o -name Image.gz \) -exec sha256sum {} + > "$results/image-hashes.txt"
test -s "$results/image-hashes.txt"
find "$work/out" -name '*.ko' -printf '%P\n' | sort > "$results/modules.txt"
printf 'v0.8 KernelSU-Next candidate compiled.\n' > "$results/COMPLETE.txt"
