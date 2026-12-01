# 实测对比：WhoShitsOnMyC vs 本 skill 的快照脚本

2026-12-01 晚间在同一台机器上实跑两边，不是看文档猜的。

## 一、怎么用的它

Release 下载受网络影响，直接下载超时，最后用断点续传拿到完整文件：

`C:\Users\<USER>\WorkBuddy\2026-09-13-15-17-28\wsmc_test\wsmc-v1.2.0.exe`

大小 14,985,450 字节，SHA256 `8d1e064f39cbdc0cb082e0acc714d4cf2e1bc088467f76e2e6b7905e00143376`。`--version` 无输出，确认是纯 GUI，没有命令行入口。本次**没有驱动它的图形界面**，而是从仓库取 master 源码，直接调用它的 Python 核心：

```python
from core.scanner import scan_to_snapshot
meta = scan_to_snapshot(root, db_path, no_mft=True, workers=8)

from core.differ_pkg import Diff
with Diff(old_db, new_db, size_source='logical') as d:
    top = d.compare_children('')
```

它的核心是可用的，不需要 pywebview，只要补齐 `core/` 和 `core/differ_pkg/` 的模块。中途遇到几个源文件被 GitHub API 静默返回空内容，补下载后才跑通。

## 二、扫描结果对比（C 盘整盘）

| 指标 | WhoShitsOnMyC | 本 skill snapshot.ps1 | 差异 |
|---|---:|---:|---|
| 扫描量 | 141,408,908,529 B（131.70 GiB） | 141,081,xxx B（131.43 GiB） | 它多约 0.27 GiB |
| 文件数 | 1,332,131 | 1,329,887 | 它多 2,244 |
| 目录数 | 203,743 | 201,464 | 它多 2,279 |
| 耗时 | 28.3 ~ 29.6 秒 | 98 秒 | 它快约 3 倍 |
| 快照体积 | 98 MB（SQLite） | 32.5 MB（JSON） | 我们的小 |
| 跳过的链接 | 177 | 1,967（重解析点全跳） | 口径不同 |

小样本 `C:\msys64` 上两边完全一致：1,395,396,443 字节 / 48,405 文件 / 1,953 目录，耗时 0.3 秒 vs 1~2 秒。

### 差异来自哪里

逐顶层目录对比，`Windows` 两边都是 30.44 GB，完全一致；`Users` 它 60.80 GB、我们 60.54 GB，差 0.26 GB。多出来的 2,268 个目录几乎全在 `C:\Users\<USER>\.adal\skills\*` 下面（lark-approval、lark-apps、lark-base 等）。

这些目录是 **junction（目录联接）**，指向 `C:\Users\<USER>\.agents\skills\*`。我们的脚本按设计跳过所有 `ReparsePoint`，避免同一份文件被算两遍；它似乎会把 junction 底下的内容也记进快照。所以它的总量略高，但里面有重复计算成分。

这不是说谁对谁错：看「磁盘上真实占用」时跳过 junction 更准；看「某个路径下能访问到多少内容」时跟着 junction 更全。

`pagefile.sys` 18.01 GB 和 `swapfile.sys` 0.27 GB 两边都扫到了，只是在我第一版对比脚本里没把根目录散文件列出来，属于对比脚本的显示问题，不是扫描差异。

## 三、对比引擎对比

两次 C 盘快照相隔约 30 分钟，它的 diff 结果：

```
总变化 +101.54 MB
Users                 +100.65 MB  grew
Program Files (x86)     +0.48 MB  grew
ProgramData             +0.41 MB  grew
Users\CodexSandboxOffline          incomparable
```

耗时 0.07 秒。我们自己的 `snapshot-diff.ps1` 也能给出同类结果（总账、顶层分布、增长/缩减/新增/消失），但实现上是把两份快照全量读进内存逐路径比，C 盘 20 万目录大概几十秒。

它的优势：

1. 按层懒加载，`compare_children('')` 只看顶层，展开哪层算哪层，百万条目也不卡。
2. 节点信息更丰富：`kind`（ GREW / SHRANK / ADDED / REMOVED / UNCHANGED / INCOMPARABLE）、`mtime`、`reparse_tag`、`link_target`、`has_grew` / `has_shrank` / `has_added` / `has_link`、`whitelisted`。
3. 快照里留了 `actual_size` 字段，支持逻辑大小与实际占用切换（本次两份快照都没记实际占用，`actual_size_recorded=False`，会自动降级为逻辑口径，这一点它处理得很诚实）。
4. 有 GUI，能点、能下钻、能勾选待删列表。

我们的优势：

1. CLI 友好，能直接塞进自动化流程，不用 GUI。
2. 快照是纯 JSON，32.5MB，用文本工具就能查；它的 SQLite 98MB。
3. 跳过所有重解析点，不重复计数，看物理占用更干净。
4. 代码在我们自己的仓库里，好改、好审计，协议不受 GPL 约束。

## 四、结论

交互式排查优先用 WhoShitsOnMyC，界面和 diff 体验明显更好，速度快三倍，节点信息也更全。但两点要注意：它不是我们的代码，GPL-3.0，仓库里只放下载方式不捆可执行文件；它的「待删列表」会真删文件，用之前仍要按本 skill 的确认、备份、逐项核验流程走，不能因为工具顺手就跳过纪律。

自动化脚本、定时基线、以及需要精确物理占用（不被 junction 干扰）的场景，继续用本 skill 的 `snapshot.ps1` / `snapshot-diff.ps1`。两套快照格式互不兼容，别混着比。

## 五、容易踩到的下载问题

它的 exe 下载慢，GitHub Release 域名在本机一度超时 5 分钟。能走 `curl -C -` 断点续传，加上 `--ssl-no-revoke` 绕开证书吊销服务器离线的问题。不要因为第一次超时就以为项目坏了。
