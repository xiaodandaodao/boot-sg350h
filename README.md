# boot-sg350h

SG350H / SK-D840N（ZTE ZX279133 / ZWRT）的 **zxboot 极简补丁 + recovery 槽 initramfs + Web 救砖** 项目。

当前状态：**阶段二代码与离线验证已完成（SG350H、SK-D840N）；尚未构建发布固件，也尚未在任何真实设备上刷写或串口实测。**
未经设备所有者明确许可，请勿在真实设备上执行安装或刷写。

本项目不是 mainline U-Boot 移植，也没有引入 `ASDguy9527/Syzygy` 的代码；实现基于原厂
zxboot 的反汇编分析，通过 U-Boot 内部空闲 cave 注入约 0.8 KiB 代码，实现启动计数、
RESET 键触发恢复、bootargs 标记注入，恢复系统运行在原 kernel0 位置（现 `recovery` MTD）的
纯 FIT kernel+initramfs 中。

## 支持的板卡

| 板卡 | DT compatible | 支持的 U-Boot 基线 | 恢复槽分区 | 动态 UBI | 改动 boot 擦除块 | bootmeta |
|---|---|---|---|---|---|---|
| STAR SG350H | `star,sg350h` | `SGUV2.0.0B07`（全镜像 sha256 `11076f1d…97a2f`） | `recovery` 32M @ `0x200000` | 179 MiB（`ubiconcat1`） | 1、3、6 | block 11 @ `0x160000` |
| Skyworth SK-D840N | `skyworth,sk-d840n` | `U-Boot 2021.01-svn308776`（stage1/stage2 哈希匹配，忽略 env） | `recovery` 32M @ `0x200000`（原 `ubiconcat0`） | 164 MiB（`ubiconcat1`） | 1、3、4 | block 13 @ `0x1a0000` |

SK-D840N 公开 stock 镜像：`0f8efd0c8cb1083e813bcf6a3c6a138670fad5f3d6ec79330b410c15afe1f941`
（`huxiangjs/SK-D840N-OpenWRT` `binary/boot.bin`）。该镜像带社区旧布局 env，工具只写
cave/hooks/version 三块，保留设备现有 env；不要整镜像刷入。`svn358069` 不在支持范围。

## 来源

- 基线：`xiaodandaodao/ZWRT` 的 `next` 分支，提交 `58d2e9de`
- 本地工作分支：`sg350h-recovery`
  - `5fa81756` 阶段一：Web 恢复框架骨架、主机侧补丁工具、CI 恢复槽构建
  - `05179548` 阶段二：SG350H zxboot stage-2 补丁、179 MiB UBI / recovery 分区、bootmeta 清零、安装与迁移脚本
  - 本次未提交改动：SK-D840N 多板卡补丁工具、SK stage-2 blob、SK DTS（164 MiB UBI + recovery 槽）、运行时/Web 板卡泛化与文档

## 目录

- `docs/sg350h-recovery.md` — SG350H 阶段二完整设计文档（分区、boot/zxboot 布局、bootmeta、安装迁移、离线验证、风险和实机验证步骤）
- `docs/sk-d840n-recovery.md` — SK-D840N 适配说明（地址差异、hook、DTS 布局、离线验证、风险）
- `target/linux/zte/sg350h-recovery/` — 主机侧工具（不接触设备）
  - `zxboot_stage2.S` / `.bin` / `.json` — SG350H 832 字节 AArch64 注入代码及符号表
  - `zxboot_stage2_sk-d840n.S` / `.bin` / `.json` — SK-D840N 866 字节注入代码及符号表
  - `build-zxboot-patch.sh` — 汇编并提取两份 blob
  - `zxboot_patch.py` — 多板卡查看/打补丁/校验/生成 bootmeta 的离线工具（自动识别或 `--board`）
  - `build-recovery-slot.sh` — 把 ZWRT `initramfs.itb` 打成 `recovery` 纯 FIT 槽镜像（`[version] [board]`）
  - `README.md` — 工具命令说明
- `target/linux/zte/files/.../zx279133-star-sg350h.dts`、`.../zx279133-skyworth-sk-d840n.dts` — 两板卡阶段二分区布局 DTS
- `target/linux/zte/mkfw/zte-onu-mkfw.py` — 打包恢复槽镜像依赖的厂商格式工具（沿用 ZWRT 上游）
- `target/linux/zte/zx279133/base-files/` — 恢复系统运行时文件（按 `/proc/device-tree/compatible` 自动适配两板卡）
  - `etc/init.d/sg350h-recovery`、`etc/init.d/sg350h-boot-ok`
  - `usr/share/sg350h-recovery/`（`common.sh`、`enter.sh`、`flash.sh`、`install.sh`、`bootmeta-clear.bin`）
  - `www/recovery/`（恢复网页与 CGI，按板卡显示标题）
