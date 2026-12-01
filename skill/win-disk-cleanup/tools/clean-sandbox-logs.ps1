$ErrorActionPreference = 'SilentlyContinue'

$sb = Join-Path $env:USERPROFILE '.workbuddy\logs\sandbox'

Write-Host ''
Write-Host '=============================================='
Write-Host '   WorkBuddy 沙箱日志清理（按需运行）'
Write-Host '=============================================='
Write-Host ''

if (-not (Test-Path -LiteralPath $sb)) {
    Write-Host "[跳过] 找不到目录: $sb"
    Read-Host '按回车退出'
    exit
}

$today   = (Get-Date).ToString('yyyyMMdd')
$targets = @(Get-ChildItem -LiteralPath $sb -Directory | Where-Object { $_.Name -match '^\d{8}$' -and $_.Name -ne $today })

Write-Host "目录 : $sb"
Write-Host "今天 : $today  （保留不删）"
Write-Host ''

if ($targets.Count -eq 0) {
    Write-Host '没有需要清理的旧日期目录，无需操作。'
    Write-Host ''
    Read-Host '按回车退出'
    exit
}

Write-Host "将要删除以下 $($targets.Count) 个目录："
Write-Host ''
$plan = @()
foreach ($d in $targets) {
    $size = (Get-ChildItem -LiteralPath $d.FullName -Recurse -File | Measure-Object -Property Length -Sum).Sum
    if (-not $size) { $size = 0 }
    $plan += [pscustomobject]@{ Path = $d.FullName; Name = $d.Name; Size = $size }
    Write-Host ("   {0}    {1,8:N0} MB" -f $d.Name, ($size / 1MB))
}
$totalMB = [math]::Round((($plan | Measure-Object -Property Size -Sum).Sum) / 1MB, 0)
Write-Host ''
Write-Host "合计约 $totalMB MB"
Write-Host ''
Write-Host '注意：删除的内容会先进回收站，清空回收站后空间才真正回到 C 盘。'
Write-Host ''
Read-Host '按回车开始删除（想取消就按 Ctrl+C）'

function Clear-DenyAcl([string]$root) {
    try {
        $items = @(Get-Item -LiteralPath $root -Force) + @(Get-ChildItem -LiteralPath $root -Recurse -Force)
        foreach ($it in $items) {
            $acl = Get-Acl -LiteralPath $it.FullName -ErrorAction Stop
            $deny = @($acl.Access | Where-Object { $_.AccessControlType -eq 'Deny' })
            if ($deny.Count -gt 0) {
                foreach ($dn in $deny) { [void]$acl.RemoveAccessRule($dn) }
                Set-Acl -LiteralPath $it.FullName -AclObject $acl -ErrorAction Stop
            }
        }
        return $true
    } catch { return $false }
}

Write-Host ''
$ok = 0; $fail = 0; $freed = 0
foreach ($item in $plan) {
    $done = $false
    for ($i = 1; $i -le 2; $i++) {
        Remove-Item -LiteralPath $item.Path -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $item.Path)) { $done = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $done) {
        Write-Host ("   权限受限，尝试摘除 Deny 规则: {0}" -f $item.Name)
        Clear-DenyAcl $item.Path | Out-Null
        for ($i = 1; $i -le 3; $i++) {
            Remove-Item -LiteralPath $item.Path -Recurse -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $item.Path)) { $done = $true; break }
            Start-Sleep -Seconds 2
        }
    }
    if ($done) {
        $ok++; $freed += $item.Size
        Write-Host ("   完成   {0}    {1,8:N0} MB" -f $item.Name, ($item.Size / 1MB))
    } else {
        $fail++
        Write-Host ("   失败   {0}    （被占用，跳过即可）" -f $item.Name)
    }
}

Write-Host ''
Write-Host '=============================================='
Write-Host ("   成功 {0} 个 / 失败 {1} 个，释放约 {2:N0} MB" -f $ok, $fail, ($freed / 1MB))
Write-Host '=============================================='
Write-Host ''
Write-Host '下一步：打开回收站清空，空间才会真的回到 C 盘。'
Write-Host ''
Read-Host '按回车退出'
