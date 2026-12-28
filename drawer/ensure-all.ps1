# ensure-all.ps1 — 兜底巡检（计划任务每 2 分钟跑一次）
#
# 为什么需要它：抽屉/代理/看门狗任一进程都可能被外力杀掉或假死（实测 2026-11-03 19:50
# 代理与看门狗一起消失，抽屉还在，于是点图标退化成"AHK 自己 Run"→ 鹰角启动器报
# Load launcher failed；控制台面板报"本地代理没有响应"）。
# 这个脚本不做任何等待，只补缺失的三件套，日志只记动作。
#
# 判定与 agent-watch.ps1 一致：pid 活着 + 心跳 ≤45s + 代理端口能连上。
# 端口只在 agent-config.ps1 里定义。

$ErrorActionPreference = 'SilentlyContinue'
$cfg = Join-Path $PSScriptRoot 'agent-config.ps1'
$AgentPort = 17433
if (Test-Path $cfg) { . $cfg }

$appDir      = Join-Path $env:LOCALAPPDATA 'DesktopPage'
$logFile     = Join-Path $appDir 'ensure-all.log'
$ahkExe      = Join-Path $appDir 'AutoHotkey64.exe'
$ahkScript   = Join-Path $appDir 'DesktopPage.ahk'
$agentScript = Join-Path $appDir 'dsh-agent.ps1'
$watchScript = Join-Path $appDir 'agent-watch.ps1'
$agentPidF   = Join-Path $appDir 'dsh-agent.pid'
$watchPidF   = Join-Path $appDir 'agent-watch.pid'
$agentHbF    = Join-Path $appDir 'dsh-agent.hb'
$drawerPidF  = Join-Path $appDir 'drawer.pid'

function Log([string]$msg) {
    $line = (Get-Date).ToString('MM-dd HH:mm:ss') + '  ' + $msg
    try {
        if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 256KB)) {
            try { Move-Item -LiteralPath $logFile -Destination ($logFile + '.1') -Force -ErrorAction Stop } catch { }
        }
        [System.IO.File]::AppendAllText($logFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function ReadPid([string]$path) {
    try {
        if (Test-Path $path) {
            $t = ([System.IO.File]::ReadAllText($path)).Trim()
            if ($t -match '^\d+') { return [int](($t -split '\|')[0]) }
        }
    } catch { }
    return 0
}

function ProcAlive([int]$procId) {
    if ($procId -le 0) { return $false }
    return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

function TestPort([int]$p, [int]$ms) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect('127.0.0.1', $p, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($ms) -and $c.Connected) { return $true }
        return $false
    } catch { return $false } finally { try { $c.Close() } catch { } }
}

function Get-ResumeAgeSec {
    # 距上一次「从睡眠 / 休眠恢复」过了多少秒；-1 = 查不到（没有事件日志权限，或这台机器从没睡过）。
    # 为什么要单独有这个：LastBootUpTime 只记开机、不记唤醒 —— 2026-12-07 实测 12-06 21:02 开机、
    # 12-07 13:27:36 从睡眠恢复（Power-Troubleshooter Id=1），此刻「开机多久」已经 59471 秒，而机器
    # 其实刚醒 9 秒；巡检就在这 9 秒里把 wxmon 杀了（心跳 54746 秒 = 它睡了多久）。两个来源取更新的
    # 那个：Power-Troubleshooter Id=1（睡眠唤醒）/ Kernel-Power Id=107（恢复）。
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

# 唤醒宽限的统一判据：某个「心跳 / beat」时间戳是不是写在机器上一次醒来之前。
# 只取可证伪的那一半：年龄比「距上次唤醒」还大 ⇒ 它必然写在醒来之前 ⇒ 不能当作
# 「这个进程现在不动」的证据。采样段（2026-12-07）、看门狗（2026-12-10）已经各自被
# 白杀过一次；本文件里剩下的两处杀进程（1b 滚轮桥 / 守卫段）是同一形状。而 2026-12-08
# 起「DesktopPage Ensure」改成 StartWhenAvailable —— 睡过去的那些轮次会在唤醒那一刻
# 立刻补跑，正好落在「所有 beat 都还是睡前那份」的窗口里，这条路只会更容易撞上。
# 窗口 180 秒：桥与守卫都是 5 秒一档的 beat（180 = 36 档余量）；真卡死最多晚 3 分钟
# 被发现，而白杀一次要赔上滚轮哑几秒 / 反作弊守卫空窗 8 秒 + 一行「hung」的假警报。
$killWakeGraceSec = 180

function Test-PredatesWake([int]$age, [int]$wakeAge, [int]$graceSec) {
    if ($age -lt 0) { return $false }
    if ($wakeAge -lt 0) { return $false }
    if ($wakeAge -ge $graceSec) { return $false }
    return ($age -gt $wakeAge)
}

function StartHidden([string]$exe, [string[]]$argv) {
    # 起一个完全没有控制台的进程（等价于 cmd /c start 的 CreateProcess 效果，但绝不带控制台窗口）。
    # 为什么不用 cmd /c start + -WindowStyle Hidden：这台机器的默认终端是 Windows Terminal，
    # -WindowStyle Hidden 对 WT 宿主无效 —— 每次重启代理/看门狗都会闪出一个空的「管理员:」终端窗，
    # 还会在 conhost 下堆积几十个 OpenConsole.exe。CreateProcess(CREATE_NO_WINDOW) 才是干净的。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    if ($argv -and $argv.Count -gt 0) { $psi.Arguments = ($argv -join ' ') }
    $psi.WorkingDirectory = $appDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        [void][System.Diagnostics.Process]::Start($psi)
        return $true
    } catch {
        Log ('ensure: spawn failed ' + $exe + ' err=' + $_.Exception.Message)
        return $false
    }
}

