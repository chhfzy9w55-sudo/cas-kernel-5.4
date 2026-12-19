# cas 4.19 内核 + KernelSU 集成（non-GKI 内置模式）

交付物：`AK3_KSU_419.zip` + SHA256 + 刷入/回滚说明

---

## 1. 基线事实（已逐项实测确认）

| 项目 | 实测值 | 取证方式 |
|---|---|---|
| 内核源码 | MiCode/Xiaomi_Kernel_OpenSource `cas-q-oss` | `git ls-remote` |
| 源码 commit | `b286e90108628643abec72c90deefbd1c17c4f94` | `git ls-remote` |
| 源码版本 | **4.19.81** | `Makefile` VERSION/PATCHLEVEL/SUBLEVEL |
| 原厂 defconfig | `arch/arm64/configs/vendor/cas_user_defconfig`（749 行） | 目录枚举 + `grep -c ''` |
| defconfig SHA256 | `fc692beb8fa4433556c613c9d9686e0321f497db7cc22edfe0313db3710a8683` | `sha256sum` |
| 原厂 build 工具链 | `clang` + `ld.lld`，`clang-r365631c`（≈clang 10） | `build.config.common` |
| **原厂实机运行内核** | **4.19.157-canary-20251005-ge80c50889**，proton clang 12.0.0 | `strings forensic/kernel` |
| 原厂 boot header | v2 / page 4096 / kernel_addr 32768 / dtb_size 1603572 | `forensic/header` + 解析 |

> ⚠️ **基线差异（重要）**：MiCode 开源分支是 **4.19.81**，而原厂实机运行的是 **4.19.157**。
> 两者 sublevel 相差 76。开源分支不含原厂后续 76 个 sublevel 的修补。
> 这属于已知风险，见 §6。

---

## 2. KernelSU 版本选择（关键决策）

**选用 `tiann/KernelSU v1.0.0`，不用 master。**

理由（实测取证）：

| 对比项 | master (aa2bf79f) | v1.0.0 |
|---|---|---|
| `docs/zh/guide/how-to-integrate-for-non-gki.md` | **不存在**（`docs/zh/` 整个目录已移除，`docs/` 仅剩 README 系列 13 个文件） | 该 tarball 的 `docs/` 同样**仅含 13 个 README 文件、无 `zh/` 目录**（实测 `ls docs/`），故文档无法作为集成分步依据 |
| 集成形态 | **仅 LKM**（`kernel/Makefile` 用 `KDIR`/`KMI`，`setup.sh` 只针对 GKI `common/drivers`） | **内置 tristate**，`Kconfig` 仅 `depends on OVERLAY_FS` |
| 4.19 适配 | 大量 `KERNEL_VERSION(6,x,0)` 分支，最低版本门槛不明确 | `kernel_compat.h` 显式覆盖 **4.15+**，无 4.19 不兼容分支 |

> 结论：任务书提到的 non-GKI 文档在当前 master 已被上游移除，KSU 已转向 LKM-only。
> 4.19 非 GKI **内置**集成必须用保留内置支持的 v1.0.0 形态。
> `v1.0.0` 源码目录结构（`ksu.c` / `core_hook.c` / `kernel_compat.h` / `export_symbol.txt`）即传统内置形态。

### 2.1 v1.0.0 与 4.19 的兼容性逐项核实

| 依赖点 | 4.19.81 实况 | 判定 |
|---|---|---|
| `kallsyms_lookup_name` 导出 | `kernel/kallsyms.c:176 EXPORT_SYMBOL_GPL` ✅ | **可用**（5.7 才移除导出） |
| 钩子方式 | 全部走 `register_kprobe`（`prctl`/`vfs_rename`/`execve`/`read`/`input_event`/`faccessat`/`newfstatat`/`pts_unix98_lookup`） | 需 `CONFIG_KPROBES` |
| `CONFIG_KSU` Kconfig 依赖 | 仅 `OVERLAY_FS`（原厂 `CONFIG_OVERLAY_FS=y` 已有） | **满足** |
| `kernel_compat.h` 版本门槛 | 只对 4.9/4.14 特判，4.19 走通用路径 | **兼容** |
| `export_symbol.txt` | `register_kprobe` / `unregister_kprobe` | 内置编译无需 |
| `__arm64_sys_*` 符号 | `syscall_wrapper.h` 标准 `__arm64_sys_##sname` | **存在** |

### 2.2 v1.0.0 版本号硬编码

上游 `kernel/Makefile` 用 `git rev-list --count HEAD` 算版本：
```
KSU_GIT_VERSION := $(shell cd $(srctree)/$(src); git rev-list --count HEAD)
$(eval KSU_VERSION=$(shell expr 10000 + $(KSU_GIT_VERSION) + 200))
... else $(warning ...); ccflags-y += -DKSU_VERSION=16
```
tarball 无 `.git` → 回落 `KSU_VERSION=16`，管理器侧判定过旧。
集成脚本已改为硬编码 `KSU_VERSION=12000`（对应 v1.0.0），并断言写入成功。

