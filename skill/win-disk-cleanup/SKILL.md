---
name: win-disk-cleanup
description: Windows 磁盘空间体检与安全清理工作流。用户说「C 盘满了 / 磁盘清理 / 看看有什么能删 / 空间不够 / 清一下缓存 / 给我一张容量图 / 全盘扫描 / 检查所有盘」「某个软件我不要了帮我清掉」时使用。含：一次问清不来回的问法、全盘容量图流水线（tools/scan_disk.py + build_treemap.py）、多盘只读扫描与逐盘对账（scripts/scan-all-drives.ps1）、本机实测漏点清单、能不能删的判据库（包管理器身份验证 / 应用数据挖用户文件 / 缓存 vs 登录态 / 重复副本）、safe-delete 机制的 fail-closed 行为规范、「拒绝访问」三成因、AI 工具会话目录回滚备份的套娃陷阱、robocopy 汇总行的本地化解析陷阱、以及写扫描代码的元数据雷区（NTFS 负数 mtime 会让 time.localtime() 抛 OSError 并污染聚合结论）。
agent_created: true
---

# Windows 磁盘清理工作流

## 0. 怎么用这个技能

**触发**：用户提 C 盘/磁盘空间、「看看什么能删」、「给我一张容量图」，或者说「XX 软件我不要了」。

### 三条纪律（违反过，都出过事）

1. **扫描 = 只读。** 第一遍只出报告和清单，绝不边扫边删。
2. **先备份、再删除。** 动任何应用数据目录前，先把它里面的**用户文件**挖出来备到别的盘。
3. **本机删除是 fail-closed 的**：进不了回收站就坚决不删，**不要试图绕过**（见 §6.1）。

### 2026-12-01 新增的三条硬规则（都出过事，违反必翻车）

1. **扫描脚本改口径，先在小目录对真值再全量跑。** robocopy 的汇总行表头是本地化的（`Dirs :` / `目录:`），按英文正则解析会静默返回全 0，不报错。改用 .NET 目录栈遍历。详见 `references/pitfalls-2026-12.md` 第 14 条。

2. **永远不要手动删 AI 工具自己的回滚备份目录。** 在 `workspace\sessions\<id>\modify_backup_v2\commits\` 下面删东西只会写墓碑标记，物理删除由后台 GC 线程节流执行；删除动作本身又被当成一次修改去提交新回滚点，提交失败就留下未索引副本，体积从 12G 顶到 26.8G。正确动作只有「完全退出工具 → 重开 → 等 1~2 分钟」，GC 会自己清干净。详见 `references/pitfalls-2026-12.md` 第 13 条。

3. **多盘扫描必须逐盘对账，不能合并。** C 盘缺口通常是 WindowsApps（TrustedInstaller 锁死）加 System Volume Information 加 NTFS 元数据，可达 21G；D/E/F 数据盘缺口一般只有 1~4G。合并对账会把系统盘的问题摊薄成「整体正常」。详见 `references/pitfalls-2026-12.md` 第 15 条。

4. **先拍快照再动手。** 每次清理前给相关盘拍一份快照存基线。下次空间又掉了，直接对比两份快照，看「谁变大了」，不用从零重扫一遍再猜。这是 WhoShitsOnMyC 那类工具的核心思路，详见 `references/snapshot-design.md`。

**每次扫描后先做三件事**：把结果单独存文件（不要覆盖上一轮）、用 diff 列出与上轮的变化、逐项核实变化是否对应真实的文件增删。最近一轮的完整案例见 `references/case-2026-12-01.md`，里面记录了 14.7G → 47G 的完整账本、四盘扫描结果、以及 19:11 复扫确认。

### ★★ 最重要的一条：**一次问完，不要一轮轮问**

用户最烦的就是「清个垃圾要来回问二十轮」。**正确姿势**：
1. 先把所有能自己查的查完（跑脚本、出图、量化体积）
2. 然后**用一次 `AskUserQuestion`（最多 4 问）把所有需要他决策的事一次问完**
3. 拿到答复后一口气执行完

**反面教材（2026-09-24 真实教训）**：那一轮我分了 8 次才清完，用户直接说「清个垃圾都要搞这么久，真的是专业一点好吗」。

---

## 1. 标准流水线（六步，别跳）

| 步 | 做什么 | 产出 |
|---|---|---|
| **S0** | 现场体检：跑 `scan_disk.py` + 一次跑完 §4.2 的必查清单 | `disk-scan.json` + 各漏点体积 |
| **S1** | 出容量图：跑 `build_treemap.py` | `C盘容量图.html`（可点钻取） |
| **S2** | 出待确认清单：三档分类（零风险 / 需确认 / 别碰），每条带路径+体积+风险 | 清单文件 |
| **S3** | **一次确认**：`AskUserQuestion` 一次问完（见 §2） | 用户的选择 |
| **S4** | 执行：先备份用户文件 → 分批删 → 每批核验 | 执行日志 |
| **S5** | 交付：报告 + 解释"空间在哪" + 下次怎么防 | 报告 + 记忆/skill 更新 |

耗时基准（本机实测）：全盘扫描 **21–56 秒**，出图 **< 5 秒**。所以"体检"这一步没有理由拖。

---

## 2. ★ 一次问清楚的清单

### 2.1 先拿数据，再问

**空手问 = 用户没法决策 = 必然来第二轮。** 问之前至少要有：各目标的具体路径、体积、性质（缓存/安装目录/用户数据）。

### 2.2 一次问完的 4 件事（用一次 AskUserQuestion 发出去）

| # | 问什么 | 选项怎么写 |
|---|---|---|
| 1 | **执行范围**（multiSelect） | 按批次列，每条写清「包含什么 / 回收多少 / 风险等级 / 需要不需要关软件」 |
| 2 | **回收站怎么处理** | 「我自己看一眼再清」/「帮我清空」 |
| 3 | **需要关软件的那批谁关** | 「我自己关好」/「你帮我关（可能丢未保存内容）」/「跳过这批」 |
| 4 | **系统设置类（pagefile 等）** | 「我自己手动改（给步骤）」/「先不动」 |

### 2.3 不用问，自己查自己定的

- 各目录体积、文件类型分布、是否被占用
- 哪个是当前版本、哪个是旧版本（查配置/版本号）
- 哪些是纯缓存、哪些含登录态
- 文件之间是否字节相同（算哈希）
- 有没有 junction / 符号链接（判断"几十份"是不是假象）

### 2.4 必须问、绝不能自作主张的

- **删除**（任何删除，逐批拿确认）
- **关掉用户正在用的软件**（可能丢未保存内容）
- **碰系统设置**（pagefile / 还原点 / 电源）
- **清空回收站**（唯一的后悔药）
- **决定"这个软件还要不要"**（你只能告诉他有什么，不能替他判断）
- **应用数据里挖出来的用户文件怎么处理**

---

## 3. 工具（随本技能携带，路径已去硬编码）

### 3.1 `tools/scan_disk.py` —— 全盘容量扫描

```bash
PY="C:/Users/<用户>/.workbuddy/binaries/python/versions/3.13.12/python.exe"
python tools/scan_disk.py <输出目录> [驱动器]        # 默认 输出目录=当前目录, 驱动器=C:\
```

- 用 `os.scandir` 迭代（**不要用 `os.walk`**）；`DirEntry.stat(follow_symlinks=False)` 在 Windows 上复用 scandir 缓存，不额外发系统调用
- **必须跳过 junction**（`entry.is_junction()`，Python ≥3.12）：否则死循环 + 重复计数（本机实测跳过 **2030** 个）
- 记录策略：深度 ≤4 无条件记录，或任意深度 ≥100 MB，最多 8 层 → 保证树完整又能钻深
- **读不到的路径单独收集**，不吞成 0
- 输出：`scanned_total` / `top_level` / `dir_size` / `big_files`(>200MB) / `unreadable` / `stats`

### 3.1b `scripts/scan-all-drives.ps1` —— 多盘只读快扫

用户说「全盘扫描」「不仅是 C 盘」「检查一下所有盘」时使用。它按盘逐个输出 `full_<X>.txt`，每份都带「扫描量 / 系统报告已用量 / 缺口 / 可用量」四行对账。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/scan-all-drives.ps1 -Root 'C:\' -OutFile "$env:TEMP\scan-C.txt"
```

要点：走 .NET `DirectoryInfo.EnumerateDirectories/EnumerateFiles` 栈式遍历，跳过 `ReparsePoint`，不用 robocopy 汇总行，不用 `Get-ChildItem` 递归（慢一个数量级）。实测四盘 2.79T、C 盘 152G / 105 万文件，全部扫完 166 秒。换机器或换口径后，先在 `C:\msys64` 这类小目录上对一次真值，再全量跑。

### 3.1c 磁盘快照：记录基线 + 找出谁在长

用户问「空间怎么又少了」「下次怎么快速定位」「全盘快照」时使用。

**交互式排查优先推荐 WhoShitsOnMyC**（`Kami958/WhoShitsonMyC`，v1.2.0 单文件 exe，GPL-3.0）。它快三倍、有图形界面、diff 能逐层下钻，节点还带 mtime、链接目标和不可比较标记。本仓库不捆它的可执行文件，只给下载地址和用法；它的「待删列表」会真删文件，用之前仍走本 skill 的确认、备份、逐项核验纪律。实测对比见 `references/whoshitsonmyc-comparison.md`。

