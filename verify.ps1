<#
  大肥鱼桌面系统 自检脚本
  用法：powershell -ExecutionPolicy Bypass -File .\verify.ps1 [-InstallDir <安装目录>]
  检查：文件齐全 → 抽屉/代理/看门狗进程 → 代理心跳与端口 → HTTP 接口 → 日志健康
  退出码 = 失败项数量（0 表示全通过）
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'DesktopPage')
)
# Invoke-WebRequest 默认会画进度条，把 [ OK ] / [FAIL] 一行行冲掉 —— 每次自检都
# 读成一团乱麻（"正在读取 Web 响应" 混在结论里）。自检的输出是给人看的，关掉。
$ProgressPreference = 'SilentlyContinue'
# 端口从唯一配置源读（drawer\agent-config.ps1），不再在本脚本里写死一份。
$AgentPort = 0
try {
    $cfg = Join-Path $PSScriptRoot 'drawer\agent-config.ps1'
    if (Test-Path $cfg) {
        $cfgText = [System.IO.File]::ReadAllText($cfg, [System.Text.Encoding]::UTF8)
        if ($cfgText -match '(?m)^\s*\$AgentPort\s*=\s*(\d+)') { $AgentPort = [int]$matches[1] }
    }
    if ($AgentPort -le 0) {
        $liveP = Join-Path $InstallDir 'agent-port.txt'
        if (Test-Path $liveP) { [void][int]::TryParse(([System.IO.File]::ReadAllText($liveP)).Trim(), [ref]$AgentPort) }
    }
} catch { }
if ($AgentPort -le 0) { $AgentPort = 17433 }
$fail = 0
function Ok([string]$m)   { Write-Host ("[ OK ] " + $m) -ForegroundColor Green }
function Bad([string]$m)  { Write-Host ("[FAIL] " + $m) -ForegroundColor Red; $script:fail++ }
function Info([string]$m) { Write-Host ("[info] " + $m) }

function Test-Tcp([int]$port, [int]$ms = 400) {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $ar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($ms)) { $c.Close(); return $false }
        $c.EndConnect($ar); $c.Close(); return $true
    } catch { return $false }
}

function Read-Pid([string]$file) {
    if (-not (Test-Path $file)) { return 0 }
    try { $raw = ([System.IO.File]::ReadAllText($file)).Trim() } catch { return 0 }
    $p = 0; [void][int]::TryParse($raw.Split('|')[0], [ref]$p); return $p
}

Write-Host "== 文件"
foreach ($f in @('AutoHotkey64.exe','DesktopPage.ahk','dsh-agent.ps1','agent-watch.ps1','agent-config.ps1','ensure-all.ps1','ensure-all.vbs','start-all.vbs','hwmon.ps1','wxmon.ps1','wheel-bridge.ps1','dock-add-host.ps1','items.tsv','layout.dat')) {
    if (Test-Path (Join-Path $InstallDir $f)) { Ok "$f 存在" } else { Bad "$f 缺失（$InstallDir）" }
}

Write-Host "== 计划任务"
# 只检查"存在且已启用"，不检查上次结果；任务缺失只提示，不算失败（有人可能故意 -SkipTask）
foreach ($tn in @('DesktopPage Autostart','DesktopPage Ensure')) {
    $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
    if ($t) {
        if ($t.State -eq 'Disabled') { Info "$tn 已禁用（不会自启）" } else { Ok "$tn 已注册（$($t.State)）" }
    } else { Info "$tn 不存在（不会开机自启 / 没有兜底巡检）" }
}
# 兜底巡检是整条自愈链唯一的定时驱动（抽屉 / 代理 / 看门狗 / 两个采样 / 滚轮桥 / dock 宿主 / 守卫
# 全靠它补），而 ensure-all 只在「动手」时才写一行日志 —— 它自己停了，屏幕上什么都不会变。
# 所以这里把「上次真的跑了吗」「拔掉电源会不会停」直接摆出来（2026-12-08）。判红交给 RUN-017；
# 本段只提示，与上面「任务缺失不算失败」保持一致（有人可能故意禁用）。
$ensureTask = Get-ScheduledTask -TaskName 'DesktopPage Ensure' -ErrorAction SilentlyContinue
if ($ensureTask) {
    $lastTxt = '上次运行：读不到'
    try {
        $etInfo = $ensureTask | Get-ScheduledTaskInfo
        if ($etInfo.LastRunTime -and $etInfo.LastRunTime.Year -gt 2000) {
            $etAgeMin = [int](((Get-Date) - $etInfo.LastRunTime).TotalMinutes)
            $nextTxt = ''
            if ($etInfo.NextRunTime -and $etInfo.NextRunTime.Year -gt 2000) { $nextTxt = ('，下一次 ' + $etInfo.NextRunTime.ToString('HH:mm')) }
            $lastTxt = ('上次运行：' + $etInfo.LastRunTime.ToString('MM-dd HH:mm') + '（' + $etAgeMin + ' 分钟前），结果 ' + $etInfo.LastTaskResult + $nextTxt)
        } else {
            $lastTxt = '上次运行：从没跑过'
        }
    } catch { }
    $sched = @()
    if ($ensureTask.Settings.DisallowStartIfOnBatteries) { $sched += '电池供电时不启动（自愈链会整链停摆）' }
    if (-not $ensureTask.Settings.StartWhenAvailable) { $sched += '错过的轮次不补跑' }
    $schedTxt = '电池也启动 / 错过补跑'
    if ($sched.Count -gt 0) { $schedTxt = ($sched -join '；') }
    Info ('DesktopPage Ensure ' + $lastTxt + '；调度：' + $schedTxt)
}

Write-Host "== 进程"
$ahk = Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue
if ($ahk) { Ok ("抽屉进程 AutoHotkey64 运行中 (pid " + ($ahk.Id -join ',') + ")") } else { Bad "抽屉进程未运行" }

