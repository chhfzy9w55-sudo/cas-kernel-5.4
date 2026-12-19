#!/bin/bash
# ============================================================================
# build_ak3_ksu419.sh — 构建 AK3_KSU_419.zip
#
# 用法: ./build_ak3_ksu419.sh <Image> <AK3_TEMPLATE_DIR> <OUT_ZIP>
#
# 设计: 动态替换路线
#   AK3 在设备端 dump 原厂 boot 分区 → 用 magiskboot unpack → 只替换 kernel
#   → repack → 回写 boot 分区。
#   因此原厂 v2 header / page_size 4096 / 原厂 cmdline / 原厂 ramdisk /
#   原厂 DTB 全部原样保留, 无需在 PC 侧重算 header id 或 AVB footer。
#
# 安全边界 (已在模板中逐项核实):
#   do.modules=0        -> do_modules() 提前 return, 不写 /data/adb
#   debugging() 门控     -> 仅在 zip 名以 -debugging 结尾或存在 .ak3-debugging 时
#                          才写 $DIR (Recovery 下 = zip 所在目录), 正常包名不触发
#   anykernel.sh 调 flash_boot (非 write_boot) -> 不触发 flash_generic dtbo
#   #flash_dtbo 已注释    -> 完全不碰 dtbo 分区
#   magiskboot dtb patch 已禁用 -> 不改 DTB 内 verity/avb 属性
#   包内不含任何 dtb/dtbo 文件
# ============================================================================
set -euo pipefail

IMG=${1:?path to kernel Image}
TPL=${2:?path to AK3 template dir}
# 转绝对路径: 脚本会 cd 到 staging 目录, 相对路径会失效
OUT=$(readlink -f "$3" 2>/dev/null || echo "$3")
case "$3" in
    /*) OUT="$3" ;;
    *)  OUT="$(pwd)/$3" ;;
esac
IMG=$(readlink -f "$IMG")
TPL=$(readlink -f "$TPL")

die() { echo "[FATAL] $*" >&2; exit 1; }
say() { echo "[AK3] $*"; }

[ -f "$IMG" ] || die "Image not found: $IMG"
[ -f "$TPL/anykernel.sh" ] || die "template missing anykernel.sh"
[ -d "$TPL/tools" ] || die "template missing tools/"

IMG_SIZE=$(stat -c%s "$IMG")
IMG_SHA=$(sha256sum "$IMG" | awk '{print $1}')
say "Image: $IMG ($IMG_SIZE B)"
say "Image SHA256: $IMG_SHA"

# 4.19 aarch64 Image 头部校验
# 偏移 0x38 为 magic, 原始字节序为 "ARM\x64" -> 41 52 4d 64
# (已用原厂 forensic/kernel 实测确认, 勿按大端误判)
MAGIC=$(dd if="$IMG" bs=1 skip=56 count=4 2>/dev/null | od -A n -t x1 | tr -d ' \n')
say "Image arm64 magic @0x38: $MAGIC"
[ "$MAGIC" = "41524d64" ] || die "unexpected arm64 Image magic ($MAGIC), expected 41524d64 (ARM\\x64)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
say "staging: $WORK"

cp -a "$TPL/." "$WORK/"
cd "$WORK"

# --- 1. 清空原 Image, 换入新 Image ---
for d in kernels/aosp kernels/miui; do
    mkdir -p "$d"
    rm -f "$d"/*
    cp "$IMG" "$d/Image"
done
say "Image installed into kernels/aosp and kernels/miui"

# --- 2. 包内严禁出现 dtb / dtbo 文件 ---
BAD=$(find . -type f \( -iname '*.dtb' -o -iname '*.dtbo' -o -name 'dtbo.img' \) | grep -v '^./tools/' || true)
if [ -n "$BAD" ]; then
    echo "$BAD"
    die "dtb/dtbo files present in package"
fi
say "no dtb/dtbo payload in package (verified)"

# --- 3. anykernel.sh 关键设置断言 ---
grep -q '^do.modules=0' anykernel.sh   || die "do.modules must be 0"
grep -q '^BLOCK=boot' anykernel.sh     || die "BLOCK must be boot"
grep -q '^flash_boot' anykernel.sh     || die "must call flash_boot directly"
if grep -qE '^[[:space:]]*flash_dtbo[[:space:]]*;' anykernel.sh; then
    die "flash_dtbo must stay commented out"
fi
if grep -qE '^[[:space:]]*write_boot[[:space:]]*;' anykernel.sh; then
    die "must not call write_boot (it would flash dtbo)"
fi
say "anykernel.sh gating assertions: PASS"

# --- 4. 更新 kernel.string 标识 ---
sed -i 's/^kernel.string=.*/kernel.string=KernelSU (cas 4.19.81, non-GKI built-in)/' anykernel.sh
say "kernel.string updated"

# --- 5. 记录构建元信息 ---
{
    echo "AK3_KSU_419 build metadata"
    echo "built_utc   : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "image_path  : $IMG"
    echo "image_size  : $IMG_SIZE"
    echo "image_sha256: $IMG_SHA"
    echo "kernel_base : 4.19.81 (MiCode cas-q-oss, b286e90108628643abec72c90deefbd1c17c4f94)"
    echo "defconfig   : arch/arm64/configs/vendor/cas_user_defconfig"
    echo "ksu         : tiann/KernelSU v1.0.0 (built-in / non-GKI)"
    echo "route       : AK3 dynamic kernel replacement (boot partition only)"
} > KSU419_BUILD_INFO.txt

# --- 6. 打包 (排除 .git / 备份文件) ---
rm -f "$OUT"
zip -r -q "$OUT" . -x '.git/*' '*.bak' '*.p10bak' '*~'
say "package written: $OUT"

# --- 7. 产物校验 ---
echo "-------------------------------------------------------------------"
echo "package size : $(stat -c%s "$OUT") B"
echo "package sha256: $(sha256sum "$OUT" | awk '{print $1}')"
echo "contents (Image/dtb check):"
unzip -l "$OUT" | grep -E 'Image|dtb|dtbo' || true
echo "-------------------------------------------------------------------"
say "done"