# 分页文件配置核查 —— 判断「设置了」到底有没有「生效」
#
# 用法： powershell -NoProfile -ExecutionPolicy Bypass -File check_pagefile.ps1
#
# 核心原理：
#   \Memory\Commit Limit  =  物理可见内存 + 当前所有【生效的】分页文件大小
#   拿它和「物理 + 各盘 pagefile.sys 文件大小」对一下，就知道谁真的在干活。
#
# 两种失败模式（都踩过）：
#   模式 A  文件存在，但没进分页集合
#           → 常见于非系统卷用「系统管理的大小」：只建文件、不激活
#   模式 B  设置时生效，重启后文件直接消失、配置还在
#           → 检查 PagefileOnOsVolume。= 1 时 SMSS 只认系统卷，
#             开机会【静默忽略】非系统卷上的分页文件配置。BitLocker 会自动写这个值。
#
# 三个必须绕开的坑：
#   1) 内核正在用的 pagefile.sys 被独占锁着，Test-Path / Get-Item 会【查不到】它
#      ⇒ 必须用 Get-ChildItem <盘>:\ -Force -Filter 去找
#   2) 文件存在 ≠ 生效（见模式 A）
#   3) 判断"哪个盘在生效"要用 Win32_PageFileUsage（按盘符给），
#      不要用 \Paging File(*) 计数器 —— 非系统卷的实例名是
#      \device\harddiskvolumeN\pagefile.sys，取首字母会得到反斜杠，误判成"没生效"

$ErrorActionPreference = 'SilentlyContinue'

Write-Host ''
Write-Host '=============================================='
Write-Host '  分页文件配置核查'
Write-Host '=============================================='

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Write-Host ("  系统: {0}  Build {1}.{2}" -f $cv.DisplayVersion, $cv.CurrentBuildNumber, $cv.UBR)
Write-Host ''

$mm = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
$mmProp = Get-ItemProperty -Path $mm

# ---------- 1. 注册表权威配置 ----------
Write-Host '[1] 注册表 PagingFiles（这才是真正生效的配置）'
$cfg = @{}
foreach ($e in $mmProp.PagingFiles) {
    Write-Host "      $e"
    if ($e -match '^\s*([a-zA-Z]):\\pagefile\.sys\s+(\d+)\s+(\d+)') {
        $cfg[$Matches[1].ToUpper()] = @{ Init = [int]$Matches[2]; Max = [int]$Matches[3] }
    }
}
Write-Host ("      自动管理 = {0}" -f (Get-CimInstance Win32_ComputerSystem).AutomaticManagedPagefile)
Write-Host ''

# ---------- 2. PagefileOnOsVolume（模式 B 的元凶） ----------
Write-Host '[2] PagefileOnOsVolume —— 决定 SMSS 开机会不会采纳非系统卷的配置'
$pfOsVol = (Get-ItemProperty -Path $mm -Name PagefileOnOsVolume).PagefileOnOsVolume
if ($null -ne $pfOsVol -and "$pfOsVol" -ne '') {
    if ([int]$pfOsVol -eq 1) {
        Write-Host ("      PagefileOnOsVolume = 1   <<< 只允许分页文件放【系统盘】")
        Write-Host '          ⇒ 非系统卷上配置的分页文件，开机会被静默忽略。'
        Write-Host '          ⇒ BitLocker/设备加密会自动写这个值，且关掉 BitLocker 也不会自己删。'
    } else {
        Write-Host ("      PagefileOnOsVolume = {0}   （允许放非系统卷）" -f $pfOsVol)
    }
} else {
    Write-Host '      （未设置 —— 默认允许放非系统卷）'
}
Write-Host ''