$lively = Get-Process -Name 'Lively' -ErrorAction SilentlyContinue
if ($lively) { Ok ("Lively 运行中 (pid " + ($lively.Id -join ',') + ")") } else { Info "Lively 未运行（壁纸不会显示）" }

$agentPid = Read-Pid (Join-Path $InstallDir 'dsh-agent.pid')
# 代理在不在，后面「端口连不上」那段也要用（唤醒宽限只对活着的进程开）
$agentAlive = ($agentPid -gt 0 -and [bool](Get-Process -Id $agentPid -ErrorAction SilentlyContinue))
if ($agentAlive) {
    Ok "桌面代理运行中 (dsh-agent.pid=$agentPid)"
} else {
    Bad "桌面代理未运行（dsh-agent.pid=$agentPid，127.0.0.1:$AgentPort 不会有响应）"
}

$watchPid = Read-Pid (Join-Path $InstallDir 'agent-watch.pid')
if ($watchPid -gt 0 -and (Get-Process -Id $watchPid -ErrorAction SilentlyContinue)) {
    Ok "代理看门狗运行中 (agent-watch.pid=$watchPid)"
} else {
    Bad "代理看门狗未运行（假死时没人重启代理）"
}

Write-Host "== 快捷启动栏宿主"
# dock-add-host.ps1 由 start-all.vbs 在登录链末段拉起一次，2026-11-27 起由 ensure-all 每 2 分钟看护
# （判活只认它自己持有的互斥体，不扫命令行）。它挂了**不留任何日志**，表现只是「抽屉顶栏点＋没反应」，
# 以前只能翻 ensure-all.log 才知道它被补起过 —— 自检里得能看见它。
# 只有「反复被拉起」才判失败：ensure-all 2 分钟一轮，正常只在开机补一次；20 分钟内 3 次以上说明
# 它起来就退（Add-Type 装不上 WinForms / 互斥体名对不上），那种状态下点＋永远是没反应的。
$dockMtx = $false
try {
    $dm = [System.Threading.Mutex]::OpenExisting('Global\DesktopPage_dockpick')
    $dm.Dispose()
    $dockMtx = $true
} catch { $dockMtx = $false }
if ($dockMtx) {
    Ok "快捷启动栏宿主运行中（互斥体 Global\DesktopPage_dockpick 在）"
} else {
    $dlog = Join-Path $InstallDir 'ensure-all.log'
    $nStart = 0
    if (Test-Path $dlog) {
        $nowD = Get-Date
        foreach ($ln in @(Get-Content $dlog -Tail 300 -Encoding utf8)) {
            if ($ln -notmatch 'ensure: dock-add-host missing') { continue }
            # ensure-all 的 Log() 只写 MM-dd（没有年份），跨年靠「超过未来一天就减一年」兜
            $m2 = [regex]::Match($ln, '^(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})')
            if (-not $m2.Success) { continue }
            try {
                $dt2 = [datetime]::ParseExact(($m2.Groups[1].Value + '-' + $m2.Groups[2].Value + ' ' + $m2.Groups[3].Value + ':' + $m2.Groups[4].Value + ':' + $m2.Groups[5].Value), 'MM-dd HH:mm:ss', $null)
                if ($dt2 -gt $nowD.AddDays(1)) { $dt2 = $dt2.AddYears(-1) }
                if (($nowD - $dt2).TotalMinutes -le 20) { $nStart++ }
            } catch { }
        }
    }
    if ($nStart -ge 3) {
        Bad ("快捷启动栏宿主没站住：20 分钟内被 ensure-all 拉起 " + $nStart + " 次（起来就退，看 dock-add-host.ps1 的 Add-Type / 互斥体名；这期间点＋没反应）")
    } else {
        Info "快捷启动栏宿主没在跑（ensure-all 每 2 分钟会补一次；这期间点＋没反应）"
    }
}

