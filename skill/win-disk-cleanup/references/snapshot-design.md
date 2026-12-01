# 磁盘快照：先冻住现状，再只看谁变大了

## 一、这个思想从哪来

用户提到 GitHub 上有个很火的项目，叫「硬盘快照」之类的。查证后确认是 **Kami958/WhoShitsOnMyC**：

| 项目 | 数据 |
|---|---|
| 地址 | https://github.com/Kami958/WhoShitsonMyC |
| Star | 1343（近 71 天涨 775） |
| Fork | 50 |
| 协议 | GPL-3.0 |
| 建立 | 2026-07-11 |
| 最近提交 | 2026-11-16 |
| 语言 | Python |
| 未关闭 issue | 5 |

它解决的是「清理完没几天又满了，但不知道是谁写回去的」。做法就是空间正常时拍一份快照，过几天再拍一份，对比出哪些目录红了、哪些绿了。作者明确说它不是清理软件，不推荐可清理项，不接 AI。

**协议注意**：它是 GPL-3.0，本站仓库不是。所以只借设计思想，不拷任何代码，实现完全自己写。

借过来的四条设计：基线/当前双快照对比；权限读不到的目录标「不可比较」，避免把「没读到」误报成暴涨；逻辑大小与实际占用分开（本实现暂时只做逻辑大小，见局限）；快照按树聚合而不是存每个文件。

## 二、我们的实现

两个脚本，都在 `scripts/` 下。

`snapshot.ps1` 用 .NET `DirectoryInfo` 栈式遍历，跳过 `ReparsePoint`，按目录聚合。输出 JSON，每个目录一条记录：

| 字段 | 含义 |
|---|---|
| `p` | 相对根目录的路径，根目录为空字符串 |
| `b` | 该目录及所有子目录的文件字节数总和 |
| `f` | 该目录及所有子目录的文件数总和 |
| `d` | 直接子目录数（不向上汇总） |
| `e` | 该目录是否遇到权限错误 |
| `j` | 跳过的链接/挂载点数量（不向上汇总） |

顶层元数据含 `schema`、`root`、`created`、`host`、`admin`、`totalBytes`、`freeBytes`、`usedBytes`、`scannedBytes`、`scannedFiles`、`skippedLinks`、`seconds`、`denied`。

`snapshot-diff.ps1` 读两份快照，校验 schema 和根目录一致，逐路径算差值，输出 Markdown 报告：总账（体积、文件数、系统已用、可用、不可比较数）、顶层增长分布、增长最多/缩减最多/新增/消失目录各 TopN。

## 三、标准用法

```powershell
# 1. 空间正常时拍基线
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot.ps1 -Root 'C:\' -OutDir 'D:\DiskSnapshots' -Label baseline

# 2. 之后空间掉了，再拍一份
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot.ps1 -Root 'C:\' -OutDir 'D:\DiskSnapshots' -Label after

# 3. 对比
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\snapshot-diff.ps1 -BasePath D:\DiskSnapshots\snap_C_旧.json -CurrentPath D:\DiskSnapshots\snap_C_新.json -OutFile D:\DiskSnapshots\diff_C.md
```

三个前提必须同时满足，否则拒绝对比或结果不可信：两份快照的 `-Root` 字符串完全一致；权限级别一致（都管理员或都普通用户），因为管理员能看到隐藏目录、普通用户看不到，两侧目录范围不同会直接把对比毁掉；拍完后拿同一份快照自比一次，结果必须是全零。

## 四、2026-12-01 基线实测

