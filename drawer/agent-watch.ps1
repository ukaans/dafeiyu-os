# agent-watch.ps1 — DSH 本地代理（dsh-agent.ps1）的看门狗。
#
# 为什么需要它：代理是单线程 HttpListener 循环，偶发"进程在、端口在、就是不回包"的假死；
# 从抽屉（AutoHotkey）里拉起代理不行——实测 AHK 当祖先时子进程 New-Object System.Net.HttpListener
# 会抛"此平台上不支持操作"，代理根本起不来；而 medium 权限的抽屉跑 schtasks /run 又是"拒绝访问"。
# 所以由一个独立的、由 start-all.vbs 拉起（没有 AHK 祖先）的脚本负责杀+重启。
#
# 判定：三件事同时成立才算健康 —— pid 活着、心跳文件新鲜（≤45s）、17433 端口能连上。
param(
    # 5 秒一轮：代理假死到重启的窗口越短，抽屉点图标越不容易撞上"等待队列"
    [int]$IntervalSec = 5,
    [int]$MaxHbAgeSec = 45,
    [int]$Port = 0
)

$ErrorActionPreference = 'SilentlyContinue'

# 端口只在 agent-config.ps1 里定义；显式传 -Port 时以参数为准。
if ($Port -le 0) {
    $cfg = Join-Path $PSScriptRoot 'agent-config.ps1'
    if (Test-Path $cfg) { . $cfg; if ($AgentPort) { $Port = [int]$AgentPort } }
}
if ($Port -le 0) { $Port = 17433 }

$appDir = Join-Path $env:LOCALAPPDATA 'DesktopPage'
$logFile = Join-Path $appDir 'agent-watch.log'
$pidFile = Join-Path $appDir 'agent-watch.pid'
$agentPidFile = Join-Path $appDir 'dsh-agent.pid'
$agentHbFile = Join-Path $appDir 'dsh-agent.hb'
$agentScript = Join-Path $appDir 'dsh-agent.ps1'

function Watch-Log([string]$msg) {
    $line = (Get-Date).ToString('MM-dd HH:mm:ss') + '  ' + $msg
    try {
        if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 256KB)) {
            try { Move-Item -LiteralPath $logFile -Destination ($logFile + '.1') -Force -ErrorAction Stop } catch { }
        }
        [System.IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# 单实例：重复启动（start-all.vbs 每次可能都拉一次）直接退出
$mtx = New-Object System.Threading.Mutex($false, 'Global\DesktopPage_agentwatch')
if (-not $mtx.WaitOne(0)) { exit 0 }
try { [System.IO.File]::WriteAllText($pidFile, [string]$PID) } catch { }
Watch-Log ("watch: start pid=" + $PID + " interval=" + $IntervalSec + "s")

function Get-AgentPid {
    try {
        if (Test-Path $agentPidFile) {
            $t = ([System.IO.File]::ReadAllText($agentPidFile)).Trim()
            if ($t -match '^\d+$') { return [int]$t }
        }
    } catch { }
    return 0
}

function Test-HbFresh {
    try {
        if (-not (Test-Path $agentHbFile)) { return $false }
        $age = ((Get-Date) - (Get-Item $agentHbFile).LastWriteTime).TotalSeconds
        return ($age -le $MaxHbAgeSec)
    } catch { return $false }
}

function Test-PortOpen([int]$p, [int]$ms) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect('127.0.0.1', $p, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($ms) -and $c.Connected) { return $true }
        return $false
    } catch { return $false } finally { try { $c.Close() } catch { } }
}

