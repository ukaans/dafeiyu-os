param()
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$root = Join-Path $env:LOCALAPPDATA 'DesktopPage'
$dock = Join-Path $root 'dock.txt'
$tsv  = Join-Path $root 'items.tsv'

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

$dlg = New-Object System.Windows.Forms.OpenFileDialog
$dlg.Title = '选择要加入快捷启动栏的程序（可多选，最多 6 个）'
$dlg.Multiselect = $true
$dlg.Filter = '程序与快捷方式 (*.lnk;*.exe)|*.lnk;*.exe|所有文件 (*.*)|*.*'
try { $dlg.InitialDirectory = [Environment]::GetFolderPath('Desktop') } catch { }

# 透明 TopMost 宿主窗口：让选择框出现在最前，不被壁纸/桌面挡住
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
$owner.Close()
if ($res -ne [System.Windows.Forms.DialogResult]::OK) { exit 0 }

$rows = @()
if (Test-Path $dock) { $rows = @(Get-Content $dock -Encoding UTF8 | Where-Object { $_ -ne '' }) }

foreach ($f in $dlg.FileNames) {
    if ($rows.Count -ge 6) { break }
    $dup = $false
    foreach ($r in $rows) { if ($r.StartsWith($f + '|')) { $dup = $true } }
    if ($dup) { continue }

    $icon = Find-ItemIcon $f
    if ($null -eq $icon) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'Build-IconCache.ps1') -AddPath $f | Out-Null
        $icon = Find-ItemIcon $f
    }
    if ($null -eq $icon) { $icon = '' }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($f)
    $rows += ($f + '|' + $name + '|' + $icon)
}
# 2026-12-22：与 dock-add-host.ps1 / Save-Dock 同一套落盘方式 —— tmp + Move-Item 原子覆盖。
# 原来 WriteAllLines 直写（先截成 0 字节再补齐），而 dock.txt 同时被代理的 Get-Dock（每次 /dock.js）
# 与 /launchpath.gif 白名单读；备用单次版跑起来会撞出「快捷启动少几项」。
$tmp = $dock + '.tmp'
try {
    [System.IO.File]::WriteAllLines($tmp, $rows, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $dock -Force -ErrorAction Stop
} catch {
    try { [System.IO.File]::Delete($tmp) } catch { }
}