# ---------- 2b. BitLocker / 设备加密状态 ----------
Write-Host '[2b] BitLocker / 设备加密状态（决定非系统卷放分页文件安不安全）'
$bl = Get-BitLockerVolume -ErrorAction SilentlyContinue
if ($bl) {
    foreach ($v in $bl) {
        $prot = switch ("$($v.ProtectionStatus)") { 'On' { '已保护' } 'Off' { '未保护' } default { "$($v.ProtectionStatus)" } }
        Write-Host ("      {0,-4} 保护={1,-6} 状态={2,-14} 加密完成 {3}%  方法={4}" -f $v.MountPoint, $prot, $v.VolumeStatus, $v.EncryptionPercentage, $v.EncryptionMethod)
    }
} else {
    Write-Host '      Get-BitLockerVolume 读不到（要管理员）。改用事件日志推断（这一步【不需要】管理员）：'
    $bm = Get-WinEvent -LogName 'Microsoft-Windows-BitLocker/BitLocker Management' -ErrorAction SilentlyContinue
    if ($bm) {
        foreach ($dl in (@($cfg.Keys) + @('C','D','E','F') | Select-Object -Unique)) {
            $enc = @($bm | Where-Object { $_.Message -match "volume ${dl}:" -and $_.Message -match 'encryption was started|Device Encryption initialized' })
            $off = @($bm | Where-Object { $_.Message -match "volume ${dl}:" -and $_.Message -match 'decryption|turned off|converted to' })
            if ($enc.Count -gt 0) {
                $first = ($enc | Sort-Object TimeCreated | Select-Object -First 1).TimeCreated
                if ($off.Count -gt 0) {
                    Write-Host ("      {0}:  {1:yyyy-MM-dd} 被设备加密初始化，但之后有解密/关闭记录 —— 需进一步确认" -f $dl, $first)
                } else {
                    Write-Host ("      {0}:  {1:yyyy-MM-dd HH:mm} 被设备加密初始化，且没有任何解密记录 ⇒ 推断【仍在加密】" -f $dl, $first)
                }
            }
        }
        Write-Host '      （要精确状态，请在管理员 PowerShell 跑：manage-bde -status  或  Get-BitLockerVolume）'
    } else {
        Write-Host '      事件日志也读不到。请在管理员 PowerShell 跑：manage-bde -status'
    }
}
Write-Host ''

# ---------- 3. 本键里的其他非默认项 ----------
Write-Host '[3] 其他非默认项（Windows 默认 0 / 不设置，非 0 多为"优化软件"写的）'
$anyTweak = $false
foreach ($n in @('DisablePagingExecutive', 'IoPageLockLimit', 'ClearPageFileAtShutdown', 'LargeSystemCache')) {
    $v = (Get-ItemProperty -Path $mm -Name $n).$n
    if ($null -ne $v -and "$v" -ne '') { Write-Host ("      {0,-26} = {1}" -f $n, $v); if ("$v" -ne '0') { $anyTweak = $true } }
}
if (-not $anyTweak) { Write-Host '      （没有非默认项）' }
Write-Host ''

# ---------- 4. 文件实体（绕开锁） ----------
Write-Host '[4] 各盘 pagefile.sys 实体'
$sizes = @{}
foreach ($dl in ((@($cfg.Keys) + @('C', 'D', 'E', 'F')) | Select-Object -Unique)) {
    $hit = Get-ChildItem -LiteralPath "${dl}:\" -Force -Filter 'pagefile.sys' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) {
        $sizes[$dl] = $hit.Length
        Write-Host ("      {0}:\pagefile.sys    {1,10:N2} GB" -f $dl, ($hit.Length / 1GB))
    } elseif ($cfg.ContainsKey($dl)) {
        Write-Host ("      {0}:\pagefile.sys    {1,10}   （配置里有，但文件不存在）" -f $dl, '缺失')
    }
}
if ($sizes.Count -eq 0) { Write-Host '      （一个都没找到）' }
Write-Host ''