快照存放位置：`D:\DiskSnapshots\`。

| 盘 | 快照文件 | 体积 | 目录数 | 文件数 | 扫描量 | 系统缺口 |
|---|---|---:|---:|---:|---:|---:|
| C: | `snap_C_20261201-203119_baseline.json` | 32.5 MB | 201,464 | 1,329,887 | 131.43 GB | 21.67 GB |
| D: | `snap_D_20261201-203155_baseline.json` | 11.8 MB | 81,501 | 812,364 | 157.66 GB | 0.63 GB |
| E: | `snap_E_20261201-203219_baseline.json` | 8.9 MB | 61,990 | 443,743 | 165.72 GB | 1.78 GB |
| F: | `snap_F_20261201-203236_baseline.json` | 4.4 MB | 30,599 | 424,178 | 1417.06 GB | 3.99 GB |

四盘合计 57.6MB，总耗时 187 秒。C 盘有 354 个权限拒绝目录、1967 个跳过链接；D 盘 6 个拒绝、6212 个链接（大量是项目里的 node_modules junction）；E 盘 2 个拒绝；F 盘 4 个拒绝。

## 五、核验记录（每一轮都跑，不许跳）

第一轮，结构核验 28 项，四盘全过：

1. schema 均为 1，root 正确，`admin` 均为 false。
2. 根目录记录的 `b` / `f` 与元数据 `scannedBytes` / `scannedFiles` 完全一致。
3. 路径无重复：C 201,464 条、D 81,501 条、E 61,990 条、F 30,599 条，重复数全为 0。
4. 父子体积守恒：每个父目录的 `b` / `f` 都不小于其所有直接子目录之和。违反数全为 0。
5. 路径合法：不以反斜杠开头、不含盘符、路径分段中没有单独的 `..` 或 `.`。注意 WinSxS 目录名里大量出现 `amd64_microsoft-windows-u..te-orchestratorcore` 这类名字，那是合法目录名，不能当成路径穿越。
6. 缺口合理：C 21.67G（WindowsApps + SVI + NTFS 元数据）、D 0.63G、E 1.78G、F 3.99G。
7. 与 19:11 的全量扫描逐盘对账，差异全在 0.22G 以内（C 多了 0.22G 是三个小时内正常写入）。

第二轮，自比核验：每份快照和自己对比，四盘全部 `TOTAL delta: 0 GB ; files 0 ; grown 0 ; shrunk 0 ; added 0 ; removed 0`。不可比较目录数分别是 263 / 5 / 2 / 4，正好对应各盘的权限拒绝目录，说明「不可比较」标记生效，没有把这些目录的缺失当成变化。

第三轮，变更检测：在临时目录造一个 12MB 文件拍快照，再加一个 7MB 文件拍第二份。对比结果准确报出根目录 +7MB / +1 文件、新增 `sub` 目录 7MB / 1 文件。测试文件已清理。

## 六、开发中踩的坑（都修掉了）

`d`（子目录数）最初在向上汇总时被重复累加，根节点报出 3904 而实际只有 1953 个目录。改成只有 `b` / `f` / `e` 向上汇总，`d` 和 `j` 保留直接计数。

PowerShell 5.1 按 GBK 读 UTF-8 脚本，对比脚本里的中文字符串直接造成语法错误。源码改成纯 ASCII，中文标签用 `\uXXXX` 转义在运行时通过 `Regex.Unescape` 解码。这正是 `pitfalls-2026-12.md` 第 18 条。

PowerShell 变量不区分大小写。参数 `$Base` 和局部变量 `$base` 是同一个变量，赋值后 `Load-Snapshot` 返回的快照对象被路径字符串覆盖，导致 `root mismatch: base= current=C:\`。参数改成 `$BasePath` / `$CurrentPath`，对象改成 `$baseSnap` / `$currSnap`。

校验脚本自身写过一次 O(n²)：对每个父目录用线性扫描找记录，C 盘 20 万目录直接被超时杀掉。改成先建 `{path: record}` 字典。

## 七、局限与后续

只记录逻辑大小（`FileInfo.Length`），不记录实际占用（簇大小、压缩、稀疏文件）。WhoShitsOnMyC 支持切换两者，看空间去哪了应该看实际占用。要补的话需要调 `GetCompressedFileSize`，百万级文件会明显变慢，按需再加。

不记录单个文件，只按目录聚合。所以能告诉你「AppData 涨了 3G」，但不能直接告诉你「是哪个文件涨的」。真要定位具体文件，用 `scripts/drill-down.ps1` 对那个目录再下钻。

管理员权限必须两次一致。C 盘有 21.67G 的权限锁死区域，普通用户拍不到；如果哪次用管理员拍、哪次不用，对比会直接失真。

快照不进 GitHub。它是本机状态数据，57MB，且含路径信息。仓库里只存设计和基线统计数字。