自动化脚本、定时基线、需要精确物理占用（不被 junction 干扰）的场景，用下面这套自己的 CLI：两个脚本 `scripts/snapshot.ps1` 拍快照，`scripts/snapshot-diff.ps1` 出对比报告。两套快照格式互不兼容，别混着比。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot.ps1 -Root 'C:\' -OutDir 'D:\DiskSnapshots' -Label baseline
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot.ps1 -Root 'C:\' -OutDir 'D:\DiskSnapshots' -Label after
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot-diff.ps1 -BasePath <旧快照.json> -CurrentPath <新快照.json> -OutFile <报告.md>
```

快照按目录聚合体积、文件数、直接子目录数、权限错误数和跳过的链接数，不逐个文件存，四盘基线合计只有 57MB。对比报告给出总账、顶层增长分布、增长/缩减/新增/消失目录，权限一侧读不到的目录标「不可比较」而不是当成暴涨。

使用前三个前提：两份快照的 `-Root` 完全一致；权限级别一致（都管理员或都普通用户）；拍完后用同一份快照自比一次，结果必须全零。完整设计与实测数据见 `references/snapshot-design.md`。

### 3.2 `tools/build_treemap.py` —— 生成可钻取的容量图

```bash
python tools/build_treemap.py <数据目录>            # 读该目录的 disk-scan.json
```

- **树形重建**：把扁平 `path -> size` 按父路径归并；子项之和小于父目录的部分补一个「（其余零散文件）」节点 —— **否则方块面积会撒谎**
- **剪枝**：子项 <150 MB 合并、每层最多 14 个 → 节点从几万降到 ~660，HTML 从 6.3 MB 降到 **~97 KB**
- squarified treemap（纯 JS ~40 行）+ 点击钻取 + 面包屑；配色按顶层分支固定色相，每层用 `shade()` 调暗表达层级
- 主题用 `prefers-color-scheme` 自适应（独立 HTML 无法预知 IDE 主题）
- 必含：摘要卡（总容量/已用/可用/**读不到**）、占比条、大文件 Top30、**读不到目录清单 + 补齐命令**

### 3.3 两个按需清理脚本（不做定时任务）

| 脚本 | 作用 |
|---|---|
| `tools/清理沙箱日志.bat` + `clean-sandbox-logs.ps1` | 删 `~/.workbuddy/logs/sandbox/` 下除今天以外的日期目录；失败会自动摘 Deny 再试 |
| `tools/清理残留日志.bat` | 删 `~/.workbuddy/logs/*.expired-*` |

**给用户的话**：「不搞定时任务，你哪天觉得占了就双击一下。」

### 3.4 `tools/check_pagefile.ps1` —— 分页文件配置核查（只读）

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File tools/check_pagefile.ps1
```

用户说「我改了虚拟内存，帮我看看对不对」时**直接跑这个**。它会：
1. 读注册表 `PagingFiles`（权威配置）+ 列出该键里的**非默认项**（优化软件痕迹）
2. 用 `Get-ChildItem -Force -Filter` 找出各盘 `pagefile.sys` 实体（**绕开内核锁导致的 `Test-Path` 假阴性**）
3. 用 `\Paging File(*)\% Usage` + `Win32_PageFileUsage` 列出**真正生效**的分页文件
4. **提交上限精算**：`实测提交上限` vs `物理 + 生效分页之和`，吻合即配置正确
5. 逐盘判定「已生效 / 文件在但没生效」，并给出修复建议

**通过判据**：提交上限 ≈ 物理 + 各盘生效分页之和；且 `Paging File(*)\% Usage` 列出**配置了几个就几个**实例。

> ⚠️ 写 .bat 的硬规矩：**必须 CRLF**。LF 写的 .bat 会让 `cmd.exe` 解析多行 `for ... do (` 出错，报出包括"拒绝访问"在内的怪错，把人误导到权限方向。
> ```bash
> sed -i 's/\r$//; s/$/\r/' x.bat ; od -c x.bat | head -2   # 验证看到 \r \n
> ```
> ⚠️ **.bat 正文一律纯 ASCII**（中文会被 cmd 按 GBK 解析成乱码，然后把行拆碎，报 `'楀彛' 不是内部或外部命令` 这类怪错）。
> **要中文输出就让被调用的 .ps1 / Python 去打印**。
> 自查用这个（⚠️ **`grep '[^\x00-\x7F]'` 在 Git Bash 里不生效** —— POSIX 括号表达式不支持 `\x` 转义，会假报"全是非 ASCII"）：
> ```bash
> LC_ALL=C grep -n '[^ -~]' x.bat        # 或者直接按字节判：
> python -c "print([i for i,l in enumerate(open(r'x.bat','rb').read().split(b'\n'),1) if any(b>127 for b in l)])"
> ```
> ⚠️ 自包含 `-EncodedCommand` 版本有上限：**cmd 命令行 8191 字符**，换算约 **源字符数 ≤ 2900**。超了就拆成 `X.bat` + `X.ps1` 两个文件，**ps1 必须带 UTF-8 BOM**（否则 PS 5.1 按本地代码页读，中文全乱）。

---

## 4. 本机必查清单（每次一次跑完，都是实测踩出来的）

### 4.1 按历史收益排序

| 排名 | 目标 | 本机实测峰值 | 性质 |
|---|---|---|---|
| 1 | `C:\pagefile.sys` | **25 G** | 系统设置，**用户手动改**，一次拿 20-23 G 且不复发 |
| 1b | `AppData\Local\Claude-3p\vm_bundles\` | **9.4 G** | Claude Code 的 Linux 沙箱虚拟机（`rootfs.vhdx` 7.5 G + `.zst` 1.25 G）。**删了不影响 CLI 本体，只丢 VM 沙箱** |
| 1c | `Roaming\Tencent\xwechat\log\` | **3.4 G / 3 周** | 微信 4.x 的 `.xlog`，**每天 100 MB+，只增不删**（2026-11-07 新发现） |
| 1d | `Edge\...\Default\Service Worker` | **2.7 G** | 纯缓存，删了 Edge 自建。需先关 Edge |
| 2 | `~/.workbuddy/logs/sandbox/` | **5.1 G** | 审计日志，**被"大范围遍历目录"引爆** |
| 3 | `AppData\Local\Temp` 的 `scoped_dir*` | **7.5 G** | 浏览器自动化残留 |
| 4 | `~/.workbuddy/logs`（含 `.expired-*`） | **3.9 G** | 官方保留机制坏了，Deny ACL 自锁 |
| 5 | 各 Electron 客户端缓存 | 各 1–2 G | Edge / 豆包 / 飞书 / WPS / WeFlow / 360se6 |
| 6 | `AppData\Local\@*updater\` | 各 0.2–0.5 G | 更新包残留 |
| 7 | 包管理器缓存 | 各 0.2–1.2 G | npm / pnpm / pip / uv |
| 8 | 打包/测试残留 | **1.9 G** | `WorkBuddy\<时间戳>\dsh-packager\` 这类 |
| 9 | 版本管理器旧版本 | 各 0.08–0.24 G | nvm / playwright / `-3p` 目录 |
| 10 | 重复运行时副本 | 约 4.5 G（可消 ~1 G） | node / codex / claude |

### 4.2 一次跑完的体检脚本

```bash
H="$HOME"; T="$H/AppData/Local/Temp"; E="$H/AppData/Local/Microsoft/Edge/User Data/Default"
df -h /c
du -sh /c/pagefile.sys /c/swapfile.sys 2>/dev/null
du -sh /c/\$Recycle.Bin
du -sh "$T"                                                   # ← 优先，最常爆
du -sh "$H/.workbuddy/logs" "$H/.workbuddy/logs/sandbox" "$H/.workbuddy/traces"
du -sh "$H"/AppData/Local/@*updater* 2>/dev/null
du -sh "$E/Service Worker" "$E/Cache" "$E/Code Cache"
du -sh "$H/AppData/Local"/{Doubao,Feishu,Microsoft,Packages,OpenAI,nvm,Programs} 2>/dev/null
du -sh "$H/AppData/Roaming"/{Tencent,LarkShell,kingsoft,weflow,secoresdk} 2>/dev/null
du -sh "$H/AppData/Local"/{npm-cache,npm-cache-new,pnpm-cache,pip,uv} 2>/dev/null
find "$H/AppData/Local/wsl" -iname "*.vhdx" -exec ls -lh {} \; 2>/dev/null
find "$H/WorkBuddy" -maxdepth 2 -type d -iname "*dsh-packager*" 2>/dev/null
```

### 4.3 每个漏点的判据

#### ① `pagefile.sys` —— 单笔最大，且不复发

- 32 G 内存被自动配成 20-25 G 很常见
- **只能用户手动改**（要管理员 + 重启），步骤：`Win+R` → `sysdm.cpl` → 高级 → 性能设置 → 高级 → 虚拟内存 → 更改
- **保守方案（推荐）**：C 盘「自定义 2048 / 4096」+ 目标盘「自定义 16384 / 32768」
- ⚠️ **目标盘千万别手动填小数字**。本机实测历史峰值用过 **18.5 G**

##### 🚨 必知：「设置了」不等于「生效了」—— 而且有两种不同的失败

**失败模式 A：文件在、体积也对，但没进分页集合**

**2026-09-25 实测**：C 设 2048/4096、D 设「系统管理的大小」，重启也做了。结果 D 那个 4.81 G 的 `pagefile.sys` 建出来了，但根本没进分页集合 ⇒ 生效的只有 C 的 2 G。
⇒ **「系统管理的大小」在非系统卷上可能只建文件、不激活。文件存在 ≠ 生效。**

**失败模式 B（更阴）：设置时生效，重启后文件整个消失 —— `PagefileOnOsVolume = 1`**

**2026-09-25 当天第二个事故**：用户把 D 改成「自定义 16384 / 32768」，**没弹重启提示**（弹的是"是否覆盖已有 pagefile.sys"，不是重启提示）。一测 —— **当场就生效了**：提交上限 33.50 → **49.50 GB**，正好 = 内存 31.5 + C 2 + D 16，而且内核计数器里多出 `\device\harddiskvolume5\pagefile.sys`。

**然后重启，全丢了**：`D:\pagefile.sys` 消失、提交上限退回 33.50 GB、内核只认 C 一个，而注册表配置完好无损（字节级检查过，没有隐藏字符）。

根因是 **`PagefileOnOsVolume = 1`**。微软 KB929820：

> 设成 1，**只有操作系统所在的卷**会被会话管理器（SMSS）考虑作为分页文件的位置。
> **BitLocker 启用时会自动创建这个值并设为 1；即使后来关掉 BitLocker，它也不会被删。**

⇒ 开机时 SMSS **静默忽略**非系统卷那条配置（**事件日志里一条记录都没有**，别指望靠日志找到它）；而设置界面走的是在线路径、不检查这个值 ⇒ **当场生效、重启就丢**。

**⚠️ 回答用户"为什么没提醒我重启"**：Windows 对分页文件分两种处理 —— **新增/改大可以当场在线生效、不要求重启**；**缩小/删除在用中的才必须重启**。所以"没弹重启提示"**不代表没生效**，实测反而证明当场就生效了。这个反直觉点一定要主动讲，否则用户会以为是自己的操作问题。

**★ 不用管理员就能确认"哪个盘加密了"**：读事件日志 `Microsoft-Windows-BitLocker/BitLocker Management`（普通权限可读），搜 `Device Encryption initialized automatically for volume X:` / `BitLocker encryption was started for volume X:`，再反查有没有解密记录。
（2026-09-25 本机实测：**C/D/E 三盘在 2026-03-15 同一天被设备加密初始化**，恢复密钥当天备份到微软账号；F 是用户自己开的 BitLocker To Go。**用户一直以为"只有 F 加密"** —— 因为设备加密用 TPM 自动解锁、开机不问密码，完全无感。）
⇒ **教训：不能拿用户的认知当事实。** 他说"只有 F 加密"是诚实的，但他的"看不到"≠"不存在"。涉及加密/安全性的判断，要么提权实测，要么用日志说话。

**还可能存在的第二个拦路虎**：数据卷靠「自动解锁」在开机后解锁，而 SMSS 建分页文件发生在开机很早的阶段 —— **可能早于数据卷解锁**。这同样能解释"在线创建总成功、开机创建总失败"。改完 `PagefileOnOsVolume` 重启若仍不生效，大概率是它，那就只能把分页文件放回系统盘。

**★ 判据库：读分页/内存指标时的三个高频陷阱**（2026-09-28 核对一份外来建议时踩到）

**1. `% Usage` 的分母是「当前分配」，不是「最大」**
`\Paging File(*)\% Usage` 与 `CurrentUsage / AllocatedBaseSize` 都是**相对当前已分配的大小**。所以"把页面文件改大 → 使用率下降"是**数学必然**，不构成任何验证。
⇒ **永远不要拿 `% Usage` 当"快满了/有风险"的证据。**
本机实测：`初始 8192 / 最大 24576`，当前分配 8192、已用 4711 ⇒ 57.5%。但**历史峰值才 5658 MB —— 连初始值都没碰到过**，离 24 G 的上限远得很。
⇒ 正确的容量判据只有两个：**提交余量**（Limit − Committed，持续 < 4 G 才危险）、**历史峰值 与 最大值 的距离**。

**2. 判断"卡顿是否来自分页"要看 `Pages Input/sec`，不是 `Page faults/sec`**
- `Page Faults/sec` 五万多是常态 —— 其中绝大多数是**软缺失**（页就在内存里，只换地址映射），**不碰磁盘、不产生卡顿**。拿它当证据等于没证据。
- `\Memory\Pages Input/sec` 才是**从盘上读回内存的速率**，持续几百以上才说明真的在硬分页。
- 本机实测（连续 12 秒采样）：`Pages Input/sec` 平均 **1.58**、最大 **6.00**，`Pages Output/sec` 全 **0** ⇒ **"页面文件快满了所以你卡"这个解释直接被证伪。**
```powershell
Get-Counter '\Memory\Pages Input/sec','\Memory\Pages Output/sec','\Memory\Commit Limit','\Memory\Committed Bytes' -SampleInterval 3 -MaxSamples 4
```

**3. `vmmem` 不一定属于 WSL —— 先验身份再下结论**
本机 3.7 G 的 `vmmem` 曾被误判成 "WSL2"。实测同族进程是 `vmwp.exe`（Hyper-V 虚拟机工作进程）+ `vmcompute.exe` + `Androws*`（安卓模拟器），而 `wslservice.exe` 仅 9 MB、`HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss` 下发行版列表为空。
⇒ **`vmmem` 是 Hyper-V 系虚拟机的通用显示名**，判归属必须连查宿主进程。
```powershell
Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'vmmem|vmwp|vmcompute|wsl|Androws|emulator' }
```

**4. 转述来的数据必须自己复验再评价** —— 那次核对外来建议共 7 处问题，其中 4 处**只有实测才能发现**（含把 `vmmem` 归错给 WSL2、以及把 GiB 按十进制 GB 算导致"提交上限 42.4 GB"这种自相矛盾的数字）。别人给的数字一律先复验。

**两个模式怎么区分**：

| | 现象 | 一句话判据 |
|---|---|---|
| A | 文件在、体积对，但没生效 | 提交上限 = 物理 + **系统盘**那个 |
| B | **注册表配置在、文件根本不存在**，且 `PagefileOnOsVolume = 1` | 同上，但文件枚举会显示"缺失" |

判据（**提交上限精算**，内核口径，最硬）：

```
\Memory\Commit Limit  =  物理可见内存 + 当前所有【生效的】分页文件大小
```

实测：物理 31.50 + C 的 2.00 = **33.50 GB** == 实测提交上限 33.50 ⇒ 精确吻合"只有 C 生效"；若 D 也生效应是 38.31 GB。

三条辅助证据（四条一起看才稳）：
```powershell
Get-Counter '\Paging File(*)\% Usage'          # 只列出 c:\pagefile.sys ⇒ 没有第二个
Get-CimInstance Win32_PageFileUsage            # 只有 C 一条
(Get-Counter '\Memory\Commit Limit').CounterSamples[0].CookedValue/1GB
```

**★ 一条反直觉的判据**：
```powershell
Test-Path C:\pagefile.sys   # → False，但它明明在（内核锁着，Test-Path 查不到）
Test-Path D:\pagefile.sys   # → True
```
**`Test-Path` 说"不存在"的那个反而是在用的那个**（被内核独占锁）。
⇒ 找 pagefile 必须用 `Get-ChildItem <盘>:\ -Force -Filter pagefile.sys`，**不要用 `Test-Path` / `Get-Item`**。

**现成脚本**：`tools/check_pagefile.ps1` —— 一次跑完上面全部检查并给出判定。**给用户改完设置后，让他跑这个脚本回贴结果验证。**

##### 配置建议（2026-09-25 修正）

**大原则先立住：分页文件放系统盘（C）永远是可靠、零加密代价的选择。** 往非系统卷搬只在"系统盘真的没空间"时才值得 —— 而且必须先确认 `PagefileOnOsVolume != 1`，否则白折腾一场。

**路线一：放系统盘（默认推荐）**

| 盘 | 设置 | 说明 |
|---|---|---|
| C（系统盘） | 自定义 **8192 / 24576** | 8 G 起步够日常；上限 24 G 兜底 |

- 系统卷的分页文件**开机必然加载**，不受 `PagefileOnOsVolume` 影响
- C 盘本来就 BitLocker 加密 ⇒ **零安全代价**
- 成本：C 盘占用 8–24 G。**先量 C 盘剩余**（剩 60 G 时这么配很轻松；剩 20 G 就别了）
- 往非系统卷搬的"收益"从 20 G 缩到 8 G —— **先量再决定值不值得**

**路线二：放非系统卷（要先把那道锁拆掉）**

| 盘 | 设置 | 说明 |
|---|---|---|
| C（系统盘） | 自定义 **2048 / 4096** | 保住内核转储能力 + 个别软件的兼容性检查 |
| 目标盘 | **自定义 16384 / 32768** | ← **不要用「系统管理的大小」**，它可能不生效 |

前置条件（缺一不可）：
1. `PagefileOnOsVolume = 0`（管理员改注册表，见"失败模式 B"），改完**重启**
2. **目标卷也开了 BitLocker / 设备加密** —— 否则内存里的密码、密钥（**包括 BitLocker 自己的卷主密钥**）可能以明文留在该卷上，小偷能绕开 C 盘加密。先 `manage-bde -status C:, D:` 确认
3. 目标卷是**内置固定 NTFS 盘**（外接/可移动盘不支持放分页文件）

**为什么目标盘也要填明确数字**：填明确的初始大小能保证 ① 一定被分配 ② 一定计入提交上限 ③ 大小可预期。「系统管理」是把大小交给 Windows 猜，实测它猜了却没分配。

**★ GUI 里改完必须点那个「设置(S)」按钮**，不点不生效 —— 这是最常见的操作失误。

##### 改完的通过判据

```powershell
(Get-Counter '\Memory\Commit Limit').CounterSamples[0].CookedValue/1GB                     # 应 ≈ 物理 + 各盘生效分页之和
Get-CimInstance Win32_PageFileUsage | Select Name, AllocatedBaseSize                        # ← 用这个【数盘符】
(Get-Counter '\Paging File(*)\% Usage').CounterSamples | Select InstanceName, CookedValue   # 仅供参考
```
⚠️ **判断"哪个盘在生效"要用 `Win32_PageFileUsage`，不要用 `\Paging File(*)` 计数器** —— 非系统卷的实例名是 `\device\harddiskvolumeN\pagefile.sys`，按首字母取盘符会得到反斜杠，把**正在生效的盘误判成"没生效"**。（`check_pagefile.ps1` 的初版就犯过这个错：D 盘明明已经生效了，脚本仍报 XX。已改用它 + 提交上限算术双重判定。）

⚠️ **别只看"提交余量够不够"，要看峰值使用率**：C 那个 2 G 的分页文件实测**峰值使用率已到 85.5%**（1751/2048 MB）—— 说明内存压力真实存在。而**分页文件的"峰值用量"会被文件大小截断**（文件只有 2 G，峰值就不可能超过 2 G），所以看到的小数字可能是被截出来的假象，要拿历史峰值（本机 18.5 G）作参照。

##### 顺带会撞见的非默认注册表项

`Memory Management` 键里若出现 `DisablePagingExecutive=1` / `IoPageLockLimit=...` / `LargeSystemCache`，**这些不是 Windows 默认值**，多半是「优化软件」（360 之类）写的。在 32 G 机器上没坏处，但**要主动告诉用户"有东西在动你的内存管理配置"** —— 他多半不知道。

⚠️ **但 `PagefileOnOsVolume` 是例外，别把它算到"优化软件"头上。** 它是 **BitLocker / 设备加密自动写的**（KB929820），且关掉 BitLocker 也不会自动删。误判成"优化软件捣乱"会把你引到错误方向。
（2026-09-25 本文档上一版就把这条写错了，已修正 —— 教训是：**注册表里的非默认值不要一律归给"优化软件"，先查它是不是某个官方机制留下的**。）

#### ② `~/.workbuddy/logs/sandbox/` —— 当前最大单项漏点

- 内容：`<YYYYMMDD>/sandbox_center_<pid>_<n>.log`，每行一次文件访问判定
  ```
  rules: decide_file query_only=true (session=... path=...\Go\test\inline_endian.go)
  ```
- **不是匀速漏，是被"大范围目录遍历"引爆的**：空闲时 **15 秒 0 KB**；遍历 N 个文件 ≈ **N × 4 行**
- 日志按 **10.1 MB** 轮转、**只滚不删**，单日能到 370 个文件 / 3.4 G
- **没有日志级别开关**（`strings` 确认无 `--log-level`、不认 `RUST_LOG`），**但有目录重定向开关**：
  - 环境变量 **`WB_LOG_DIR`** —— `sandbox-center.exe` / `sandbox-cli.exe` / `sandbox-cli-gc.exe` / `sandbox_ffi.dll` 四个都引用它，默认路径串是 `.workbuddy`+`logs`+`sandbox`
  - ⇒ 可以把它重定向到 D 盘。⚠️ **无官方文档，要实测验证再承诺**（设变量 → 重启 WorkBuddy → 看新目录有没有日志）
- ⚠️ 删之前先 `find … -type f ! -name "*.log"`：里面有 **`.mmap3` 内存映射文件**，可能被运行中的进程占着，**跳过即可，别当错误**
- **权限**：`sandbox/` **没有 Deny ACL**，可直接删
- **报告时要说是哪个目录引爆的**，而不是笼统说"日志写太多" —— 而且**清掉那个被狂扫的目录 = 同时堵住漏点**（一石二鸟）

#### ③ `AppData\Local\Temp` 的 `scoped_dir*`

- Chrome / Puppeteer / Playwright 的临时 user-data-dir，**调用方不清理就每次留 63-64 M**
- **打开看内容就能定位是谁漏的**：
  ```bash
  d=$(ls -d "$TEMP"/scoped_dir* | head -1); ls -la "$d"
  # 实测输出：CRX_INSTALL/ + autoclaw-chrome-0.0.8.crx → 是往 Chrome 装扩展留下的
  ```
- **按日期统计一眼看出爆发日**：
  ```bash
  ls -dl "$TEMP"/scoped_dir* | awk '{print $6" "$7}' | sort | uniq -c
  # 实测 09-17 = 69 个、09-18 = 66 个 → 两天 8.6 G
  ```
- **Temp 在 `$TMPDIR` 下 ⇒ 走真 rm，永久删除，空间立刻回来**（本机唯一能立即释放的路径）
- **根治**：光清没用，得找调用方（本机是 openclaw/autoclaw 的装扩展流程）。见 §5.1 的「外部扩展注册表钩子」

#### ④ `~/.workbuddy/logs` 的 `.expired-*` —— 官方机制自锁死循环

- WorkBuddy **每周日**把该删的旧日志改名为 `<日期>.expired-<毫秒时间戳>-<哈希>`，然后调删除 → **删不掉**
- 根因：**它给每个按日期命名的日志目录加了一条显式 Deny-Delete ACL**（`IsInherited=False`），自己的删除动作被这条 Deny 挡住 → fail-closed → **日志永远堆积**
- 时间戳解码 `date -d @$((ts/1000))` → 实测两个值正好落在两个周日
- **修法**：递归摘掉 `.expired-*` 上的 Deny（属主即可，**免管理员**）→ 再删
  ```powershell
  # 见 §6.2 的完整脚本
  ```
  ⚠️ **只摘 `.expired-*` 的**，别动当前日期目录（那是它故意的防篡改）
- **会复发**（每周跑、每周失败）→ 适合连同周检一起自动化

#### ⑤ 各 Electron 客户端缓存

| 目标 | 类型 |
|---|---|
| `Edge/User Data/Default/{Service Worker,Cache,Code Cache}` | 纯缓存（**需先关 Edge**）|
| `Doubao/User Data/Default/{Cache,Code Cache,GPUCache,Service Worker}` | **只清这几个**，别整个 `User Data` |
| `Feishu/<版本号目录>` | 旧版本（用 `lark.ini` 判断当前版本）|
| `Roaming/{LarkShell/aha, weflow/cache, kingsoft/wps, secoresdk/360se6}` | 缓存/备份 |
| `TRAE SOLO CN/ModularData/ai-agent/vm` | 自带运行时（**但同一目录下 `work-mode-projects` 是用户文件！**见 §5.2）|

#### ⑤b 微信 4.x 的 `xlog` —— 每天 100 MB+ 的慢性漏点（2026-11-07 新发现）

路径：`AppData\Roaming\Tencent\xwechat\log\`，文件名形如 `mm1_20261015.xlog` / `mm2_xxx.xlog`，**一天两个，单个 60–120 MB**。

**判据**：按日期统计一眼看出是不是匀速漏
```bash
ls -1 *.xlog | sed -E 's/.*_([0-9]{8})\.xlog/\1/' | sort | uniq -c
```
本机实测：2026-10-14 起 24 天不间断，53 个文件 / 3.4 G。**没有自动轮转删除机制**（或者阈值极大）。

**删法**：纯日志，删了微信自己重建，不影响聊天记录（记录在别处）。⚠️ **必须先退出微信**（`Weixin.exe` 持有句柄）—— 用 PowerShell `Stop-Process -Name Weixin -Force`，别在 Git Bash 里 `taskkill //F`。
⚠️ 同目录下 `XPlugin/`（1.7 G，小程序/视频号插件）、`radium/`（1.7 G，内置浏览器内核）**不是日志**，属于运行时本体，别当垃圾删。

#### ⑤c Claude Code 的 `vm_bundles` —— 一次性 9.4 G

路径：`AppData\Local\Claude-3p\vm_bundles\claudevm.bundle\`

| 文件 | 体积 | 性质 |
|---|---|---|
| `rootfs.vhdx` | 7.5 G | **动态 vhdx，非稀疏**，实打实占盘。克隆自压缩包 |
| `rootfs.vhdx.zst` | 1.25 G | **安装源压缩包**，解压完就没用了 |
| `sessiondata.vhdx` | 548 M | **VM 的持久化数据盘 —— 可能存了用户在 VM 里的产出，删前先备份到别的盘** |
| `initrd(.zst)` / `vmlinuz(.zst)` / `smol-bin.vhdx` | ~120 M | 内核与引导件 |

- `.cowork-adopted` 存在 ⇒ 这个 bundle 已被 Claude 采用（不是下载了一半的残件）
- **删 `vm_bundles` 整个目录 = Claude 的 VM 沙箱功能没了，CLI 本体（`claude-code/`）照常能用**
- 再用 VM 时 Claude 会重新下载 ~1.3 G 并解压 ⇒ **要跟用户讲清这个代价再删**
- ⚠️ **别碰 `claude-code/`（CLI 本体）、`Network`/`Local Storage`/`IndexedDB`（登录态）**

#### ⑤d 微信输入法（WeType）升级留旧版本 —— 每升一次多 410 M

路径：`C:\Program Files\Tencent\WeType\`

**特性**：升级时只建新目录，**旧目录改名成 `<版本>.tmp0` 留着不删**。本机实测四个版本并存 = 1.63 G：

| 目录 | 体积 | 判断 |
|---|---|---|
| `3.0.1.35/` + `WetypeCore_3.0.1.35/` | 421 M | **当前版本，留** |
| `3.0.1.28.tmp0/` `3.0.1.27.tmp0/` `3.0.0.38.tmp0/` | 各 407-410 M | 升级垃圾，删 |

**怎么确认哪个是现役**（两条都要看，别只信目录名排序）：
```powershell
(Get-ItemProperty "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*" | Where-Object DisplayName -match '微信输入法').DisplayVersion
Get-Process wetype_* | Select-Object Name, Path
```
本机实测：注册表 `DisplayVersion = 3.0.1.35`，`wetype_renderer` / `wetype_server` / `wetype_update` 三个进程的 Path 全指向 `3.0.1.35`。

⚠️ **在 `Program Files` 下，属主 `BUILTIN\Administrators`，普通权限删不掉**（同 §4.3⑥ 的 GoogleUpdater）。`wetype_update` 进程还持有句柄，**重启后再删成功率更高**。

#### ⑥ `AppData\Local\@<厂商>updater\` —— 更新包残留

- `installer.exe` 或 `pending\*.exe`，每次更新留一份，几百 MB
- 实测攒过：`@genieworkbuddy-desktop-updater` 507 M、`@zcodedesktop-updater` 241 M、`@guanjia-openclawelectron-updater` 541 M
- ⚠️ **`pending\*.exe` 默认保留**（删了等于取消更新）。**下次来时复查**：程序目录版本号 vs 安装包版本号，一致才删，顺手查有没有留旧版本目录（见 §5.5）

#### ⑦ 包管理器缓存

- ✅ 可删：`npm-cache` / `npm-cache-new` / `pnpm-cache` / `pip` / `uv`(cache 部分)
- ❌ 别碰：安装目录（见 §5.1）

#### ⑧–⑩ 孤本 / 旧版本 / 重复副本

见 §5.6。

---

## 5. 判据库：「能不能删」

### 5.1 🚨 铁律：包管理器目录必须验明身份才能删

> **2026-09-13 真实事故**：把 `AppData\Local\Microsoft\WinGet\`（652M）当"下载缓存"整删，**结果删掉了用户用 winget 装的 FFmpeg 8.1** —— 便携包的安装目录就在 `WinGet\Packages\` 里。

**规则 1：不许靠目录名猜内容。**
带 `cache / 缓存 / Temp / tmp` 才可能是缓存；带 **`Packages / Tools / bin / store / versions / envs`** 的**基本是"东西本身"**。

**规则 2：这些目录默认按"安装目录"处理，未检查不许删。**

| 目录 | 真实性质 | 结论 |
|---|---|---|
| `AppData\Local\Microsoft\WinGet\Packages\` | **便携包安装处** | ❌ 整目录禁删（要清用 `winget uninstall`）|
| `AppData\Local\Microsoft\WinGet\` | 混装 | ⚠️ 只能删明确的子目录 |
| `AppData\Roaming\npm\node_modules\` | 全局包**安装处** | ❌ 用 `npm uninstall -g` |
| `AppData\Local\npm-cache\_cacache` | 真缓存 | ✅ |
| `AppData\Local\pnpm\store` | 内容寻址存储 | ⚠️ 用 `pnpm store prune` |
| `AppData\Local\uv\tools\` | uv 装的 CLI**安装处** | ❌ |
| `AppData\Local\uv\cache\` | 真缓存 | ✅ |
| `AppData\Local\nvm\<版本号>\` | Node **安装处** | ❌（卸载用 `nvm uninstall`）|
| `~\.cargo\bin`、`~\.bun\bin`、`~\.local\bin` | 工具本体 | ❌ |
| `~\.conda\envs`、任意 `venv`/`env` | Python 环境 | ❌ |
| `AppData\Local\Programs\<App>` | 用户态**程序本体** | ❌ |

**规则 3：待删清单必须和 PATH 交叉比对（强制步骤）。**

```bash
echo "$PATH" | tr ':' '\n' | grep -iF -f /tmp/delete-candidates.txt
```
事故当时 PATH 里写着 `...\WinGet\Packages\Gyan.FFmpeg_...\ffmpeg-8.1-full_build\bin`，跑这一句就能当场拦下。

**规则 4：删完必须提醒用户「先别清空回收站」。**
话术：「这些都只是进了回收站，没真正消失。**建议先正常用一两天，确认没有软件报错、命令找不到，再清空回收站。**」

**规则 5：出事后的复盘姿势。**
先**取证再解释**（PATH / 环境变量 / 残留配置都不会撒谎）；明确**区分哪些是本次造成的、哪些是历史遗留**；**逐项排查同类风险**，别只说"只删了那个"。

> ⚠️ **同一条铁律适用于"外部扩展注册表钩子"**：日志停止 ≠ 不再产生影响。程序本体不运行了，它留下的注册表/计划任务/开机项可能还在持续制造垃圾。

### 5.2 删「应用数据目录」前，先挖有没有用户文件

> **2026-09-24 实测**：用户说「TRAE SOLO CN 我不要了」，`AppData\Roaming\TRAE SOLO CN` 5.2 G。按目录名看全是缓存，**但挖下去发现 32 M 用户手稿**：`奇门类像大全.md`、`老金核心方法论笔记.md`、`世界杯预测项目-完整执行文档.md`、两个技能包、`.xlsx`、`.bat`……
> **这就是 FFmpeg 事故的同一类错误（靠目录名判断）。**

**标准动作（顺序不能换）**：

```bash
T="$HOME/AppData/Roaming/<App>"

# 1. 先看「可能藏数据」的固定位置，不要看缓存目录
find "$T" -maxdepth 4 -type f \( -name "*.md" -o -name "*.py" -o -name "*.ts" -o -name "*.bat" -o -name "*.html" \) 2>/dev/null | head -30
du -sh "$T"/{User,Workspaces,Backups,projects,workspace,data,ModularData} 2>/dev/null

# 2. 备份到别的盘（先备份、再删除）
mkdir -p /d/Backup/<App>-$(date +%Y%m%d)
cp -r "$T/ModularData/ai-agent/work-mode-projects" /d/Backup/<App>-日期/   # 用户文件
cp -r "$T/User" /d/Backup/<App>-日期/                                      # 应用设置

# 3. 逐个校验关键文件确实备到了
find /d/Backup/<App>-日期 -name "关键文档.md" | head

# 4. 最后才 rm -rf
```

**Electron / VS Code 系应用（Trae、Cursor、Windsurf…）的固定套路**：

| 目录 | 处理 |
|---|---|
| `User/`（含 `settings.json`、`globalStorage/state.vscdb`、`History`）| **必须备份** |
| `Backups/` | **必须检查**（未保存文件的备份）|
| `Workspaces/` | 小，可跳过 |
| `ModularData/<xxx>/projects`、`work-mode-projects`、`workspace` | **必查！用户产出** |
| `ModularData/<xxx>/vm`、`CachedData/`、`Code Cache/`、`GPUCache/` | 缓存与自带运行时，可删 |

### 5.3 缓存 vs 登录态（Chromium 系 profile 目录）

**千万别删**（删了要重新登录）：

| 目录 | 原因 |
|---|---|
| `Local Storage` / `Local Extension Settings` | 登录令牌、站点偏好 |
| `IndexedDB` / `WebStorage` | 应用数据 |
| `Network`（含 Cookies） | 登录态核心 |
| `Extensions` | 已装扩展 |
| `Login Data` / `Preferences` / `Secure Preferences` | 密码与设置 |

**可以放心删的纯缓存**：`Service Worker`、`Cache`、`Code Cache`、`GPUCache`、`old_GPUCache_*`、`GrShaderCache`、`ShaderCache`、`DawnWebGPUCache`、`DawnGraphiteCache`、`Crashpad`、`BrowserMetrics-spare.pma`。

**验证方法**：删完检查 `Local Storage` / `IndexedDB` / `Network` 是否还在。

### 5.4 当前版本 vs 旧版本

- 飞书这类会留多个版本目录 → 读配置判断：
  ```bash
  cat ~/AppData/Local/Feishu/lark.ini     # 输出 "app" → 当前是 app 目录，7.66.5 是升级残留
  ```
- 其他判据：目录 mtime、主 exe 的相对路径、有没有 `.old` / 版本号后缀
- `nvm` 的旧版本**用 `nvm uninstall <版本>`**（手删目录会留版本元数据；且实测它自己可能因权限删不掉，会提示手动删）
- 通用：`Get-Item <exe> | %{ $_.VersionInfo.FileVersion }` 比目录名可靠

### 5.5 待装更新包：默认保留，下次回来收尾

> **2026-09-24 正例**：`@guanjia-openclawelectron-updater\pending\QClaw-Setup-0.3.0...`（541 M）上午判为"今天刚下的待装包"而保留；**下午它自己装上了**（`C:\Program Files\QClaw\v0.3.0.631`）。幸好没删。

1. 看到 `@*updater\pending\*.exe` → **默认保留**
2. **下次来时复查**：程序目录版本号 vs 安装包版本号
3. 一致 ⇒ 已完成使命 ⇒ 删
4. 顺手查**有没有留旧版本目录**（`Program Files\<App>\<旧版本号>\`）—— 那才是真垃圾

```bash
ls -1 "/c/Program Files/<App>"                        # 只有一个版本目录 = 干净
ls "/c/Users/<u>/AppData/Local/@<厂商>-*/pending/"     # 版本号对得上就删
```

### 5.6 重复副本：先分清**符号链接假象**和**真副本**

**第一步：判断是不是真副本。** 很多"几十份"是**符号链接**造成的视觉错觉（资源管理器把链接显示成普通文件夹）。

```bash
# 只找真目录（-type d 不含符号链接）—— 真副本在这里露头
find "$HOME" -maxdepth 4 -type d -name "<名字>" 2>/dev/null | wc -l
# 对比：连链接一起找 —— 数量会大很多
find "$HOME" -maxdepth 4 -name "<名字>" 2>/dev/null | wc -l
# 抽查
for h in .adal .claude .codex .hermes; do p="$HOME/$h/skills/<技能>"; [ -L "$p" ] && echo "$h → $(readlink "$p")" || echo "$h 真目录"; done
```

> **实测案例**：`lark-note` 有 **53 个路径**，其中 **52 个是符号链接**（全指向 `~/.agents/skills/lark-note`），**真副本只有 1 个（16 KB）**。
> ⇒ 某个工具做的"一套技能分发到 N 个 agent 家目录"机制，**已经在共用同一份，0 浪费**。**这种情况要明确告诉用户「不用管」，别当问题去改。**

**真副本的三档处理**：

**第一档｜删孤本（零风险）** —— 优先
- **打包/测试残留**：`WorkBuddy\<时间戳>\dsh-packager\`（`install-sim`/`install-sim2`/`portable` 各塞一份完整 payload，同一份存三遍）
  - ⚠️ **但先看目录里有没有你的工程文件**：实测里面有 `构建说明.md`、`installer.sed`、成品 `Setup.exe` ⇒ **只删重复的 payload，保留主树 + 源码 + 成品**
- **版本管理器旧版本**：`nvm\v<旧版>`、`ms-playwright-go\<旧版>`、`Claude-3p\claude-code\<旧版>`

**第二档｜硬链接合并"字节完全相同"的副本（风险低到中）**

先**算哈希确认字节相同**，别只看大小：
```powershell
Get-FileHash -LiteralPath $f -Algorithm MD5 | Select-Object -ExpandProperty Hash
fsutil hardlink list "<路径>"      # 链接数 >1 说明已经是硬链接，不用处理
```
同卷内建硬链接（**不需要管理员**，符号链接才需要）：`mklink /H "目标" "源"`

- 收益：一份数据挂两个名字，两个路径都能用，空间只算一份
- 实测：3 个 `codex.exe`(341.6 MB) 哈希相同 → 省 683 M；npm 里 2 个 `claude.exe`(273.8 MB) 相同 → 省 274 M
- **风险**：应用「新建替换」→ 链接断开退回两份（无害）；应用「**原地改写**」→ 改坏共享数据、同时打坏另一个
- **降风险判据**：看安装目录名是不是**内容哈希**（如 `...\Codex\bin\d7e8094cfb76a267\`）⇒ 内容寻址安装 ⇒ 更新时建新目录 ⇒ 相对安全
- **必须同时给回滚方法**：删掉链接、重新复制一份即可
- ⚠️ **本机实测这条路可能被 safe-delete 挡住**（要删原文件才能建链接，而删除被拦）⇒ 遇到就如实说"环境挡了，需要换法子"，别硬试

**第三档｜不能动**：各应用**自带的私有运行时**（Doubao / TRAE / DeepSeekHarness / `.stepfun` / `.workbuddy\binaries`）—— 路径硬编码、版本各异，动它们 = 弄坏应用。

**必须向用户讲清**：**「全部合成一份」做不到**。三个硬障碍：① 版本不同（实测 18 个 `node.exe` 至少 5 个版本）② 路径硬编码 ③ 硬链接被原地改写会互相打坏。
⇒ 正确目标不是"大一统"，而是「**消掉同版本冗余 + 清掉旧版本孤本**」。

### 5.7 归档包 vs 解压目录：数量对不上就别删

`project_xxx.tar.gz` 内有 188 条、解压目录只有 147 个文件 → **不能假定互为副本**（归档里可能有增量）。一律撤下让用户自己判断。

```bash
tar -tzf x.tar.gz | wc -l          # 归档条目数
find x_extracted -type f | wc -l   # 解压后文件数
```

### 5.8 系统的：别碰清单

| 目标 | 为什么 |
|---|---|
| `C:\Windows\WinSxS` | 只能 `DISM /Online /Cleanup-Image /StartComponentCleanup` |
| `C:\Windows\Installer` | **删了软件无法卸载/修复** |
| `C:\Program Files\WindowsApps` | 商店应用，要减只能在「设置→应用」卸载 |
| `ProgramData\Microsoft\Windows\AppRepository` | 商店应用状态库 |
| `ProgramData\Microsoft\Windows\WUModels` | Windows 更新模型 |
| `C:\System Volume Information` | 系统保护数据 |
| `C:\360SANDBOX` | 360 沙箱注册表快照，360 自己在用 |
| `C:\msys64` | Git Bash 本体 |
| NTFS 元数据（MFT / `$LogFile` / `$UsnJrnl`）| 动不了也不该动 |

**C 盘根目录那堆看着可疑的小目录**（`$WinREAgent` / `AHCache` / `XmpCache` / `WSL` / `inetpub` / `OneDriveTemp` / `PerfLogs` / `Recovery`）—— **实测全是 0 或几十 M，加起来不到 20 M，别为它花时间**。（`C:\tmp` / `C:\qclaw_tmp` 里**可能混有用户手写脚本**，先看再决定。）

---

## 6. 环境机制与权限

### 6.1 本机 safe-delete 机制（必须遵守）

`rm` / `unlink` / `rmdir` **被 shim 劫持**，实现在 `WorkBuddy\resources\app.asar.unpacked\cli\vendor\shim\`：

| 行为 | 说明 |
|---|---|
| **强制进回收站** | 非临时路径一律走 `genie-trash` → Windows 回收站。**所以删完 C 盘空间不变**，要等清空回收站 |
| **fail-closed** | 进不了回收站就**坚决不删**。报错 `[safe-delete][SAFE_DELETE_FAIL_CLOSED] reason:"trash-failed"` |
| **临时目录例外** | `$TMPDIR`（= `~/AppData/Local/Temp`）、`/tmp` 下走**真 rm**，立即释放 |
| **批量守卫** | 单轮累计删除 ≥ `safeDeleteBulkThreshold`（本机 500）会要求确认，配在 `~/.workbuddy/settings.json` |
| **禁止绕过** | 不要用 `cmd /c del`、Python `os.remove`、`shutil` 绕。PowerShell `Remove-Item` 同样被拦 |

### 6.2 「拒绝访问」的三种成因 —— 别只查 Deny

**2026-09-24 踩坑**：处理 `nvm\v24.14.0` 时同样报拒绝访问，**但 ACL 里一条 Deny 都没有**，白排查一轮。

| 成因 | 判据 | 解决 |
|---|---|---|
| ① **被进程占用**（句柄） | 独占打开**失败**，报"正被另一进程使用" | 关进程 / 重启后重试 |
| ② **显式 Deny ACE** | 独占打开**成功**，`Get-Acl` 有 `Deny` | 摘 Deny（属主即可，**免管理员**）|
| ③ **属主是 SYSTEM / TrustedInstaller，用户只有只读** | 独占打开**失败**、`Get-Acl` **无 Deny**，但 `Owner` 是 `NT AUTHORITY\SYSTEM` | **必须管理员**（`takeown` + `icacls`，或用原安装器卸载）|

三种成因在 safe-delete 下**报错完全相同**（`Some operations were aborted`），**必须做这三步检查**：

```powershell
# 1) 先看属主
(Get-Acl $p).Owner
# 2) 再看有没有 Deny
(Get-Acl $p).Access | Where-Object { $_.AccessControlType -eq 'Deny' }
# 3) 再做独占打开（能打开 = 没被锁）
$fs = [System.IO.File]::Open($p,'Open','ReadWrite','None'); $fs.Close()
```

**成因 ③ 的实测样本**（nvm 装的旧 node）：
```
Owner: NT AUTHORITY\SYSTEM          ← 注意，不是用户
NT AUTHORITY\Authenticated Users | ReadAndExecute | Allow | 继承=False
NT AUTHORITY\SYSTEM             | FullControl     | Allow | 继承=False
```

**摘 Deny 的完整脚本**（成因 ②，免管理员）：
```powershell
$root = "$env:USERPROFILE\.workbuddy\logs"
Get-ChildItem $root -Directory -Filter "*.expired-*" | ForEach-Object {
  $items = @($_) + @(Get-ChildItem $_.FullName -Recurse -Force -ErrorAction SilentlyContinue)
  foreach ($it in $items) {
    try {
      $acl = Get-Acl -LiteralPath $it.FullName -ErrorAction Stop
      $denies = @($acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' })
      if ($denies.Count -gt 0) {
        foreach ($dn in $denies) { [void]$acl.RemoveAccessRule($dn) }
        Set-Acl -LiteralPath $it.FullName -AclObject $acl -ErrorAction Stop
      }
    } catch {}
  }
}
# 然后再 rm -rf
```

**成因 ③ 的修法**（管理员）：
```powershell
takeown /f "<路径>" /r /d y
icacls "<路径>" /grant "<用户名>:F" /t
Remove-Item "<路径>" -Recurse -Force
```

### 6.3 程序黑名单

本机安全策略禁止某些程序，调用返回 `PROGRAM BLOCKED BY SECURITY POLICY`，提示**「不能批准、不能绕过、不要换别的方式重试」**。

**已实测被禁**：`wsl.exe`、`reg.exe`
⇒ **不要换壳重试**（cmd / PowerShell / 脚本都不行），**直接告诉用户**：
- 要么去「安全中心 → 命令安全 → 程序黑名单」移除
- 要么**让用户自己跑**那条命令

**替代方案**：
- 查软件是否安装（代替 `reg query`）：`ls -d ~/AppData/Local/Programs/<软件名> "/c/Program Files/<软件名>"`
- 查卸载命令（代替 `reg query Uninstall`）：用 PowerShell 读注册表
  ```powershell
  Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                   'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -EA SilentlyContinue |
    Where-Object { $_.DisplayName -match '<关键字>' } |
    Select-Object DisplayName, InstallLocation, UninstallString, QuietUninstallString
  ```
- 认 WSL 发行版（代替 `wsl --list`）：读 `HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss`（见 §7 症状表）

### 6.4 权限边界

**默认跑在普通用户下**。自查：`net session >/dev/null 2>&1 && echo ADMIN || echo NOT-ADMIN`

**提权能多做、但收益有限**：

| 能力 | 收益 | 命令 |
|---|---|---|
| 查卷影副本 / 还原点 | 可能几 G | `vssadmin list shadowstorage` |
| 清 WinSxS | 1–3 G | `DISM /Online /Cleanup-Image /StartComponentCleanup` |
| 读 `System Volume Information` | 让总账对平 | — |
| 读 `$Recycle.Bin\S-1-5-18` | 数字更准 | — |

**提权也解决不了的**：
- `pagefile.sys` 调整：要管理员，但**必须重启生效**，且要同一界面同时改两处 → **图形界面比命令行稳，让用户手动做**
- `HKCU` 下的注册表（外部扩展钩子等）：**本来就不需要管理员**

**提权的代价（必须主动告知）**：
1. 所有文件操作以管理员身份跑，**删除失误的影响面从"用户目录"扩大到"整个系统"**
2. **safe-delete 那套保护（强制回收站 + fail-closed）在提权后是否仍生效，不能保证**
3. ⇒ **建议：不要为了清盘常驻管理员。** 按任务临时提权，干完恢复

---

## 7. 症状索引（出问题先查这里）

| 症状 | 判据 / 原因 | 解法 |
|---|---|---|
| 目录删不掉，报 `trash-failed` | 走 §6.2 三步检查 | 按成因处理 |
| **报 FAIL 但其实删了一半** | 大目录删除中途失败，复查体积掉了一大半 | 删除函数写成「**重试 N 次 + 每次复查残余**」，别失败就放弃 |
| 密集删除时偶发 `state lock timeout` | 守卫的文件锁 2 秒超时 | **重试一次就好**，不是真失败 |
| 个别文件被锁住 | 在**同一目录**新建一个文件再删：能删 → 证明是**特定文件被进程占** | 关进程/重启后再清，**别硬刚** |
| 要关浏览器/客户端 | Git Bash 里 `taskkill //F` 报"无效参数"、`cmd //c` 会开成交互式 cmd | **用 PowerShell 的 `Stop-Process -Name msedge -Force`** |
| — | ⚠️ **绝不能杀 `msedgewebview2.exe`** | 那是 WorkBuddy/飞书/豆包的内嵌浏览器，杀了会让正在运行的软件崩 |
| `find ... \| head` 只返回 1 条 | **SIGPIPE**：head 提前关闭管道，find 被中断 | 先落盘再截断：`find … > /tmp/a.txt; head /tmp/a.txt` |
| .bat 报莫名其妙的错（含"拒绝访问"）| **LF 换行** | 转 CRLF，`od -c` 验证 |
| .ps1 里中文乱码 | 没带 **UTF-8 BOM**，PS 5.1 按本地代码页读 | 存成 UTF-8 with BOM |
| 自包含 .bat 的 base64 太长 | cmd 命令行上限 **8191** | 源字符 ≤ ~2900；超了拆成 bat + ps1 |
| 数字对不上（删了 X 只少 Y）| 同期有东西在装/涨 | **前后两次扫描做差分**（见 §8）|
| `du` 和实际释放量不符 | junction 重复计数 / NTFS 压缩稀疏 / 口径差异 | **以卷空闲空间为权威**，`du` 只用于排序 |
| `test -e` / `Test-Path` 说隐藏的系统文件不存在 | `pagefile.sys` 等是隐藏+系统属性 | 用 `Get-Item -Force` 或 `ls -lh` |
| **设置分页文件后"没弹重启提示"** | **正常**：新增/改大可在线生效、不要求重启；只有缩小/删除在用中的才要重启 | 别当成操作失误。用提交上限实测（见 §4.3①） |
| **分页文件设置时生效、重启后失效**（文件整个消失、配置还在） | `PagefileOnOsVolume = 1` —— BitLocker 写的，只允许分页文件放系统盘 | 见 §4.3①「失败模式 B」；或直接改放系统盘（更省事） |
| 提交上限 = 物理内存 + **只有**系统盘那个分页文件 | 非系统卷那个盘属于失败模式 A 或 B | 跑 `tools/check_pagefile.ps1` 一次判完 |
| 想读 WSL 发行版但 `wsl.exe` 被禁 | — | 读 `HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss` |
| **要删的东西比回收站容量还大**（如 9.4 G 的 vhdx）| safe-delete 强行走回收站，而 C 盘回收站默认约 5%（≈10 G），装了 1.8 G 旧东西后就装不下 | **先把回收站清空，再删大件，最后再清一次**。顺序反了会 fail-closed 或部分失败 |
| `Program Files` 下的缓存删不掉（属主 `BUILTIN\Administrators`、无 Deny、独占打开报"访问被拒绝"）| §6.2 成因 ③，用户只有只读 | 需管理员；或让用户自己在管理员 PowerShell 里删。**本机实测 `GoogleUpdater\crx_cache`（524 M）就是这一类** |
| 清完 C 盘过一天又少 8 G，一看 `pagefile.sys` 从 13.5 G 涨到 17.4 G | **不是垃圾反弹，是分页文件随开机时长累积**（进程内存只增不减） | **重启即回落到配置下限**（本机 8192 MB）。实测重启前提交 36.5 G / 余量 12 G → 重启后提交 12.0 G / 余量 27.5 G、pagefile 只用了 402 MB。⇒ **判"内存不够"之前必须先重启验证一次，别拿"已提交 > 物理内存"直接下硬件结论** |

**WSL 完整清法**（用户自己跑，因为要 `wsl.exe`）：
```powershell
wsl --shutdown                    # 停虚拟机，解锁 ext4.vhdx（普通权限即可）
wsl --unregister Ubuntu-24.04     # 注销 → vhdx 一并删除（⚠️ 永久，不进回收站）
# 想留后路先： wsl --export Ubuntu-24.04 D:\Backup\ubuntu.tar
```
启动前自检：`tasklist | grep -iE "vmmem|wslservice"` —— 有 `vmmem` 说明 VM 在跑，vhdx 被锁。
收尾（注销后 AI 可代做）：删 `AppData\Local\wsl\<GUID>\` 残留 + `~/.wslconfig`。
平台本体（可选 843 M）：`winget uninstall MicrosoftCorporationII.WindowsSubsystemForLinux` + `dism /disable-feature`。

---

## 8. 「扫到的 ≠ 已用的」怎么交代

**2026-09-24 实测**：扫到 125.11 G，磁盘实际已用 146 G，**差 20.34 G**。

**不要随口猜「是还原点」。先测再下结论。**
（踩过：我判断"C 盘 20 G 缺口最大嫌疑是系统还原点"，用户一跑 `vssadmin list shadowstorage` → **「找不到满足查询的项目」，根本没有还原点**。）

**按这个顺序排查**：

1. **先量化已知的读不到目录**（给用户一条可粘贴的管理员命令）
   ```powershell
   $p = 'C:\Program Files\WindowsApps',
        'C:\ProgramData\Microsoft\Search\Data',
        'C:\ProgramData\Microsoft\Windows Defender',
        'C:\ProgramData\Microsoft\Diagnosis',
        'C:\ProgramData\Microsoft\Windows\AppRepository',
        'C:\ProgramData\Microsoft\Windows\SystemData',
        'C:\Windows\WUModels',
        'C:\Windows\Installer'
   foreach ($d in $p) {
     $s = (Get-ChildItem $d -Recurse -File -Force -EA SilentlyContinue | Measure-Object Length -Sum).Sum
     if (-not $s) { $s = 0 }
     '{0,-64} {1,8:N2} GB' -f $d, ($s/1GB)
   }
   fsutil volume diskfree C:      # 看 Total reserved = NTFS 给 MFT 预留的空间
   ```
2. **`vssadmin list shadowstorage`** —— 返回「找不到满足查询的项目」就是**没有**，别硬说
3. **NTFS 元数据**：127 万文件 ⇒ MFT 本身 1–2 GB，加 `$LogFile`、`$UsnJrnl`、`$Bitmap`。**这部分永远算不进任何扫描，是正常的**，要主动说明
4. **`fsutil volume diskfree C:`** 的 `Total reserved` 同样永远不算进"已用文件"
5. **90% 的情况**：差额 ≈ `WindowsApps` + `Search\Data` + **`ProgramData\Microsoft\Windows Defender`（隔离区/扫描记录/特征库缓存，全 SYSTEM 属主，连管理员默认都读不了）** + `Diagnosis` + `AppRepository` + `WUModels`

**做法**：在容量图上记成一整块灰色「读不到的系统目录（需管理员）」，并给一条可直接粘贴的补齐命令。**不要为了好看而虚报或平摊。**

**同时要诚实告诉用户「能清多少」** —— 上面这些**都不能手动动**（动了应用会坏、软件无法卸载/修复），所以这类系统占用**看着大、实际能回收的只有 1–3 G**。
**别把「读不到的目录」当成「可以清的垃圾」推销给用户。**

### ★ 差分定位法：删了 X G 盘只少了 Y G

**实测**：删掉 Trae 全家族（`du` 口径 6.1 G）后，全盘扫描只少了 1.11 G，用户立刻质疑「你是不是没删掉」。

**不要猜，做差分**（扫描很快，前后各跑一次，对比顶层）：

```
顶层              14:40      16:05        变化
Users            81.18      76.22      -4.96   ← 删除生效
Program Files    10.78      14.63      +3.85   ← 同期装了东西（QClaw 自动更新 4.1 G）
扫描总量         156.98     155.87      -1.11   ← 净值骗人
```

**教训**：
1. **磁盘空间是"流入流出同时发生"的**，只看净值会得出完全错误的结论
2. **前后扫描 diff 是定位意外变化最快的办法**
3. 报告要同时给**净值**和**分解**
4. **以卷的空闲空间（`Get-Volume` / `shutil.disk_usage`）为权威**

---

## 9. 根因取证：为什么满了 / 为什么没提示

用户最常问这两个。别猜。

### 9.1 判断「突然」还是「慢性」

**看日增长，不是总量**：
```bash
du -sh ~/.workbuddy/logs/*/ 2>/dev/null | sort -hr | head -14
find ~/.workbuddy/logs -type f -size +20M 2>/dev/null \
 | while read f; do echo "$(stat -c %s "$f")|$f"; done | sort -rn | head -8 \
 | awk -F'|' '{printf "%6.1f MB  %s\n", $1/1048576, $2}'
```
实测：`<日期>/sdk/conversations/*.log` **单个会话日志能到 266 MB**，重度使用日单日 450 MB ⇒ 结论是「**每天漏**」而非「突然」。

### 9.2 全盘找「最近才长出来的大件」

```bash
find /c/Users /c/ProgramData "/c/Program Files" -type f -size +200M 2>/dev/null \
 | while read f; do printf "%s|%s\n" "$(stat -c '%Y' "$f")" "$f"; done \
 | sort -rn | head -35 | while IFS='|' read ts path; do
     printf "%s  %8s  %s\n" "$(date -d "@$ts" '+%Y-%m-%d %H:%M')" "$(du -h "$path" | cut -f1)" "${path#/c}"
   done
```
能直接暴露**软件更新残留**（`@*updater/installer.exe`、`xwechat/update/patch/*`、`GoogleUpdater/crx_cache/`、`Feishu/<版本号>/`）和**同一运行时被存多份**。

### 9.3 查「为什么没提示」—— Windows 存储感知

```powershell
Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy"
```
参数含义（**实测对照，非官方文档**）：

| 名称 | 含义 |
|---|---|
| `01` | 总开关 |
| `04` | 清理临时文件 |
| `08` | 回收站保留天数 |
| `32` | 下载文件夹保留天数（0=从不）|
| `128` | **运行频率（天）：1=每天 / 7=每周 / 30=每月** |
| `StoragePoliciesLastTrigger` | 上次运行（**FILETIME**，8 字节小端；Unix秒 = n/10000000 − 11644473600）|

**关键盲区（必须告诉用户）**：存储感知**只管临时文件 / 回收站 / 下载文件夹**，**完全不管 `AppData` 下的应用缓存和日志**。而 AppData 通常才是真正的大头。⇒ 「存储感知开着」≠「不会满」。

### 9.4 查系统有没有报过警

```powershell
Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=(Get-Date).AddDays(-60)} -ErrorAction Stop |
  Where-Object { $_.Message -match '磁盘空间|空间不足|low on|free space' } |
  Select-Object -First 15 TimeCreated, ProviderName, Id, Message
```
⚠️ `Microsoft-Windows-Ntfs` **id=98 是"卷运行状况良好"**，不是告警，别误判。
实测近 60 天**一条低磁盘告警都没有** —— Windows 的低磁盘提示只是弱的一次性 toast，不进系统日志；另外**国产安全软件的"免打扰模式"会接管/压制系统通知**。

---

## 10. 交付与话术

### 10.1 报告四段式（回答「为什么满了」）

1. **是慢性还是突发**（用日增长数据说话，别说"我觉得"）
2. **具体清掉了什么、分别多大**（归类：日志 / 缓存 / 更新残留 / 重复副本）
3. **为什么没提示**（存储感知频率 + 盲区 + 通知被压制）
4. **下次怎么防**（给方案，别让用户靠碰运气发现）

### 10.2 必须主动说的话

- **「这些只是进了回收站，没真正消失，清空回收站才回来」** —— 否则用户会以为清理失败
- **「先别急着清空回收站」** —— 回收站是唯一的后悔药
- **「提权的代价」** —— 见 §6.4
- **「能清多少」** —— 别把读不到的系统目录当可清垃圾推销
- **自我纠错**：上一份报告判断错了（比如误判某目录是旧版本堆积、误判是还原点），**在新报告里明确撤回**

### 10.3 清单的三档格式

| 档 | 含义 | 写法 |
|---|---|---|
| 🟢 零风险 | 缓存/日志/孤本，删了软件自己重建 | 路径 + 体积 + 「硬件会自建」|
| 🟡 需确认 | 可能含登录态/用户数据/需关软件 | 路径 + 体积 + **具体风险** + 执行前提 |
| 🔴 别碰 | 安装目录/系统组件/用户文件 | 路径 + 体积 + **为什么不能删** |

---

## 11. 血案记录（别重犯）

| 时间 | 事故 | 根因 | 现在的防线 |
|---|---|---|---|
| 2026-09-13/14 | 删 `WinGet\` 导致 **FFmpeg 8.1 消失**，转写产线改走 WSL → 被封 → 被迫重写 PyAV | 靠目录名猜内容是缓存；没和 PATH 交叉比对；用户提前清空回收站 | §5.1 全套规则 |
| 2026-09-24 | 差点删掉 `TRAE SOLO CN` 里 **32 M 用户手稿** | 同上（靠目录名判断）| §5.2 先挖再删 + 先备份 |
| 2026-09-24 | 判断"C 盘 20 G 缺口是系统还原点" → 实测**根本没有还原点** | 随口推测，没先测 | §8 先测再下结论 |
| 2026-09-24 | 删了 6.1 G 但盘只少 1.1 G，被用户质疑 | 没意识到同期有 3.85 G 流入 | §8 差分定位法 |
| 2026-09-24 | 反复重试被黑名单拦的 `wsl.exe` | 把"权限问题"当成了默认假设 | §6.3 |
| 2026-11-07 | 用户说「Claude 那个虚拟机可以删了」，但"虚拟机"可能指 `vm_bundles` / `claude-code` / 整个 `Claude-3p` 三个不同范围 | 口语里的叫法和磁盘目录名不是一一对应 | 先列候选目录让用户认；`sessiondata.vhdx` 先备份到别的盘再删；**只删 vm_bundles，保留 claude-code 与登录态** |

---

## 附：写扫描代码的雷区 —— NTFS 坏元数据

> 任何遍历文件的代码都会撞。**不是本机独有，是 NTFS + Windows CRT 的坑。**

### ① 负数 mtime 会让 `time.localtime()` 直接抛

| 输入 | Python 3.13 / Windows |
|---|---|
| `-1` | `OSError: [Errno 22] Invalid argument` |
| `-11644318675.68`（**真实存在**）| 同上 |
| `253402300799`（9999 年）、`1e12` | 同上 |
| `nan` | `ValueError` |
| `inf` | `OverflowError` |

**关键：`os.stat()` / `DirEntry.stat()` 对坏值全部「成功返回」。`except OSError` 拦不住 —— 必须判值。**

真实案例：微信输入法词典 `%USERPROFILE%\AppData\LocalLow\Tencent\WeType\Dict\**\*.bin`，5 个文件 mtime = `-11644318675.68624`（**资源管理器自己也显示 `01/03/1601`**）。C 盘 135.8 万文件里就这 5 个，却能让 112 万文件的整场扫描白跑。

### ② 比崩溃更麻烦：坏值污染聚合

**把 `strftime` 包 try 让它不崩，是不够的。**
```python
lo = None
for f in files:
    m = stat(f).st_mtime
    if lo is None or m < lo: lo = m   # ← 负数混进来，「最老的东西」= 1601 年
```
⇒ **过滤必须放在聚合之前，不是放在格式化之前。** 否则表面不报错，实际把整个目录的"年代"判错（实测：一个今年还在动的目录，被归到 1969 年前）。

### ③ 防护写法（照抄）

```python
TS_MIN, TS_MAX = 0, 253402300799          # 1970 ~ 9999 年

def safe_epoch(m):
    try:
        v = float(m)
    except (TypeError, ValueError):
        return None
    if v != v or v in (float("inf"), float("-inf")):
        return None
    if not (TS_MIN <= v <= TS_MAX):
        return None
    return v

def fmt_date(m, unknown="时间未知"):
    v = safe_epoch(m)
    if v is None:
        return unknown
    try:
        return time.strftime("%Y-%m-%d", time.localtime(v))
    except (OSError, OverflowError, ValueError):
        return unknown
```

三条配套规矩：
1. **派生量也要防**：「闲置天数」会算出 **155488 天**（15.5 万年）这种荒唐数字
2. ★ **改了函数的返回域（新增 `None`），所有调用点立刻变成新 bug 候选。**
   实测：`idle_days()` 改成可返回 `None` 后，下游**除法因子**和 `round()` 两处当场 `TypeError`。
   ⇒ **改返回值语义之前先 `grep -n "<函数名>"` 把调用点列全**
3. **单条算不出来就降级保留，不要丢条目**：保住体积和文件数、时间标「未知」。丢条目 = 用户以为盘里只有这些，比报错更危险

### ④ 怎么把这些坏文件揪出来

```python
for dp, dns, fns in os.walk(root):
    for fn in fns:
        p = os.path.join(dp, fn)
        try:
            m = os.stat(p).st_mtime
        except OSError:
            continue
        if m < TS_MIN or m > TS_MAX:
            print(m, p)
```
交叉验证：拿资源管理器的「修改日期」列看一眼 —— 两边都显示 1601 才实锤。

### ⑤ 交付时怎么说

**别只报「已修复崩溃」。** 讲两层：① 它会让程序崩；② **就算不崩，它也会把「这个目录最老的东西」算成 1601 年、把结论带歪。** 第 ② 层才是真正值钱、也最容易被忽略的部分。
