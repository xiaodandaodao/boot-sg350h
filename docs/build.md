# 构建与首次安装

本文件是给**做镜像的人**看的：怎么在本机离线生成补丁 boot 和恢复槽镜像，以及怎么把设备迁到新布局。
只想用恢复页的话看 `README.md` 就够了。

全文的 `<stock>` 指设备自己的原厂 boot dump（2 MiB，`/dev/mtd0` 或编程器读出的 `boot.bin`），
不要用别人的镜像代替：每台设备的 env 和坏块信息都在里面。

## 1. 目录与主机侧工具

```
target/linux/zte/sg350h-recovery/
├── zxboot_stage2.S / .bin / .json              # SG350H 832 B AArch64 注入代码 + 符号表
├── zxboot_stage2_sk-d840n.S / .bin / .json     # SK-D840N 866 B 注入代码 + 符号表
├── build-zxboot-patch.sh                        # 汇编并提取两份 blob
├── zxboot_patch.py                              # 查看/打补丁/校验/生成 bootmeta（自动识别或 --board）
├── build-recovery-slot.sh                       # initramfs.itb → recovery 纯 FIT 槽镜像
└── README.md                                    # 工具命令细节
```

运行时代码在 `target/linux/zte/zx279133/base-files/`，两板卡共用，按
`/proc/device-tree/compatible` 自动适配。分区布局在
`target/linux/zte/files/.../zx279133-star-sg350h.dts` 和 `...-skyworth-sk-d840n.dts`。

## 2. 离线生成阶段二 boot 镜像

```sh
sh target/linux/zte/sg350h-recovery/build-zxboot-patch.sh /tmp/out

# SG350H（要求原厂镜像 sha256 11076f1d…97a2f）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <sg-stock-boot-mtd0.bin> /tmp/out/sg-boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/out/sg-boot-stage2-2m.bin

# SK-D840N（自动识别；只接受 stage1/stage2 哈希匹配的 svn308776 镜像）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <sk-stock-boot.bin> /tmp/out/sk-boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/out/sk-boot-stage2-2m.bin
```

| 板卡 | blob | 注入地址 | hook | 版本串 | 改写的擦除块 |
|---|---|---|---|---|---|
| SG350H | 832 B | `0x20200` | `0x620dc` / `0x624b4` | `SGUV2.0.0B08` | 1 / 3 / 6 |
| SK-D840N | 866 B | `0x20200` | `0x62d90` / `0x63140` / `0x631d0` | `rec308776` | 1 / 3 / 4 |

两份 `.bin` 都提交进了版本库；CI（`.github/workflows/release.yml`）会用 clang 重新汇编，
与提交的 blob 逐字节比对，不一致即失败，避免源码与二进制脱节。

1 字节 BootROM 放行测试镜像：`zxboot_patch.py test-version <stock> <out-2m.bin>`。

SK-D840N 的公开 stock 镜像 sha256：`0f8efd0c8cb1083e813bcf6a3c6a138670fad5f3d6ec79330b410c15afe1f941`
（`huxiangjs/SK-D840N-OpenWRT` 的 `binary/boot.bin`）。它带社区旧布局 env，工具只写
cave/hooks/version 三块、保留设备现有 env；不要整镜像刷入。`svn358069` 不在支持范围。

## 3. 生成恢复槽镜像

恢复槽由 ZWRT 构建出的 `initramfs.itb` 离线打包（纯 FIT，`rootfs_size=0`，`0x1e0` 厂商头）：

```sh
# SG350H
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <sg-recovery-kernel0.bin> [version]

# SK-D840N
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <sk-recovery.bin> SKD840N-REC-1 sk-d840n
```

## 4. 首次迁移到新布局

**旧布局不能直接 `sysupgrade` 后重启到新布局**：新内核只暴露缩减后的 UBI（SG350H 179 MiB、
SK-D840N 164 MiB），旧 UBI 会被挂载失败。

1. 先备份：正常系统里跑 `sg350h-backup`，把包拷到电脑。
2. TFTP 启动新构建的 `initramfs.itb`（只在 RAM 里跑，不写闪存）。
3. 确认 `/proc/mtd` 出现 `recovery` 分区、`ubi` 为缩减后大小。
4. 安装（`install.sh` 自动识别板卡）：

```sh
sh /usr/share/sg350h-recovery/install.sh \
    --recovery /tmp/recovery.bin \
    --boot /tmp/boot-stage2-2m.bin

sysupgrade -n /tmp/sysupgrade.bin
```

`--boot` 只允许在 initramfs 中执行，会校验版本串、cave 标记和 hook，只擦写对应擦除块，
并写入清零后的 bootmeta。装完 `sysupgrade -n` 写 kernel1 与缩减后的 UBI。

## 5. 补丁快照

`patches/` 是相对 ZWRT `next`（`58d2e9de`）的标准格式补丁，可以直接 `git am`。它是**历史快照**，
恢复页的刷写/备份/还原/体检改动尚未并入；从本仓库出固件前需要在 ZWRT 工作树里覆盖
`target/linux/zte/` 对应目录后重新 `git format-patch`。

## 6. 未包含的文件

- 用户设备的完整 boot dump
- 由它生成的补丁 boot 镜像
- 固件构建产物与 Release 文件

这些都需要用自己设备的备份按上面的步骤离线生成。