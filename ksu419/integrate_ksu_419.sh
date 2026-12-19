#!/bin/bash
# ============================================================================
# integrate_ksu_419.sh
#   基于 cas-q-oss (4.19.81) 源码树集成 KernelSU v1.0.0 (内置模式 / non-GKI)
#
# 用法:  ./integrate_ksu_419.sh <KERNEL_TREE> <KSU_KERNEL_DIR> <KSU_VERSION>
#   KERNEL_TREE    : cas-q-oss 内核树根 (含 arch/ fs/ drivers/)
#   KSU_KERNEL_DIR : KernelSU-1.0.0/kernel 目录 (只读源)
#   KSU_VERSION    : 写入 KSU_VERSION 宏的整数 (无 .git 时必须显式给)
#
# 幂等: 重复执行不会重复追加 Makefile/Kconfig 条目
# 原则: 不改动 defconfig 以外的原厂文件; defconfig 改动仅为追加 CONFIG 行
# ============================================================================
set -euo pipefail

KROOT=${1:?kernel tree}
KSUDIR=${2:?ksu kernel dir}
KSVER=${3:-12000}

die() { echo "[FATAL] $*" >&2; exit 1; }
say() { echo "[INTEG] $*"; }

[ -f "$KROOT/Makefile" ] || die "not a kernel tree: $KROOT"
[ -d "$KSUDIR" ]         || die "not a ksu kernel dir: $KSUDIR"
[ -f "$KSUDIR/Kconfig" ] || die "KSU Kconfig missing"

# ---------------------------------------------------------------------------
# 0. 版本断言: 只对 4.19 树生效, 防止误用
# ---------------------------------------------------------------------------
V=$(awk -F'= *' '/^VERSION/{print $2; exit}' "$KROOT/Makefile")
P=$(awk -F'= *' '/^PATCHLEVEL/{print $2; exit}' "$KROOT/Makefile")
S=$(awk -F'= *' '/^SUBLEVEL/{print $2; exit}' "$KROOT/Makefile")
say "kernel base version: $V.$P.$S"
[ "$V.$P" = "4.19" ] || die "expected 4.19.x tree, got $V.$P.$S"

# ---------------------------------------------------------------------------
# 1. 拷贝 KernelSU 源码到 drivers/kernelsu (自包含, 不依赖外部路径)
# ---------------------------------------------------------------------------
DEST="$KROOT/drivers/kernelsu"
if [ -d "$DEST" ]; then
    say "drivers/kernelsu already exists, refreshing sources"
    rm -rf "$DEST"
fi
mkdir -p "$DEST"
cp -a "$KSUDIR/." "$DEST/"
# 上游 Makefile 用 git rev-list 计算版本号; tarball 无 .git 会导致版本回落
# 到 KSU_VERSION=16 (管理器侧判定为过旧), 因此改为硬编码版本号。
sed -i -E 's/^KSU_GIT_VERSION :=.*$/# KSU_GIT_VERSION disabled (tarball source, no .git)/' "$DEST/Makefile"
sed -i -E "s/^\\\$\(eval KSU_VERSION=.*$/\\\$(eval KSU_VERSION=$KSVER)/" "$DEST/Makefile"
grep -q "KSU_VERSION=$KSVER" "$DEST/Makefile" || die "failed to pin KSU_VERSION"
say "KSU sources copied to drivers/kernelsu (KSU_VERSION=$KSVER)"

# ---------------------------------------------------------------------------
# 2. 挂接 Kbuild
# ---------------------------------------------------------------------------
grep -q 'obj-\$(CONFIG_KSU)' "$KROOT/drivers/Makefile" || \
    printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KROOT/drivers/Makefile"
say "drivers/Makefile: obj-\$(CONFIG_KSU) += kernelsu/"

grep -q 'drivers/kernelsu/Kconfig' "$KROOT/drivers/Kconfig" || \
    sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "$KROOT/drivers/Kconfig"
say "drivers/Kconfig: source drivers/kernelsu/Kconfig"

# ---------------------------------------------------------------------------
# 3. 官方要求的源码钩子 (non-GKI 必需)
# ---------------------------------------------------------------------------
# 3.1 fs/exec.c: 在 do_execveat_common 入口调用 ksu_handle_execveat
EXEC_C="$KROOT/fs/exec.c"
if ! grep -q 'ksu_handle_execveat' "$EXEC_C"; then
    # 声明 + 调用点同时插入, 避免 implicit declaration
    python3 - "$EXEC_C" <<'PYEOF'