Write-Host "== 采样进程（hwmon / wxmon）"
# 这两个进程各自每轮写一份数据（hwmon 2 秒、wxmon 300 秒），并刷自己的 *.hb 心跳。
# 判活必须看心跳、不能只看 pid：2026-11-24 wxmon 卡在 DNS 解析上 12 小时 —— 进程一直在、
# wxmon.log 停在原地、wx-data.js 冻在最后一帧，pid 判活完全看不出来（那次只有 RES-009 报了）。
# 2026-11-30 起再加一档：心跳只证明「循环在转」，不证明「数据写进了壁纸目录」。两个采样脚本的
# 写盘失败分支原来都是 catch { }（目录被换掉 / 权限变了 / 文件被占住），那种时候心跳照旧新鲜、
# 面板却冻住 —— 所以单独看一眼壁纸目录里那份数据文件的 mtime。两个脚本现在也会把写盘失败记进
# 自己的日志（hwmon.log / wxmon.log），红了先看那里的 write failed 行。
# 宽限三档（2026-12-07 从两档改成三档）：
#   ① 数据文件存在、但它的年龄比「机器清醒多久」还大 → 写在睡/开机之前，不能算「现在不动」→ info。
#      这一档是给睡眠唤醒的：机器睡多久心跳就停多久（2026-12-07 实测心跳 54746 秒 = 睡了 15.5 小时），
#      而唤醒后采样进程 5 秒内就进下一轮、那一轮还要先把定位/天气跑完（本机全失手 40 秒以上）。
#      必须带「比清醒时长还老」这一条可证伪的判据 —— 只看「清醒不足 900 秒」会把唤醒后真卡死、
#      以及「心跳文件根本不存在」也一起遮掉（RES-026 咬住的正是后者）。
#   ② 心跳与数据文件都还没有、且机器清醒不足 900 秒 → info（刚装 / 刚开机，一回合还没跑完）。
#   ③ 心跳过期但不超过「阈值 + 900 秒」→ info。ensure-all 每 2 分钟一轮，会「心跳老化
#      → 复核 → 定点杀 → 当场重拉」，刚过期的那一刻正是它在干活的时候。
# 三档都不中才 FAIL：那时自愈也已经失败了（与游戏守卫那段同一个理由）。
# 「开机多久」不等于「清醒多久」：睡眠唤醒不重置 LastBootUpTime（2026-12-07 实测 12-06 21:02 开机、
# 12-07 13:27:36 从睡眠恢复，开机时长 59471 秒，而机器只醒了 9 秒）→ 唤醒后人跑自检，第一档宽限
# 根本不会触发，报的是「自愈也没成功」的假红。清醒时长取「开机时长」与「距上次唤醒」里更小的那个。
$bootAge = -1
try { $bootAge = [int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime).TotalSeconds } catch { $bootAge = -1 }
$wakeAge = -1
try {
    $nowW = Get-Date
    foreach ($evq in @(
            @{ Provider = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 },
            @{ Provider = 'Microsoft-Windows-Kernel-Power'; Id = 107 }
        )) {
        $evs = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $evq.Provider; Id = $evq.Id } -MaxEvents 1 -ErrorAction Stop)
        if ($evs.Count -gt 0 -and $evs[0].TimeCreated) {
            $evAge = [int]($nowW - $evs[0].TimeCreated).TotalSeconds
            if ($evAge -ge 0 -and ($wakeAge -lt 0 -or $evAge -lt $wakeAge)) { $wakeAge = $evAge }
        }
    }
} catch { }
$awakeAge = $bootAge
if ($wakeAge -ge 0 -and ($awakeAge -lt 0 -or $wakeAge -lt $awakeAge)) { $awakeAge = $wakeAge }