# ---------- 5. 内核视角 ----------
Write-Host '[5] 内核视角：哪些分页文件真的在生效'
$live = @{}
foreach ($u in (Get-CimInstance Win32_PageFileUsage)) {
    Write-Host ("      {0,-24} 分配 {1} MB / 已用 {2} MB / 峰值 {3} MB" -f $u.Name, $u.AllocatedBaseSize, $u.CurrentUsage, $u.PeakUsage)
    if ($u.Name -match '^([A-Za-z]):') { $live[$Matches[1].ToUpper()] = $u.AllocatedBaseSize }
}
Write-Host '      --- 性能计数器（实例名，仅供参考）---'
Get-Counter '\Paging File(*)\% Usage' -ErrorAction SilentlyContinue | ForEach-Object {
    foreach ($s in $_.CounterSamples) {
        if ($s.InstanceName -eq '_total') { continue }
        Write-Host ("      {0,-40} 使用率 {1,6:N1}%" -f $s.InstanceName, $s.CookedValue)
    }
}
Write-Host ''

# ---------- 6. 提交上限精算 ----------
Write-Host '[6] 提交上限精算（最终判据）'
$os = Get-CimInstance Win32_OperatingSystem
$ram = $os.TotalVisibleMemorySize / 1MB
$lim = (Get-Counter '\Memory\Commit Limit').CounterSamples[0].CookedValue / 1GB
$com = (Get-Counter '\Memory\Committed Bytes').CounterSamples[0].CookedValue / 1GB
Write-Host ("      物理可见内存          {0,8:N2} GB" -f $ram)
Write-Host ("      实测提交上限          {0,8:N2} GB" -f $lim)
Write-Host ("      已提交                {0,8:N2} GB" -f $com)
Write-Host ("      余量                  {0,8:N2} GB  ({1:N0}%)" -f ($lim - $com), (100 * ($lim - $com) / $lim))
Write-Host ''

# ---------- 7. 判定 ----------
Write-Host '[7] 判定'
$effSum = 0
$dead = @()
$missing = @()
foreach ($dl in ($cfg.Keys | Sort-Object)) {
    $gb = 0; $hasFile = $false
    if ($sizes.ContainsKey($dl)) { $gb = $sizes[$dl] / 1GB; $hasFile = $true }
    $isLive = $live.ContainsKey($dl)
    if ($cfg[$dl].Init -eq 0 -and $cfg[$dl].Max -eq 0) { $sz = '系统管理' } else { $sz = "$($cfg[$dl].Init)/$($cfg[$dl].Max) MB" }
    if ($isLive) {
        $effSum += $gb
        Write-Host ("      {0}:  {1,7:N2} GB   配置[{2}]   OK 已生效" -f $dl, $gb, $sz)
    } elseif ($hasFile) {
        $dead += $dl
        Write-Host ("      {0}:  {1,7:N2} GB   配置[{2}]   XX 文件在但没生效" -f $dl, $gb, $sz)
    } else {
        $missing += $dl
        Write-Host ("      {0}:  {1,7}      配置[{2}]   XX 文件根本没建" -f $dl, '-', $sz)
    }
}
foreach ($dl in $sizes.Keys) {
    if (-not $cfg.ContainsKey($dl)) {
        Write-Host ("      {0}:  {1,7:N2} GB   文件在但注册表里没配置！" -f $dl, ($sizes[$dl] / 1GB))
    }
}
Write-Host ''
Write-Host ("      理论提交上限 = 物理 {0:N2} + 生效分页 {1:N2} = {2:N2} GB" -f $ram, $effSum, ($ram + $effSum))
Write-Host ("      实测提交上限 = {0:N2} GB" -f $lim)
Write-Host ''
if ([math]::Abs($lim - ($ram + $effSum)) -lt 0.6) {
    Write-Host '      结论：实测与理论吻合 —— 生效的那部分是自洽的'
} else {
    Write-Host '      结论：对不上 —— 有额外占用或读不到的东西，需要人工看'
}
if ($dead.Count -gt 0 -or $missing.Count -gt 0) {
    Write-Host ("      ⇒ 有盘没生效：{0}" -f ((@($dead) + @($missing)) -join ', '))
}
Write-Host ''