import sys
p = sys.argv[1]
src = open(p, encoding='utf-8', errors='surrogateescape').read()
decl = (
    "\n#ifdef CONFIG_KSU\n"
    "extern int ksu_handle_execveat(int *fd, struct filename **filename_ptr,\n"
    "\t\t\t\tvoid *argv, void *envp, int *flags);\n"
    "#endif\n"
)
anchor = "static int do_execveat_common(int fd, struct filename *filename,"
assert anchor in src, "anchor for do_execveat_common not found"
src = src.replace(anchor, decl + "\n" + anchor, 1)
# 说明: KernelSU v1.0.0 的 ksu_handle_execveat 及其两个被调函数
# (ksud.c:ksu_handle_execveat_ksud / sucompat.c:ksu_handle_execveat_sucompat)
# 只读取 *filename_ptr 做路径匹配, 不存在 *filename_ptr = ... 的写回赋值
# (已 grep 核实: kernel/ 下无 *filename_ptr= / *argv= / *envp= / *flags=)。
# 因此此处传 &argv / &envp 取址得到的是栈副本的地址, 无副作用,
# 与 AOSP 上游 fs/exec.c 按值传 struct user_arg_ptr 的语义一致。
# 不使用 goto: 该函数体在 4.19.81 中仅有一条 return 语句, 若在此处前置
# 跳转标签会使 C90/gnu89 风格的后续声明跨越标签, 触发 -Wdeclaration-after-statement。
call = (
    "#ifdef CONFIG_KSU\n"
    "\tksu_handle_execveat(&fd, &filename, &argv, &envp, &flags);\n"
    "#endif\n"
)
# 插入到函数体开头 (第一个 '{' 之后)
idx = src.index(anchor)
brace = src.index('{', idx)
src = src[:brace+1] + "\n" + call + src[brace+1:]
open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
print("[INTEG] fs/exec.c: execveat hook inserted")
PYEOF
else
    say "fs/exec.c already hooked"
fi

# 3.2 fs/open.c: ksu_handle_faccessat
OPEN_C="$KROOT/fs/open.c"
if ! grep -q 'ksu_handle_faccessat' "$OPEN_C"; then
    python3 - "$OPEN_C" <<'PYEOF'
import sys
p = sys.argv[1]
src = open(p, encoding='utf-8', errors='surrogateescape').read()
decl = (
    "\n#ifdef CONFIG_KSU\n"
    "extern int ksu_handle_faccessat(int *dfd, const char __user **filename_user,\n"
    "\t\t\t\tint *mode, int *flags);\n"
    "#endif\n"
)
anchor = "SYSCALL_DEFINE3(faccessat, int, dfd, const char __user *, filename, int, mode)"
assert anchor in src, "faccessat syscall anchor not found"
src = src.replace(anchor, decl + "\n" + anchor, 1)
open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
print("[INTEG] fs/open.c: faccessat hook declared")
PYEOF
else
    say "fs/open.c already hooked"
fi

# 3.3 fs/stat.c: ksu_handle_stat
STAT_C="$KROOT/fs/stat.c"
if ! grep -q 'ksu_handle_stat' "$STAT_C"; then
    python3 - "$STAT_C" <<'PYEOF'
import sys
p = sys.argv[1]
src = open(p, encoding='utf-8', errors='surrogateescape').read()
decl = (
    "\n#ifdef CONFIG_KSU\n"
    "extern int ksu_handle_stat(int *dfd, const char __user **filename_user, int *flags);\n"
    "#endif\n"
)
anchor = "SYSCALL_DEFINE4(newfstatat, int, dfd, const char __user *, filename,"
assert anchor in src, "newfstatat syscall anchor not found"
src = src.replace(anchor, decl + "\n" + anchor, 1)
open(p, 'w', encoding='utf-8', errors='surrogateescape').write(src)
print("[INTEG] fs/stat.c: newfstatat hook declared")
PYEOF
else
    say "fs/stat.c already hooked"
fi

# ---------------------------------------------------------------------------
# 4. defconfig: 追加配置 (保留原厂全部条目)
# ---------------------------------------------------------------------------
DEFCFG="$KROOT/arch/arm64/configs/vendor/cas_user_defconfig"
[ -f "$DEFCFG" ] || die "defconfig not found: $DEFCFG"

add_cfg() {
    local k="$1" v="$2"
    if grep -qE "^${k}=|^# ${k} is not set" "$DEFCFG"; then
        sed -i -E "s|^#? ?${k}[= ].*$|${k}=${v}|" "$DEFCFG"
    else
        printf '%s=%s\n' "$k" "$v" >> "$DEFCFG"
    fi
}

for entry in \
    "CONFIG_KSU y" \
    "CONFIG_KPROBES y" \
    "CONFIG_KPROBE_EVENTS y" \
    "CONFIG_KALLSYMS y" \
    "CONFIG_KALLSYMS_ALL y"
do
    set -- $entry
    add_cfg "$1" "$2"
    say "defconfig: $1=$2"
done

# 清理可能存在的 "is not set" 反向条目 (KSU 相关)
sed -i -E '/^# CONFIG_KSU is not set$/d' "$DEFCFG"

say "integration done"
