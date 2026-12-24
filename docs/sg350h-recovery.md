# SG350H Web 恢复框架（zxboot 极简补丁 + kernel0 initramfs 恢复槽）

状态：**阶段二代码与离线验证已完成（未构建固件、未刷写、未上机）**
分支：`sg350h-recovery`（基于 `next`）

> 本文为 STAR SG350H 的设计与参数。Skyworth SK-D840N（164 MiB UBI / bootmeta block 13 /
> U-Boot `svn308776`）的差异与说明见 [sk-d840n-recovery.md](sk-d840n-recovery.md)。

目标：在 SG350H（ZX279133 / ZWRT）上实现类似第三方 U-Boot 的「系统损坏也能进 Web 刷机」能力，
同时尽量不动原厂 zxboot 的核心引导逻辑：

- **原厂 zxboot** 只做极小补丁：复用 U-Boot 镜像内部空闲 cave 放入约 0.8 KiB 注入代码，
  改两条指令做 hook，实现 bootmeta 计数 + RESET 键触发 + 向 bootargs 注入恢复标记；
  正常启动仍走 `kernel1` + UBI。
- **恢复 Linux（initramfs）** 内完成重活：LAN 192.168.1.1 + DHCP、静态 Web 页面、
  上传 `sysupgrade.bin`、SHA-256 校验、校验镜像并刷写 `kernel1 + UBI`、清引导计数、重启。
- **分区调整**：把原 `ubiconcat0`（32 MiB，原厂 kernel0）改成独立 `recovery` 分区作为恢复槽；
  共享 `ubi` 只保留 `ubiconcat1` 179 MiB；`boot` 去掉只读以便写 bootmeta。

> **用户约束**：在用户明确允许之前，禁止在真实路由器上刷写、串口实测或运行安装脚本。
> 本文所有验证均为离线验证。

---

## 1. 总体流程

```
上电
  │  zxboot（stage-2 补丁）
  ├─ 读 bootmeta（NAND boot 分区 offset 0x160000，块 11，64 字节）并校验 CRC
  ├─ 检查 RESET 键（gpio0.0 active low，约 200 ms 去抖）
  ├─ 判定：w20 = 0 选 kernel0/recovery，w20 = 1 选 kernel1/normal
  │     ├─ bootmeta 无效 → 初始化 tries=1/max=3/flags=0/seq=1 写回，选 normal
  │     ├─ RESET 键按下 → 若 meta 有效则 tries=0/flags=0/seq++ 写回，选 recovery
  │     ├─ flags & 3 或 tries >= max_tries → tries=0/flags=0/seq++ 写回，选 recovery
  │     └─ 否则 → tries++/seq++ 写回，选 normal
  ├─ 原厂槽指针校验：所选槽无效会自动切另一槽并打印 switch to kernel%d
  ├─ 若最终 w20 == 0：向 bootargs 追加 " sg350h.recovery=1 "
  └─ 引导所选槽：normal = kernel1 (FIT) + UBI 179 MiB → ZWRT
                 recovery = kernel0 纯 FIT kernel+initramfs（32 MiB 槽）
             │
             ▼
      恢复 Linux (initramfs, / is rootfs)
             ├─ /etc/init.d/sg350h-recovery 检测 board=star,sg350h 且为 initramfs
             ├─ br-lan = lan1+lan2（fallback 桥接 lan1..lan4）192.168.1.1/24
             ├─ dnsmasq：DHCP 100–249
             ├─ uhttpd：0.0.0.0:80 → /www/recovery（CGI /cgi-bin/recovery）
             │
      浏览器 http://192.168.1.1/
             ├─ 上传 sysupgrade.bin（/tmp/sg350h-recovery/upload.bin，≤64 MiB）
             ├─ 服务端 sha256sum，前端展示
             ├─ 点「开始刷写」→ 后台 flash.sh → sysupgrade -n <img>
             │     ├─ platform.sh：校验 tar/board/kernel slot → 擦写 kernel1 + UBI 179 MiB
             │     └─ 成功后 sg350h_bootmeta_clear() 清 tries → sync → reboot
             └─ 重启后 patched zxboot 正常槽启动新固件；30 s 后 sg350h-boot-ok 再清一次
```

正常系统启动流程：

- `/etc/init.d/sg350h-recovery`：检测到 `/` 不是 `rootfs/tmpfs` 且 cmdline 无 `sg350h.recovery=1`，
  立即返回，不启动 dnsmasq/uhttpd，不接管网络。
