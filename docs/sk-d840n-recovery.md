# SK-D840N Web 恢复适配（zxboot 极简补丁 + recovery 槽）

与 [SG350H 方案](sg350h-recovery.md) 同级：只修改原厂 `zxboot`（U-Boot 2021.01-svn308776）
的 3 个擦除块，注入同一套 stage-2 逻辑（bootmeta 计数、RESET 键强制恢复、连续失败回退、
bootargs 追加 `" sg350h.recovery=1 "`），由恢复槽中的纯 FIT kernel+initramfs 提供 Web 救砖。

> 未在真实 SK-D840N 上实测或刷写。以下均为离线分析与验证结果，实机操作必须得到设备所有者明确许可。

## 1. 支持的基线

- 机型：Skyworth SK-D840N（`skyworth,sk-d840n`），ZX279133，256 MiB SPI-NAND（128 KiB 擦除块）。
- U-Boot：`U-Boot 2021.01-svn308776`，公开 stock 镜像 2 MiB：
  `https://raw.githubusercontent.com/huxiangjs/SK-D840N-OpenWRT/011319bed96959107423a223e975b6e78d87ce68/binary/boot.bin`
  - 整镜像 SHA-256：`0f8efd0c8cb1083e813bcf6a3c6a138670fad5f3d6ec79330b410c15afe1f941`
  - stage1（`0x0..0x20000`）SHA-256：`d4d7a4bf90fc26cc61c76000bb272fac3113c14525ab7119c3d10fbd477231f4`
  - stage2（`0x20000..0x180000`）SHA-256：`5b084490813b540c1a82ddf2e2d4de46080e6cfe47b15b2e6575bdf3fe198fe9`
- 工具按 stage1+stage2 哈希匹配、**忽略 env**；只写 cave/hooks/version 所在擦除块，保留设备现有 env。
- `woodnaonly` 文档中提到的 `svn358069` 不在当前支持范围：工具会拒绝，需要先 dump 设备 boot 再重新分析适配。

## 2. SK-D840N 与 SG350H 的关键差异

| 项目 | SG350H | SK-D840N |
|---|---|---|
| U-Boot 链接映射 | `VA = file + 0x88000000` | `VA = file + 0x87fe0000`（stage2 `0x20000` → `0x88000000`） |
| cave | `0x20200`（0x600 B） | `0x20200`（0x600 B） |
| hook 1 slot | `0x620dc` `b64b40f9` → `49f8fe97`，final slot 在 `w20` | `0x62d90` `b55740f9` → `1cf5fe97`，final slot 在 `w19` |
| hook 2 | `0x624b4` `a1030491` → `f6f7fe97`（bootargs） | `0x63140` `f30300aa` → `d6f4fe97`（stash：`w19` 存 `[x29,#0x90]`） |
| hook 3 bootargs | 无（SG 仅 2 个 hook） | `0x631d0` `a1630491` → `b5f4fe97`，缓冲区 `x29+0x118`，最多追加 0xec 字节 |
| 版本串 | `0xd1600` len 12 `SGUV2.0.0B07` → `SGUV2.0.0B08` | `0x92927` len 9 `svn308776` → `rec308776` |
| 改动擦除块 | 1、3、6 | 1、3、4（块 0、块 12 env 不触碰） |
| bootmeta | block 11 @ `0x160000` | block 13 @ `0x1a0000`（块 14–15 保持 FF 预留） |
| 外部函数 VA | 见 SG 文档 | `mtd_read 0x88049144`、`mtd_write 0x880491cc`、`run_command 0x88012094`、`crc32 0x88063d20`、`memset 0x880653e0`、`strlen 0x88065304`、`memcpy 0x88065458`、`printf 0x8806677c` |
| 稳定 blob | `zxboot_stage2.bin` 832 B | `zxboot_stage2_sk-d840n.bin` 866 B |

SK 的 `0x62d90` 原指令是 `ldr x21,[x29,#0xa8]`；patch 后所在函数继续执行时 `x19` 在
`0x63140`/`0x63168` 被覆盖，因此在 `0x63140` 额外插入 stash hook 把最终 slot 存入函数帧
未使用的 `[x29,#0x90]`，供 `hook_bootargs` 在 `0x631d0` 判断 `slot==0 && strlen<=0xec` 后追加
`" sg350h.recovery=1 "`（19 字符+NUL=20）。`0x631d4` 会用 `x19` 重设 `x0`，故 bootargs hook
返回时令 `x1=x29+0x118` 并保留 `x19/x20` 即可。

## 3. 分区布局（DTS 生效后，256 MiB）

| MTD | 偏移 / 大小 | 用途 |
|---|---|---|
| boot | `0x000000` / 2 MiB | BootROM 头 + BTL + U-Boot + env(block12) + bootmeta(block13)；可写 |
| recovery（原 kernel0 / ubiconcat0） | `0x00200000` / 32 MiB | 恢复槽：纯 FIT kernel+initramfs |
| kernel1 | `0x02200000` / 32 MiB | ZWRT 正常固件 kernel（`#conf@133`） |
| others / parameter tags / usercfg / middleware / wlan | `0x04200000` 起原偏移不变 | 出厂/校准只读分区 |
| ubi（仅 `ubiconcat1`） | `0x05c00000` / 164 MiB | dynamic rootfs + rootfs_data |