function StartHiddenCmd([string]$cmdline) {
    # 用 cmd.exe /c 起进程，唯一目的是能把子进程的 stderr 重定向到文件 ——
    # 桥解析级死亡（丢 BOM / 语法错）时进程一条日志都写不出来，stderr 是唯一线索。
    # 必须 ShellExecute：子进程不能继承本脚本的 stdout 管道，否则桥（长期进程）会一直
    # 占着句柄，任何「用管道读 ensure-all 输出」的调用方都会挂到桥退出（2026-11-14 实测）。
    # WindowStyle Hidden 保证不闪控制台（2026-11-03 的教训见 StartHidden 注释）。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $psi.Arguments = $cmdline
    $psi.WorkingDirectory = $appDir
    $psi.UseShellExecute = $true
    $psi.WindowStyle = 'Hidden'
    try {
        [void][System.Diagnostics.Process]::Start($psi)
        return $true
    } catch {
        Log ('ensure: cmd spawn failed err=' + $_.Exception.Message)
        return $false
    }
}

function AgentHealthy {
    if (-not (Test-Path $agentHbF)) { return $false }
    $age = ((Get-Date) - (Get-Item $agentHbF).LastWriteTime).TotalSeconds
    if ($age -gt 45) { return $false }
    return (TestPort $AgentPort 400)
}

# ---- 抽屉存活判定 ----
# 用 FindWindow 找抽屉自己的 Gui（类 AutoHotkeyGUI / 标题 DesktopPage）：
# 窗口隐藏时也能找到，而且诊断脚本（probe 也是 AutoHotkey64）不会被误判成抽屉。
# 教训：2026-11-03 20:05 只按进程名判断，导致"抽屉还活着"被判成"已死"，
# 于是又起了一个实例，旧实例被 #SingleInstance 顶掉，用户看到抽屉自己闪退。
function InitNative {
    if ('EnsNative' -as [type]) { return }
    Add-Type -Namespace Ens -Name Native -MemberDefinition @"
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowW(string cls, string title);
"@
}

function DrawerAlive {
    InitNative
    try {
        if ([Ens.Native]::FindWindowW('AutoHotkeyGUI', 'DesktopPage') -ne [IntPtr]::Zero) { return $true }
    } catch { }
    # 兜底一：drawer.pid 里的进程还活着且确实是 AutoHotkey64
    $dp = ReadPid $drawerPidF
    if (ProcAlive $dp) {
        $nm = ''
        try { $nm = (Get-Process -Id $dp).ProcessName } catch { }
        if ($nm -like 'AutoHotkey*') { return $true }
    }
    # 兜底二（2026-11-24）：抽屉要到启动末段才写 drawer.pid（前面 LoadItems / RestoreIconState
    # 还要走代理，实测 40 秒以上），这段窗口里 pid 文件已被上一实例的 OnExit 删掉、gDrawer
    # 也还没建 —— 旧判据直接判死，于是每 2 分钟拉一个新实例。11-23 21:33:03 就是这样起了
    # 第二份，两份并存 15 小时（announce 每 30 秒互相覆盖，桥在两个 hwnd 之间来回切）。
    # 给「刚起来、还没自报家门」的实例 120 秒宽限，与 agent-watch.ps1 的 45 秒宽限同一个思路。
    $starting = @()
    try {
        $starting = @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue |
            Where-Object { ((Get-Date) - $_.StartTime).TotalSeconds -lt 120 })
    } catch { $starting = @() }
    if ($starting.Count -gt 0) {
        $age = [int]((Get-Date) - $starting[0].StartTime).TotalSeconds
        Log ('ensure: drawer starting (pid=' + $starting[0].Id + ', age=' + $age + 's), left alone')
        return $true
    }
    return $false
}