- `/etc/init.d/sg350h-boot-ok`（阶段二新增）：仅正常启动时，在后台等待 30 秒后调用
  `sg350h_bootmeta_clear()`，把 bootmeta 的 tries 清零；避免启动早期崩溃被误记成功。

失败/兜底：

- 恢复槽本身若损坏：原厂 BTL/U-Boot 串口仍可用 `tftpboot` + `bootm` 在 RAM 启动 initramfs 修复，
  或通过 BTL xmodem 恢复 boot 分区。
- kernel1 槽头/FIT 无效：原厂已有槽校验会自动切另一个槽；若 kernel0 恢复槽有效则进入恢复系统。
- 正常槽反复启动失败（tries 达 3 次）：自动切 kernel0 进 Web 恢复。
- 恢复环境刷写失败：`sysupgrade` 返回非 0 时**不重启**，日志显示在 Web 页面，可重试。

---

## 2. 分区布局（阶段二 DTS 生效后）

`target/linux/zte/files/arch/arm64/boot/dts/zte/zx279133-star-sg350h.dts`（并行 NAND 与 SPI-NAND 两套分区同步修改）：

| MTD | 偏移/大小 | 阶段二后用途 |
|---|---|---|
| boot | 0x000000 / 2 MiB | ZXIC BootROM 头 + BTL + U-Boot 2021.01（补丁后版本串 `SGUV2.0.0B08`）+ env + bootmeta；去掉 `read-only` |
| recovery（原 kernel0/ubiconcat0） | 0x200000 / 32 MiB | **恢复槽**：纯 FIT kernel+initramfs（`recovery-kernel0.bin` ≤ 31.5 MiB） |
| kernel1 | 0x2200000 / 32 MiB | ZWRT 正常固件 pure-FIT kernel（sysupgrade 写入） |
| others | 0x4200000 / 6 MiB | 原厂只读元数据（含 BootImageNum / ZXICVID） |
| parameter tags | 0x4800000 / 4 MiB | 原厂只读参数 |
| ubiconcat1 | 0x4c00000 / 179 MiB (0x0b300000) | 唯一 UBI 物理载体；经单设备 `mtd-concat` 暴露为虚拟 `ubi` |
| GN25L95_datas | 0xff00000 / 1 MiB | 原厂只读数据 |
| ubi（虚拟） | 179 MiB | dynamic `ubi0:rootfs` SquashFS + `ubi0:rootfs_data` UBIFS overlay |

说明：

- `ubi-concat` / `ubi-concat-spi` 的 `devices` 只保留 `<&ubiconcat1>` / `<&spi_ubiconcat1>`，
  `partition@0` reg 由 `0x0d300000` 改为 `0x0b300000`；节点 label 仍为 `ubi`。
- `mtd_of_concat_probe()` 当前实现只要求 `count > 0`，且 `mtd_concat_create()` 支持 1 个子设备
  （master 上不要求 `num_devs >= 2`）；ECC 元数据传播循环 `for (i = 1; ...)` 在 1 设备时直接跳过，
  不影响功能。无需再改 `264-mtd-of-concat-driver.patch`。
- 现有代码没有其他硬编码 `ubiconcat0` / `0x0d300000` 的依赖；`pon-onus.mk` 的
  `Device/star_sg350h`（`KERNEL_SIZE := 32256k`，kernel1 32 MiB 扣 4 坏块）不变。
- **UBI 缩小影响**：kernel1 上限仍为 31.5 MiB，rootfs squashfs 上限约 168 MiB（当前 9.6 MB），
  不影响 sysupgrade 镜像上限；但 overlay（rootfs_data）由约 190.7 MiB（1575 LEB）降到约 158–160 MiB
  （按 179 MiB = 1432 PEB，扣除 rootfs 76 LEB 与 UBI 内部保留约 34 PEB 估算），仍充足。

### 2.1 首次迁移到 179 MiB UBI（重要）

旧固件的 `ubi` 是 211 MiB（`ubiconcat0 + ubiconcat1`），UBI 卷表/rootfs 位于 `ubiconcat0` 起点的 PEB；
新 DTS 只暴露 `ubiconcat1` 179 MiB，且 kernel0 被恢复槽占用。**不能从旧 211 MiB 系统直接
`sysupgrade` 到新布局后重启**（新内核会找不到旧 UBI 卷表导致根文件系统无法挂载）。

首次迁移必须在 **RAM initramfs**（新固件构建出的 `initramfs.itb`）里进行：