# 壁纸目录：与 hwmon.ps1 / wxmon.ps1 的 Resolve-WallpaperDir 同一套优先级
# （DSH_WALLPAPER → Lively 的 WallpaperLayout.json → 含 dsh.js 的最新副本）。
# 解析不到就只跳过「数据新鲜度」这一档，别的判据照旧 —— 自检不该因为没装 Lively 整段哑掉。
$wallDir = ''
try {
    if ($env:DSH_WALLPAPER -and (Test-Path -LiteralPath (Join-Path $env:DSH_WALLPAPER 'index.html'))) {
        $wallDir = $env:DSH_WALLPAPER
    }
    if (-not $wallDir) {
        $lay = Join-Path $env:LOCALAPPDATA 'Lively Wallpaper\WallpaperLayout.json'
        if (Test-Path -LiteralPath $lay) {
            $j = [System.IO.File]::ReadAllText($lay, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($it in @($j)) {
                $wp = [string]$it.LivelyInfoPath
                if ($wp -and (Test-Path -LiteralPath (Join-Path $wp 'dsh.js'))) { $wallDir = $wp; break }
            }
        }
    }
    if (-not $wallDir) {
        $best = ''; $bestTs = [datetime]::MinValue
        foreach ($d in @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Lively Wallpaper\Library\wallpapers') -Directory -ErrorAction SilentlyContinue)) {
            if (-not (Test-Path -LiteralPath (Join-Path $d.FullName 'dsh.js'))) { continue }
            if ($d.LastWriteTime -gt $bestTs) { $best = $d.FullName; $bestTs = $d.LastWriteTime }
        }
        $wallDir = $best
    }
} catch { $wallDir = '' }

foreach ($smp in @(
        @{ Name = 'hwmon'; Limit = 180; Data = 'hw-data.js' }
        @{ Name = 'wxmon'; Limit = 900; Data = 'wx-data.js' }
    )) {
    $nm = $smp.Name
    $lim = [int]$smp.Limit
    $spid = Read-Pid (Join-Path $InstallDir ($nm + '.pid'))
    $alive = ($spid -gt 0 -and [bool](Get-Process -Id $spid -ErrorAction SilentlyContinue))
    $beatF = Join-Path $InstallDir ($nm + '.hb')
    $age = -1
    if (Test-Path $beatF) { try { $age = [int]((Get-Date) - (Get-Item $beatF).LastWriteTime).TotalSeconds } catch { $age = -1 } }
    # 数据文件在壁纸目录（不在 DesktopPage）：心跳新鲜而这份不更新 = 写盘失败 / 换了目录
    $dAge = -1
    if ($wallDir) {
        $dF = Join-Path $wallDir $smp.Data
        if (Test-Path -LiteralPath $dF) { try { $dAge = [int]((Get-Date) - (Get-Item -LiteralPath $dF).LastWriteTime).TotalSeconds } catch { $dAge = -1 } }
    }
    $hbOk = ($alive -and $age -ge 0 -and $age -le $lim)
    $dataOk = ((-not $wallDir) -or ($dAge -ge 0 -and $dAge -le $lim))
    if ($hbOk -and $dataOk) {
        if ($wallDir) {
            Ok ($nm + " 运行中且心跳新鲜（pid=" + $spid + "，" + $age + " 秒前，阈值 " + $lim + "s；" + $smp.Data + " " + $dAge + " 秒前）")
        } else {
            Ok ($nm + " 运行中且心跳新鲜（pid=" + $spid + "，" + $age + " 秒前，阈值 " + $lim + "s；没解析到壁纸目录，数据新鲜度未判）")
        }
        continue
    }
    # 心跳文件不存在 ≠ 坏了（2026-12-02）：手动重启 wxmon 后 6 秒跑自检，报的是「心跳文件不存在
    # —— 自愈也没成功，面板会冻在最后一帧」，而进程完全正常 —— 它正卡在首次定位上（系统定位 8s
    # + 反查 6s/8s + IP 三家，全失手时 40 秒以上）。那段时间里心跳一次都还没写，于是这段判据
    # 既冤枉了采样进程，又给出一个查不下去的结论。先看进程多大：刚起 300 秒内只记 info。
    # （ensure-all 的采样段对「pid 在、心跳文件不在」是零动作，不会因此杀掉它。）
    if ($alive -and $age -lt 0) {
        $procAge = -1
        try { $procAge = [int]((Get-Date) - (Get-Process -Id $spid -ErrorAction Stop).StartTime).TotalSeconds } catch { $procAge = -1 }
        if ($procAge -ge 0 -and $procAge -le 300) {
            Info ($nm + " 刚起 " + $procAge + " 秒，还没写第一份心跳（首次定位最长 40 秒），等一轮再看")
            continue
        }
    }
    $bits = @()
    if (-not $alive) {
        if ($spid -gt 0) { $bits += ("进程不在（pid=" + $spid + " 已死）") } else { $bits += '进程不在（没有 pid 记录）' }
    }
    if ($age -lt 0) { $bits += '心跳文件不存在' }
    elseif ($age -gt $lim) { $bits += ("心跳 " + $age + "s 没更新（阈值 " + $lim + "s）") }
    if (-not $dataOk) {
        if ($dAge -lt 0) { $bits += ($smp.Data + " 不在壁纸目录（" + $wallDir + "）") }
        else { $bits += ($smp.Data + " 已 " + $dAge + "s 没更新（阈值 " + $lim + "s，心跳却还在刷 —— 写盘失败）") }
    }
    $why = ($bits -join '，')
    $hintTail = ''
    if (-not $dataOk) { $hintTail = '；看 ' + $nm + '.log 的 write failed 行' }
    $staleAge = if ($dataOk) { $age } else { $dAge }
    $wokeStale = ($awakeAge -ge 0 -and $awakeAge -le 900 -and $staleAge -ge 0 -and $staleAge -gt $awakeAge)
    $noEvidence = ($age -lt 0 -and $dAge -lt 0)
    if ($wokeStale) {
        Info ($nm + " 不健康（" + $why + "），但这份数据比机器醒着的时间还老（清醒 " + $awakeAge + " 秒 = 开机 " + $bootAge + "s / 距上次唤醒 " + $wakeAge + "s）—— 写在睡之前，等 ensure-all 拉" + $hintTail)
    } elseif ($noEvidence -and $awakeAge -ge 0 -and $awakeAge -le 900) {
        Info ($nm + " 不健康（" + $why + "），但机器清醒才 " + $awakeAge + " 秒且一回合还没跑完 —— 唤醒 / 刚启动期间正常，等 ensure-all 拉" + $hintTail)
    } elseif ($staleAge -ge 0 -and $staleAge -le ($lim + 900)) {
        Info ($nm + " 不健康（" + $why + "），仍在恢复宽限内（ensure-all 每 2 分钟补一次）" + $hintTail)
    } else {
        Bad ($nm + " 不健康（" + $why + "）—— 自愈也没成功，面板会冻在最后一帧" + $hintTail)
    }
}

Write-Host "== 代理心跳与端口"
# 这两项是全脚本最后一对「绝对年龄 / 绝对可达」判据，而睡眠会把心跳冻结在睡前那一刻、
# 把端口探测挤进冷启动里。真机证据（2026-12-14 从 12-13 23:20:32 的长睡醒来）：
#   21:07:23 唤醒 → 21:07:36（+13 秒）agent-watch 记
#   `agent unhealthy #1 pid=13240 alive=True hb=True port=False` —— 进程在、心跳新鲜，
#   400ms 的 TCP 探测就是打不住；同一时刻 dsh-agent.log 的第一次 /state.js 要 6516ms，
#   到 21:08:13 才回到 46ms。夜间自动化正好在唤醒后十几秒跑自检，旧写法必报「端口连不上」。
# 宽限带可证伪的那一半：心跳比「距上次唤醒」还老 ⇒ 必然写在睡之前；只认「刚醒」会把
# 「真丢了心跳 / 真没监听」一起遮掉。进程已死、拿不到唤醒事件、醒够 120 秒照旧判 FAIL。
$hbFresh = $false
$hbSlept = $false
$hb = Join-Path $InstallDir 'dsh-agent.hb'
if (Test-Path $hb) {
    $hbAge = ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds
    $hbFresh = ($hbAge -le 45)
    $hbSlept = ($awakeAge -ge 0 -and $hbAge -gt $awakeAge)
    if ($hbFresh) { Ok ("心跳新鲜（{0:N0} 秒前）" -f $hbAge) }
    elseif ($hbSlept -and $awakeAge -le 120) { Info ("心跳停在睡之前（{0:N0} 秒没更新，而机器才醒 {1:N0} 秒）—— 唤醒后还没轮到代理，等 agent-watch" -f $hbAge, $awakeAge) }
    else { Bad ("心跳过期（{0:N0} 秒）——代理可能假死，等 agent-watch 自愈" -f $hbAge) }
} else {
    Info "dsh-agent.hb 不存在（代理从没起来过）"
}
$tcpOk = Test-Tcp $AgentPort 600
if ($tcpOk) {
    Ok "127.0.0.1:$AgentPort 可连接"
} elseif ($awakeAge -ge 0 -and $awakeAge -le 120 -and $agentAlive -and ($hbFresh -or $hbSlept)) {
    Info ("127.0.0.1:" + $AgentPort + " 连不上，但机器才醒 " + $awakeAge + " 秒、代理进程在、心跳也在 —— 唤醒后头几十秒冷启动打不住 600ms 探测（真机 +13 秒时 agent-watch 同样记 port=False），稍等再验")
} else {
    Bad "127.0.0.1:$AgentPort 连不上（代理没监听）"
}

Write-Host "== 游戏守卫（库外进程 SessionGuard）"
# 守卫装在 %LOCALAPPDATA%\SessionGuard\，**不在本仓库**。它只做一件事：`[games]` 名单里有游戏
# 在跑时让 AutoHotkey 退出（先 WM_CLOSE、1.5s 不退强杀），免得反作弊看见抽屉。它与桌面系统
# 没有编译依赖，所以**没装不算失败**（换机 / 不玩游戏的机器本来就不会有）。
# 判据给了 10 分钟宽限：ensure-all 每 2 分钟自愈一次，刚被重拉的那几秒里「进程在但心跳还没刷」
# 或「进程还没起来」都是正常过渡，按秒判会变成每次重启都假红（11-14 那串 restart FAILED 的教训）。
# 超过 10 分钟还没恢复，说明自愈也失败了，那时才判 FAIL，并把 ensure-all 里最后一次失败原文带上。
$guardExe = Join-Path $env:LOCALAPPDATA 'SessionGuard\SessionGuard.exe'
if (-not (Test-Path -LiteralPath $guardExe)) {
    Info "本机没装游戏守卫（$guardExe 不存在）—— 与桌面系统无依赖，跳过"
} else {
    $guardDir   = Split-Path -Parent $guardExe
    $guardBeat  = Join-Path $guardDir 'guard-heartbeat.txt'
    $guardPidF  = Join-Path $guardDir 'guard.pid'
    $guardProcs = @(Get-Process -Name 'SessionGuard' -ErrorAction SilentlyContinue)
    $gAge = -1
    if (Test-Path -LiteralPath $guardBeat) {
        try { $gAge = [int]((Get-Date) - (Get-Item -LiteralPath $guardBeat).LastWriteTime).TotalSeconds } catch { $gAge = -1 }
    }
    $gProcOk = ($guardProcs.Count -gt 0)
    $gBeatOk = ($gAge -ge 0 -and $gAge -le 60)
    # 睡眠唤醒（2026-12-12）：心跳停在睡前那一刻，`$gAge` 里绝大部分是「机器在睡」而不是
    # 「守卫没恢复」。可证伪的那一半 —— 心跳比「距上次唤醒」还老 ⇒ 必然写在醒来之前；
    # 醒来之后才写的心跳照旧判过期（与 verify 的采样段 2026-12-07、ensure-all 2026-12-11 同一套）。
    $gSlept = ($gAge -ge 0 -and $awakeAge -ge 0 -and $gAge -gt $awakeAge)
    if ($gProcOk) { Ok ("游戏守卫运行中 (pid " + ($guardProcs.Id -join ',') + ")") }
    else { Info "游戏守卫没在跑（ensure-all 每 2 分钟会补一次）" }
    if ($gBeatOk) { Ok ("守卫心跳新鲜（{0:N0} 秒前）" -f $gAge) }
    elseif ($gAge -lt 0) { Info "guard-heartbeat.txt 不存在（守卫从没写过心跳）" }
    elseif ($gSlept) { Info ("守卫心跳停在睡之前（{0:N0} 秒没更新，而机器清醒才 {1:N0} 秒）—— 唤醒后正常，等 ensure-all 拉" -f $gAge, $awakeAge) }
    else { Info ("守卫心跳已 {0:N0} 秒没更新（>60s 视为卡死，ensure-all 会按 guard.pid 重拉）" -f $gAge) }

    if (-not ($gProcOk -and $gBeatOk)) {
        # 「多久没恢复」以心跳为准；心跳文件都没有就看 guard.pid，两个都没有 = 从没起来过，只提示
        $gStale = $gAge
        if ($gStale -lt 0 -and (Test-Path -LiteralPath $guardPidF)) {
            try { $gStale = [int]((Get-Date) - (Get-Item -LiteralPath $guardPidF).LastWriteTime).TotalSeconds } catch { $gStale = -1 }
        }
        # 「多久没恢复」在跨过一次睡眠后不能拿绝对年龄：一觉 21 小时醒来，$gStale 是 78,000 秒，
        # 可实际「醒来后还没恢复」只有几十秒，而 ensure-all 的唤醒宽限（180 秒）正故意不动它 ——
        # 按绝对年龄判就是一句「自愈也失败」的假红（2026-12-12 真机：唤醒 22:53:36，守卫心跳 22:56
        # 才刷新，前 2.4 分钟里这一段必报红）。标记写在睡之前时，只算醒来之后那一段。
        $gJudge = $gStale
        $gJudgeSlept = $false
        if ($gStale -ge 0 -and $awakeAge -ge 0 -and $gStale -gt $awakeAge) { $gJudge = $awakeAge ; $gJudgeSlept = $true }
        if ($gJudge -gt 600) {
            $gFail = $null
            $egl = Join-Path $InstallDir 'ensure-all.log'
            if (Test-Path $egl) {
                $el = @(Get-Content $egl -Tail 200 -Encoding utf8 | Where-Object { $_ -match 'SessionGuard start FAILED' })
                if ($el.Count -gt 0) { $gFail = $el[-1].Trim() }
            }
            if ($gFail) { Bad ("游戏守卫已 {0:N0} 秒没恢复，自愈也失败过：{1}" -f $gJudge, $gFail) }
            elseif ($gJudgeSlept) { Bad ("游戏守卫醒来后已 {0:N0} 秒没恢复（心跳停在睡之前，自动宽限已过）—— 这期间开游戏，抽屉可能被误拉起" -f $gJudge) }
            else { Bad ("游戏守卫已 {0:N0} 秒没恢复（进程={1}，心跳={2}s）—— 这期间开游戏，抽屉可能被误拉起" -f $gJudge, $gProcOk, $gAge) }
        } else {
            Info ("守卫正在恢复中（进程=" + $gProcOk + "，心跳=" + $gAge + "s），10 分钟内不算失败")
        }
    }
}

Write-Host "== HTTP 接口"
# 这一段是全脚本最后一处「拿热态假设套唤醒窗口」的固定超时（与 §8-54 / §8-55 / §8-56 同族）：
# 睡眠醒来后第一次访问代理要先把页面从休眠文件换回内存 —— 真机 dsh-agent.log 实测：
#   12-13 11:32:32（唤醒 +11s） /state.js 6922ms、11:32:56 9484ms
#   12-14 21:07:44（唤醒 +21s） /state.js 6516ms
#   12-15 21:46:50 /state.js 10781ms、21:48:42 41781ms
# 旧写法逐条 -TimeoutSec 6 且失败一律 Bad → 落在这些窗口里报「GET /state.js 失败：操作已超时」
# → 退出码 ≥1，而代理完全正常。唤醒窗口（清醒 ≤900 秒）内把单条超时放宽到 15 秒；真超时只在
# 「刚醒 ≤900 秒 + 代理进程在（$agentAlive）+ 心跳有证据（$hbFresh / $hbSlept）」时降为 info，
# 醒够久 / 进程已死 / 拿不到唤醒事件照旧判失败（宽限必须带可证伪的那一半）。
$httpTimeoutSec = 6
if ($awakeAge -ge 0 -and $awakeAge -le 900) { $httpTimeoutSec = 15 }
$state = ''
foreach ($ep in @('/state.js','/log.js','/media.js','/scroll.js','/dock.js','/todo.gif','/rect.gif')) {
    try {
        $r = Invoke-WebRequest -Uri ('http://127.0.0.1:' + $AgentPort + $ep) -TimeoutSec $httpTimeoutSec -UseBasicParsing
        if ($r.StatusCode -ne 200) { Bad "GET $ep 状态码 $($r.StatusCode)" ; continue }
        $body = ''
        if ($r.Content -is [string]) { $body = $r.Content }
        if ($body) { Ok ("GET $ep -> " + $body.Substring(0, [Math]::Min(60, $body.Length)).Replace("`r", ' ').Replace("`n", ' ')) }
        else { Ok "GET $ep -> 200（二进制/空响应）" }
        if ($ep -eq '/state.js') { $state = $body }
    } catch {
        if ($awakeAge -ge 0 -and $awakeAge -le 900 -and $agentAlive -and ($hbFresh -or $hbSlept)) {
            Info ("GET $ep 在唤醒窗口内超时（机器才醒 " + $awakeAge + " 秒，代理进程在、心跳也有证据）—— 冷 I/O 未预热，这一次不判失败：" + $_.Exception.Message)
        } else {
            Bad ("GET $ep 失败：" + $_.Exception.Message)
        }
    }
}
if ($state) {
    if ($state -match 'web:true')   { Ok "DSH web 在线" } else { Info "DSH web 不在线（state.web=false）" }
    if ($state -match 'drawer:true') { Ok "抽屉状态已上报" } else { Info "抽屉状态未上报（drawer=false）" }
    if ($state -match 'busy:true')  { Info "state.busy=true（有指令在跑，或 pid 记录异常）" }
}

Write-Host "== 壁纸回传"
$rect = Join-Path $InstallDir 'panel-rect.txt'
if (Test-Path $rect) {
    $line = (Get-Content $rect -Raw).Trim()
    $parts = $line -split '\s+'
    if ($parts.Count -eq 4 -and $parts[2] -ne '0') { Ok ("panel-rect.txt = " + $line) }
    elseif ($parts.Count -eq 4 -and $line -eq '0 0 0 0') { Info "控制台当前未显示（显式零矩形 0 0 0 0 —— 正常态，AHK 据此不接管右侧滚轮）" }
    else { Info ("panel-rect.txt 内容异常：" + $line) }
    $rage = ((Get-Date) - (Get-Item $rect).LastWriteTime).TotalSeconds
    if ($rage -gt 120) { Info ("panel-rect.txt 已 {0:N0} 秒没更新（壁纸被全屏窗口遮住时正常）" -f $rage) }
} else { Info "panel-rect.txt 还不存在（壁纸没打开时正常）" }

Write-Host "== 日志健康"
$wheel = Join-Path $InstallDir 'wheel.log'
if (Test-Path $wheel) {
    $wl = @(Get-Content $wheel -Tail 400 -Encoding utf8)
    # 「末 400 行出现过 ERROR 就失败」是假红制造机（与 start-all.log 的 -Tail 12 是同一个病）：
    # wheel.log 只在事件时写，一次历史 ERROR 会一直红下去 —— 2026-11-24 实测：12:21 那版脚本
    # 的 `A_ProcessID` 未定义报错留在日志里，12:22 修好重启后 verify 仍然红，而当时抽屉一切正常。
    # 改成按轮次判：抽屉每次启动写一行 `startup: items=`，只看**最后一次启动之后**的 ERROR。
    # 没找到 startup 行（日志刚轮转 / 刚装）才退回按全窗口判。
    $lastStart = -1
    for ($i = 0; $i -lt $wl.Count; $i++) { if ($wl[$i] -match 'startup: items=') { $lastStart = $i } }
    $scope = '末 400 行'
    if ($lastStart -ge 0) {
        $scope = "本次启动之后（从第 $($lastStart + 1) 行起）"
        $tail = @()
        if ($lastStart -lt ($wl.Count - 1)) { $tail = @($wl[($lastStart + 1)..($wl.Count - 1)]) }
        $errs = @($tail | Where-Object { $_ -match 'ERROR' })
    } else {
        $errs = @($wl | Where-Object { $_ -match 'ERROR' })
    }
    if ($errs.Count -eq 0) { Ok ("wheel.log $scope 无 ERROR") } else { Bad ("wheel.log $scope 有 $($errs.Count) 条 ERROR，末条：" + $errs[-1]) }
    if (@($wl | Where-Object { $_ -match 'rawinput: register=1' }).Count -ge 1) { Ok "滚轮 Raw Input 已注册" } else { Info "wheel.log 里没看到 rawinput: register=1" }
} else { Bad "wheel.log 不存在" }

$sal = Join-Path $InstallDir 'start-all.log'
if (Test-Path $sal) {
    # 「末尾 N 行里出现过 STILL DOWN 就失败」是假红制造机：一轮启动只写 4~6 行，末 12 行
    # 里能同时躺着两轮多，一次失败会连着红好几轮。历史上有两条（11-05 21:47、11-14 0:38），
    # 之后几十轮全是 done —— 按老写法只要它还留在窗口里就一直报。与 RES-008 同一套判据：
    # 按 "start: appDir=" 切轮次，**只看最新一轮**：
    #   有 done                → 成功，再确认这一轮没有 STILL DOWN
    #   没 done 且起点在睡之前    → 被睡眠打断，不下结论（2026-12-13）
    #   没 done 且 ≤120s        → 这一轮还在跑，跳过
    #   没 done 且 >120s        → 卡住（11-05 那次 start-all.vbs 漏 Dim 就是这个形状）
    $sl = @(Get-Content $sal -Tail 300 -Encoding utf8)
    $rounds = @(); $cur = $null
    foreach ($l in $sl) {
        if ($l -match 'start:\s*appDir=') { if ($cur) { $rounds += , @($cur) }; $cur = @($l) }
        elseif ($cur) { $cur += $l }
    }
    if ($cur) { $rounds += , @($cur) }
    if ($rounds.Count -eq 0) {
        Info "start-all.log 里没有轮次标记（start: appDir=），无从判断启动链"
    } else {
        # 只判**最新一轮**。旧轮次已被更新的启动取代，拿它下结论就是「把历史当现在」：
        # 2026-12-13 之前，最新一轮没 done 且 ≤120 秒时会 `continue` 到上一条，然后把**上一条**
        # 的结论写成「最近一轮走到 done」；上一条若留着 STILL DOWN 还会当场报红 —— 而真正那一轮
        # 正在跑（「建完后顺手跑一次自检」正好落在这 120 秒里）。
        $r = @($rounds[-1])
        $ageSec = 999999.0
        $ageKnown = $false
        if ($r[0] -match '^(\d{4}-\d{1,2}-\d{1,2}\s+\d{1,2}:\d{2}:\d{2})') {
            # 小时不补零（11-14 那轮写的是 0:38:35），格式串用单字符 M/H
            try {
                $ageSec = ((Get-Date) - [datetime]::ParseExact($matches[1], 'yyyy-M-d H:mm:ss', $null)).TotalSeconds
                $ageKnown = $true
            } catch { $ageSec = 999999.0; $ageKnown = $false }
        }
        $hasDone = [bool]($r -match 'done\s*$')
        # 「多久没走到 done」在跨过一次睡眠后不能拿绝对年龄比（与 §8-47 采样段、§8-52 守卫段
        # 同一条可证伪判据）：一觉 10 小时醒来，$ageSec 是 36,000 秒，可这一轮只跑了十几秒就被
        # 系统断开（start 写了、done 没写）。起点比「距上次唤醒」还老 ⇒ 必然跨过睡眠 ⇒ 不下结论。
        # 时间戳解析不出来时不放这个宽限（$ageKnown = $false）—— 否则日志格式一坏，真卡死就永久变成 info。
        $roundSlept = ($ageKnown -and $awakeAge -ge 0 -and $ageSec -gt $awakeAge)
        $down = @($r -match 'STILL DOWN')
        if ($down.Count -gt 0) {
            Bad ("启动链路最近一轮有 STILL DOWN：" + $down[-1])
        } elseif (-not $hasDone -and $roundSlept) {
            Info ("启动链路最近一轮跨过了一次睡眠（起点 {0:N0} 秒前，机器只清醒了 {1:N0} 秒，没走到 done）—— 被睡眠打断，本轮不下结论" -f $ageSec, $awakeAge)
        } elseif (-not $hasDone -and $ageSec -le 120) {
            Info "启动链路最近一轮还在跑（≤120 秒未到 done，本轮不下结论）"
        } elseif (-not $hasDone) {
            Bad ("启动链路最近一轮卡住了（没走到 done，已有 {0:N0} 秒，wscript 可能弹着模态框）：{1}" -f $ageSec, $r[-1])
        } else {
            Ok ("启动链路最近一轮走到 done，无 STILL DOWN（本轮 " + $r.Count + " 行 / 窗口内 " + $rounds.Count + " 轮）")
        }
    }
} else { Info "start-all.log 不存在（还没通过计划任务启动过）" }

$awl = Join-Path $InstallDir 'agent-watch.log'
if (Test-Path $awl) {
    # 「出现过 restart FAILED」不能直接判失败：机器满载时代理冷启动要十几秒，看门狗 25→45 秒
    # 等不到心跳就记一条 FAILED，下一轮往往就起来了（2026-11-14 21:39~22:06 那一串，22:06:42
    # 恢复后十几个小时没再动）。只报「现在还在失败」：最近 60 分钟内失败过，或最后一次动手
    # 就是失败、之后没有成功重启。历史失败写成 info，保留证据但不制造噪音。
    $al2 = @(Get-Content $awl -Tail 60 -Encoding utf8)
    $nowW = Get-Date
    $rst = @()
    foreach ($ln in $al2) {
        $kind = $null
        if ($ln -match 'restart FAILED') { $kind = 'FAILED' } elseif ($ln -match 'restart ok') { $kind = 'ok' }
        if (-not $kind) { continue }
        $m = [regex]::Match($ln, '(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})')
        if (-not $m.Success) { continue }
        try {
            $dt = [datetime]::ParseExact(($m.Groups[1].Value + '-' + $m.Groups[2].Value + ' ' + $m.Groups[3].Value + ':' + $m.Groups[4].Value + ':' + $m.Groups[5].Value), 'MM-dd HH:mm:ss', $null)
            if ($dt -gt $nowW.AddDays(1)) { $dt = $dt.AddYears(-1) }
            $rst += [pscustomobject]@{ At = $dt; Kind = $kind; Line = $ln.Trim() }
        } catch { }
    }
    $rst = @($rst | Sort-Object At)
    $bad = @($rst | Where-Object { $_.Kind -eq 'FAILED' })
    if ($bad.Count -eq 0) {
        Ok "agent-watch.log 无 restart FAILED"
    } else {
        $lastBad = $bad[-1]
        $mins = [int](($nowW - $lastBad.At).TotalMinutes)
        $okAfter = @($rst | Where-Object { $_.Kind -eq 'ok' -and $_.At -gt $lastBad.At }).Count -gt 0
        if ($mins -le 60) { Bad ("agent-watch.log 最近 " + $mins + " 分钟内有 restart FAILED：" + $lastBad.Line) }
        elseif (-not $okAfter) { Bad ("agent-watch.log 最后一次重启失败之后再没成功过：" + $lastBad.Line) }
        else { Info ("agent-watch.log 有 " + $bad.Count + " 次历史 restart FAILED（最近 " + $mins + " 分钟前），此后已成功重启 —— 不判失败") }
    }
} else { Info "agent-watch.log 不存在" }

$agl = Join-Path $InstallDir 'dsh-agent.log'
if (Test-Path $agl) {
    # 只判断本次启动之后：日志是追加的，历史 FATAL 不代表现在有问题
    $rows = @(Get-Content $agl -Tail 200 -Encoding utf8)
    $si = -1
    for ($i = $rows.Count - 1; $i -ge 0; $i--) { if ($rows[$i] -match 'agent: start pid=') { $si = $i; break } }
    $cur = if ($si -ge 0) { @($rows[$si..($rows.Count - 1)]) } else { $rows }
    $fat = @($cur | Where-Object { $_ -match 'FATAL' })
    if ($fat.Count -ge 1) { Bad ("本次启动后有 FATAL：" + $fat[-1]) } else { Ok "本次启动后无 FATAL" }
    if (@($cur | Where-Object { $_ -match 'listening on' }).Count -ge 1) { Ok "本次启动有 listening 记录" } else { Info "本次启动没看到 listening" }
} else { Info "dsh-agent.log 不存在" }

Write-Host "== 审计日志"
# 三端（抽屉 [AHK ]、代理 [API ]、壁纸 [WEB ]）写同一份 audit.log。
# 只做健康检查：不存在只提示（刚装还没写过），最近没更新也只提示（空闲时正常），
# 绝不让审计日志缺失影响 verify.ps1 的退出码。
$audit = Join-Path $InstallDir 'audit.log'
if (Test-Path $audit) {
    $aItem = Get-Item $audit
    Ok ("audit.log 存在（" + $aItem.Length + " 字节）")
    $aAge = ((Get-Date) - $aItem.LastWriteTime).TotalMinutes
    if ($aAge -gt 5) {
        Info ("最近 {0:N0} 分钟没有审计记录（没人操作时正常）" -f $aAge)
    } else {
        Ok ("最近 {0:N1} 分钟内有审计记录" -f $aAge)
    }
    if (Test-Path ($audit + '.1')) { Info ("audit.log.1 存在（已轮转过，旧一份 " + (Get-Item ($audit + '.1')).Length + " 字节）") }
    # 末几行里三种标签都出现过，说明三端确实都接上了
    try {
        $atail = @(Get-Content $audit -Tail 200 -Encoding utf8)
        $tags = @()
        foreach ($t in @('[AHK ]', '[API ]', '[WEB ]')) { if (@($atail | Where-Object { $_.Contains($t) }).Count -ge 1) { $tags += $t } }
        if ($tags.Count -gt 0) { Ok ("末 200 行里出现的来源：" + ($tags -join ' ')) } else { Info "末 200 行里没有三端标签（格式可能被改坏）" }
    } catch { Info "audit.log 读取失败（可能正被占用）" }
} else {
    Info "audit.log 不存在（刚装还没写过审计，不算失败）"
}

# 抽屉 pid 文件与实际运行实例一致（ensure-all / start-all 靠它判断"是不是同一个抽屉"）
$drawerPid = Read-Pid (Join-Path $InstallDir 'drawer.pid')
if ($ahk -and $drawerPid -gt 0 -and (@($ahk.Id) -contains $drawerPid)) {
    Ok "drawer.pid 与实际抽屉进程一致 (pid=$drawerPid)"
} else {
    Bad ("drawer.pid 与实际抽屉进程不一致（drawer.pid=" + $drawerPid + "，实跑 pid=" + ($ahk.Id -join ',') + "）")
}

# 启动队列不该有残留：有残留说明代理/看门狗都没在消费（点图标会"点了没反应"）
$qf = Join-Path $InstallDir 'launch-queue.txt'
if (Test-Path $qf) { Info ("launch-queue.txt 有残留（" + (Get-Item $qf).Length + "B），看门狗每秒会消费一次") } else { Ok "启动队列无残留" }

Write-Host ""
if ($fail -eq 0) { Write-Host "全部通过。" -ForegroundColor Green } else { Write-Host ("有 " + $fail + " 项失败，见上面 [FAIL]。") -ForegroundColor Yellow }
exit $fail