# 互斥体还在 = 进程还持有它（比 pid 文件可靠：文件可能被清理/被别的程序写坏）
function Test-Mutex([string]$name) {
    try {
        $m = [System.Threading.Mutex]::OpenExisting($name)
        $m.Dispose()
        return $true
    } catch { return $false }
}

# >>> SessionGuard patch A >>>
# 游戏守卫（SessionGuard.exe）运行期间不补抽屉：反作弊在跑，AutoHotkey 必须保持退出。
# 标记由守卫每 5s 刷新；>120s 视为陈旧（守卫已死），走正常补抽屉流程，避免永久锁死。
$guardFlagF = Join-Path $appDir 'game-guard.on'
$guardActive = $false
try {
    if (Test-Path $guardFlagF) {
        $guardAge = ((Get-Date) - (Get-Item $guardFlagF).LastWriteTime).TotalSeconds
        if ($guardAge -lt 120) { $guardActive = $true }
        else {
            # 睡眠唤醒（2026-12-21）：游戏开着睡过去时标记停在睡前；醒来后 ensure-all 若抢在
            # 守卫下一次刷标记（每 5s）之前跑，会把「游戏还在跑」误判成「标记陈旧 = 守卫已死」
            # 而去补抽屉 —— 反作弊直接连坐。标记比「距上次唤醒」还老 ⇒ 必然写在睡前 ⇒
            # 按「仍在守卫」保守处理；180 秒窗口与 $killWakeGraceSec 一致，醒够久仍陈旧就
            # 照旧放手（守卫真死了，标记陈旧后抽屉要能自愈）。
            $guardWakeAge = Get-ResumeAgeSec
            if (Test-PredatesWake ([int]$guardAge) $guardWakeAge $killWakeGraceSec) {
                $guardActive = $true
                Log ('ensure: game guard mark ' + [int]$guardAge + 's predates the wake (' + $guardWakeAge + 's ago) - treated active')
            }
        }
    }
} catch { $guardActive = $false }
if ($guardActive) {
    if (-not (DrawerAlive)) { Log 'ensure: drawer down but game guard active, skipped' }
} elseif (-not (DrawerAlive)) {
    if ((Test-Path $ahkExe) -and (Test-Path $ahkScript)) {
        StartHidden $ahkExe @(('"' + $ahkScript + '"'))
        Log 'ensure: drawer was down, started'
    } else {
        Log 'ensure: drawer down and files missing'
    }
}
# <<< SessionGuard patch A <<<

