# 2026-12-01 新增的三个坑

这三条都是当天实际踩出来的，编号接 `win-disk-audit/docs/pitfalls.md` 的 1~12 条之后。

## 13. 在 AI 工具自己的会话目录里删东西，会越删越大（手动删不掉，只能重启让它自己清）

现象：让 AI 清理 5.8G 缓存，删完可用空间反而少 5.7G，工具自己的会话目录从 12G 涨到 26.8G。此时去看 `modify_backup_v2` 文件夹，属性里可能只显示几 KB。

实际：AI 客户端的「文件修改回滚」把每次被删改的原文件完整复制到 `workspace\sessions\<会话ID>\modify_backup_v2\commits\<序号>\`。删的范围越大，快照越大。这次 22G 的清理动作，有 11.5G 变成了快照。

关键机制有三层。第一，删除不是同步的：在 `commits\` 下删东西只写「墓碑」（tombstone）标记，物理删除交给后台 `modify-backup-gc` / `gc-tombstone-cleaner` 线程，且有 `gc-pacer` 节流，一个 commit 一个 commit 扫，所以删完当场看不到空间回来。第二，删除动作本身又被当成一次文件修改，客户端尝试提交成新回滚点，这次提交失败：

```
15:08:51 cmd_commit_modify_backup: commit_msg=file-rollback:01a23061...
15:08:51 dispatch: 命令处理失败 (command=sandbox.backup.commit_modify_backup ...)
```

失败的提交留下已复制但未索引的暂存文件，体积叠加上去。第三，真正回收发生在下一次启动：

```
15:32:59 收到 shutdown 优雅退出
15:34 重新启动（新 sandbox-center 进程）
15:34:48 modify-backup-gc: operation=cleanup_complete ... label=1
15:34:48 gc-tombstone-cleaner: 墓碑清理完成 (commits\1\)
15:35:02 ... label=12
15:35:12 ... label=13 / 14 / 15 / 16
15:35:33 ... label=17
```

清完 sessions 从 26.8G 掉到 0.11G，可用空间从 20.25G 回到 47.11G。用户全程没手动删任何东西。

正确做法只有「完全退出工具，再重开」，不是关窗口，是托盘右键退出进程。不要手动删 `modify_backup_v2` 或 `commits\` 子目录，那只会制造新墓碑和新失败提交。判断清完的标准：量 `sessions` 总量，回到 1G 内即正常。残留的 `.modify_backup_meta`（本次 11.5 万小文件 / 16MB）和空壳 `modify_backup_v2` 是元数据，不用管。

## 14. 用 robocopy 汇总行算体积，换个语言环境就全变 0

现象：同一份扫描脚本，之前跑出 C 盘 150.06G，这次每个目录都是 `0.00 GB`，对账行显示 `SCANNED 0.00 GB / GAP 152.76 GB`。脚本不报错，就是全零。

原因：robocopy 汇总行表头是本地化的。英文 `Dirs : / Files : / Bytes :`，中文 `目录: / 文件: / 字节:`。用 `^\s*\S+\s+[0-9]` 抓「以非空白开头、后面跟数字」的行，遇到 `Dirs :` 时 `\S+` 吃掉 `Dirs`，`\s+` 吃掉空格，`[0-9]` 撞上冒号就失败，Dirs 行被跳过、后续行列错位，最终取到空值变成 0。

最阴的地方是不报错，你拿到一份格式完好、数字全是 0 的报告。

修法：别解析文本汇总行，直接走 .NET 栈式遍历。用 `System.Collections.Stack` 存目录，`DirectoryInfo.EnumerateDirectories()` 压栈、`EnumerateFiles()` 累加长度，跳过带 `ReparsePoint` 属性的目录。完整实现见 `scripts/scan-all-drives.ps1` 和仓库里的 `scripts/disk-audit.ps1`。

速度比 robocopy 还快：四盘 2.79T、C 盘 152G / 105 万文件，全部扫完 166 秒（C 57、D 57、E 33、F 19 秒）。

必须做的验证：换口径后先拿小目录对真值。本次用 `C:\msys64` 验证，脚本报 1.30 GB / 48,405 文件，与 `du` 口径一致才敢全量跑。任何测量脚本改完都要先在小样本上对一次真值，否则只是在生产更精致的错数字。

判断 ReparsePoint 要用 `($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0` 位运算，不要用 `-match 'ReparsePoint'` 拼字符串，也不要用 `Get-ChildItem | Where-Object {...}`——后者在几十万文件的目录上慢一个数量级。

## 15. 全盘扫描要逐盘对账，别加总

四块盘扫完，先把每块盘各自做一次「扫描量 vs 系统报告已用量」的对账，再加总。不同盘的缺口成因完全不同：C 盘缺口通常是 WindowsApps（TrustedInstaller 锁死）加 System Volume Information 加 NTFS 元数据；D/E/F 数据盘缺口一般只有 1~4G，属于正常 NTFS 元数据开销。合并对账会把 C 盘那 21G 的缺口摊薄，看起来像「整体没问题」，实际上系统盘的问题被藏住了。

本次实测：C 缺口 21.55G（权限锁死区域，正常）、D 缺口 1.25G、E 缺口 1.78G、F 缺口 3.99G。

## 16. 回收站不清，删除等于没删

这台机器的删除操作被包了一层，连 .NET 的 `[System.IO.Directory]::Delete` 也会先进回收站。删完 5.8G 缓存后可用空间只回来 0.15G，查回收站发现 5.8G 全堆在那里。必须 `Clear-RecycleBin -DriveLetter C -Force` 才真正释放。

判据：每次批量删除后同时量「目标目录体积」和「回收站体积」。如果前者降、后者涨、可用空间不变，就是进了回收站。用户自己清过一轮回收站（5.36G / 39467 项）后，C 盘立刻回到 35.60G。

## 17. 只读属性和 ACL 会让删除「成功一半」

`[System.IO.Directory]::Delete($path, $true)` 遇到只读文件会中途抛异常，前面删掉、后面留下，报错「访问被拒绝」，看起来像进程占用，其实没有任何进程。正确姿势是先递归清掉 ReadOnly 属性再删，失败重试三次。

当天 20 项删除里有 10 个目录报「访问被拒绝」，查进程为空，原因是 git 的 `.idx` 文件和几个配置文件带只读位。清掉只读位重跑就通了。

真正删不掉的是带 ACL 保护的单文件，比如 `.stepclaw\runtime\policy-snapshot.json`，1.6KB，`.NET` 的 `File.Delete` 也拒绝。1.6KB 不值得折腾，别在这上面耗时间。

## 18. PowerShell 5.1 按 GBK 读 UTF-8 脚本会截断中文

写 `.ps1` 时如果脚本里有中文字符串，PowerShell 5.1 会按 GBK 解释 UTF-8 字节，输出乱码或字符串被截断。方案：扫描与诊断脚本一律写纯英文，报告中文在输出阶段再生成。