# ---------- 8. 根因诊断与建议 ----------
$needFix = ($dead.Count -gt 0) -or ($missing.Count -gt 0) -or ($effSum -lt 4)
if ($needFix -or ($effSum -lt 8)) {
    Write-Host '[8] 根因与建议'
    if (($dead.Count + $missing.Count) -gt 0) {
        if ([int]$pfOsVol -eq 1) {
            Write-Host '      根因锁定：PagefileOnOsVolume = 1'
            Write-Host '        · 这是 BitLocker/设备加密自动写下的，作用是"只允许分页文件放系统盘"，'
            Write-Host '          防止内存里的密码/密钥以明文落到未加密的卷上。'
            Write-Host '        · 关掉 BitLocker 也不会自动删这个值。'
            Write-Host '        · 后果：注册表里非系统卷那几条配置，开机会被 SMSS 静默忽略；'
            Write-Host '          而"设置"界面走的是在线路径、不检查这个值，所以当场能生效、重启就丢。'
            Write-Host ''
            Write-Host '      两条路，二选一：'
            Write-Host '      ── A. 把分页文件放回系统盘（最稳，无加密代价）'
            Write-Host '           GUI: sysdm.cpl → 高级 → 性能设置 → 高级 → 虚拟内存 → 更改'
            Write-Host '                C 选「自定义大小」填 8192 / 24576 → 点【设置(S)】'
            Write-Host '                非系统卷选「无分页文件」→ 点【设置(S)】→ 确定 → 重启'
            Write-Host '      ── B. 让非系统卷生效（要担加密风险）'
            Write-Host '           管理员 PowerShell 执行（先备份）：'
            Write-Host '             reg export "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" "%USERPROFILE%\Desktop\mm-backup.reg" /y'
            Write-Host '             reg add "HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" /v PagefileOnOsVolume /t REG_DWORD /d 0 /f'
            Write-Host '           然后【重启】（不要关机再开机）。'
            Write-Host '           ⚠️ 若目标卷未加密，内存中的密钥可能以明文留在该卷上。'
            Write-Host '              先确认目标卷的加密状态：manage-bde -status C:, D:'
            Write-Host ''
            Write-Host '      ⚠️ ExistingPageFiles 不要手动改 —— 它只是"当前实际使用的位置"的记录。'
        } elseif ($missing.Count -gt 0) {
            Write-Host ("      现象：{0} 盘配置在、文件根本没建，而 PagefileOnOsVolume 不是 1。" -f ($missing -join '/'))
            Write-Host '        · 可能原因：目标卷在开机时还没就绪（第三方文件系统过滤驱动拖慢）、'
            Write-Host '          或该卷是外接/可移动介质（不支持放分页文件）。'
            Write-Host '        · 先确认目标卷是【内置固定 NTFS 盘】，再重启一次看。'
            Write-Host '        · 仍不行就改用系统盘承载分页文件。'
        } else {
            Write-Host ("      现象：{0} 盘文件在、但没进分页集合。" -f ($dead -join '/'))
            Write-Host '        · 典型的「系统管理的大小」在非系统卷只建文件不激活。'
            Write-Host '        · 改成「自定义大小」填明确数字（初始/最大都写死），点【设置(S)】，重启。'
        }
    }
    if ($effSum -lt 8) {
        Write-Host ("      · 当前生效的分页文件只有 {0:N2} GB，偏小。" -f $effSum)
        Write-Host '        参考基准：本机历史峰值真实用过 18.5 GB。'
        Write-Host '        余量不足时，即使物理内存空闲，程序也会报"内存不足"被系统杀掉。'
    }
    Write-Host ''
    Write-Host '      改完重启后重跑本脚本。通过判据：提交上限 ≈ 物理 + 各盘生效分页 之和，'
    Write-Host '      且 [5] 里 Win32_PageFileUsage 列出你期望的那些盘。'
} else {
    Write-Host '[8] 结论：配置与生效一致，没问题。'
}
Write-Host ''
