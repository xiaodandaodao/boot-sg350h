# SG350H recovery host tools

阶段二工具（全部只操作离线镜像文件，不改设备；未经用户允许禁止刷写实测）：

- `build-recovery-slot.sh <initramfs.itb> <out.bin> [version]`
  调 `../mkfw/zte-onu-mkfw.py` 把 ZWRT `initramfs.itb` 包成 kernel0 用的纯 FIT 槽镜像
  （无 `-r`，`--slot-size 0x2000000 --spare-blocks 4`），用于 `recovery` 分区。
- `build-zxboot-patch.sh [out-dir]`
  用 AArch64-capable clang 汇编 `zxboot_stage2.S`，并由 `zxboot_patch.py build-blob`
  提取重定位后的平坦 blob 与符号表，生成 `zxboot_stage2.bin`（832 B）与 `zxboot_stage2.json`。
- `zxboot_patch.py info <mtd0-boot.bin>`
  打印 boot 2 MiB 布局、版本串、cave 状态、阶段二 hook 地址。
- `zxboot_patch.py make-bootmeta --out bootmeta.bin [--size 0x800] [--tries N --max-tries 3 --flags 0x1]`
  默认输出 128 KiB 整块；`--size 0x800` 生成块 11 页镜像（固件里的 `bootmeta-clear.bin` 即 2048 B）。
- `zxboot_patch.py parse-bootmeta bootmeta.bin`
- `zxboot_patch.py test-version <mtd0-boot.bin> <out-2m.bin>`
  1 字节版本串测试补丁（`SGUV2.0.0B07` → `B08`），用于串口验证 BootROM 是否放行修改后的镜像。
- `zxboot_patch.py stage2 <mtd0-boot.bin> <out-2m.bin> [--blob ... --map ...]`
  对已知 stock 镜像（sha256 `11076f1d…97a2f`）应用阶段二补丁：
  - 注入 blob 到 U-Boot 内 FF cave（文件 `0x20200..0x20800`）；
  - hook `0x620dc`（slot 选择）与 `0x624b4`（bootargs 追加 `sg350h.recovery=1`）；
  - 版本串 `SGUV2.0.0B07` → `SGUV2.0.0B08`；
  - 只改 NAND 擦除块 1、3、6。
- `zxboot_patch.py verify-stage2 <patched-2m.bin>`
  校验版本串、cave blob、两条 hook 指令。
- `zxboot_patch.py compose <dump> --out <out-2m.bin> ...`
  阶段一旧组合命令（保留；block 7 patch-code 已不用于阶段二）。

阶段二安装/迁移在固件内进行：新 initramfs 下运行
`/usr/share/sg350h-recovery/install.sh --recovery <recovery-kernel0.bin> --boot <boot-patched-2m.bin>`，
再 `sysupgrade -n <sysupgrade.bin>`。详见 `docs/sg350h-recovery.md`。