---

## 3. 集成改动清单（共 6 个文件，零越界）

脚本：`scripts/integrate_ksu_419.sh`（已在真实 4.19.81 树实跑验证，日志见 `integration.log`）

| # | 文件 | 改动 | 行数 |
|---|---|---|---|
| 1 | `drivers/kernelsu/` | 新增目录，拷贝 KSU v1.0.0 kernel 源码（267 KB） | 新增 |
| 2 | `drivers/Makefile` | 追加 `obj-$(CONFIG_KSU) += kernelsu/` | +1 |
| 3 | `drivers/Kconfig` | `endmenu` 前插入 `source "drivers/kernelsu/Kconfig"` | +1 |
| 4 | `fs/exec.c` | `do_execveat_common` 入口插入 `ksu_handle_execveat` 调用 + extern 声明 | +10 |
| 5 | `fs/open.c` | `faccessat` syscall 前插入 `ksu_handle_faccessat` extern 声明 | +4 |
| 6 | `fs/stat.c` | `newfstatat` syscall 前插入 `ksu_handle_stat` extern 声明 | +4 |
| 7 | `vendor/cas_user_defconfig` | 追加 4 行 CONFIG（`KALLSYMS_ALL` 原厂已有，值相同不产生 diff） | +4 |

### 3.1 fs/exec.c 实际插入内容（diff 实录）

```diff
@@ -1858,11 +1858,21 @@
+#ifdef CONFIG_KSU
+extern int ksu_handle_execveat(int *fd, struct filename **filename_ptr,
+				void *argv, void *envp, int *flags);
+#endif
+
 static int do_execveat_common(int fd, struct filename *filename,
 			      struct user_arg_ptr argv,
 			      struct user_arg_ptr envp,
 			      int flags)
 {
+#ifdef CONFIG_KSU
+	ksu_handle_execveat(&fd, &filename, &argv, &envp, &flags);
+#endif
+
 	return __do_execve_file(fd, filename, argv, envp, flags, NULL);
 }
```

**语义核实**：`do_execveat_common` 在 4.19.81 中 `argv`/`envp` 是**按值传的结构体**，
`&argv` 取到的是栈副本地址。已 `grep` 核实 KSU 源码中**不存在**
`*filename_ptr = ` / `*argv = ` / `*envp = ` / `*flags = ` 的写回赋值
（`kernel/` 下仅 `sucompat.c:210` 有 `int *flags = (int *)&PT_REGS...` 这种局部指针定义）。
因此按值传递无副作用，与上游 AOSP 语义一致。

**未使用 goto**：该函数体只有一条 `return`，若前置跳转标签会使后续声明跨越标签，
触发 gnu89 风格的 `-Wdeclaration-after-statement`。故改为 `#ifdef` 条件块。

### 3.2 defconfig 实际改动（纯追加，原厂 749 行零删除）

```diff
@@ -747,3 +747,7 @@
 CONFIG_XLOGCHAR=y
 CONFIG_MILLET=y
 CONFIG_MI_RECLAIM=y
+CONFIG_KSU=y
+CONFIG_KPROBES=y
+CONFIG_KPROBE_EVENTS=y
+CONFIG_KALLSYMS=y
```

> 原厂 defconfig 第 42 行已有 `CONFIG_KALLSYMS_ALL=y`；第 667 行 `CONFIG_EXT4_FS=y`；
> 第 676 行 `CONFIG_OVERLAY_FS=y`；第 688 行 `CONFIG_SECURITY=y`；第 72 行 `CONFIG_COMPAT=y`。
> 这些 KSU 所需依赖**原厂已全部满足**，无需额外改动。

---

## 4. 打包路线：AK3 动态替换（按你的指示）

放弃手工重打包 boot.img，改走 **AnyKernel3 动态替换**。

### 4.1 为什么这条路线更安全

AK3 在**设备端**执行：dump 原厂 boot 分区 → `magiskboot unpack` → 替换 kernel → `repack` → 回写 boot 分区。
因此原厂 **v2 header / page_size 4096 / 原厂 cmdline / 原厂 ramdisk / 原厂 DTB / AVB 追加结构全部天然原样保留**，
无需在 PC 侧重算 header id 或 AVB footer。

### 4.2 手工重打包路线为何被放弃（实测发现的结构问题）

对原厂 `boot_orig.img`（134217728 B）做 AVB 结构探测，发现：

