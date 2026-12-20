param(
    [int]$Interval = 2
)
$mtx = New-Object System.Threading.Mutex($false, 'Global\DesktopPage_hwmon')
if (-not $mtx.WaitOne(0)) { exit 0 }
$pidFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\hwmon.pid'
[System.IO.File]::WriteAllText($pidFile, "$PID")
$ErrorActionPreference = 'SilentlyContinue'

# 壁纸目录解析顺序（与 dsh-agent.ps1、DesktopPage.ahk 的 FindWallpaperDir() 保持一致）：
#   1) 环境变量 DSH_WALLPAPER（手动覆盖）
#   2) Lively 的 WallpaperLayout.json 里「当前正应用」的那份 —— 唯一权威来源
#   3) Lively 库里含 dsh.js 的最新一份
#   4) 兜底 dsqq0001.ab1
# 不要写死目录名：install.ps1 允许装成任意名字，机器上也可能同时有多份副本。
function Resolve-WallpaperDir {
    $e = $env:DSH_WALLPAPER
    if ($e -and (Test-Path (Join-Path $e 'index.html'))) { return $e }
    $libBase = Join-Path $env:LOCALAPPDATA 'Lively Wallpaper'
    try {
        $lay = Join-Path $libBase 'WallpaperLayout.json'
        if (Test-Path $lay) {
            $j = [System.IO.File]::ReadAllText($lay, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($it in @($j)) {
                $p = [string]$it.LivelyInfoPath
                if ($p -and (Test-Path (Join-Path $p 'dsh.js'))) { return $p }
            }
        }
    } catch { }
    $best = ''
    $bestTs = [datetime]::MinValue
    try {
        $base = Join-Path $libBase 'Library\wallpapers'
        foreach ($d in (Get-ChildItem $base -Directory -ErrorAction Stop)) {
            if (-not (Test-Path (Join-Path $d.FullName 'dsh.js'))) { continue }
            if ($d.LastWriteTime -gt $bestTs) { $best = $d.FullName; $bestTs = $d.LastWriteTime }
        }
    } catch { }
    if (-not $best) { $best = Join-Path $libBase 'Library\wallpapers\dsqq0001.ab1' }
    return $best
}
$dir = Resolve-WallpaperDir
$outFile = Join-Path $dir 'hw-data.js'
$tmpFile = Join-Path $dir 'hw-data.tmp'
# 心跳文件（2026-11-26 新增）：pid 只能证明进程还在，「进程在、循环不动」在本机真发生过
# （2026-11-24 wxmon 活了 12 小时没写一个字节）。ensure-all 的采样段按它判 hwmon 还在不在转；
# 2 秒一轮 → 阈值 180s（90 轮），满载时偶尔慢几秒属正常，判太紧会反复重拉。
$hbFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\hwmon.hb'

# 写盘结果要留痕（2026-11-30 新增）：以前两个 `catch { }` 把「目录被换掉 / 权限变了 /
# 文件被占住」全吞掉了，而心跳照旧在刷 —— 于是 ensure-all 判「它在转」、verify 判「心跳新鲜」，
# 面板却冻在最后一帧，只有跑测试时 RES-009 才看得见。现在失败写一行 hwmon.log。
# 只记事件、不记每一轮：失败首条 + 之后每 5 分钟一条，恢复时补一条 —— 2 秒一轮全记会把日志刷爆。
$hwLogFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\hwmon.log'
function Write-HwLog([string]$msg) {
    try {
        if ((Test-Path -LiteralPath $hwLogFile) -and ((Get-Item -LiteralPath $hwLogFile).Length -gt 256KB)) {
            Move-Item -LiteralPath $hwLogFile -Destination ($hwLogFile + '.1') -Force
        }
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $msg + "`r`n"
        [System.IO.File]::AppendAllText($hwLogFile, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}
# 心跳写入（2026-12-05 抽出，并在启动那一刻先写一次）：ensure-all 靠「pid 在 + 心跳新鲜」区分
# 「活着」与「卡在某个调用里」。为什么必须在第一轮采样之前先写一次 —— 2026-12-05 12:21 实测：
# 机器 12:20:09 开机，start-all 12:21:03 拉起 hwmon（pid 9296），2 分钟巡检 12:21:07 看到的
# hwmon.hb 还是上一次开机留下的（age 42850s），复核 2.1 秒没等到刷新就把这个刚起 4 秒的正常
# 进程杀了重拉（hwmon.log 08 秒内连着两条 start）。第一轮要先 Get-CimInstance(Win32_Processor /
# Win32_OperatingSystem) + CPU 计数器 + nvidia-smi，冷启动要 3~10 秒，这段窗口里心跳只能是
# 上一辈子那份。先写一次就把这个洞堵死：pid 还在 = 心跳至少有一份，之后每轮刷新。
# 与 wxmon 的 Write-WxHb（2026-12-02）完全同构，别再退回「只在每轮末尾写」。
function Write-HwHb {
    try {
        [System.IO.File]::WriteAllText($hbFile + '.tmp', ('ts=' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath ($hbFile + '.tmp') -Destination $hbFile -Force
    } catch { }
}
$script:writeErr = ''
function Write-HwData([string]$js) {
    try {
        [System.IO.File]::WriteAllText($tmpFile, $js, (New-Object System.Text.UTF8Encoding($false)))
        # -ErrorAction Stop 不能省：本脚本 $ErrorActionPreference = 'SilentlyContinue'，
        # 不加它时 Move-Item 失败既不抛也不记，函数会误判成「写成功了」（那正是要修的病）。
        Move-Item -LiteralPath $tmpFile -Destination $outFile -Force -ErrorAction Stop
        $script:writeErr = ''
        return $true
    } catch {
        $script:writeErr = $_.Exception.Message
        return $false
    }
}
# 壁纸目录每 10 分钟复核一次（Lively 里换了一份副本 / 重新添加壁纸后，旧目录还在、写还是
# 成功的，只是没人读了 —— 这种静默失效以前只能靠重启采样进程解决）。
$resolveEvery = 600
$nextResolve = (Get-Date).AddSeconds($resolveEvery)
$writeFailN = 0
$lastFailLog = [datetime]::MinValue
# 启动即留痕：pid + 这一轮解析到的壁纸目录。没有这行的话，「它到底在往哪个目录写」只能靠猜
# —— 换过壁纸副本时最容易怀疑的就是这里。
Write-HwLog ('start pid=' + $PID + ' dir=' + $dir)
Write-HwHb          # 先写心跳再采第一轮：冷启动 3~10 秒里巡检要能看见「它还活着」

try {
    $proc = Get-CimInstance Win32_Processor | Select-Object -First 1
    $rawCpu = "$($proc.Name)".Trim()
    $cores = "$($proc.NumberOfLogicalProcessors) 线程"
    $osInfo = Get-CimInstance Win32_OperatingSystem
    $boot = $osInfo.LastBootUpTime
    $rawOs = "$($osInfo.Caption)".Trim()
} catch {
    $rawCpu = 'CPU'
    $cores = ''
    $rawOs = 'Windows'
    $boot = (Get-Date)
}

# CPU 型号压缩：i7-12650H 之类保留，其余去掉厂商前缀与多余空格
$cpuShort = $rawCpu
if ($rawCpu -match '(i[3579]-\d{4,5}[A-Z]*)') {
    $cpuShort = $matches[1]
} else {
    $cpuShort = ($rawCpu -replace '\(R\)|\(TM\)|CPU|@.*$', '' -replace '\s+', ' ').Trim()
    if ($cpuShort.Length -gt 26) { $cpuShort = $cpuShort.Substring(0, 26) }
}

# GPU：优先 nvidia-smi（快且准），否则用 WMI 列表
$gpuShort = 'GPU'
$hasSmi = Test-Path 'C:\Windows\System32\nvidia-smi.exe'
if ($hasSmi) {
    $line = & 'C:\Windows\System32\nvidia-smi.exe' --query-gpu=name --format=csv,noheader 2>$null | Select-Object -First 1
    if ($line) {
        $gpuShort = ($line -replace 'NVIDIA\s+', '' -replace 'GeForce\s+', '' -replace '\s+GPU', '').Trim()
    }
} else {
    $vids = @(Get-CimInstance Win32_VideoController | Select-Object -ExpandProperty Name)
    if ($vids.Count -gt 0) {
        $gpuShort = ($vids -join ' + ' -replace 'Intel\(R\)\s*', '' -replace 'NVIDIA\s+', '' -replace '\s+Graphics', '')
        if ($gpuShort.Length -gt 30) { $gpuShort = $gpuShort.Substring(0, 30) }
    }
}

# 系统名压缩
$osShort = $rawOs -replace 'Microsoft\s+', '' -replace '\s*中文版$', ''
if ($osShort.Length -gt 18) { $osShort = $osShort.Substring(0, 18) }

$memTotal = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
$memText = "$memTotal GB"

function ConvertTo-JsString([string]$s) {
    if ($null -eq $s) { return '' }
    return ($s -replace '\\', '\\\\' -replace "'", "\'" -replace "`r", ' ' -replace "`n", ' ')
}

while ($true) {
    # 每 10 分钟复核一次壁纸目录：换了一份副本后自己跟过去（新目录必须真有 dsh.js 才切，
    # 解析兜底的 dsqq0001.ab1 在别的机器上可能不存在 —— 宁可留在原地也别搬到空目录去）。
    if ((Get-Date) -ge $nextResolve) {
        $nextResolve = (Get-Date).AddSeconds($resolveEvery)
        $newDir = Resolve-WallpaperDir
        if ($newDir -and ($newDir -ne $dir) -and (Test-Path -LiteralPath (Join-Path $newDir 'dsh.js'))) {
            Write-HwLog ('dir: ' + $dir + ' -> ' + $newDir)
            $dir = $newDir
            $outFile = Join-Path $dir 'hw-data.js'
            $tmpFile = Join-Path $dir 'hw-data.tmp'
        }
    }

    $cpuLoad = 0
    try {
        $perf = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" |
            Select-Object -First 1
        if ($perf) { $cpuLoad = [double]$perf.PercentProcessorTime }
    } catch { }

    $gpuLoad = 0
    if ($hasSmi) {
        try {
            $v = & 'C:\Windows\System32\nvidia-smi.exe' --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null |
                Select-Object -First 1
            if ($v) { $gpuLoad = [double]$v }
        } catch { }
    }

    $up = (Get-Date) - $boot
    $upText = '{0} D {1:D2} H {2:D2} M' -f [int]$up.TotalDays, $up.Hours, $up.Minutes

    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $js = "/* generated by hwmon.ps1 */`nwindow.__HW = { ts: $ts, cpu: $([math]::Round($cpuLoad,1)), gpu: $([math]::Round($gpuLoad,1)), cpuName: '$(ConvertTo-JsString $cpuShort)', gpuName: '$(ConvertTo-JsString $gpuShort)', os: '$(ConvertTo-JsString $osShort)', uptime: '$(ConvertTo-JsString $upText)', cores: '$(ConvertTo-JsString $cores)', mem: '$(ConvertTo-JsString $memText)' };`n"

    if (Write-HwData $js) {
        if ($writeFailN -gt 0) {
            Write-HwLog ('write ok (recovered after ' + $writeFailN + ' failed round(s))')
            $writeFailN = 0
        }
    } else {
        $writeFailN++
        if ($writeFailN -eq 1 -or ((Get-Date) - $lastFailLog).TotalMinutes -ge 5) {
            $lastFailLog = Get-Date
            Write-HwLog ('write failed (n=' + $writeFailN + '): ' + $script:writeErr + ' dir=' + $dir)
        }
    }

    # 心跳：tmp + 原子覆盖（读到空文件会让 ensure-all 判成「刚起来」，与 wxmon.hb 同一套）
    Write-HwHb

    Start-Sleep -Seconds $Interval
}