DTS：`target/linux/zte/files/arch/arm64/boot/dts/zte/zx279133-skyworth-sk-d840n.dts`。
相比原厂 DTS 的改动：`boot` 去掉 `read-only`；`ubiconcat0` 标签移除并改为无标签
`partition@200000`、`label = "recovery"`、`reg = <0x00200000 0x02000000>`；
`ubi-concat` 的 `devices = <&ubiconcat1>`，子分区 `ubi` reg 改为 `<0x0 0x0a400000>`（164 MiB）。

## 4. 离线生成与验证

```sh
# 生成两份 stage2 blob（幂等；SG350H 输出保持字节不变）
sh target/linux/zte/sg350h-recovery/build-zxboot-patch.sh /tmp/out

# 识别 stock 镜像（自动识别 sk-d840n）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py info <sk-stock-boot.bin>

# 阶段二补丁 + 校验
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py stage2 \
    <sk-stock-boot.bin> /tmp/out/sk-boot-stage2-2m.bin
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py verify-stage2 \
    /tmp/out/sk-boot-stage2-2m.bin

# 1 字节版本串测试镜像（用于串口验证 BootROM 放行）
python3 target/linux/zte/sg350h-recovery/zxboot_patch.py test-version \
    <sk-stock-boot.bin> /tmp/out/sk-boot-version-test-2m.bin
```

已知离线结果（基于公开 stock 镜像 `0f8efd0c…f941`）：

- patched 镜像 2 MiB，只改动块 1/3/4；SHA-256 `e2e9107602e93e8d08faa19d06baf124014fccb6d564dcce9f205574178b8246`。
- version-test 镜像 SHA-256 `318e2dbc97c307f4b63b63a3bd7b7a54cc79e6c686baf4c36a52eea10ba165b6`。
- Unicorn 仿真（8 组场景）与真实 patched hook 入口仿真全部通过：无效 meta、tries 计数、
  `max_tries` 回退、`flags` 强制 recovery、RESET 键、meta 清除、stash+bootargs 边界 0xec/0xed、
  寄存器/栈恢复。
- 公开镜像的 env 是社区旧布局（`bootcmd=mtd read kernel ...`，kernel 8M/dtb/root），
  与 ZWRT 期望的 `bootcmd=zxboot` + kernel1 + 164 MiB UBI 布局不同。**不要整镜像刷入**；
  `install.sh` 只写 cave/hooks/version 三块，保留设备现有 env。若设备当前是社区 env，
  需另行处理 env/bootcmd。

## 5. 恢复槽与安装

恢复槽可用现有 ZWRT `initramfs.itb` 生成（产品名 `"SKYWORTH SK-D840N RECOVERY"`，默认版本
`SKD840N-REC-1`）：

```sh
sh target/linux/zte/sg350h-recovery/build-recovery-slot.sh \
    <initramfs.itb> <sk-recovery.bin> SKD840N-REC-1 sk-d840n
```

首次迁移（必须在 RAM initramfs 中执行；`install.sh` 自动按 DT compatible 识别板卡）：

```sh
sh /usr/share/sg350h-recovery/install.sh \
    --recovery /tmp/sk-recovery.bin \
    --boot /tmp/sk-boot-stage2-2m.bin

sysupgrade -n /tmp/sysupgrade.bin
```

`install.sh` 对 SK-D840N 校验：版本串 `rec308776` @ `0x92927` len 9、cave 首字
`ff0324d1` @ `0x20200`、三个 hook `1cf5fe97` @ `0x62d90` / `d6f4fe97` @ `0x63140` /
`b5f4fe97` @ `0x631d0`、boot 分区 ≥ `0xa0000`，只写擦除块 `1/3/4`，并在最后向
bootmeta block 13 @ `0x1a0000` 写入清零页（2048 B，CRC 与 SG 共用 `bootmeta-clear.bin`）。
恢复系统与 Web 页面按 `/proc/device-tree/compatible` 显示 `Skyworth SK-D840N`。

## 6. 风险与待确认项

- 需确认目标设备 U-Boot 为 `svn308776`（不是 `svn358069`）；若不是，当前 profile 会拒绝，需 dump 后重新分析。
- 需确认设备 boot 分区 `0x1a0000..0x200000` 全 FF（工具会强制检查）；否则不能写入 bootmeta。
- 公开镜像只有社区 env，无用户设备的原厂 env dump；`bootcmd=zxboot`、内核/UBI 布局需实机确认。
- D840N 是否走与 SG 相同的 RESET GPIO（`gpio0.0` active low）尚未实机验证；DTS 与原厂/参考文档一致。
- 刷写 boot 块 1/3/4 期间断电需要串口 BTL/xmodem 恢复；首次上机先用版本测试镜像和串口验证。
- 恢复 Web 无登录认证，仅应在受控 LAN 使用。