1. 先备份配置：`sysupgrade -b /tmp/backup.tar.gz`（或提前在正常系统备份）。
2. 串口/原厂 U-Boot 用 TFTP 将**新构建的** `zwrt-zte-zx279133-star_sg350h-initramfs.itb`
   加载到内存并 `bootm`（不写 NAND）；确认进入 initramfs shell（此时运行的是新 DTS：179 MiB UBI）。
3. 在 initramfs 中执行安装脚本（仅在拿到用户许可后实机做）：

   ```sh
   sh /usr/share/sg350h-recovery/install.sh \
       --recovery /tmp/zwrt-zte-zx279133-star_sg350h-recovery-kernel0.bin \
       --boot /tmp/SG350H-boot-mtd0-stage2-patched-20261220.bin
   ```

   脚本只在 initramfs 下允许 `--boot`：
   - 校验 recovery 槽镜像（`zte_onu_check_kernel_slot`）；
   - 擦写 `recovery` 分区（kernel0）；
   - 校验 boot 镜像（2 MiB、ZXIC 魔数、`SGUV2.0.0B08`、cave 标记）；
   - **只擦写 boot 擦除块 1/3/6**（块 0 BootROM+BTL 保持原样），不清除其他块；
   - 写 block 11 清零 bootmeta（tries=0/flags=0/valid CRC，2048 B 页镜像）。

4. 仍在该 initramfs 中执行：

   ```sh
   sysupgrade -n /tmp/zwrt-zte-zx279133-star_sg350h-sysupgrade.bin
   ```

   当前 DTS 的 `ubi` 是 179 MiB，sysupgrade 会写 kernel1 + 重建 179 MiB UBI，然后重启。
5. 重启由 patched zxboot 进入新正常固件；之后按需恢复配置备份（`sysupgrade -r` 或手工）。

> 备选（无需串口 TFTP）：先发布一版把 `kernel1` 打成 initramfs pure-FIT 的过渡固件，
> 从旧系统 `sysupgrade` 后由 initramfs RAM 启动，再执行上面的 install + sysupgrade 两步。
> 该过渡固件当前未构建；首次建议直接用 TFTP 启动新 initramfs。

### 2.2 boot 分区布局（2 MiB，128 KiB 擦除块）

| 文件偏移 | 擦除块 | 状态/用途 |
|---|---|---|
| 0x000000–0x009c80 | 0 | ZXIC BootROM 头 + 第一阶段 BTL（串口 CLI `BTL#`、xmodem 恢复，约 0x9480 载荷） |
| 0x009c80–0x020000 | 0 | 零填充 |
| 0x020000–0x0d1630 | 1–6 | U-Boot proper（入口 0x20028，text 0x20800）；**不是独立可执行块布局** |
| **0x020200–0x020800** | 1 | **阶段二注入 cave**（原全 0xFF 填充；可用 0x600 字节，现用 0x340 = 832 字节） |
| 0x0620dc | 3 | hook 点 1：原 `ldr x22,[x29,#0x90]` → `BL 0x88020200`（slot hook） |
| 0x0624b4 | 3 | hook 点 2：原 `add x1,x29,#0x100` → `BL hook_bootargs`（VA 见 map） |
| 0x0d1600–0x0d160c | 6 | 版本串 `SGUV2.0.0B07` → `SGUV2.0.0B08`（补丁/校验标记） |
| 0x0d1630–0x0e0000 | 6 | U-Boot 尾部空闲；不单独使用 |
| 0x0e0000–0x100000 | 7 | 全 0xFF；**阶段一原计划放 patch-code，但实测不可映射为 CPU 可执行地址，阶段二不再使用** |
| 0x100000–0x160000 | 8–10 | 全 0xFF 预留 |
| 0x160000–0x180000 | 11 | **bootmeta 块**（小端结构前 32 字节，其余 0xFF） |
| 0x180000–0x1a0000 | 12 | U-Boot env（`mtdids`/`mtdparts` 等，自定义 CRC；绝不修改） |
| 0x1a0000–0x200000 | 13–15 | 全 0x00 预留 |

U-Boot 自身 `mtdparts`（env 中可见）包含 `boot 2048k@0x0`、`kernel0 32768k@0x200000`、
`kernel1 32768k@0x2200000`、`others 6144k@0x4200000` 等；因此注入代码可通过
`mtd read boot <addr> 0x160000 0x40`、`mtd erase boot 0x160000 0x20000` 访问块 11。

阶段二补丁**只改块 1、3、6**，不重写块 0（BootROM 头 + BTL）和其它未变块；`install.sh` 也按块跳过写入。