# 1b) 滚轮桥（wheel-bridge.ps1 → 由 powershell.exe 承载）
# 为什么要有它：本机 AHK 进程的鼠标通道会整条哑掉（WheelDown/WheelUp 热键不触发、
# WM_INPUT 一条都收不到），而同一时刻普通 .NET 进程装 WH_MOUSE_LL 能稳定收到滚轮
# （2026-11-04 23:2x 对照实测）。编译成 exe 的同一份代码反而收不到事件，
# 所以桥由 powershell.exe 承载（23:44–23:50 三组对照）。
#
# 存活判定（2026-11-13 事故后重写）：旧实现找「命令行里含 wheel-bridge.ps1 的 powershell」，
# 探针/自检命令会误匹配；更糟的是桥解析级死亡时压根没有进程可匹配 —— 于是每天每 2 分钟
# 「正确地拉起一个必死的桥」，35 小时没人知道（桥日志零新行）。现在只看桥自己持有的
# 互斥体 Local\DshWheelBridge（probe 不持有它），再用心跳判卡死：
#   互斥体不在            → 拉起，并把 stderr 重定向留痕 + 6 秒内复查是否真起来
#   互斥体在但心跳 >180s  → 卡死，按 pid 文件 T 掉、当场重拉
#                           （心跳停在睡前那份 = 机器在睡，不是桥卡死 → 只记一行放过，见 Test-PredatesWake）
$bridgeScript = Join-Path $appDir 'wheel-bridge.ps1'
$bridgeErr    = Join-Path $appDir 'wheel-bridge-launch.err'
$bridgeBoot   = Join-Path $appDir 'wheel-bridge-boot.log'
$bridgePidF   = Join-Path $appDir 'wheel-bridge.pid'
$bridgeLog    = Join-Path $appDir 'wheel-bridge.log'
if (Test-Path $bridgeScript) {
    $ageBeat = -1
    if (Test-Path $bridgeLog) { $ageBeat = [int]((Get-Date) - (Get-Item $bridgeLog).LastWriteTime).TotalSeconds }
    # 先判互斥体（唯一可信的判活依据）；若互斥体在但 beat 太老 = 卡死，杀掉并当场重启，
    # 不把恢复留给下一轮（下一次 ensure 最多要等 2 分钟，这段时间滚轮是哑的 —— 2026-11-14 实测）。
    $needStart = -not (Test-Mutex 'Local\DshWheelBridge')
    if (-not $needStart -and $ageBeat -gt 180) {
        # 睡眠唤醒：beat 停在睡前那一刻。年龄比「距上次唤醒」还大 ⇒ 它写在醒来之前，
        # 不能当「桥卡死」的证据（原来这里直接 kill，日志还会写「hung」—— 其实机器在睡）。
        $bridgeWake = Get-ResumeAgeSec
        if (Test-PredatesWake $ageBeat $bridgeWake $killWakeGraceSec) {
            Log ('ensure: wheel-bridge beat ' + $ageBeat + 's predates the wake (' + $bridgeWake + 's ago) - left alone')
        } else {
            $bp = ReadPid $bridgePidF
            if ($bp -gt 0 -and (ProcAlive $bp)) {
                & taskkill.exe /PID $bp /T /F 2>&1 | Out-Null
                Log ('ensure: wheel-bridge hung (no beat ' + $ageBeat + 's), killed pid=' + $bp)
            } else {
                Log ('ensure: wheel-bridge hung (no beat ' + $ageBeat + 's) but pid file missing/stale')
            }
            $needStart = $true
        }
    }
    if ($needStart) {
        $bootBefore = 0
        if (Test-Path $bridgeBoot) { $bootBefore = (Get-Item $bridgeBoot).Length }
        try { [IO.File]::WriteAllText($bridgeErr, '') } catch { }
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        # cmd 命令串：无外层引号 + 末尾 >NUL。这是实测唯一能同时做到「stderr 进文件」和
        # 「不挂住调用方」的写法（外层引号形式 cmd 会误解析，stderr 文件根本不生成）。
        if ($psExe -match ' ' -or $bridgeScript -match ' ' -or $bridgeErr -match ' ') {
            Log 'ensure: wheel-bridge launch skipped (path contains space; stderr capture unsupported)'
            $cmd = $null
        } else {
            $cmd = '/c ' + $psExe + ' -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $bridgeScript + '" 2>"' + $bridgeErr + '" >NUL'
        }
        if ($cmd -and (StartHiddenCmd $cmd)) {
            $t0 = [Environment]::TickCount
            $up = $false
            while ((([Environment]::TickCount - $t0) -lt 6000)) {
                Start-Sleep -Milliseconds 300
                if (Test-Mutex 'Local\DshWheelBridge') { $up = $true; break }
            }
            if ($up) {
                Log ('ensure: wheel-bridge was down, started (mutex up, previous beat age ' + $ageBeat + 's)')
            } else {
                $why = ''
                # stderr 的编码取决于子进程启动时的控制台代码页（实测两种都出现过：
                # UTF-8 与 936/GBK）。先按严格 UTF-8 解，解不开再按 936 解，才能保证留痕可读。
                try {
                    if (Test-Path $bridgeErr) {
                        $bytes = [IO.File]::ReadAllBytes($bridgeErr)
                        $strict = New-Object System.Text.UTF8Encoding($false, $true)
                        try { $why = $strict.GetString($bytes) }
                        catch { $why = [Text.Encoding]::GetEncoding(936).GetString($bytes) }
                        $why = $why -replace '\s+', ' '
                    }
                } catch { }
                $why = $why.Trim()
                if ($why.Length -gt 240) { $why = $why.Substring(0, 240) + '…' }
                $bootNow = 0
                if (Test-Path $bridgeBoot) { $bootNow = (Get-Item $bridgeBoot).Length }
                $phase = 'died before its first line (BOM/encoding/parse)'
                if ($bootNow -gt $bootBefore) { $phase = 'died after boot line (Add-Type/mutex/window)' }
                Log ('ensure: wheel-bridge FAILED to start - ' + $phase + '; stderr=' + $why)
            }
        }
    }

} else {
    Log 'ensure: wheel-bridge.ps1 missing'
}