function Get-AwakeAgeSec {
    # 距上一次「从睡眠 / 休眠恢复」过了多少秒；-1 = 查不到（无事件日志权限 / 这台机器从没睡过）。
    # 与 ensure-all.ps1 的 Get-ResumeAgeSec 同一条判据、同一组来源（Power-Troubleshooter Id=1 /
    # Kernel-Power Id=107 取较新者）：LastBootUpTime 只记开机、不记唤醒 —— 2026-12-10 实测
    # 12-06 21:02 开机、12-10 21:37:23 从睡眠恢复（一觉 22.3 小时），此时「开机多久」已经是 4 天。
    # 只在「看起来不健康」时才调用：Get-WinEvent 要走几百毫秒，不能每轮都查。
    $now = Get-Date
    $t = $null
    try {
        $e1 = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 } -MaxEvents 3 -ErrorAction Stop | Sort-Object TimeCreated -Descending)
        if ($e1.Count -gt 0 -and $e1[0].TimeCreated) { $t = $e1[0].TimeCreated }
    } catch { }
    try {
        $e2 = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 107 } -MaxEvents 3 -ErrorAction Stop | Sort-Object TimeCreated -Descending)
        if ($e2.Count -gt 0 -and $e2[0].TimeCreated) { if (-not $t -or $e2[0].TimeCreated -gt $t) { $t = $e2[0].TimeCreated } }
    } catch { }
    if (-not $t) { return -1 }
    $sec = [int]($now - $t).TotalSeconds
    if ($sec -lt 0) { return 0 }
    return $sec
}

# 刚拉起的代理给多久宽限（秒）。机器满载时冷启动要十几秒（2026-11-14 21:36 实测单请求
# /state.js 15s、/rect.gif 15.5s），原来的「fails≥2 就杀」会把 9 秒前刚起来、还没绑端口的
# 进程杀掉 —— 重启被自己打断，日志里就是一连串 restart FAILED。
$graceAfterStartSec = 45
$script:lastStartPid = 0
$script:lastStartTick = 0

# 睡眠唤醒后的宽限（秒）。看门狗是整条自愈链里最后一个「唤醒后还会白杀组件」的地方：
# ensure-all 的采样段在 2026-12-07 加了唤醒档、verify.ps1 同一时刻改成看「清醒时长」，
# 而真正会 taskkill 代理的只有这里 —— 它 5 秒一轮、连输两次就杀，唤醒后第一轮检查常常
# 早于代理进程被调度（就算代理心跳 250ms 一刷，也得先拿到 CPU 才写得进去）。
$script:wakeGraceSec = 60
# 一轮「Start-Sleep 1 秒」实际跨了多久 = 机器睡了多久。计数器不能带过这条时间线（见循环里那段）。
$script:sleepGapSec = 120

function Start-Agent {
    # 用 CreateProcess(CREATE_NO_WINDOW) 拉起：PowerShell 立刻返回，也不会有控制台窗口。
    # 原来走 cmd.exe /c start + -WindowStyle Hidden：这台机器默认终端是 Windows Terminal，
    # Hidden 对 WT 宿主无效，每次重启代理都会闪出一个空的「管理员:」终端窗并堆 OpenConsole。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $agentScript + '"'), '-Port', "$Port") -join ' ')
    $psi.WorkingDirectory = $appDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        if ($p) { $script:lastStartPid = [int]$p.Id; $script:lastStartTick = [Environment]::TickCount }
    }
    catch { Watch-Log ('watch: start agent FAILED err=' + $_.Exception.Message) }
}

$queueFile = Join-Path $appDir 'launch-queue.txt'
# 5 分钟内排队的点击仍然有意义（抽屉在代理假死期间排的队）；超过就丢，避免"日志里点过、十分钟后才莫名启动"
$queueMaxAgeSec = 300