### 2.3 bootmeta 结构（块 11，偏移 0x160000，128 KiB 擦除块 / 2048 B 页写入）

小端，前 32 字节有效，其余擦除后保持 0xFF：

| 偏移 | 类型 | 字段 | 说明 |
|---|---|---|---|
| 0x00 | char[4] | magic | `SGRC`（u32 LE 0x43524753） |
| 0x04 | u16 | version | 1 |
| 0x06 | u16 | max_tries | 允许范围 1..10，默认 3 |
| 0x08 | u32 | tries | zxboot 每次选 normal 前 +1；正常启动完成 / 恢复刷写成功后清 0 |
| 0x0c | u32 | flags | bit0 `FORCE_RECOVERY`、bit1 `RECOVERY_REQUEST`；任一置位则下次进恢复 |
| 0x10 | u32 | seq | 每次更新 +1（调试/磨损参考） |
| 0x14 | 8 B | reserved | 0 |
| 0x1c | u32 | crc32 | 覆盖 0x00–0x1b 的 CRC32（IEEE，与 U-Boot `crc32(0,buf,0x1c)` / Python `binascii.crc32` 一致） |

阶段二 zxboot 注入逻辑（与 `zxboot_stage2.S` 一致）：

1. `mtd read boot 0x160000 0x40`；读失败 / magic 非 `SGRC` / version≠1 / max_tries∉[1,10] / CRC 错 → 视为无效。
2. 检测 RESET 键（见下）得 `reset=0/1`。
3. 若 `reset=1`：若 meta 有效则 `tries=0, flags=0, seq++`、重算 CRC 并写回；选 recovery；若无效则直接 recovery（不写）。
4. 否则若 meta 有效：
   - `flags & 3 != 0` → `tries=0, flags=0, seq++` 写回，选 recovery；
   - `tries >= max_tries` → 同上选 recovery；
   - 否则 `tries++, seq++` 写回，选 normal。
5. 否则（meta 无效且未按 RESET）：按 magic/version/max_tries=3/tries=1/flags=0/seq=1 初始化、计算 CRC 写回，选 normal。
6. 写回流程：栈上 2048 B 缓冲 `memset 0xFF` + 拷贝 32 字节 bootmeta → 执行
   `mtd erase boot 0x160000 0x20000` → 仅当 erase 返回 0 时 `mtd write boot 0x160000 0x800 <buf>`。
   擦写失败按非致命处理，继续原引导流程（bootmeta 无效只退化为不计数，不阻断启动）。
7. 最终 `w20 = recovery ? 0 : 1`，并等价恢复原指令 `x22 = [x29, #0x90]` 后返回。

正常系统侧清零：

- 静态镜像 `target/linux/zte/zx279133/base-files/usr/share/sg350h-recovery/bootmeta-clear.bin`
  （2048 B，tries=0/max=3/flags=0/seq=0，CRC 0xc9a79934）。
- `common.sh` 的 `sg350h_bootmeta_clear()`：按 `/sys/class/mtd/*/name == boot` 找到 boot MTD，
  `flash_erase <dev> 0x160000 1`（只擦 1 个擦除块，不碰 block 12 env），再
  `nandwrite -p -s 0x160000 <dev> bootmeta-clear.bin`，失败返回非 0。
- 调用点：恢复 `flash.sh`（sysupgrade 成功后、reboot 前）和正常系统 `/etc/init.d/sg350h-boot-ok`
  （启动 30 s 后后台执行，仅非 initramfs 的 SG350H）。
- 已知代价：正常启动每次有 2 次 block 11 擦写（zxboot 计数 + boot-ok 清零），后续可优化为仅在
  tries 非 0 时写或合并计数策略。

---

## 3. zxboot 阶段二补丁细节

### 3.1 注入代码与构建

- 源码：`target/linux/zte/sg350h-recovery/zxboot_stage2.S`
- 构建：`target/linux/zte/sg350h-recovery/build-zxboot-patch.sh`（需要 AArch64-capable clang），
  调用 `zxboot_patch.py build-blob` 解析 ELF `.text` 与重定位，生成：
  - `zxboot_stage2.bin`（832 字节 / 0x340，位于 cave `0x20200..0x20800`）
  - `zxboot_stage2.json`（符号偏移：`hook_slot=+0x0`，`hook_bootargs=+0x28c`）
- 注入代码只用 PC 相对 BL/ADR、栈和硬件 MMIO 常量，不含绝对 RAM 地址；随 U-Boot 加载/重定位一起移动仍正确。
- 字符串放在代码后同一 cave 内（`"boot"`、`"mtd erase boot 0x160000 0x20000"`、
  `" sg350h.recovery=1 "`、日志格式串）。