# 2) 看门狗
$watchPid = ReadPid $watchPidF
$watchAlive = (ProcAlive $watchPid) -or (Test-Mutex 'Global\DesktopPage_agentwatch')
if (-not $watchAlive) {
    if (Test-Path $watchScript) {
        StartHidden 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $watchScript + '"'))
        Log ('ensure: watch was down (pid=' + $watchPid + '), started')
    } else {
        Log 'ensure: agent-watch.ps1 missing'
    }
}

# 3) 代理 —— 只补缺失，不杀不健康（2026-11-15 分工收敛）
# 唯一有权「杀 + 重启」代理的是 agent-watch.ps1（5 秒一轮，看得住心跳与端口）；
# 本脚本是 2 分钟兜底：进程根本不在才补起一个，「在但不健康」只记一行、交给看门狗。
# 不再 taskkill —— 两边都能杀时，11-14 21:39~22:06 就是两者交替动手把重启打成风暴
# （watch: restart FAILED 与 ensure: agent restart FAILED 混着出现），机器越忙越刹不住。
$agentPid = ReadPid $agentPidF
if (-not (ProcAlive $agentPid)) {
    if (Test-Path $agentScript) {
        StartHidden 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $agentScript + '"'))
        $t0 = [Environment]::TickCount
        $ok = $false
        while ((([Environment]::TickCount - $t0) -lt 20000)) {
            Start-Sleep -Milliseconds 500
            if (AgentHealthy) { $ok = $true; break }
        }
        $v = 'FAILED'
        if ($ok) { $v = 'ok' }
        Log ('ensure: agent missing (pid=' + $agentPid + '), started ' + $v + ' pid=' + (ReadPid $agentPidF))
    } else {
        Log 'ensure: dsh-agent.ps1 missing'
    }
} elseif (-not (AgentHealthy)) {
    Log ('ensure: agent alive but unhealthy (pid=' + $agentPid + '), left to watch')
}
# 3b) 采样进程（wxmon 300s 一轮 / hwmon 2s 一轮）—— 2026-11-24 新增，2026-11-26 扩到 hwmon
# 为什么：本脚本管抽屉、代理、看门狗、桥、守卫，唯独采样脚本没人管。它们死了面板就冻在
# 最后一帧；更糟的是「进程还在、循环卡住」用 pid 完全看不出来 —— 2026-11-24 实测 wxmon 活了
# 12 小时、wx-data.js 一个字节没写（卡在一个没有超时的调用里，-TimeoutSec 管不到 DNS）。
# 判据（逐条按各自周期）：pid 不在 → 拉起；pid 在但心跳超过阈值 → 杀掉重拉。
# 阈值必须跟着周期走：wxmon 300s×3 = 900s；hwmon 2s 一轮，用 180s（90 轮）而不是 6s ——
# 满载时单轮偶尔慢几秒是常态，判太紧会把正常采样当卡死反复重拉。
# 与桥的处理同构（定点杀 + 当场拉），不把恢复留给下一轮。没有心跳文件时不判杀（首次安装）。
$samplers = @(
    @{ name = 'wxmon'; script = (Join-Path $appDir 'wxmon.ps1'); pidF = (Join-Path $appDir 'wxmon.pid'); hbF = (Join-Path $appDir 'wxmon.hb'); maxAge = 900 },
    @{ name = 'hwmon'; script = (Join-Path $appDir 'hwmon.ps1'); pidF = (Join-Path $appDir 'hwmon.pid'); hbF = (Join-Path $appDir 'hwmon.hb'); maxAge = 180 }
)
# 唤醒年龄只在「有采样进程看起来卡死」时才去查（Get-WinEvent 要几百毫秒，不能每轮都查）。
$spWakeAge = -1
$spWakeAgeDone = $false
foreach ($sp in $samplers) {
    if (-not (Test-Path $sp.script)) { continue }
    $spPid = ReadPid $sp.pidF
    $spAge = -1
    $spMtime = $null
    if (Test-Path $sp.hbF) {
        $spHbItem = Get-Item $sp.hbF
        $spAge = [int]((Get-Date) - $spHbItem.LastWriteTime).TotalSeconds
        $spMtime = $spHbItem.LastWriteTimeUtc
    }
    $spArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $sp.script + '"'))
    if (-not (ProcAlive $spPid)) {
        StartHidden 'powershell.exe' $spArgs
        Log ('ensure: ' + $sp.name + ' missing (pid=' + $spPid + '), started')
    } elseif ($spAge -gt $sp.maxAge) {
        # 心跳比进程本身还老 = 那份心跳是上一次开机 / 上一个实例留下的，不能算「这个进程不动」。
        # 2026-12-05 12:21 实测：机器 12:20:09 开机，start-all 12:21:03 拉起 hwmon（pid 9296），
        # 巡检 12:21:07 读到的是上一次开机留下的 hwmon.hb（age 42850s），复核 2.1 秒没等到刷新
        # 就把这个刚起 4 秒的正常进程杀了重拉 —— hwmon.log 里 08 秒内连着两条 start。
        # 判据只用「可证伪」的那一半：心跳比进程活得还久，就必然不是它写的。300 秒口径与
        # verify.ps1 的「刚起 300 秒内只记 info」一致；进程本身够老时照旧复核 + 杀。
        # 第二档（2026-12-07）：睡眠唤醒。机器睡多久，心跳就停多久 —— 唤醒后 5 秒内采样进程就会进下一轮，
        # 但那一轮要先把定位 / 天气跑完（本机实测系统定位 + 两家反查 + IP 全失手 40 秒以上），这段窗口里
        # 巡检读到的还是「睡前那份」心跳。判据同样只用可证伪的那一半：心跳的年龄比「距上次唤醒」还大
        # ⇒ 它必然写在机器醒来之前 ⇒ 不能当作「这个进程现在不动」的证据。600 秒窗口：唤醒后 5 秒就进
        # 下一轮，600 秒是它的百倍余量；真卡死最多晚 10 分钟被发现（ensure 每 2 分钟一轮，共 5 轮），
        # 而白杀一次的代价是面板空窗 + 白跑一遍定位（2026-12-07 13:27:45 实测就是这么白杀的）。
        if (-not $spWakeAgeDone) { $spWakeAge = Get-ResumeAgeSec; $spWakeAgeDone = $true }
        $spWoke = ($spWakeAge -ge 0 -and $spWakeAge -lt 600 -and $spAge -gt $spWakeAge)
        if ($spWoke) {
            Log ('ensure: ' + $sp.name + ' heartbeat ' + $spAge + 's predates the wake (' + $spWakeAge + 's ago) - left alone')
            continue
        }
        $spPidAge = -1
        try {
            $spProc = Get-Process -Id $spPid -ErrorAction Stop
            if ($spProc) { $spPidAge = [int]((Get-Date) - $spProc.StartTime).TotalSeconds }
        } catch { $spPidAge = -1 }
        $spFromPrev = ($spPidAge -ge 0 -and $spPidAge -lt 300 -and $spAge -gt $spPidAge)
        if ($spFromPrev) {
            Log ('ensure: ' + $sp.name + ' just started (pid=' + $spPid + ' age=' + $spPidAge + 's), heartbeat ' + $spAge + 's predates it - left alone')
        } else {
            # 心跳老了先复核再杀：机器刚从睡眠恢复时心跳本来就是旧的（写不出来），而 wxmon 一轮
            # 300s —— 只看一次 mtime 会在唤醒后的窗口里误杀一个正在跑的采样进程（2026-11-25 的
            # 「睡眠冻结计时」就是这么来的）。2 秒内 mtime 前进了 = 它还在转，记一行就放走。
            # 判据必须是「文件 mtime 真的前进了」（直接比 LastWriteTimeUtc），不能比两次各自算出来
            # 的年龄：2026-12-19 唤醒后 w32time 把系统时钟往回拨了 5.2 秒（Kernel-General 1 记
            # -5222 ms），文件一个字节都没动，$recheck -lt $spAge 照样成立 —— 真卡死的采样进程被
            # 当成 refreshed 放走（RES-020 沙箱形态二当场报红）。
            $recheck = -1
            $refreshed = $false
            for ($i = 0; $i -lt 3; $i++) {
                Start-Sleep -Milliseconds 700
                if (-not (Test-Path $sp.hbF)) { break }
                $hbNow = Get-Item $sp.hbF
                $recheck = [int]((Get-Date) - $hbNow.LastWriteTime).TotalSeconds
                if ($spMtime -and $hbNow.LastWriteTimeUtc -gt $spMtime) { $refreshed = $true; break }
            }
            if ($refreshed) {
                Log ('ensure: ' + $sp.name + ' heartbeat refreshed (' + $spAge + 's -> ' + $recheck + 's), left alone')
            } else {
                & taskkill.exe /PID $spPid /T /F 2>&1 | Out-Null
                Start-Sleep -Milliseconds 300
                StartHidden 'powershell.exe' $spArgs
                Log ('ensure: ' + $sp.name + ' hung (no heartbeat ' + $spAge + 's), killed pid=' + $spPid + ', restarted')
            }
        }
    }
}