function Invoke-LaunchQueue {
    if (-not (Test-Path $queueFile)) { return }
    $qlines = @()
    try { $qlines = [System.IO.File]::ReadAllLines($queueFile) } catch { }
    # 「吃掉」队列必须能证明。原来用 Remove-Item -Force -ErrorAction SilentlyContinue，
    # 而本脚本 $ErrorActionPreference='SilentlyContinue' —— 删失败（AHK 正开着句柄追加 /
    # 安全策略拦截）连日志都没有，文件还在，下一秒就把同一批路径再启动一遍。
    # 顺序：删 → 确认已消失 → 退化成截空 → 两者都不成就这一轮不启动（宁可晚一秒，不可重复启动）。
    $consumed = $false
    try { [System.IO.File]::Delete($queueFile) } catch { }
    if (-not (Test-Path $queueFile)) {
        $consumed = $true
    } else {
        try { [System.IO.File]::WriteAllText($queueFile, '') } catch { }
        $left = Get-Item $queueFile -ErrorAction SilentlyContinue
        if (-not $left -or $left.Length -le 0) { $consumed = $true }
    }
    if (-not $consumed) {
        Watch-Log 'watch: launch queue busy (delete failed), retry next tick'
        return
    }
    foreach ($ln in $qlines) {
        $v = $ln.Trim()
        if ($v -eq '') { continue }
        $ts = 0; $p = $v
        if ($v.Contains('|')) {
            $parts = $v.Split('|', 2)
            [void][int]::TryParse($parts[0], [ref]$ts)
            $p = $parts[1]
        }
        $age = -1
        if ($ts -gt 0) { $age = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $ts) }
        if (($ts -gt 0) -and ($age -gt $queueMaxAgeSec)) { Watch-Log ('watch: dropped stale launch queue (' + $age + 's): ' + $p); continue }
        try {
            # 交给 explorer 启动：CreateProcess 立刻返回，不会把看门狗自己阻塞几秒
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $p + '"') | Out-Null
            Watch-Log ('watch: queued launch ' + $p)
        } catch {
            Watch-Log ('watch: queued launch FAILED ' + $p + ' err=' + $_.Exception.Message)
        }
    }
}