### 3.2 已确认 U-Boot 辅助函数（线性分析坐标 VA base 0x88000000，文件偏移 = VA−base）

| 函数 | VA | 用途/签名 |
|---|---|---|
| `mtd_read` 包装 | 0x88068300 | `(name, offset, len, dst)` → 拼接 `mtd read <name> <dst> <off> <len>` 并 `run_command` |
| `mtd_write` 包装 | 0x88068388 | `(name, offset, len, src)` → `mtd write <name> <src> <off> <len>` |
| `run_command` | 0x88032054 | `(cmd, flag)`；erase 直接用静态命令 `"mtd erase boot 0x160000 0x20000"`，避开 `.spread` 可能跳过坏块擦到下一块的包装 |
| `crc32` | 0x8808284c | `(init_crc, buf, len)`，按 U-Boot 标准 CRC32（init=0 等价 `binascii.crc32`） |
| `memset` / `strlen` / `strcpy` / `printf` | 0x88083f0c / 0x88083e30 / 0x88083d44 / 0x880852a8 | 标准签名 |

### 3.3 hook 点与行为

- **slot hook @ file 0x620dc**（原 `ldr x22,[x29,#0x90]`）→ `BL 0x88020200`：
  - 使用栈帧 0x900 字节（2048 B 页缓冲 + 64 B metabuf + 保存寄存器）；
  - 保存 x19/x21/x23–x26/x30，读取/判定 bootmeta 与 RESET 键，写回后设置 `w20`；
  - 返回前恢复被保存寄存器，`x22=[x29,#0x90]`，恢复 sp；原主流程 `0x620e0` 接着执行。
  - 主流程 `0x620ec..0x62138` 会用 `[x29+0x90+w20*8]` 检查所选槽指针；无效时自动切另一槽。
- **bootargs hook @ file 0x624b4**（原 `add x1,x29,#0x100`）→ `BL hook_bootargs`（VA 0x8802048c）：
  - 保存/恢复 x0、x19、x30；若当前 `w20==0`（recovery）且 strlen(bootargs) ≤ 0xec，
    在 `x29+0x100` 的 0x100 字节 bootargs 缓冲尾部追加 `" sg350h.recovery=1 "`；
  - 返回时恢复 x0（保留 `adrp x0,#0x880a2000` 的页面基址）、设置 `x1=x29+0x100`，回到 0x624b8。
- **RESET 键检测**（未实机验证，依据 DTS 与 pinctrl 驱动推导）：
  - pinctrl bank0 寄存器 0x10e20000，p0-14 mux 位 `[30:29]`，GPIO mux 值 1 → 清 `0x60000000` 后置 `0x20000000`；
  - gpio0 基址 0x10d10000：`DIR` u16 @+0x00 清 bit0 为输入；`DATA` u16 @+0x14 bit0 为 0 表示按下；
  - 首次采样按下后，用 `cntfrq_el0/5`（约 200 ms）忙等再次采样确认；`cntfrq_el0` 为 0 时直接判未按。
  - 只在启动早期判定**一次**，之后不再看该引脚：读到低电平、约 200 ms 后复核仍为低即判定按下。
    因此这不是「按住 N 秒」的窗口式交互，只要求上电瞬间处于按下状态；按住时长不影响结果，
    判定完成后即可松开，也不会额外延长启动时间。
  - 注意：直接读写这两个寄存器以及时钟计数在 zxboot 阶段的行为尚未实机验证。
- **BootROM/安全启动**：原厂 BootROM 头含 RSA2048 描述；反汇编 `is_secure` 非安全路径返回 0 时跳过验签，
  但修改 U-Boot 代码是否被 BootROM 接受**必须先用 1 字节版本补丁在串口实测确认**（需用户许可）。

### 3.4 主机工具

`target/linux/zte/sg350h-recovery/zxboot_patch.py`（仅操作离线文件，不碰设备）：

```text
info <dump>                             查看布局/版本/cave 状态
make-bootmeta --out F [--size 0x800]    生成 bootmeta 镜像（默认 128 KiB，0x800 为页镜像）
parse-bootmeta <file>                   校验/解码 bootmeta
test-version <dump> <out>               仅改版本串 B07→B08 的 1 字节测试镜像
build-blob <obj> <bin> <json>           从汇编 ELF 提取平坦 blob + 符号表
stage2 <stock dump> <out>               生成补丁 boot 2 MiB 镜像（校验 stock sha256）
verify-stage2 <patched dump>            离线校验补丁镜像
compose ...                             阶段一旧组合命令（保留；block 7 patch-code 已不用于阶段二）
```