# 4) 启动队列：抽屉点图标时代理不在 → 它写 launch-queue.txt 而不是让 AHK 自己 Run
#    （AHK 祖先会让鹰角启动器报 Load launcher failed）。看门狗通常 1 秒内就处理了；
#    这里处理"看门狗也死了"的情形，阈值放宽到 3 分钟，超过就丢弃并记日志。
$queueFile = Join-Path $appDir 'launch-queue.txt'
if (Test-Path $queueFile) {
    $qlines = @()
    try { $qlines = [System.IO.File]::ReadAllLines($queueFile) } catch { }
    # 同 agent-watch.ps1：删掉才算消费。本脚本没有设 $ErrorActionPreference（默认 Continue），
    # 所以 Remove-Item -ErrorAction SilentlyContinue 失败时既抛不出去也不记日志 ——
    # 队列文件留着，下一轮（2 分钟后）把同一批路径再启动一遍。
    $consumed = $false
    try { [System.IO.File]::Delete($queueFile) } catch { }
    if (-not (Test-Path $queueFile)) {
        $consumed = $true
    } else {
        try { [System.IO.File]::WriteAllText($queueFile, '') } catch { }
        $left = Get-Item $queueFile -ErrorAction SilentlyContinue
        if (-not $left -or $left.Length -le 0) { $consumed = $true }
    }
    if (-not $consumed) { Log 'ensure: launch queue busy (delete failed), skipped this round' }
    foreach ($ln in $(if ($consumed) { $qlines } else { @() })) {
        $v = $ln.Trim()
        if ($v -eq '') { continue }
        $ts = 0; $p = $v
        if ($v.Contains('|')) { $parts = $v.Split('|', 2); [void][int]::TryParse($parts[0], [ref]$ts); $p = $parts[1] }
        $age = -1
        if ($ts -gt 0) { $age = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $ts) }
        if (($ts -gt 0) -and ($age -gt 600)) { Log ('ensure: dropped stale launch queue (' + $age + 's): ' + $p); continue }
        # 交给 explorer 启动：CreateProcess 立刻返回，不会把这个看门狗进程也拖住几秒
        try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $p + '"') | Out-Null; Log ('ensure: queued launch ' + $p) }
        catch { Log ('ensure: queued launch FAILED ' + $p + ' err=' + $_.Exception.Message) }
    }
}


