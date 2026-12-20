# boot-sg350h

SG350H（ZTE ZX279133 / ZWRT）的 **zxboot 极简补丁 + kernel0 initramfs 恢复槽 + Web 救砖** 项目。

当前状态：**阶段二代码与离线验证已完成；尚未构建发布固件，也尚未在真实路由器上刷写或串口实测。**
未经设备所有者明确许可，请勿在真实设备上执行安装或刷写。

本项目不是 mainline U-Boot 移植，也没有引入 `ASDguy9527/Syzygy` 的代码；实现基于原厂
zxboot 的反汇编分析，通过 U-Boot 内部空闲 cave 注入约 0.8 KiB 代码，实现启动计数、
RESET 键触发恢复、bootargs 标记注入，恢复系统运行在 kernel0 的纯 FIT kernel+initramfs 中。

## 来源

- 基线：`xiaodandaodao/ZWRT` 的 `next` 分支，提交 `58d2e9de`
- 本地工作分支：`sg350h-recovery`
  - `5fa81756` 阶段一：Web 恢复框架骨架、主机侧补丁工具、CI 恢复槽构建
  - `05179548` 阶段二：zxboot stage-2 补丁、179 MiB UBI / recovery 分区、bootmeta 清零、安装与迁移脚本

## 目录

- `docs/sg350h-recovery.md` — 阶段二完整设计文档（分区、boot/zxboot 布局、bootmeta、安装迁移、离线验证、风险和实机验证步骤）
- `target/linux/zte/sg350h-recovery/` — 主机侧工具（不接触设备）
  - `zxboot_stage2.S` / `zxboot_stage2.bin` / `zxboot_stage2.json` — 832 字节 AArch64 注入代码及符号表
  - `build-zxboot-patch.sh` — 汇编并提取 blob
  - `zxboot_patch.py` — 查看/打补丁/校验/生成 bootmeta 的离线工具
  - `build-recovery-slot.sh` — 把 ZWRT `initramfs.itb` 打成 kernel0 纯 FIT 恢复槽镜像
  - `README.md` — 工具命令说明
- `target/linux/zte/files/.../zx279133-star-sg350h.dts` — 阶段二分区布局后的完整 DTS
- `target/linux/zte/mkfw/zte-onu-mkfw.py` — 打包恢复槽镜像依赖的厂商格式工具（沿用 ZWRT 上游）
- `target/linux/zte/zx279133/base-files/` — 恢复系统运行时文件
  - `etc/init.d/sg350h-recovery`、`etc/init.d/sg350h-boot-ok`
  - `usr/share/sg350h-recovery/`（`common.sh`、`enter.sh`、`flash.sh`、`install.sh`、`bootmeta-clear.bin`）
  - `www/recovery/`（恢复网页与 CGI）
- `patches/` — 相对 ZWRT `next`（`58d2e9de`）的两个标准格式补丁，可直接应用到 ZWRT 仓库
- `LICENSES/GPL-2.0` — GPL-2.0 许可证文本

> 未包含的文件：原厂 2 MiB boot dump、由其生成的完整补丁 boot 镜像、固件构建产物和 Release 文件。
> 这些文件体积较大或属于设备固件转储，请使用自己的设备备份按下面步骤离线生成。

## 核心流程

```
上电 → patched zxboot
  ├─ 读 bootmeta（boot 分区 block 11，offset 0x160000）并校验 CRC
  ├─ 检测 RESET 键（gpio0.0，active low，约 200 ms 去抖）
  ├─ 判定 kernel1/normal 或 kernel0/recovery；连续失败达到 max_tries=3 自动进 recovery
  ├─ recovery 时向 bootargs 追加 " sg350h.recovery=1 "
  └─ normal: kernel1 + 179 MiB UBI → ZWRT
     recovery: kernel0 纯 FIT kernel+initramfs → LAN 192.168.1.1 + DHCP + 恢复 Web
恢复 Web：上传 sysupgrade.bin → SHA-256 → sysupgrade -n → 清 bootmeta → 重启
```

分区布局（DTS 生效后）：

| MTD | 偏移 / 大小 | 用途 |
|---|---|---|
| boot | 0x000000 / 2 MiB | BootROM 头 + BTL + U-Boot + env(block12) + bootmeta(block11)；可写 |
| recovery（原 kernel0） | 0x200000 / 32 MiB | 恢复槽：kernel+initramfs 纯 FIT |
| kernel1 | 0x2200000 / 32 MiB | ZWRT 正常固件 kernel |
| ubi（虚拟 concat） | 179 MiB | 唯一物理载体 ubiconcat1，dynamic rootfs + rootfs_data |

## 离线生成阶段二 boot 镜像（不接触设备）

需要自己的原厂 2 MiB boot dump（SHA-256 应为 `11076f1d21a6fb259df8e153a1e97e9de07967bfdc64c16945f637413df97a2f`）：

```sh
sh target/linux/zte/sg350h-recovery/build-zxboot-patch.sh /tmp/sg350h-out

python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <stock-boot-mtd0.bin> /tmp/sg350h-out/boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/sg350h-out/boot-stage2-2m.bin
```

阶段二补丁镜像应满足：832 B blob 位于文件 `0x20200`，hook 位于 `0x620dc` / `0x624b4`，
版本串为 `SGUV2.0.0B08`，只改 boot 擦除块 1、3、6。
1 字节 BootROM 放行测试镜像：`zxboot_patch.py test-version <stock> <out-2m.bin>`。

## 恢复槽与首次迁移

恢复槽镜像由 ZWRT 构建出的 `initramfs.itb` 离线生成：

```sh
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <recovery-kernel0.bin> [version]
```

**旧 211 MiB UBI 布局不能直接 `sysupgrade` 后重启到新布局**（新内核只暴露 179 MiB ubiconcat1）。
首次迁移必须先把新构建的 `initramfs.itb` 通过 TFTP 在 RAM 中启动，然后：

```sh
sh /usr/share/sg350h-recovery/install.sh \
    --recovery /tmp/recovery-kernel0.bin \
    --boot /tmp/boot-stage2-2m.bin

sysupgrade -n /tmp/sysupgrade.bin
```

`install.sh` 的 `--boot` 只允许在 initramfs 中执行，会校验版本串、cave 标记和两条 hook，
只擦写 boot 块 1/3/6，并写入清零后的 bootmeta。完整步骤与风险见 `docs/sg350h-recovery.md`。

## 安全提示

- 本项目尚未在真实 SG350H 上验证。首次上机建议先串口验证 1 字节版本测试镜像 BootROM 是否放行，
  再验证新 initramfs 的 `/proc/mtd` 分区，最后才执行安装脚本。
- 刷写 boot 块 1/3/6 时断电需要串口 BTL/xmodem 恢复；请提前准备原厂 boot dump 与串口工具。
- 恢复板上的 Web 页面没有登录认证，仅应在受控 LAN 中使用。