- `patches/` — 相对 ZWRT `next`（`58d2e9de`）的标准格式补丁，可直接应用到 ZWRT 仓库
- `LICENSES/GPL-2.0` — GPL-2.0 许可证文本

> 未包含的文件：用户设备的完整 boot dump、由其生成的完整补丁 boot 镜像、固件构建产物和 Release 文件。
> 请使用自己的设备备份按下面步骤离线生成。

## 核心流程

```
上电 → patched zxboot
  ├─ 读 bootmeta（SG350H block 11 @0x160000；SK-D840N block 13 @0x1a0000）并校验 CRC
  ├─ 检测 RESET 键（gpio0.0，active low，约 200 ms 去抖）
  ├─ 判定 kernel1/normal 或 recovery（原 kernel0）；连续失败达到 max_tries=3 自动进 recovery
  ├─ recovery 时向 bootargs 追加 " sg350h.recovery=1 "
  ├─ normal: kernel1 + 动态 UBI（SG350H 179 MiB / SK-D840N 164 MiB）→ ZWRT
  └─ recovery: recovery 槽纯 FIT kernel+initramfs → LAN 192.168.1.1 + DHCP + 恢复 Web
恢复 Web：上传 sysupgrade.bin → SHA-256 → sysupgrade -n → 清 bootmeta → 重启
```

## 离线生成阶段二 boot 镜像（不接触设备）

```sh
sh target/linux/zte/sg350h-recovery/build-zxboot-patch.sh /tmp/out

# SG350H（需要自己的原厂 dump，sha256 11076f1d…97a2f）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <sg-stock-boot-mtd0.bin> /tmp/out/sg-boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/out/sg-boot-stage2-2m.bin

# SK-D840N（自动识别 sk-d840n；只接受 stage1/stage2 哈希匹配的 svn308776 镜像）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <sk-stock-boot.bin> /tmp/out/sk-boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/out/sk-boot-stage2-2m.bin
```

SG350H：832 B blob @ `0x20200`，hook `0x620dc` / `0x624b4`，版本 `SGUV2.0.0B08`，只改擦除块 1/3/6。
SK-D840N：866 B blob @ `0x20200`，hook `0x62d90` / `0x63140` / `0x631d0`，版本 `rec308776`，只改擦除块 1/3/4。
1 字节 BootROM 放行测试镜像：`zxboot_patch.py test-version <stock> <out-2m.bin>`。

## 恢复槽与首次迁移

恢复槽镜像由 ZWRT 构建出的 `initramfs.itb` 离线生成：

```sh
# SG350H
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <sg-recovery-kernel0.bin> [version]

# SK-D840N
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <sk-recovery.bin> SKD840N-REC-1 sk-d840n
```

**旧布局不能直接 `sysupgrade` 后重启到新布局**（新内核只暴露缩减后的 UBI：SG350H 179 MiB，SK-D840N 164 MiB）。
首次迁移必须先把新构建的 `initramfs.itb` 通过 TFTP 在 RAM 中启动，然后（`install.sh` 自动识别板卡）：

```sh
sh /usr/share/sg350h-recovery/install.sh \
    --recovery /tmp/recovery.bin \
    --boot /tmp/boot-stage2-2m.bin

sysupgrade -n /tmp/sysupgrade.bin
```

`install.sh` 的 `--boot` 只允许在 initramfs 中执行，会按板卡校验版本串、cave 标记和 hook，
只擦写对应擦除块（SG350H 1/3/6，SK-D840N 1/3/4），并写入清零后的 bootmeta。
完整步骤与风险见 `docs/sg350h-recovery.md`、`docs/sk-d840n-recovery.md`。

## 安全提示

- 本项目尚未在真实设备上验证。首次上机建议先串口验证 1 字节版本测试镜像 BootROM 是否放行，
  再验证新 initramfs 的 `/proc/mtd` 分区，最后才执行安装脚本。
- 刷写 boot 相关擦除块时断电需要串口 BTL/xmodem 恢复；请提前准备对应设备的原厂 boot dump 与串口工具。
- 恢复板上的 Web 页面没有登录认证，仅应在受控 LAN 中使用。
- 未得到设备所有者明确允许，禁止在真实路由器上测试或刷写。