已生成的离线补丁镜像（基于 `SG350H-boot-mtd0-20261220.bin`，stock sha256
`11076f1d…97a2f`）：

- 输出 sha256：`fa0e31b3e4b7aa214bf55bcca21b5a7f65eccd414b0f3bb28cc81dab1692aa4b`
- hook：0x620dc `49f8fe97` (`bl 0x88020200`)，0x624b4 `f6f7fe97` (`bl 0x8802048c`)
- 改动擦除块：仅 1、3、6；其余字节与 stock 一致。

---

## 4. 恢复槽镜像与安装脚本

- 输入：ZWRT 构建产物 `zwrt-zte-zx279133-star_sg350h-initramfs.itb`。
- 打包：`target/linux/zte/sg350h-recovery/build-recovery-slot.sh <initramfs.itb> <out.bin> [version]`
  → `zte-onu-mkfw.py`，**不带 `-r`**（纯 FIT，rootfs_size=0），`--slot-size 0x2000000 --spare-blocks 4`，
  产出 0x1e0 厂商头 + FIT 的 kernel0 恢复槽镜像。
- CI（`.github/workflows/zwrt-build-sg350h.yml`，阶段一修改，尚未随分支推送）在构建后生成
  `zwrt-zte-zx279133-star_sg350h-recovery-kernel0.bin` 并随 Release 发布。
- `install.sh`（固件内 `/usr/share/sg350h-recovery/install.sh`）：
  - 参数：`--recovery <file>` 必填，`--boot <file>` 可选；
  - `--boot` 只在 initramfs 中接受（防止在正常系统上重写正在使用的 boot 分区）；
  - 不提供 `--boot` 时可在正常系统更新 recovery 分区（新 DTS 下 recovery 与 UBI 独立）；
  - 只擦写 boot 块 1/3/6；恢复槽整分区擦写；安装后可选清 bootmeta。

阶段一/阶段二固件内文件：

```
target/linux/zte/zx279133/base-files/
├── etc/init.d/sg350h-recovery                      # START=99；仅两板卡 initramfs 进入恢复 Web
├── etc/init.d/sg350h-boot-ok                       # START=99；正常启动 30 s 后清 bootmeta tries
├── usr/sbin/
│   ├── recovery-request                             # 正常系统一键请求进恢复（置 flags bit1 后重启）
│   └── sg350h-backup                                # 正常系统备份（含配置 overlay）
├── usr/share/sg350h-recovery/
│   ├── common.sh                                    # 板卡/MTD/bootmeta/槽解析/CRC/JSON 共用函数
│   ├── crc32.awk                                    # 纯 awk CRC32（busybox awk 无位运算）
│   ├── bootmeta.awk                                 # bootmeta 解析 → BM_* 变量
│   ├── enter.sh                                     # LAN/DHCP/uhttpd
│   ├── flash.sh                                     # sysupgrade -n + 清 bootmeta + reboot
│   ├── check.sh                                     # 只读体检，--json 输出
│   ├── backup.sh                                    # 备份打包（boot + 恢复槽 + 可选配置）
│   ├── restore.sh                                   # 包校验 / 还原（恢复槽，可选 boot）
│   ├── install.sh                                   # 阶段二安装/迁移（--check 走 check.sh）
│   ├── bootmeta-clear.bin                           # 2048 B 清零 bootmeta 页
│   └── bootmeta-request.bin                         # 2048 B flags=RECOVERY_REQUEST 页
└── www/recovery/
    ├── index.html                                   # 恢复 Web 页面（Apple 风格，深浅色自适应）
    └── cgi-bin/recovery                             # CGI status/check/upload/flash/backup/restore/log/reboot
```

### 4.1 Web / CGI 接口