```
offset 39112932 : "AVB0"   ← 镜像主体内的 vbmeta
offset 39061393 : "AVBf"   ← 镜像主体内的 footer
offset 43544576 : "AVB0"   ← 分区末尾追加的 vbmeta
offset 134217664: "AVBf"   ← 分区末尾追加的 footer（P-64）
```

即原厂 boot.img 尾部带 **AVB 追加数据块**，且总量按分区大小 128 MB 对齐。
手工重打包只产出 43,544,576 B 的裸 boot 内容，**丢失 AVB 追加块与分区尾部对齐**，
这与此前 Skyward 线 `v26` 卡 Fastboot 的根因属同一类问题（bootloader 阶段 AVB 校验失败）。

> 结论：在拿不到 vbmeta 签名私钥的前提下，手工重打包无法安全重建 AVB 结构；
> AK3 动态替换是唯一既能满足「原厂结构原样」又能完成 kernel 替换的可行路线。

### 4.3 AK3 模板安全审计（逐项核实，全部 PASS）

模板：`ak3_cas_build/`（既有已验证模板），打包脚本：`scripts/build_ak3_ksu419.sh`

| 风险点 | 门控条件 | 判定 |
|---|---|---|
| 写 `/data/adb`、`make_ext4fs`/`mke2fs` | `do.modules=0` → `do_modules()` 首行 `return 1` | **阻断** |
| `debugging()` 无条件写 `$DIR`（Recovery 下 = zip 所在目录） | zip 名以 `-debugging` 结尾 或 存在 `/tmp/.ak3-debugging` 等标记文件 | **不触发**（包名 `AK3_KSU_419`） |
| `write_boot` 内含 `flash_generic dtbo` | 模板调用 `flash_boot`（直接调用，非 `write_boot`） | **不触发** |
| `flash_dtbo` | 已注释为 `#flash_dtbo;` | **不触发** |
| `magiskboot dtb patch`（改 DTB verity/avb） | 源码内已 `# DISABLED` | **不执行** |
| 包内 dtb/dtbo 文件 | 打包脚本断言 `find *.dtb/*.dtbo` 必须为空 | **已断言 PASS** |
| `BLOCK` | `BLOCK=boot`（只写 boot 分区） | **确认** |

打包脚本内置断言（任一不满足即 abort）：
```
grep -q '^do.modules=0'   anykernel.sh   || die
grep -q '^BLOCK=boot'     anykernel.sh   || die
grep -q '^flash_boot'     anykernel.sh   || die
grep -qE '^\s*flash_dtbo\s*;' anykernel.sh && die   # 必须保持注释
grep -qE '^\s*write_boot\s*;' anykernel.sh && die   # 不允许 write_boot
find *.dtb *.dtbo → 必须为空
Image magic @0x38 必须为 41524d64（ARM\x64，实测原厂 kernel 一致）
```

### 4.4 打包脚本端到端自检（已实跑）

用原厂 kernel（`forensic/kernel`, 39028752 B, SHA256 `bba80cb5…`）作为输入跑完整链路：

```
[AK3] Image arm64 magic @0x38: 41524d64
[AK3] no dtb/dtbo payload in package (verified)
[AK3] anykernel.sh gating assertions: PASS
package size : 56602252 B
package sha256: 914a3ed1b2aa4eef8d33c995b03ef15ea7277b6f7d65fd850878eaee3306efab
contents (Image/dtb check):
 39028752  kernels/aosp/Image
 39028752  kernels/miui/Image
```

> 注意：该自检产物（`AK3_KSU_419_selfcheck.zip`）是**原厂 kernel 的对照包**，
> 仅用于验证打包链路与断言链，**不是** KernelSU 内核，不可刷入。

---

## 5. 构建（CI，非手机端）

工作流：`workflow/build-cas-ksu-419.yml`（10 steps，YAML 已校验可解析）

| Step | 内容 |
|---|---|
| 1 | apt 装依赖（clang/lld/llvm/gcc-aarch64/ccache，5 次重试） |
| 2 | `git clone --depth=1 -b cas-q-oss` 并断言 defconfig 存在 |
| 3 | `curl codeload .../v1.0.0` 拉 KSU，记录 tarball SHA256 |
| 4 | 跑 `integrate_ksu_419.sh`，回显 defconfig / 3 个钩子点 |
| 5 | 构建前配置硬门槛（KSU/KPROBES/KPROBE_EVENTS/KALLSYMS/KALLSYMS_ALL + OVERLAY_FS + EXT4_FS），任一缺失即 fail |
| 6 | `make ARCH=arm64` in-tree 构建，保留完整 `build.log`，失败即 fail |
| 7 | **构建后**复查同一组配置（防 olddefconfig 静默丢弃），并检查 `drivers/kernelsu/*.o` 存在（证明源码真被编译） |
| 8 | Image 内 KSU 符号核验（`kernelsu_init`/`ksu_handle_execveat`/`ksu_handle_prctl`/`/data/adb/ksud`） |
| 9 | 调 `build_ak3_ksu419.sh` 产出 `AK3_KSU_419.zip` |
| 10 | 归档 Image/.config/System.map/modules.builtin/modules.dep/日志/zip |

