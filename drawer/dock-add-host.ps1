$ErrorActionPreference = 'Stop'
# 常驻的「快捷启动栏 - 添加」窗口宿主：
# 预先加载 WinForms，触发文件一出现就立刻弹选择框（冷启动 ms 级）
$root = Join-Path $env:LOCALAPPDATA 'DesktopPage'
$trigger = Join-Path $root 'dock-add.trigger'
$state = Join-Path $root 'dock-add.state'
$dock = Join-Path $root 'dock.txt'
$tsv = Join-Path $root 'items.tsv'
$logFile = Join-Path $root 'dock-add-host.log'

# 为什么它要写日志：本进程由 start-all.vbs 拉起、由 ensure-all 第 4b 段按互斥体看护，但它挂了
# **不留任何痕迹**（没有 pid、没有心跳、没有其它日志）—— 用户看到的现象只是「点＋没反应」，
# 排查时只能翻 ensure-all.log 里那句 `dock-add-host missing (mutex down), started` 反推，
# 看不出它到底是没起来、还是起来了在 Add-Type 那一步就退。这里只记事件（起/退/弹框/加了几项），
# 一行一个，不当调试日志用。
function Log([string]$msg) {
    # 与 dsh-agent / agent-watch 同一范式：超过 256KB 先改名成 .1。
    # **改名成功才轮转**（Move 失败就继续往老文件追加）—— 不能为了腾地方把唯一的历史抹掉。
    try {
        if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 256KB)) {
            Move-Item -LiteralPath $logFile -Destination ($logFile + '.1') -Force
        }
    } catch { }
    try {
        [System.IO.File]::AppendAllText($logFile, ((Get-Date).ToString('MM-dd HH:mm:ss') + '  ' + $msg + [string][char]13 + [string][char]10), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

try {
    $mtx = New-Object System.Threading.Mutex($false, 'Global\DesktopPage_dockpick')
    if (-not $mtx.WaitOne(0)) { Log ('host: already running, exit (pid=' + $PID + ')'); exit 0 }
} catch { Log ('host: mutex FAILED: ' + $_.Exception.Message) }

try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
} catch {
    # 「起来就退」最常见的一种：低完整性级别 / 缺 .NET 组件时装不上 WinForms。
    Log ('host: Add-Type FAILED, exit 1: ' + $_.Exception.Message)
    exit 1
}
Log ('host: start pid=' + $PID)

function Write-Atomic([string]$path, [string]$text) {
    # tmp + Move-Item 覆盖（与代理的 Save-Dock / hwmon 同一范式）。
    # dock.txt 与 dock-add.state 都有人高频读：代理的 Get-Dock 每次 /dock.js 都读 dock.txt
    # （壁纸左侧那 6 格），/launchpath.gif 的白名单也读它；dock-add.state 则每轮 /dock.js 读一次
    # 来判断「选择框还开着」。直写是「先截断成 0 字节再补齐」，撞上读者就是「快捷启动少几项」
    # 或 busy 误判成 0。写不动就抛给调用方，由它决定这一轮不写，绝不退回直写。
    $tmp = $path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}
function Set-State([string]$s) {
    try { Write-Atomic $state $s } catch { }
}
Set-State 'idle'

function Find-ItemIcon([string]$path) {
    # 从 items.tsv 查一个路径对应的图标文件名：找不到该路径返回 $null，有行但图标列为空返回 ''。
    # items.tsv 四列：名称<TAB>路径<TAB>图标PNG<TAB>类型（Build-IconCache.ps1 生成）。
    # 2026-12-28 之前这里是拿「行首 == 路径 + TAB」去比第一列（名称），永远匹配不上：
    # 每加一项都要白跑一次 Build-IconCache -AddPath（Add-Type 编译要几秒，把宿主循环卡住），
    # 而且新加的项 icon 恒为空 —— 壁纸快捷启动格只画一个「·」。改成按第 2 列（路径）比对。
    if (-not (Test-Path $tsv)) { return $null }
    foreach ($ln in [System.IO.File]::ReadAllLines($tsv, [Text.Encoding]::UTF8)) {
        if (-not $ln) { continue }
        $cols = $ln.Split("`t")
        if ($cols.Length -lt 3) { continue }
        if ($cols[1] -eq $path) {
            if ($cols[2]) { return [System.IO.Path]::GetFileName($cols[2]) }
            return ''
        }
    }
    return $null
}
function Add-Paths([string[]]$paths) {
    $rows = @()
    if (Test-Path $dock) { $rows = @([System.IO.File]::ReadAllLines($dock, [Text.Encoding]::UTF8) | Where-Object { $_ -ne '' }) }
    foreach ($f in $paths) {
        if ($rows.Count -ge 6) { break }
        $dup = $false
        foreach ($r in $rows) { if ($r.StartsWith($f + '|')) { $dup = $true } }
        if ($dup) { continue }
        $icon = Find-ItemIcon $f
        if ($null -eq $icon) {
            try { & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Build-IconCache.ps1') -AddPath $f | Out-Null } catch { }
            $icon = Find-ItemIcon $f
        }
        if ($null -eq $icon) { $icon = '' }
        $name = [System.IO.Path]::GetFileNameWithoutExtension($f)
        $rows += ($f + '|' + $name + '|' + $icon)
    }
    # 原子写：dock.txt 由代理 / 壁纸 / 本宿主三方共读（见 Write-Atomic 的注释）。
    # WriteAllLines 的换行与 AppendLine 一致（都是 CRLF），内容格式不变。
    $sb = New-Object System.Text.StringBuilder
    foreach ($r in $rows) { [void]$sb.AppendLine($r) }
    try { Write-Atomic $dock $sb.ToString() } catch { }
    Log ('host: dock now ' + $rows.Count + ' item(s)')
}

# 兜底：任何没被下面 try/catch 吃掉的终止错误，先留一行痕迹再退（原来退出时零日志）。
trap { Log ('host: died, exit 1: ' + $_.Exception.Message); exit 1 }

while ($true) {
    Start-Sleep -Milliseconds 120
    if (-not (Test-Path $trigger)) { continue }
    try { Remove-Item $trigger -Force } catch { continue }
    Set-State 'open'
    Log 'host: picker open'
    try {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = '选择要加入快捷启动栏的程序（可多选，最多 6 个）'
        $dlg.Multiselect = $true
        $dlg.Filter = '程序与快捷方式 (*.lnk;*.exe)|*.lnk;*.exe|所有文件 (*.*)|*.*'
        try { $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop') } catch { }
        $owner = New-Object System.Windows.Forms.Form
        $owner.Text = 'dock-picker'
        $owner.FormBorderStyle = 'None'
        $owner.ShowInTaskbar = $false
        $owner.StartPosition = 'Manual'
        $owner.Location = New-Object System.Drawing.Point(0, 0)
        $owner.Size = New-Object System.Drawing.Size(1, 1)
        $owner.TopMost = $true
        $owner.Opacity = 0.01
        $owner.Show()
        $owner.Activate()
        $res = $dlg.ShowDialog($owner)
        $picked = @($dlg.FileNames)
        $owner.Close()
        $dlg.Dispose()
        if ($res -eq [System.Windows.Forms.DialogResult]::OK -and $picked.Count -gt 0) {
            Log ('host: picked ' + $picked.Count + ' path(s)')
            Add-Paths $picked
        } else {
            Log 'host: picker cancelled'
        }
    } catch {
        Log ('host: picker FAILED: ' + $_.Exception.Message)
    }
    Set-State 'idle'
}