$fails = 0
$tick = 0
$lastTickWall = Get-Date
while ($true) {
    Start-Sleep -Seconds 1
    # 「睡 1 秒」实际跨了几小时 = 机器睡过去了。这一轮的左端点是上一轮末尾，跨过睡眠时那个
    # 点落在睡前 —— 计数器（$fails）不能带过这条时间线：睡前若刚好读到一次不健康（fails=1），
    # 醒来第一轮就是 fails=2，当场 taskkill，而那只代理只是心跳被冻在睡前。与 wxmon 2026-12-09
    # 修掉的「只看得见等待期、看不见开工期」是同一个盲区，只是这次盲区在「计数器」上。
    # 正常一轮是 1 秒，120 秒足够宽。
    $nowWall = Get-Date
    $gapSec = [int]($nowWall - $lastTickWall).TotalSeconds
    $prevWall = $lastTickWall
    $lastTickWall = $nowWall
    if ($gapSec -gt $script:sleepGapSec) {
        $fails = 0
        $script:lastStartPid = 0
        $script:lastStartTick = 0
        Watch-Log ('watch: slept ' + $gapSec + 's since ' + $prevWall.ToString('MM-dd HH:mm:ss') + ', counters reset')
    }
    $tick++
    Invoke-LaunchQueue
    if (($tick % $IntervalSec) -ne 0) { continue }
    if (($tick % 300) -eq 0) { Watch-Log ('watch: alive pid=' + $PID + ' fails=' + $fails) }
    $pid2 = Get-AgentPid
    $alive = $false
    if ($pid2 -gt 0) { $alive = [bool](Get-Process -Id $pid2 -ErrorAction SilentlyContinue) }
    $hb = Test-HbFresh
    $portOk = Test-PortOpen $Port 400

    # 唤醒宽限：心跳必然停在睡前那一刻 —— 那不是「代理卡了」，是时间线断了。只有同时满足
    # ①刚醒不到 60 秒 ②心跳文件的时间戳真的早于醒来那一刻（⇒ 它必然写在睡前）才放过；
    # 醒来之后才写的心跳还判过期，那就是真卡了，照旧往下判死。没有心跳文件时不给宽限（无证据）。
    if ($alive -and (-not $hb)) {
        $awakeAge = Get-AwakeAgeSec
        if (($awakeAge -ge 0) -and ($awakeAge -lt $script:wakeGraceSec)) {
            $hbAge = -1
            try { if (Test-Path $agentHbFile) { $hbAge = [int]((Get-Date) - (Get-Item $agentHbFile).LastWriteTime).TotalSeconds } } catch { }
            if (($hbAge -ge 0) -and ($hbAge -gt $awakeAge)) {
                Watch-Log ('watch: hb ' + $hbAge + 's predates the wake (awake ' + $awakeAge + 's) - left alone')
                $fails = 0
                continue
            }
        }
    }

    if ($alive -and $hb -and $portOk) {
        if ($fails -ge 2) { Watch-Log 'watch: agent healthy again' }
        $fails = 0
        $script:lastStartPid = 0
        $script:lastStartTick = 0
        continue
    }

    # 宽限：这一轮不健康，但如果进程就是我 45 秒内刚拉起来的、且还活着，那它多半只是还没绑端口。
    # 先别杀 —— 杀了就是「重启被自己打断」，下一轮再从零开始，机器越忙越起不来。
    $graceMs = -1
    if (($pid2 -gt 0) -and ($pid2 -eq $script:lastStartPid) -and ($script:lastStartTick -gt 0)) {
        $graceMs = [Environment]::TickCount - $script:lastStartTick
    }
    if ($alive -and ($graceMs -ge 0) -and ($graceMs -lt ($graceAfterStartSec * 1000))) {
        Watch-Log ('watch: grace pid=' + $pid2 + ' age=' + [int]($graceMs / 1000) + 's hb=' + $hb + ' port=' + $portOk + ' (刚拉起，这一轮不判死)')
        $fails = 1
        continue
    }

    $fails++
    Watch-Log ('watch: agent unhealthy #' + $fails + ' pid=' + $pid2 + ' alive=' + $alive + ' hb=' + $hb + ' port=' + $portOk)
    if ($fails -lt 2) { continue }

    if ($pid2 -gt 0) {
        & taskkill.exe /PID $pid2 /T /F 2>&1 | Out-Null
        $t0 = [Environment]::TickCount
        while ((([Environment]::TickCount - $t0) -lt 5000) -and (Get-Process -Id $pid2 -ErrorAction SilentlyContinue)) {
            Start-Sleep -Milliseconds 200
        }
        $stillAlive = [bool](Get-Process -Id $pid2 -ErrorAction SilentlyContinue)
        Watch-Log ('watch: kill pid=' + $pid2 + ' ok=' + (-not $stillAlive))
        if ($stillAlive) { Watch-Log 'watch: kill FAILED, giving up this round'; $fails = 1; continue }
    }

    if (-not (Test-Path $agentScript)) { Watch-Log ('watch: agent script missing: ' + $agentScript); continue }
    Start-Agent
    $t0 = [Environment]::TickCount
    $ok = $false
    # 45 秒（原来 25 秒）：满载时代理冷启动十几秒，判太短会把「正在起来」当成「起不来」。
    while ((([Environment]::TickCount - $t0) -lt 45000)) {
        Start-Sleep -Milliseconds 500
        if ((Test-HbFresh) -and (Test-PortOpen $Port 300)) { $ok = $true; break }
    }
    $verdict = 'FAILED'
    if ($ok) { $verdict = 'ok' }
    # 结论行要能自己解释原因：pid 有没有换、心跳新不新、端口通不通、等了多久。
    Watch-Log ('watch: restart ' + $verdict + ' pid=' + (Get-AgentPid) + ' hb=' + (Test-HbFresh) +
        ' port=' + (Test-PortOpen $Port 300) + ' waited=' + [int](([Environment]::TickCount - $t0) / 1000) + 's')
    $fails = 0
}