# 4b) 快捷启动栏的「添加」宿主（dock-add-host.ps1）—— 2026-11-27 新增
# 为什么：它由 start-all.vbs 在登录链末段拉起，此后没有任何人看护（2026-11-26 挂账）。
# 挂掉的表现非常安静：抽屉顶栏点「＋」→ 代理只写 dock-add.trigger → 没有人消费 →
# 用户看到的就是「点了没反应」，而且那条 trigger 会一直留着，下次登录宿主一启动就
# 自己弹出「选择程序」框（看着像见鬼）。它挂了也不影响别的功能，所以优先级低。
# 判活只看它自己持有的互斥体 Global\DesktopPage_dockpick（与桥、看门狗同一套姿势，
# 不按命令行扫进程 —— 探针命令会误匹配）。重复拉起无害：拿不到互斥体时它 WaitOne(0)
# 直接 exit 0，所以这里宁可多拉一次。
$dockHostScript = Join-Path $appDir 'dock-add-host.ps1'
if (Test-Path $dockHostScript) {
    if (-not (Test-Mutex 'Global\DesktopPage_dockpick')) {
        StartHidden 'powershell.exe' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $dockHostScript + '"'))
        Log 'ensure: dock-add-host missing (mutex down), started'
    }
}
# >>> SessionGuard patch B >>>
# 游戏守卫自愈：进程不在、或心跳超过 60s（真卡死），就杀掉重拉；心跳停在睡前那份
# （睡眠唤醒）不算卡死，只记一行放过 —— 唤醒后它几百毫秒内就会自己刷回来。
# 守卫自己有单实例互斥体（Local\SessionGuard.SingleInstance），重复启动只留一个，所以这里
# 宁可多拉一次也不放过假死。心跳由守卫每 5s 写一次；进程名固定 SessionGuard。
$guardExe = Join-Path $env:LOCALAPPDATA 'SessionGuard\SessionGuard.exe'
if (Test-Path -LiteralPath $guardExe) {
    $guardDir = Split-Path -Parent $guardExe
    $guardBeatF = Join-Path $guardDir 'guard-heartbeat.txt'
    $guardAge = -1
    try {
        if (Test-Path -LiteralPath $guardBeatF) {
            $guardAge = [int]((Get-Date) - (Get-Item -LiteralPath $guardBeatF).LastWriteTime).TotalSeconds
        }
    } catch { $guardAge = -1 }
    $guardProcs = @(Get-Process -Name 'SessionGuard' -ErrorAction SilentlyContinue)
    $restart = $false
    $why = ''
    if ($guardProcs.Count -eq 0) { $restart = $true; $why = 'process missing' }
    elseif ($guardAge -gt 60) {
        # 守卫每 5 秒刷一次心跳，机器睡多久它就停多久 —— 唤醒后几百毫秒内就会刷回来。
        # 年龄比「距上次唤醒」还大 ⇒ 必然写在醒来之前 ⇒ 不是「守卫卡死」（与滚轮桥同一判据）。
        $guardWake = Get-ResumeAgeSec
        if (Test-PredatesWake $guardAge $guardWake $killWakeGraceSec) {
            Log ('ensure: SessionGuard heartbeat ' + $guardAge + 's predates the wake (' + $guardWake + 's ago) - left alone')
        } else {
            foreach ($gp in $guardProcs) {
                try {
                    if ($gp.Path -ieq $guardExe) { Stop-Process -Id $gp.Id -Force -ErrorAction SilentlyContinue }
                } catch { }
            }
            Start-Sleep -Milliseconds 400
            $restart = $true
            $why = 'heartbeat stale ' + $guardAge + 's'
        }
    }
    if ($restart) {
        # 2026-12-20：拉起后的复核改成比心跳文件 mtime 前进，不再用「now - mtime < 10」的单次年龄阈值 ——
        # 时钟一次跳动（>10 秒，例如醒后 w32time 校正）会把真的写了心跳的新守卫记成 start FAILED。
        $gMtime0 = [DateTime]::MinValue
        try {
            if (Test-Path -LiteralPath $guardBeatF) { $gMtime0 = (Get-Item -LiteralPath $guardBeatF).LastWriteTimeUtc }
        } catch { }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $guardExe
        $psi.WorkingDirectory = $guardDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $up = $false
        try {
            [void][System.Diagnostics.Process]::Start($psi)
            $t0 = [Environment]::TickCount
            while ((([Environment]::TickCount - $t0) -lt 8000)) {
                Start-Sleep -Milliseconds 300
                if (Test-Path -LiteralPath $guardBeatF) {
                    try {
                        if ((Get-Item -LiteralPath $guardBeatF).LastWriteTimeUtc -gt $gMtime0) { $up = $true; break }
                    } catch { }
                }
            }
        } catch { }
        if ($up) { Log ('ensure: SessionGuard restarted (' + $why + '), heartbeat ok') }
        else { Log ('ensure: SessionGuard start FAILED (' + $why + '), no fresh heartbeat in 8s') }
    }
}
# <<< SessionGuard patch B <<<