| 方法 | URL | 说明 |
|---|---|---|
| GET | `?action=status` | JSON：板卡、版本、内核、内存、uptime、上传区、`restore_pkg`、`flashing`/`restoring` |
| GET | `?action=check` | 只读体检 JSON（`check.sh --json`）：引导区、补丁标记、bootmeta、恢复槽、逐项 `checks[]` |
| POST | `?action=upload&kind=sysupgrade` | 固件原始 body（Content-Length 必须），≤64 MiB，返回 size/sha256 |
| POST | `?action=upload&kind=recovery` | 同上，上传恢复槽镜像，存到 `/tmp/sg350h-recovery/recovery.img` 供 `install.sh --recovery` 使用（页面不直接写槽） |
| POST | `?action=flash` | 启动后台 `flash.sh`（`sysupgrade -n`），互斥于还原 |
| POST | `?action=restore&stage=verify` | 上传备份包，解包校验（板卡/长度/CRC/SHA-256），返回摘要与 `token`（=包 sha256） |
| POST | `?action=restore&stage=apply&token=…&allow_boot=1` | 后台 `restore.sh --apply`；`allow_boot=1` 仅 initramfs 生效，且需显式勾选 |
| GET | `?action=backup` | 即时打包并以 `application/gzip` 流式下载 |
| GET | `?action=log&kind=flash` / `kind=restore` | 最近日志；`kind` 缺省为 `flash` |
| POST | `?action=reboot` | 刷写/还原中拒绝；延迟 1s 重启 |

刷写与还原用 `flashing` / `restoring` 两个标记文件互斥，页面同一时间只允许一个写操作。

### 4.2 备份包格式（`sg350h-backup-<board>-<UTC>.tar.gz`）

```
sg350h-backup-sg350h-20261224-101500/
├── board            # 板卡 id（sg350h / sk-d840n）
├── mtd.txt          # 备份来源机器的 /proc/mtd
├── boot.bin         # 2 MiB 原样 boot 分区（BTL + 补丁 zxboot + env + bootmeta）
├── recovery.bin     # 恢复槽，按厂商头 0x68 的实际长度裁剪、2048 B 对齐
├── config.tar.gz    # 可选：sysupgrade -b 配置包（仅正常系统能取到 overlay）
├── SHA256SUMS       # sha256sum -c 兼容
└── manifest.json    # 格式版本、板卡、时间、内核、模式、各文件大小/sha256
```

`restore.sh --verify` 只读校验，`--apply` 默认只重写恢复槽；`--with-boot` 才写 boot 块 1–15
（**块 0 永不写**，BTL/BootROM 头保持原样），且必须从 initramfs 执行。写入后读回比对并清 bootmeta。

### 4.3 正常系统侧命令

| 命令 | 作用 |
|---|---|
| `recovery-request` | 置 bootmeta `flags` bit1 并重启，下次启动直接进恢复 Web（断电也不丢） |
| `recovery-request --no-reboot` | 只置标志，稍后自行重启 |
| `recovery-request --cancel` | 清掉挂起的请求 |
| `recovery-request --status` | 打印 bootmeta（tries/flags/CRC）与恢复槽状态 |
| `sg350h-backup [-o DIR] [--no-config]` | 生成备份包（默认含配置），stdout 只输出包路径 |
| `install.sh --check [--json]` | 只读体检（等价 `check.sh`） |

---

## 5. 已完成的离线验证（未接触路由器）

1. `build-zxboot-patch.sh` 用 Apple clang `-target aarch64-none-elf` 汇编成功；blob 832 B < cave 0x600 B。
2. `zxboot_patch.py stage2` 严格校验 stock sha256、版本串、两条原指令与 cave 全 0xFF；生成镜像后
   `verify-stage2` 通过；capstone 反汇编确认两条 hook 分别落到 `0x88020200` / `0x8802048c`，
   外部 `bl` 均解析到正确 U-Boot 函数（如 0x88068300、0x8808284c 等）。
3. **Unicorn 2.1.4 AArch64 仿真测试**（本地工作区脚本，非仓库依赖）覆盖 8 类场景全部通过：
   - meta 无效 + 未按键 → normal，写回 tries=1/seq=1/valid CRC；
   - clear meta、tries=2 → normal，tries 递增/seq 递增；
   - tries=3 → recovery，清 tries/flags/seq++；
   - flags=3 → recovery，清标志；
   - meta 无效 + RESET（含 200 ms 计时路径）→ recovery 且不写 meta；
   - meta 有效 + RESET → recovery，tries=0/flags=0/seq++ 写回；
   - bootargs 追加、normal 不追加、长度 >0xec 不追加、=0xec 追加；
   - 寄存器保存/恢复、x22=slot0 指针、栈平衡、pinctrl mux 与 GPIO 方向位写入均断言通过。
4. Python `py_compile`、shell 脚本 `sh -n` 全部通过。
5. DTS 静态检查：两套分区 boot 去 read-only、recovery 32 MiB、ubi-concat 单设备 + 0xb300000 已同步。

---

## 6. 后续实机验证步骤（必须等用户明确允许）