### 5.1 工具链选择说明

原厂 `build.config.common` 指定 `clang` + `ld.lld` + `clang-r365631c`（≈clang 10）。
CI 使用 ubuntu-22.04 自带 `clang`（14/15）+ `ld.lld`，并设 `LLVM=1` + `CROSS_COMPILE=aarch64-linux-gnu-`。
这与既有 5.4 工作流（clang-14）策略一致。**这是唯一主动偏离原厂工具链的地方**，
若构建出现 clang 版本相关错误，需改为安装 AOSP `clang-r365631c` 预编译包。

### 5.2 构建硬门槛纪律

- 关键 CONFIG 在 **olddefconfig 之后**复查（不能只查 `scripts/config` 修改前结果）
- 构建失败保留完整日志，**禁止通过扩大修改范围强行消除错误**
- **构建 GO ≠ 刷写授权**（Build GO / Flash NO-GO）

---

## 6. 风险与限制（必须阅读）

### R1 — sublevel 基线差异（最高风险）
开源 `cas-q-oss` = **4.19.81**，原厂实机 = **4.19.157**。
开源分支缺少原厂后续 76 个 sublevel 的修补。用 4.19.81 直接构建出的内核，
在 cas 硬件上可能遇到原厂已修复的问题（历史上 5.4 移植线在 UFS/ION/SCM/TEE 上就踩过大量此类坑）。

### R2 — 工具链非原厂
见 §5.1。clang 14/15 vs 原厂 r365631c。

### R3 — KSU 功能未实机验证
内置集成在源码层已核实（kallsyms 导出、Kconfig 依赖、kprobe 符号、版本门槛），
但**未做过任何实机启动或 KSU 功能验证**。管理器侧兼容性亦未验证。

### R4 — `KSU_VERSION=12000` 为硬编码
非上游 git 计算值，需确认管理器 APK 接受该版本号。

### R5 — 未验证项（显式保留 UNKNOWN）
- Image 实际能否在 cas 上启动：**UNKNOWN**
- KSU 管理器能否识别内核：**UNKNOWN**
- 刷入后 dm-verity/AVB 是否被 bootloader 拒绝：**UNKNOWN**（AK3 走 `PATCH_VBMETA_FLAG=auto`，
  若原厂 vbmeta 的 boot digest 校验开启且未修补，可能仍会触发校验失败 → 参考 Skyward `v26` 卡 Fastboot 案例）
- `CONFIG_KPROBES` 引入后对原厂性能/行为的影响：**UNKNOWN**

---

## 7. 刷入说明

前置：设备已解锁 bootloader、已装 Magisk/KernelSU 管理器 APK、已在 Recovery 或 KernelSU Manager 中操作。

```
1. 把 AK3_KSU_419.zip 放入 /sdcard/Download/
2. 核对 SHA256（见 §8），必须完全一致
3. 重启进入 Recovery（或 TWRP）
4. 刷入 AK3_KSU_419.zip
5. 重启系统
6. 检查内核版本：adb shell uname -a   → 应显示 4.19.81 相关版本串
7. 打开 KernelSU 管理器 → 应显示内核已集成
```

> 包名**不得**改为 `*-debugging` 结尾，否则会触发 `debugging()` 写 zip 所在目录。

## 8. 回滚说明

**方式 A（推荐）— 重刷原厂 boot.img**
```
fastboot flash boot  <原厂boot.img>
```
原厂 boot.img 可从官方完整包 `payload.bin` 中提取（`boot` 分区），
或直接使用本工作区已取证的 `forensic/boot_orig.img`
（SHA256 `a8cca10acfdd28ab1cb65280a417e11aefe5bbb3a7276dedbb77b2d053fd5af4`）。

**方式 B — AK3 无自动回滚**
AK3 包本身不含原厂 kernel，回滚必须用方式 A。

**回滚后验证**
```
adb shell uname -a   → 应恢复为 4.19.157-canary-20251005-ge80c50889
```

## 9. 明确禁止的操作（本次交付未触碰）

- ❌ 手机端编译
- ❌ 刷 super / vbmeta
- ❌ 修改 fstab
- ❌ 动 userdata
- ❌ 触碰 dtbo 分区（包内无 dtbo，脚本断言保证）
- ❌ 触碰 dtb（包内无 dtb，脚本断言保证）

---

## 10. 交付物清单

见 `MANIFEST.txt` 与 `SHA256SUMS`。
