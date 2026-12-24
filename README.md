# boot-sg350h

给 ZX279133 路由器（STAR SG350H、创维 SK-D840N）加一个**断电也进得去的 Web 恢复页**：
固件刷坏了不用拆机，浏览器里重新刷写、导出备份、或从备份还原。

实现方式是给原厂 zxboot 打一个约 0.8 KiB 的补丁，恢复系统跑在原 `ubiconcat0` 位置的
32 MiB `recovery` 槽里，与正常固件完全独立。

## 支持的板卡

| 板卡 | 恢复槽 | 正常固件 UBI | 补丁改写的 boot 擦除块 |
|---|---|---|---|
| STAR SG350H | `recovery` 32 MiB @ `0x200000` | 179 MiB | 1 / 3 / 6 |
| 创维 SK-D840N | `recovery` 32 MiB @ `0x200000` | 164 MiB | 1 / 3 / 4 |

## 能做什么

- **进得去**：连续 3 次启动失败自动进恢复；长按 RESET 上电进恢复；正常系统里一条命令进恢复。
- **刷得回**：上传 `sysupgrade.bin`，校验 SHA-256 后 `sysupgrade -n`，清计数并自动重启。
- **备得走**：把 boot 分区 + 恢复槽（正常系统下还带配置）打成一个包下载到电脑。
- **还原得准**：备份包先只读校验（板卡、长度、厂商标头 CRC32、SHA-256），摘要确认后才写入。
- **看得清**：只读体检，逐项检查引导区、补丁标记、启动计数、恢复槽。

## 如何使用

### 1. 进恢复页

三种方式，任选一种。恢复系统起来后：网线插 lan1/lan2，DHCP 拿地址，浏览器打开
**http://192.168.1.1/**。

| 方式 | 操作 |
|---|---|
| 正常系统主动进 | `recovery-request`（会立即重启；`--no-reboot` 只置标志） |
| 按住 RESET 上电 | 上电前按住 RESET，判定完成（约 1 秒内）即可松开，等 20–30 秒 |
| 启动失败兜底 | 连续 3 次启动失败后自动进恢复（`max_tries=3`） |

请求写在 bootmeta 的 flags 位里，写完就断电也不会丢。

RESET 不是「按住 N 秒」那种交互：固件只在启动早期读一次引脚电平，读到按下后再隔约 200 ms
复核一次（防抖），确认按下就进恢复，之后不再检测。所以关键是**上电那一刻键已经按下**，
按多久不影响结果，判定完成后松手即可。

### 2. 刷写固件

恢复页「刷写」→ 选择 `*-sysupgrade.bin`（≤64 MiB）→ 上传后自动算 SHA-256 →
「开始刷写」。写入 kernel1 与 UBI，完成后自动重启，约 2–4 分钟。**过程中不要断电。**

### 3. 备份

推荐在**正常系统**里做，这样能连配置一起备份：

```sh
sg350h-backup                  # 输出路径，默认 /tmp/sg350h-recovery/
sg350h-backup -o /tmp/share    # 指定目录
sg350h-backup --no-config      # 只备固件层
scp root@192.168.1.1:'<包路径>' .
```

也可以直接在恢复页「备份」里点「导出备份」（只有固件层，读不到 overlay）。

### 4. 还原

恢复页「还原」→ 选备份包 → 上传校验（不写闪存）→ 看摘要 →「开始还原」。

默认**只重写恢复槽**；勾选「同时还原引导分区」才会写 boot 块 1–15（块 0 永不写，且只在
恢复环境里允许）。命令行等价：

```sh
restore.sh --verify /tmp/xxx.tar.gz                # 只读校验，输出 JSON
restore.sh --apply  /tmp/xxx.tar.gz                # 重写恢复槽
restore.sh --apply  /tmp/xxx.tar.gz --with-boot    # 连 boot 分区一起还原
```

### 5. 体检

恢复页「体检」，或命令行：

```sh
install.sh --check          # 人读
install.sh --check --json   # 给脚本用
```

### 命令速查

| 命令 | 作用 |
|---|---|
| `recovery-request` | 置标志并重启，下次启动直接进恢复页 |
| `recovery-request --status` | 看 bootmeta（tries/flags/CRC）与恢复槽状态 |
| `recovery-request --cancel` | 取消挂起的恢复请求 |
| `sg350h-backup` | 生成备份包并打印路径 |
| `restore.sh --verify/--apply` | 校验 / 还原备份包 |
| `check.sh [--json]` | 只读体检 |

## 发布

每次推 `main` 自动打一个快照 Release（也可在 Actions 里手动触发）。tag 与产物名都带 UTC 时间戳
`YYYYMMDD-HHMMSS`，字典序就是时间序，列表里越靠上越新。

```
snapshot-20261224-111757
├─ boot-sg350h-20261224-111757-2199e2d.tar.gz      源码快照（补丁、blob、文档）
├─ patches-20261224-111757.tar.gz                  补丁快照
├─ zxboot_stage2-20261224-111757.bin               SG350H 注入代码
├─ zxboot_stage2_sk-d840n-20261224-111757.bin      SK-D840N 注入代码
├─ zxboot_stage2*-20261224-111757.json             hook 地址表
└─ SHA256SUMS-20261224-111757.txt / manifest.json  校验值
```

```sh
shasum -a 256 -c SHA256SUMS-*.txt
```

CI 会用 clang 重新汇编两份 `.S`，与仓库里提交的 blob 逐字节比对，不一致直接失败——所以
Release 里的二进制一定和源码对得上。

## 注意

- 刷写 boot 相关擦除块时断电需要串口（BTL/xmodem）恢复，请先备好原厂 boot dump 与串口工具。
- 恢复页没有登录认证，只监听 LAN，别把 lan1/lan2 接到公网。
- 本项目**尚未在真实设备上刷写验证**；首次上机请先串口确认 BootROM 放行，再按
  `docs/build.md` 的步骤迁移。
- 未经设备所有者明确许可，请勿在真实设备上安装或刷写。

## 文档

- `docs/build.md` — 离线生成补丁 boot / 恢复槽镜像、首次迁移、补丁快照说明
- `docs/sg350h-recovery.md` — 完整设计（分区、zxboot 布局、bootmeta、Web API、风险）
- `docs/sk-d840n-recovery.md` — SK-D840N 适配差异

## 来源与许可

- 基线：`xiaodandaodao/ZWRT` 的 `next` 分支（`58d2e9de`）
- GPL-2.0（见 `LICENSES/GPL-2.0`）
