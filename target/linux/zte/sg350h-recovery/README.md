# ZX279133 recovery host tools (SG350H / SK-D840N)

阶段二工具（全部只操作离线镜像文件，不改设备；未经用户允许禁止刷写实测）：

- `build-recovery-slot.sh <initramfs.itb> <out.bin> [version] [board]`
  调 `../mkfw/zte-onu-mkfw.py` 把 ZWRT `initramfs.itb` 包成 32 MiB 纯 FIT 槽镜像
  （无 `-r`，`--slot-size 0x2000000 --spare-blocks 4`）。`board` 默认 `sg350h`，
  SK-D840N 用 `sk-d840n`；分别写入 SG350H `recovery`（原 kernel0）或 SK-D840N
  `ubiconcat0` 回收出的 `recovery` 分区。
- `build-zxboot-patch.sh [out-dir]`
  用 AArch64-capable clang 汇编两份 stage2，并由 `zxboot_patch.py build-blob`
  提取平坦 blob 与符号表：
  - `zxboot_stage2.bin/.json`（SG350H，832 B）
  - `zxboot_stage2_sk-d840n.bin/.json`（SK-D840N，866 B）
- `zxboot_patch.py info <mtd0-boot.bin> [--board sg350h|sk-d840n]`
  打印 2 MiB boot 布局、版本串、cave 状态、hook 地址；默认按 stock 哈希/版本串
  自动识别板卡。
- `zxboot_patch.py make-bootmeta --out bootmeta.bin [--board ...] [--size 0x800] [--tries N --max-tries 3 --flags 0x1]`
  默认输出 128 KiB 整块；`--size 0x800` 生成运行时页镜像（固件里的
  `bootmeta-clear.bin` 即 2048 B）。
- `zxboot_patch.py parse-bootmeta bootmeta.bin`
- `zxboot_patch.py test-version <mtd0-boot.bin> <out-2m.bin> [--board ...]`
  仅改版本/banner 串的测试补丁（SG350H `SGUV2.0.0B07`→`B08`；SK-D840N
  `svn308776`→`rec308776`），用于串口验证 BootROM 是否放行修改后的镜像。
- `zxboot_patch.py stage2 <mtd0-boot.bin> <out-2m.bin> [--board ... --blob ... --map ...]`
  对已知 stock 镜像应用阶段二补丁：

  | board | stock 匹配 | cave/hook 地址 | 版本串 | 改动擦除块 | bootmeta |
  |---|---|---|---|---|---|
  | `sg350h` | 全镜像 sha256 `11076f1d…97a2f` | U-Boot VA=file+`0x88000000`；hook `0x620dc`、`0x624b4` | `0x0d1600` | 1、3、6 | block 11 @`0x160000` |
  | `sk-d840n` | stage1 `d4d7a4bf…31f4` + stage2 `5b084490…8fe9`（忽略 env） | U-Boot VA=file+`0x87fe0000`；hook `0x62d90`、`0x63140`、`0x631d0` | `0x092927` | 1、3、4 | block 13 @`0x1a0000` |

  SK-D840N 的公开 `svn308776` 镜像（sha256 `0f8efd0c…f941`）带社区版 env，
  与刷 ZWRT 的原厂 env 可能不同；工具只校验 stage1/stage2 并保持 env 块
  （`0x180000..0x1a0000`）原样，只写入 cave/hooks/version 所在擦除块。
- `zxboot_patch.py verify-stage2 <patched-2m.bin> [--board ...]`
  校验版本串、cave blob、hook 指令和 stage1 stock 哈希。
- `zxboot_patch.py compose <dump> --out <out-2m.bin> ...`
  阶段一旧组合命令（保留；block 7 patch-code 仅 SG350H、已不用于阶段二）。

阶段二安装/迁移在固件内进行：新 initramfs 下运行
`/usr/share/sg350h-recovery/install.sh --recovery <recovery-slot.bin> --boot <boot-patched-2m.bin>`，
再 `sysupgrade -n <sysupgrade.bin>`（两块板卡相同，`install.sh` 自动识别板卡）。
详见 `docs/sg350h-recovery.md` 与 `docs/sk-d840n-recovery.md`。