1. **BootROM 放行验证**：先准备 1 字节版本补丁镜像，在用户许可下通过串口/已确认安全的方式实测
   BootROM 接受修改后的 U-Boot；保留原厂 2 MiB boot dump 与串口恢复手段。
2. **新 initramfs 内存启动**：TFTP 启动新 `initramfs.itb`，确认新 DTS 下 `mtd` 列表出现 `recovery`、
   `ubi` 大小为 179 MiB；不写 NAND 先检查 `/proc/mtd`。
3. **安装阶段二**：运行 `install.sh --recovery ... --boot ...` 后，读取 boot 块 1/3/6 与 block 11
   校验；再 `sysupgrade -n` 写 kernel1 + 179 MiB UBI。
4. **触发测试**：正常启动检查 bootmeta 计数/30 s 清零日志；先按住 RESET 再上电应进入恢复 Web
   （判定在启动早期完成，不需数秒长按）；
   连续 3 次中断正常启动应自动进恢复；恢复 Web 上传 sysupgrade 后应清计数并正常重启。
5. **坏 kernel1 回退**：擦除 kernel1 头部（在用户许可下）确认原厂切槽逻辑进入 recovery。

---

## 7. 风险与待确认项

- **BootROM 完整性/验签**：改 U-Boot 代码是否放行未实机验证；先做 1 字节版本补丁测试。
- **GPIO/pinctrl 复位键寄存器**：p0-14 mux/GPIO0 寄存器地址与位段由 DTS/pinctrl 驱动反推，
  未在 zxboot 阶段验证；存在读不到按键或误触发风险，需串口实测确认。
- **`mtd erase boot 0x160000 0x20000` 行为**：U-Boot 2021.01 普通 `mtd erase` 在 block 11 为坏块时的
  返回/跳过行为未实测；代码在 erase 返回非 0 时跳过 write，避免误写。`.spread` 包装可能导致跨块，
  故未使用。
- **NAND 磨损**：正常启动每次 2 次 block 11 擦写（zxboot 计数 + boot-ok 清零）；按 10 万次寿命估算
  约 5 万次启动，后续可优化减少写入。
- **block 11 损坏**：计数退化（每次按无效 meta 处理，正常槽仍可启动，RESET 仍可进恢复）；
  坏块时写入被跳过并继续启动。
- **UBI 首次迁移**：必须按 2.1 从 RAM initramfs 执行；直接旧→新 sysupgrade 会导致新内核挂载 UBI 失败。
  迁移前备份配置；恢复槽写入会覆盖原 `ubiconcat0` 中的旧 UBI 数据。
- **恢复槽更新**：页面可上传恢复槽镜像并保存到 `/tmp`，但写入仍由 `install.sh --recovery` 执行；
  恢复槽写入失败不会影响正常系统（kernel1 + UBI 独立），但会让「坏 kernel1 自动回退」失效。
- **Web 安全**：恢复页面无登录，仅监听 LAN；恢复模式下只使用 lan1/lan2（fallback 桥接 1–4）。
- **安全启动/断电**：刷新 boot 块 1/3/6 时断电需 BTL 串口恢复；先确保用户允许并备好串口工具。

### 7.1 恢复槽 A/B 双份：结论与过渡方案

参考 `fxfall/zwrt-uboot` 的双槽设计做过评估，结论是**当前不做**：

- 原厂厂商头（`0x1e0` 字节）里只有一个槽起点字段，zxboot 的切槽逻辑按固定地址选槽；
  要做 A/B 必须改 bootargs/槽指针表（`[x29+0x90+w20*8]` 指向 RAM 中另一份头），属于反汇编级改造，
  风险和验证成本都远超「救砖」目标。
- 现有结构已经能覆盖「固件坏了还能进页面」：正常槽（kernel1 + UBI）与恢复槽（recovery 32 MiB）
  物理独立，恢复槽写坏了仍可用 `install.sh --recovery` 从 TFTP initramfs 重写。
- 过渡方案：`sg350h-backup` 定期导出 `recovery.bin` + `boot.bin`；固件升级/改分区前先备份，
  出问题在恢复页「还原」一键写回，或从 initramfs 跑 `restore.sh --apply`。

### 7.2 patches/ 快照说明

`patches/` 是相对 ZWRT `next`（`58d2e9de`）的**历史快照**，尚未包含本轮 Web 恢复页、
`check/backup/restore`、`recovery-request`、`sg350h-backup` 的改动。构建前需要从
`target/linux/zte/zx279133/base-files/` 重新生成（在 ZWRT 工作树里覆盖对应目录后 `git format-patch`）。
