#requires -Version 5.1
<#
  40-runtime.ps1 —— 运行时健康与语义
  前面三组是"代码对不对"，这一组是"现在这台机器上跑得对不对"。
  重点不是端口通不通（verify.ps1 已经查了），而是：
    · 返回的数据结构是不是前端真正能吃的（缺字段 = 面板显示 --）
    · 延迟有没有踩到单线程代理的 200ms 红线（踩了就连坐所有接口）
    · 心跳是不是"空闲也刷新"（否则看门狗会把健康代理当假死杀掉）
#>

function Run-ReadPid([string]$file) {
    if (-not (Test-Path -LiteralPath $file)) { return 0 }
    try { $raw = ([System.IO.File]::ReadAllText($file)).Trim() } catch { return 0 }
    $p = 0; [void][int]::TryParse($raw.Split('|')[0], [ref]$p); return $p
}

function Run-Alive([int]$procId) {
    # 参数不能叫 $pid：那是 PowerShell 的只读自动变量，赋值会抛「无法覆盖变量 pid」
    if ($procId -le 0) { return $false }
    return [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue)
}

function Run-Prop([string]$body, [string]$key) {
    # JSONP 体是 JS 字面量，不是 JSON：`web:true` / `bal:"¥15.36"` 都能用这个抠出来
    $m = [regex]::Match($body, '(?:^|[{,])' + [regex]::Escape($key) + '\s*:\s*("[^"]*"|\[[^\]]*\]|[^,}]+)')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value.Trim()
}

Test-Case RUN-001 '运行时' '四件套进程存活' high {
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return @{ Status = 'skip'; Detail = '还没安装（运行目录不存在）' } }
    $bad = @()

    $ahk = @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)
    if ($ahk.Count -eq 0) { $bad += '抽屉(AutoHotkey64)未运行' }
    elseif ($ahk.Count -gt 1) { $bad += ('抽屉进程有 ' + $ahk.Count + ' 个（多实例会抢钩子，滚轮表现随机）') }

    $agentPid = Run-ReadPid (Join-Path $inst 'dsh-agent.pid')
    if (-not (Run-Alive $agentPid)) { $bad += ('代理未运行(dsh-agent.pid=' + $agentPid + ')') }

    $watchPid = Run-ReadPid (Join-Path $inst 'agent-watch.pid')
    if (-not (Run-Alive $watchPid)) { $bad += ('看门狗未运行(agent-watch.pid=' + $watchPid + ')') }

    $lively = @(Get-Process -Name 'Lively' -ErrorAction SilentlyContinue)
    if ($lively.Count -eq 0) { $bad += 'Lively 未运行（壁纸不显示）' }

    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    ('抽屉 ' + ($ahk.Id -join ',') + ' / 代理 ' + $agentPid + ' / 看门狗 ' + $watchPid + ' / Lively ' + ($lively.Id -join ',') + ' 全部存活')
} -Hint '依次重启：先杀 agent-watch（否则 5s 内重拉旧代理）→ 代理/采样 → AutoHotkey64 → 跑 Autostart 任务'

Test-Case RUN-002 '运行时' 'pid 文件与实际进程一致' medium {
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    $drawerPid = Run-ReadPid (Join-Path $inst 'drawer.pid')
    $ahk = @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)
    $bad = @()
    if ($ahk.Count -gt 0 -and $drawerPid -gt 0 -and (@($ahk.Id) -notcontains $drawerPid)) {
        $bad += ('drawer.pid=' + $drawerPid + ' 但实跑 ' + ($ahk.Id -join ','))
    }
    foreach ($n in @('hwmon.pid', 'wxmon.pid')) {
        $p = Run-ReadPid (Join-Path $inst $n)
        if ($p -gt 0 -and -not (Run-Alive $p)) { $bad += ($n + ' 指向的进程已死(' + $p + ')') }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；' + ' —— ensure-all 会因此误判并重复拉起') }
    'drawer/hwmon/wxmon 的 pid 记录与实际一致'
} -Hint 'pid 文件过期会让 ensure-all 认为"没起"，反复拉起 → 多实例抢同一个锁'

Test-Case RUN-003 '运行时' '代理心跳新鲜且空闲也刷新' high {
    $inst = Get-DshInstall
    $hb = Join-Path $inst 'dsh-agent.hb'
    if (-not (Test-Path -LiteralPath $hb)) { throw 'dsh-agent.hb 不存在（代理从没起来过，或新版删了心跳）' }

    $age = ((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalSeconds
    if ($age -gt 45) { throw ('心跳已 ' + [int]$age + ' 秒没刷新（阈值 45s）——代理可能假死') }

    # 空闲刷新是历史事故点：早期实现只在"有请求"时刷心跳，代理一空闲就被看门狗判死，
    # 每 50 秒被杀一次，用户看到的是"点应用卡住、提示等待队列"。
    # 采样窗口：单次 1.3 秒太紧 —— 整机被别的用例拉隔离实例（PowerShell 启动 + 绑端口）抢一下 CPU，
    # 单线程代理的 250ms 循环就可能错过一个整秒，于是这条高危用例偶发假红（2026-11-07 02:19 实测一次，
    # 同一分钟连跑 5 次全绿）。真故障（心跳只在有请求时才刷）三次都会红，所以最多试 3 次、每次 800ms，
    # 任一次前进即算通过；三次都不动才报，并把三次采样值一起写进消息，便于分清"假红"和"真停"。
    $s1 = (Read-Raw $hb).Trim()
    $seen = New-Object System.Collections.Generic.List[string]
    $seen.Add($s1)
    $moved = $false
    $s2 = $s1
    for ($i = 0; $i -lt 3; $i++) {
        Start-Sleep -Milliseconds 800
        $s2 = (Read-Raw $hb).Trim()
        if ($s2 -ne $s1) { $moved = $true; break }
        $seen.Add($s2)
    }

    if (-not $moved) {
        throw ('空闲 2.4 秒内心跳一次都没前进（连续采样：' + ($seen -join ' / ') + '）—— 说明心跳仍只在有请求时刷新，看门狗会误杀')
    }
    ('心跳 ' + [int]$age + ' 秒前；空闲期间从 ' + $s1.Substring(11) + ' 前进到 ' + $s2.Substring(11))
} -Hint '主循环必须用 GetContextAsync + 250ms 超时刷心跳，不能裸 GetContext()'

Test-Case RUN-004 '运行时' '四个数据接口可达且不踩延迟红线' high {
    if (-not (Test-DshApiUp)) { throw ('代理无响应（' + (Get-DshApiBase) + '）') }
    $latLimit = $script:DshLatencyLimitMs
    $bad = @()
    $slow = @()
    $soft = @()
    $rows = @()
    # /scroll.js 会"取走"滚动增量（读后清零），这里只探一次，影响最多一个滚轮刻度
    foreach ($ep in @('/state.js', '/media.js', '/dock.js', '/scroll.js')) {
        $r = Invoke-DshHttp -Path $ep -TimeoutMs 3000
        if (-not $r.Ok) { $bad += ($ep + ' 失败：' + $r.Error); continue }
        if ($r.Status -ne 200) { $bad += ($ep + ' 状态码 ' + $r.Status); continue }
        if ($r.Ms -gt $latLimit) {
            $lv = Get-DshLatencyVerdict -ms $r.Ms -limit $latLimit -what $ep
            if ($lv.Status -eq 'fail') { $slow += $lv.Why } else { $soft += $lv.Why }
        }
        $rows += ($ep + ' ' + $r.Ms + 'ms')
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    if ($slow.Count -gt 0) {
        throw ('这些接口超过 ' + $latLimit + 'ms（单线程代理会连坐其它接口）：' + ($slow -join '、'))
    }
    if ($soft.Count -gt 0) {
        return @{ Status = 'warn'; Detail = (($rows -join '，') + '；' + ($soft -join '、')) }
    }
    ($rows -join '，')
} -Hint '超过 200ms 的同步操作要挪出请求线程或加缓存；用 stopwatch 分段定位到具体 handler'

Test-Case RUN-005 '运行时' 'state.js 字段齐全' high {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $r = Invoke-DshHttp -Path '/state.js' -TimeoutMs 3000
    Assert-True $r.Ok ('请求失败：' + $r.Error)
    $b = [string]$r.Body
    Assert-Match $b 'window\.__DSH_STATE\s*=' 'JSONP 赋值前缀'
    # 2026-11-14 事故：Write-Js 连写两行 ',dbg:'，响应变成 `dbg:,dbg:false` ——
    # 键值齐全、正则全过，但整条赋值是 JS 语法错误，__DSH_STATE 未定义 → 控制台永久「离线」。
    # 所以这里必须做结构检查，不能只看"键名存在"。
    $keys = @([regex]::Matches($b, '(?<=[{,])\s*([A-Za-z_$][\w$]*)\s*:') | ForEach-Object { $_.Groups[1].Value })
    $dup = @($keys | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($dup.Count -gt 0) {
        throw ('重复键：' + (($dup | ForEach-Object { $_.Name + '×' + $_.Count }) -join '、') + '（整条赋值会语法错误）')
    }
    if ($b -match ':[,}]') { throw '有空值字段（冒号后面直接是 , 或 }），整条 JS 会语法错误' }
    $need = @('web', 'scroll', 'busy', 'bal', 'drawer', 'drawerUp', 'lines', 'sig', 'err', 'dbg')
    $miss = @()
    foreach ($k in $need) { if ($null -eq (Run-Prop $b $k)) { $miss += $k } }
    if ($miss.Count -gt 0) { throw ('缺字段：' + ($miss -join '、') + '（前端会显示 -- 或不更新）') }
    ('11 个字段齐全且无重复键/空值：web=' + (Run-Prop $b 'web') + ' busy=' + (Run-Prop $b 'busy') + ' bal=' + (Run-Prop $b 'bal') + ' drawer=' + (Run-Prop $b 'drawer') + ' drawerUp=' + (Run-Prop $b 'drawerUp') + ' sig=' + (Run-Prop $b 'sig'))
} -Hint 'dsh.js 的 poll() 直接读这些键；重复键/空值会让整条赋值语法错误，页面永久「离线」（2026-11-14 事故）'

Test-Case RUN-006 '运行时' 'state.lines 是可渲染字符串数组' medium {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $b = [string](Invoke-DshHttp -Path '/state.js' -TimeoutMs 3000).Body
    $v = Run-Prop $b 'lines'
    if ($null -eq $v) { throw 'lines 字段缺失' }
    if ($v -notmatch '^\[') { throw ('lines 不是数组：' + $v.Substring(0, [Math]::Min(60, $v.Length))) }
    # 典型的 PS 序列化事故：数组被 ToString() 成 "System.Object[]"，面板上就显示这串字
    if ($v -match 'System\.(Object|String)\[\]|Microsoft\.PowerShell') {
        throw ('lines 里出现 .NET 类型名，说明数组被字符串化了：' + $v.Substring(0, [Math]::Min(80, $v.Length)))
    }
    $cnt = ([regex]::Matches($v, '"')).Count
    ('lines 是数组，含 ' + [int]($cnt / 2) + ' 条字符串')
} -Hint 'Get-LogTail 必须返回 string[]；接字符串时要 -join 或逐条加引号'

Test-Case RUN-007 '运行时' 'state.js 响应稳定（无抖动）' medium {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $t = @()
    for ($i = 0; $i -lt 5; $i++) {
        $r = Invoke-DshHttp -Path '/state.js' -TimeoutMs 3000
        if (-not $r.Ok) { throw ('第 ' + ($i + 1) + ' 次失败：' + $r.Error) }
        $t += $r.Ms
        Start-Sleep -Milliseconds 120
    }
    $min = ($t | Measure-Object -Minimum).Minimum
    $max = ($t | Measure-Object -Maximum).Maximum
    $avg = [int](($t | Measure-Object -Average).Average)
    # 缓存命中时应该稳定在个位数毫秒；某个采样突然跳到上百说明缓存没命中或有同步慢调用
    $lv = Get-DshLatencyVerdict -ms $max -limit $script:DshLatencyLimitMs
    if ($lv.Status -eq 'fail') { throw ('最慢 ' + $max + 'ms（明细 ' + ($t -join ',') + '）') }
    if ($lv.Status -eq 'warn') { return @{ Status = 'warn'; Detail = ('最慢 ' + $max + 'ms（明细 ' + ($t -join ',') + '）；' + $lv.Why) } }
    if ($min -gt 0 -and ($max / [Math]::Max($min, 1)) -gt 8 -and $max -gt 60) {
        return @{ Status = 'warn'; Detail = ('抖动大：' + ($t -join ',') + 'ms（均值 ' + $avg + '）') }
    }
    ('5 次 ' + ($t -join '/') + 'ms，均值 ' + $avg + 'ms')
} -Hint '缓存键漏了会让某项每次都重算；看 dsh-agent.log 里的 cache=0:xxx 判断是谁在重算'

Test-Case RUN-008 '运行时' 'media.js 字段齐全' medium {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $b = [string](Invoke-DshHttp -Path '/media.js' -TimeoutMs 3000).Body
    Assert-Match $b 'window\.__MEDIA\s*=' 'JSONP 赋值前缀'
    $need = @('ok', 'playing', 'app', 'title', 'artist', 'pos', 'dur', 'est')
    $miss = @()
    foreach ($k in $need) { if ($null -eq (Run-Prop $b $k)) { $miss += $k } }
    if ($miss.Count -gt 0) { throw ('缺字段：' + ($miss -join '、')) }
    ('8 个字段齐全：playing=' + (Run-Prop $b 'playing') + ' est=' + (Run-Prop $b 'est'))
} -Hint 'media.js 的 fit() 依赖 est 判断是否显示 ≈；删字段会让面板卡在旧值'

Test-Case RUN-009 '运行时' 'dock.js 结构正常且不超上限' medium {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $b = [string](Invoke-DshHttp -Path '/dock.js' -TimeoutMs 3000).Body
    Assert-Match $b 'window\.__DOCK\s*=' 'JSONP 赋值前缀'
    $v = Run-Prop $b '__DOCK'
    $m = [regex]::Match($b, 'window\.__DOCK\s*=\s*(\[[^\]]*\])')
    if (-not $m.Success) { throw '解析不出 __DOCK 数组' }
    $arr = $m.Groups[1].Value
    $n = ([regex]::Matches($arr, '\{')).Count
    if ($n -gt 6) { throw ('快捷启动有 ' + $n + ' 项，超过面板上限 6（第 7 项开始画不出来）') }
    if ($b -notmatch 'window\.__DOCK_BUSY') { throw '__DOCK_BUSY 缺失（dsh.js 判断"正在选择文件"要用）' }
    ('__DOCK 有 ' + $n + ' 项，__DOCK_BUSY 存在')
} -Hint 'dock.txt 最多 6 行；加项要在 dock-add-host.ps1 里拦，不要靠前端裁剪'

Test-Case RUN-010 '运行时' 'OPTIONS 预检与 JSONP 内容类型' low {
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $o = Invoke-DshHttp -Path '/state.js' -Method OPTIONS -TimeoutMs 2500
    if (-not $o.Ok) { throw ('OPTIONS 失败：' + $o.Error) }
    if ($o.Status -ne 204) { throw ('OPTIONS 期望 204，实际 ' + $o.Status) }
    $g = Invoke-DshHttp -Path '/state.js' -TimeoutMs 2500
    if ($g.ContentType -notmatch 'javascript') {
        throw ('.js 接口 Content-Type 是 ' + $g.ContentType + '，应为 application/javascript（否则 <script src> 可能被当文本）')
    }
    ('OPTIONS 204；/state.js Content-Type=' + $g.ContentType)
} -Hint 'JSONP 必须 application/javascript；某些浏览器对 text/html 的 script 会拒绝执行'

Test-Case RUN-011 '运行时' '抽屉文件通道可达（AHK 真在跑）' medium {
    # 这是唯一能验到 AutoHotkey 主循环的用例：本机安全策略掐掉 /validate，也没有可用的
    # 自动化通道去点抽屉，但 summon.cmd 是它每 400ms 轮询一次的输入口。
    # 用 diag（只落一行快照到 wheel.log，不弹窗）来证明三件事同时成立：
    # 抽屉活着、文件通道通、日志可写。
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    if (-not @(Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)) {
        return (Test-DshAbort)
    }
    $summon = Join-Path $inst 'summon.cmd'
    $wheelLog = Join-Path $inst 'wheel.log'
    $before = 0
    if (Test-Path -LiteralPath $wheelLog) {
        $before = @(Sec-ReadShared $wheelLog 500 | Where-Object { $_ -match 'diag:' }).Count
    }

    # 抽屉用 FileRead(..., "UTF-8") 读，所以写 UTF-8 无 BOM（带 BOM 会让首字符变成 U+FEFF）
    [System.IO.File]::WriteAllText($summon, 'diag', (New-Object System.Text.UTF8Encoding($false)))

    $ok = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 250
        if (-not (Test-Path -LiteralPath $summon)) { $ok = $true; break }
    }
    if (-not $ok) {
        try { [System.IO.File]::Delete($summon) } catch { }
        throw ('summon.cmd 3.7 秒内没被消费（文件还在）—— 抽屉主循环卡住，或文件通道失效')
    }

    # 文件被吃掉了，再确认 diag 真的落了日志（防止"吃掉了但没执行"）
    $after = 0
    for ($i = 0; $i -lt 8; $i++) {
        Start-Sleep -Milliseconds 250
        $after = @(Sec-ReadShared $wheelLog 500 | Where-Object { $_ -match 'diag:' }).Count
        if ($after -gt $before) { break }
    }
    if ($after -le $before) {
        return @{ Status = 'warn'; Detail = 'summon.cmd 被消费了，但 wheel.log 里没看到新的 diag: 行（日志可能已轮转/写失败）' }
    }
    ('summon.cmd 被消费，wheel.log 新增 diag 快照（diag 行 ' + $before + ' → ' + $after + '）')
} -Hint '这条红了先看 wheel.log 有没有在增长；抽屉卡死时 Ctrl+Alt+D 也救不回桌面图标，需重启 Autostart 任务'

Test-Case RUN-012 '运行时' '滚轮桥热跟随（桥没在旧 hwnd 上打转）' medium {
    # 桥把抽屉的脚本窗口 hwnd 缓存成投递目标，抽屉重启后 hwnd 会变。
    # 改前必须手动 kill 掉桥再跑一次 start-all，忘了就出现「滚轮完全没反应」，
    # 而 wheel-bridge.log 里一直刷 post FAILED target=<旧hwnd>（日志看着像桥活着，其实投给死窗口）。
    # 改后桥每 5 秒 tick 和每次投递前都重读 wheel-bridge.hwnd，并丢掉已死的目标。
    # 这条用例只读文件、不碰钩子：beat 行里有 follows= 说明跑的是新代码，beat 的 target 应等于抽屉 announce 的 hwnd。
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    $log = Join-Path $inst 'wheel-bridge.log'
    $hwndFile = Join-Path $inst 'wheel-bridge.hwnd'
    if (-not (Test-Path -LiteralPath $log)) { return (Test-DshAbort) }
    $beats = @(Sec-ReadShared $log 400 | Where-Object { $_ -match 'beat ' })
    if ($beats.Count -eq 0) {
        return @{ Status = 'warn'; Detail = 'wheel-bridge.log 里没有 beat 行（桥没跑，或刚起来还没到第一个 5 秒 tick）' }
    }
    $last = $beats[-1].Trim()
    if ($last -notmatch 'follows=') {
        throw ('桥还在跑旧代码（beat 里没有 follows= 字段）：' + $last + ' → kill 掉 powershell 桥再跑一次 start-all，新代码才会热跟随')
    }
    $mFollow = [regex]::Match($last, 'follows=(\d+)')
    $mTarget = [regex]::Match($last, 'target=(\d+)')
    $mAlive = [regex]::Match($last, 'alive=(\d+)')
    $follows = if ($mFollow.Success) { $mFollow.Groups[1].Value } else { '?' }
    $beatTarget = if ($mTarget.Success) { [long]$mTarget.Groups[1].Value } else { 0 }
    $alive = if ($mAlive.Success) { $mAlive.Groups[1].Value } else { '?' }

    $fileHwnd = 0
    if (Test-Path -LiteralPath $hwndFile) {
        try { $raw = ([System.IO.File]::ReadAllText($hwndFile)).Trim() } catch { $raw = '' }
        if ($raw -match '^\d+$') { $fileHwnd = [long]$raw }
    }
    if ($fileHwnd -le 0) {
        return @{ Status = 'warn'; Detail = ('wheel-bridge.hwnd 空着或不是数字（抽屉还没 announce 成功）：beat=' + $last) }
    }
    if ($beatTarget -ne $fileHwnd) {
        # beat 是 60 秒一行、follow 是 5 秒一次 tick：抽屉刚重启时「已经跟随、但还没到下一个 beat」是
        # 合法窗口，不是故障（2026-11-09 实测误报：02:05:31 已写 `target: follow hwnd=1704044`，
        # 02:06:01 的 beat 才带上新目标，中间那次判据直接抛红）。所以先看「最后一次 beat 之后有没有 follow」。
        $all = @(Sec-ReadShared $log 400)
        $lastBeatIdx = -1
        for ($i = 0; $i -lt $all.Count; $i++) { if ($all[$i] -match 'beat ') { $lastBeatIdx = $i } }
        $followed = $false
        for ($i = $lastBeatIdx + 1; $i -lt $all.Count; $i++) {
            if ($all[$i] -match ('target: follow hwnd=' + $fileHwnd + '(?!\d)')) { $followed = $true; break }
        }
        if ($followed) {
            return ('桥已跟随到 ' + $fileHwnd + '（最后一次 beat 之后有 follow 行），下一个 beat 才会带上新目标；follows=' + $follows + ' alive=' + $alive)
        }
        $fileAge = ((Get-Date) - (Get-Item -LiteralPath $hwndFile).LastWriteTime).TotalSeconds
        $logAge = ((Get-Date) - (Get-Item -LiteralPath $log).LastWriteTime).TotalSeconds
        if ($fileAge -lt 30 -and $fileAge -lt $logAge) {
            # 抽屉刚 announce、桥还没走到下一个 tick：不是故障，别误报
            return @{ Status = 'warn'; Detail = ('抽屉 ' + [int]$fileAge + ' 秒前才 announce，桥还没等到下一个 tick：beat target=' + $beatTarget + '，文件=' + $fileHwnd) }
        }
        throw ('桥没跟随：beat target=' + $beatTarget + '，但 wheel-bridge.hwnd=' + $fileHwnd + '（最后一次 beat 之后也没有对应的 follow 行；跟随逻辑失效）')
    }
    ('桥热跟随正常：beat target = wheel-bridge.hwnd = ' + $fileHwnd + '，follows=' + $follows + ' alive=' + $alive)
} -Hint '红了先看 wheel-bridge.log 末尾：target=0/alive=0 说明抽屉没 announce（回 wheel.log 搜 announce 落盘失败）；没有 follows= 字段说明桥还在跑旧脚本，kill 掉重启一次'

Test-Case RUN-013 '运行时' 'log.js 会话正文通道可用' high {
    # 2026-11-05 起，桌面控制台不再把日志尾巴当纯文本刷，而是渲染成「我说的话 + DSH 的回答」。
    # 正文走 /log.js（一次 ≤60000 字符），/state.js 只给 sig 让页面判断要不要来拿。
    if (-not (Test-DshApiUp)) { return (Test-DshAbort) }
    $r = Invoke-DshHttp -Path '/log.js' -TimeoutMs 5000
    if (-not $r.Ok) { throw ('/log.js 请求失败：' + $r.Error) }
    if ($r.Status -ne 200) { throw ('/log.js 状态码 ' + $r.Status) }
    if ($r.ContentType -notmatch 'javascript') { throw ('/log.js Content-Type=' + $r.ContentType + '，应为 application/javascript') }
    $b = [string]$r.Body
    Assert-Match $b 'window\.__DSH_LOG\s*="' 'JSONP 赋值前缀'
    # 60KB 正文 + 转义余量：超过就说明 Get-LogText 的上限没生效，单线程代理会被拖死
    if ($b.Length -gt 70000) { throw ('/log.js 响应 ' + $b.Length + ' 字符，超过 60000 上限（页面会卡，代理也会排队）') }
    $st = [string](Invoke-DshHttp -Path '/state.js' -TimeoutMs 3000).Body
    $sig = Run-Prop $st 'sig'
    if ([string]::IsNullOrWhiteSpace($sig) -or $sig -eq '""') {
        # 日志文件不存在时 sig 是空串，属于正常（还没发过指令）
        return ('__DSH_LOG ' + $b.Length + ' 字符（' + $r.Ms + 'ms）；日志为空，sig 未生成')
    }
    ('__DSH_LOG ' + $b.Length + ' 字符（' + $r.Ms + 'ms）；sig=' + $sig)
} -Hint '红了先 curl http://127.0.0.1:17433/log.js 看回包；sig 一直不变说明 Get-LogSig 读不到 dsh-run.log（代理没权限或路径不对）'

Test-Case RUN-014 '运行时' 'wxmon 心跳新鲜（进程在且循环在转）' medium {
    # pid 只能证明进程还在；「进程在、循环不动」是这台机器上真实发生过的静默故障
    # （2026-11-24 冻 12 小时、2026-11-25 睡眠后延迟两分半），两种都只有心跳看得出来。
    # 阈值与 ensure-all 的采样段一致：900s（3 个周期）。机器刚恢复通电时按清晰度折算 ——
    # 睡眠期间心跳本来就写不出来，那不是故障。
    $inst = Get-DshInstall
    $hb = Join-Path $inst 'wxmon.hb'
    if (-not (Test-Path -LiteralPath $hb)) { throw '没有 wxmon.hb：采样进程从没写过心跳，ensure-all 判不出「进程在但不动」' }
    $raw = [System.IO.File]::ReadAllText($hb)
    if ($raw -notmatch 'ts=(\d{10,})') { throw ('wxmon.hb 内容不是 ts=<epoch毫秒>：' + $raw.Trim()) }
    $tsMs = [long]$Matches[1]
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if (($nowMs - $tsMs) -lt -120000) { throw ('wxmon.hb 的时间戳在未来 ' + [int](($tsMs - $nowMs) / 1000) + 's（时钟或写入逻辑有问题）') }
    $age = [int]((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalSeconds
    $limit = 900
    $awake = Get-DshAwake
    $awakeSec = if ($awake) { [int]$awake.Seconds } else { -1 }
    if ($awakeSec -ge 0 -and $awakeSec -lt $limit) {
        return ('心跳 ' + $age + 's 前；机器 ' + $awakeSec + 's 前才恢复通电（阈值 ' + $limit + 's 内不判）')
    }
    if ($age -gt $limit) {
        throw ('心跳已 ' + $age + 's 没更新（阈值 ' + $limit + 's）—— 进程在但循环停了，等 ensure-all 的采样段兜底' )
    }
    $pidTxt = ''
    try { $pidTxt = ([System.IO.File]::ReadAllText((Join-Path $inst 'wxmon.pid'))).Trim() } catch { }
    ('心跳 ' + $age + 's 前（阈值 ' + $limit + 's）；pid=' + $pidTxt)
} -Hint '心跳停了但进程还在 = 卡在某个调用里（wxmon.log 末行能看到卡在哪一步）；ensure-all 每 2 分钟按 900s 判一次并定点重拉'

Test-Case RUN-015 '运行时' 'hwmon 心跳新鲜（进程在且循环在转）' medium {
    # 与 RUN-014 同构：hwmon 每 2 秒写一次 hw-data.js，进程卡住时面板只是冻在最后一帧，
    # 而 pid 判活完全看不出来 —— 2026-11-26 起它每轮也写 hwmon.hb，ensure-all 的采样段
    # 按 180s（90 轮）判卡死并定点重拉。阈值在这里必须与那段一致。
    $inst = Get-DshInstall
    $hb = Join-Path $inst 'hwmon.hb'
    if (-not (Test-Path -LiteralPath $hb)) {
        throw '没有 hwmon.hb：hwmon 从没写过心跳（跑的还是旧脚本，或它根本没起），ensure-all 判不出「进程在但不动」'
    }
    $raw = [System.IO.File]::ReadAllText($hb)
    if ($raw -notmatch 'ts=(\d{10,})') { throw ('hwmon.hb 内容不是 ts=<epoch毫秒>：' + $raw.Trim()) }
    $tsMs = [long]$Matches[1]
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if (($nowMs - $tsMs) -lt -120000) { throw ('hwmon.hb 的时间戳在未来 ' + [int](($tsMs - $nowMs) / 1000) + 's（时钟或写入逻辑有问题）') }
    $age = [int]((Get-Date) - (Get-Item -LiteralPath $hb).LastWriteTime).TotalSeconds
    $limit = 180
    $awake = Get-DshAwake
    $awakeSec = if ($awake) { [int]$awake.Seconds } else { -1 }
    if ($awakeSec -ge 0 -and $awakeSec -lt $limit) {
        return ('心跳 ' + $age + 's 前；机器 ' + $awakeSec + 's 前才恢复通电（阈值 ' + $limit + 's 内不判）')
    }
    if ($age -gt $limit) {
        throw ('心跳已 ' + $age + 's 没更新（阈值 ' + $limit + 's = 2s 一轮 × 90）—— 进程在但循环停了，等 ensure-all 的采样段兜底')
    }
    $pidTxt = ''
    try { $pidTxt = ([System.IO.File]::ReadAllText((Join-Path $inst 'hwmon.pid'))).Trim() } catch { }
    ('心跳 ' + $age + 's 前（阈值 ' + $limit + 's）；pid=' + $pidTxt)
} -Hint '红了先看 hwmon.pid 的进程在不在、hwmon.ps1 里那段心跳写没写；ensure-all 每 2 分钟按 180s 判一次并定点重拉'

# ---------------------------------------------------------------- 启动路径唯一
# 2026-12-06：本机每次开机，启动链与抽屉都各跑了两遍。来源不是仓库里的代码，而是三条
# 历史自启项（都在 install.ps1 / uninstall.ps1 的管理范围之外，仓库里 grep 不到）：
#   ① HKCU\…\Run\DesktopPage   = AutoHotkey64.exe "DesktopPage.ahk"  → explorer 直拉抽屉，
#      绕过启动链「等 explorer 就绪 / 按顺序拉起」那两步；实测 AHK pid 25824 的父进程就是 explorer.exe
#   ② HKCU\…\Run\SessionGuard  = SessionGuard.exe                    → 守卫根本没有对应的计划任务
#      （项目地图 §2 一直写「由计划任务（登录）拉起」），卸载后它照样自启
#   ③ 启动文件夹\DesktopPage.vbs → wscript start-all.vbs             → 整条启动链再跑一遍
# 证据（本机）：start-all.log 每次开机两轮（12-06 21:03:25 / 21:06:51、12-05 3 分钟两轮、
#   11-26 1.7 分钟两轮）；wheel.log 每次开机两条 startup（21:03 state=unknown / 21:05 state=hidden）；
#   启动链的抽屉段同一时刻还自己拉了一份（21:03:42 落「drawer: alive」= 走的是「我拉起来的」分支）。
# 后果：抽屉在登录后 2 分钟被 #SingleInstance Force 顶掉重建一次（§8-32 的「两份并存」形态），
#   111 个图标白重算一遍；两边交替 announce 时滚轮可能落到旧 hwnd。
# 这里只报 warn：删掉它们属于「改用户自启配置」，按铁律需人确认，用例不做任何删除。
Test-Case RUN-016 '运行时健康' '启动路径唯一：机器上没有绕过启动链的第二条自启' low {
    $inst = Get-DshInstall
    $bad = @()

    # ① + ② 注册表 Run 键：本系统的进程不该由 explorer 直接拉起
    foreach ($h in @(
            @('HKCU', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'),
            @('HKLM', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'),
            @('HKLM32', 'HKLM:\Software\Wow6432Node\Microsoft\Windows\CurrentVersion\Run'))) {
        if (-not (Test-Path -LiteralPath $h[1])) { continue }
        $k = Get-Item -LiteralPath $h[1]
        foreach ($n in @($k.GetValueNames())) {
            $v = [string]$k.GetValue($n, '', 'DoNotExpandEnvironmentNames')
            if ($v -match '(?i)DesktopPage\.ahk|DesktopPage\\AutoHotkey64\.exe|SessionGuard\.exe') {
                $bad += ('注册表 ' + $h[0] + '\Run\' + $n + '（' + $v + '）')
            }
        }
    }

    # ③ 启动文件夹里调用启动链的脚本（.vbs 可能是 UTF-16，也可能像本机这样是无 BOM 的 UTF-8）
    $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    if (Test-Path -LiteralPath $startupDir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $startupDir -File -ErrorAction SilentlyContinue)) {
            if ($f.Extension -notin @('.vbs', '.cmd', '.bat', '.ps1')) { continue }
            $txt = ''
            try {
                $b = [System.IO.File]::ReadAllBytes($f.FullName)
                $txt = if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { [System.Text.Encoding]::Unicode.GetString($b) } else { [System.Text.Encoding]::UTF8.GetString($b) }
                $txt = $txt.TrimStart([char]0xFEFF)
            } catch { }
            if ($txt -match '(?i)start-all\.vbs|DesktopPage\.ahk|AutoHotkey64\.exe') {
                $bad += ('启动文件夹 ' + $f.Name + '（调用启动链）')
            }
        }
    }

    # 补充证据：开机后 10 分钟内启动链跑了两轮 = 有人在计划任务之外又跑了一遍
    $log = Join-Path $inst 'start-all.log'
    if (Test-Path -LiteralPath $log) {
        $b = [System.IO.File]::ReadAllBytes($log)
        $txt = if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { [System.Text.Encoding]::Unicode.GetString($b) } else { [System.Text.Encoding]::UTF8.GetString($b) }
        $txt = $txt.TrimStart([char]0xFEFF)
        # UTF-16 的 BOM（U+FEFF）会挂在第一行头上，不剥掉的话「第一行正好是轮次行」会被 ^ 锚点漏掉（沙箱首跑就抓到了）
        $boot = $null
        try { $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { }
        $rounds = @()
        foreach ($line in ($txt -split [string][char]10)) {
            $m = [regex]::Match($line, '^(\d{4})-(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2}):(\d{2})\s+start: appDir=')
            if (-not $m.Success) { continue }
            try {
                $rounds += , (New-Object DateTime ([int]$m.Groups[1].Value), ([int]$m.Groups[2].Value), ([int]$m.Groups[3].Value),
                    ([int]$m.Groups[4].Value), ([int]$m.Groups[5].Value), ([int]$m.Groups[6].Value))
            } catch { }
        }
        if ($boot -and $rounds.Count -ge 2) {
            $after = @($rounds | Where-Object { $_ -ge $boot.AddSeconds(-30) -and $_ -le $boot.AddSeconds(600) })
            if ($after.Count -ge 2) {
                $bad += ('开机后 10 分钟内启动链跑了 ' + $after.Count + ' 轮（' + (($after | ForEach-Object { $_.ToString('HH:mm:ss') }) -join ' / ') + '）')
            }
        }
    }

    if ($bad.Count -gt 0) {
        return @{ Status = 'warn'; Detail = ('有 ' + $bad.Count + ' 条绕过启动链的自启路径：' + ($bad -join '；') + ' —— 需人确认后再删') }
    }
    ('Run 键 / 启动文件夹里没有本系统的第二自启项，开机后启动链也只跑了一轮')
} -Hint '这是「改用户自启配置」，需人确认：删 Run 键 DesktopPage 与 SessionGuard、把启动文件夹的 DesktopPage.vbs 移走（不要直接删，先备份）。删前确认 guard 有别的拉起路径（目前只有 ensure-all 2 分钟自愈），详见项目地图 §8-46'

# ---------------------------------------------------------------- 兜底巡检自己有没有在转
# 2026-12-08：查「谁看着看门狗」时发现，整条自愈链唯一的定时驱动 —— 计划任务 `DesktopPage Ensure`
# （每 2 分钟跑一次 ensure-all.vbs）—— 既没有心跳、也只在「动手」时才写一行日志，而 verify.ps1 的
# 任务段只看「存在且已启用」。于是它一旦停摆（被禁用 / 调度设置把它挡在电池之外 / 注册丢了），
# 抽屉、代理、看门狗、两个采样、滚轮桥、dock 宿主、游戏守卫全都不会被补，屏幕上什么都不会变，
# 所有自检照样报绿 —— 与本系统历来那批「静默故障」同族，只是这次坏在驱动者身上。
# 本机证据（2026-12-08）：这台是笔记本（Win32_Battery 有电池、BatteryStatus=2 = 正在用交流电），
#   而任务设置是 DisallowStartIfOnBatteries=True / StopIfGoingOnBatteries=True / StartWhenAvailable=False
#   （`schtasks /create` 的默认值，install.ps1 建任务时没有归一），对照 `DesktopPage Autostart` 三个都是反的。
#   也就是说：一拔电源，兜底巡检不再启动，而自检只会说「已注册（Ready）」。
# 判据分两半：①装机侧 —— install.ps1 建完任务必须用 Set-ScheduledTask 归一（换台笔记本装不能带同一个洞）；
#   ②运行侧 —— 本机任务的上次运行时间 / 结果码 / 调度设置。
Test-Case RUN-017 '运行时健康' '兜底巡检自己在转吗：计划任务真的在跑、拔掉电源也不会停' low {
    $bad = @()
    $notes = @()

    # ① 装机侧：schtasks 默认「只在交流电下启动」，install.ps1 必须把两个任务的设置归一
    $installTxt = Read-Raw (Join-Path (Get-DshRoot) 'install.ps1')
    if ($installTxt -notmatch 'Set-ScheduledTask') { $bad += 'install.ps1 建完任务后没有归一调度设置（schtasks 默认「只在交流电下启动」）' }
    if ($installTxt -notmatch '\-AllowStartIfOnBatteries') { $bad += 'install.ps1 的归一里没有 -AllowStartIfOnBatteries（笔记本一拔电就整链停摆）' }
    if ($installTxt -notmatch '\-StartWhenAvailable') { $bad += 'install.ps1 的归一里没有 -StartWhenAvailable（错过的轮次不补跑）' }

    # ② 运行侧：本机任务
    $t = Get-ScheduledTask -TaskName 'DesktopPage Ensure' -ErrorAction SilentlyContinue
    if (-not $t) {
        $notes += '本机没有 DesktopPage Ensure 任务（-SkipTask 安装 / 还没安装），只验了装机侧'
    } else {
        if ($t.State -eq 'Disabled') { $bad += '任务已被禁用（兜底巡检不再运行）' }
        $ti = $null
        try { $ti = $t | Get-ScheduledTaskInfo } catch { }
        if ($ti) {
            if ($ti.LastTaskResult -ne 0 -and $ti.LastTaskResult -ne 267009) {
                if ($ti.LastTaskResult -eq 267011) { $notes += '任务从没跑过（267011）' }
                else { $bad += ('上次运行结果 = ' + $ti.LastTaskResult + '（既不是 0 也不是「正在运行」）') }
            }
            if ($ti.LastRunTime -and $ti.LastRunTime.Year -gt 2000) {
                $ageSec = [int](((Get-Date) - $ti.LastRunTime).TotalSeconds)
                $awake = Get-DshAwake
                $awakeSec = -1
                if ($awake) { $awakeSec = [int]$awake.Seconds }
                if ($awakeSec -ge 0 -and $ageSec -gt ($awakeSec + 300)) {
                    # 这段间隔比机器这一轮清醒的时间还长 ⇒ 中间在睡，不算停摆（与 RES-029 同一条可证伪判据）
                    $notes += ('上次运行 ' + $ti.LastRunTime.ToString('MM-dd HH:mm') + '，比机器这轮清醒的时间还早（中间在睡，不判）')
                } elseif ($ageSec -gt 900) {
                    $wokeTxt = '清醒时长读不到'
                    if ($awakeSec -ge 0) { $wokeTxt = ('机器已清醒 ' + [int]($awakeSec / 60) + ' 分钟') }
                    $bad += ('上次运行 ' + $ti.LastRunTime.ToString('MM-dd HH:mm') + '（' + [int]($ageSec / 60) + ' 分钟前，' + $wokeTxt + '）—— 每 2 分钟一轮的任务 15 分钟没动，兜底巡检停了')
                } else {
                    $notes += ('上次运行 ' + $ageSec + 's 前，结果 ' + $ti.LastTaskResult)
                }
            }
        } else { $notes += '读不到任务的上次运行信息' }
        if ($t.Settings.DisallowStartIfOnBatteries) { $bad += '调度设置「只在交流电下启动」= 拔掉电源后整条自愈链停摆' }
        if (-not $t.Settings.StartWhenAvailable) { $notes += '调度设置「错过的轮次不补跑」（睡醒后要等到下一个整 2 分钟）' }
    }

    if ($bad.Count -gt 0) { return @{ Status = 'warn'; Detail = (($bad -join '；') + ' —— 需人确认 / 重跑 install.ps1（见项目地图 §8-48）') } }
    ('装机侧已归一（电池也启动 / 错过补跑）；本机任务：' + ($notes -join '；'))
} -Hint '自愈链的定时驱动只有 `DesktopPage Ensure` 一个，它停了抽屉/代理/看门狗/两个采样/滚轮桥/宿主都不会被补，而它们各自只在「动手」时才写日志。修法：`Set-ScheduledTask -TaskName ''DesktopPage Ensure'' -Settings (New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries)`（install.ps1 已归一），被禁用则先启用；详见项目地图 §8-48'

# ---------------------------------------------------------------- 启动链任务本身起得来吗
# 2026-12-09：12-08 补的 `RUN-017` 只盯了「兜底巡检在不在转」（`DesktopPage Ensure`），
# 登录那一半没人看。`DesktopPage Autostart` 是整条链唯一的入口：它被禁用 / 触发器被关 /
# 动作指向的文件没了（仓库或安装目录搬过家）/ 调度退回「只在交流电下启动」，登录后屏幕上
# 什么都不会变，而 `verify.ps1` 的任务段只会说「已注册（Ready）」—— 与 12-08 那条同族，
# 只是坏在「入口」而不是「驱动者」身上。
# 本机实测两处不对称（取路径的正则必须两个都认）：`Autostart` 的参数带引号
# （`wscript.exe "…\start-all.vbs"`），`Ensure` 不带（`wscript.exe C:\…\ensure-all.vbs`）。
# 只报 warn（low）：这些值改的是用户计划任务，宿主机状态不该让回归测试翻红。
Test-Case RUN-018 '运行时健康' '登录启动链本身起得来吗：没被禁用、触发器开着、动作指向的文件还在' low {
    $bad = @()
    $notes = @()
    foreach ($spec in @(
        @{ Name = 'DesktopPage Autostart'; Expect = 'start-all\.vbs';  What = '登录启动链' },
        @{ Name = 'DesktopPage Ensure';    Expect = 'ensure-all\.vbs'; What = '兜底巡检' }
    )) {
        $t = $null
        try { $t = Get-ScheduledTask -TaskName $spec.Name -ErrorAction Stop } catch { }
        if (-not $t) { $notes += ($spec.What + ' 任务不在（-SkipTask 安装 / 还没装）'); continue }
        if ($t.State -eq 'Disabled') { $bad += ($spec.Name + ' 已被禁用 —— 它永远不会被叫醒') }

        # 动作指向的落地文件：搬过家 = 任务还在、每次触发都静默失败（退出码 2），自检照样报「已注册」
        $argText = (@($t.Actions | ForEach-Object { [string]$_.Arguments }) -join ' ')
        $m = [regex]::Match($argText, '(?i)([A-Za-z]:\\[^"]*?\.vbs)')
        if ($m.Success) {
            $vbs = $m.Groups[1].Value
            $want = ($spec.Expect -replace '\\', '')
            if (-not (Test-Path -LiteralPath $vbs)) {
                $bad += ($spec.Name + ' 的动作指向 ' + $vbs + '，该文件不存在 —— 每次触发都当场失败')
            } elseif ([IO.Path]::GetFileName($vbs) -notmatch $spec.Expect) {
                $bad += ($spec.Name + ' 现在跑的是 ' + [IO.Path]::GetFileName($vbs) + '，不是 ' + $want)
            }
        } else {
            $notes += ($spec.Name + ' 的动作里读不到 .vbs 路径（' + $argText.Trim() + '）')
        }

        if ($t.Settings.DisallowStartIfOnBatteries) { $bad += ($spec.Name + ' 设置「只在交流电下启动」') }
        if ($t.Settings.StopIfGoingOnBatteries) { $bad += ($spec.Name + ' 设置「切到电池就停」 —— 启动链可能被打断') }
        $live = @($t.Triggers | Where-Object { $_.Enabled })
        if ($live.Count -eq 0) { $bad += ($spec.Name + ' 一个启用的触发器都没有（任务在、永远不触发）') }
    }

    # 登录链上一次到底是成功还是失败（0 / 正在运行 / 从没跑过之外都算坏）
    $ta = $null
    try { $ta = Get-ScheduledTask -TaskName 'DesktopPage Autostart' -ErrorAction Stop } catch { }
    if ($ta) {
        $ti = $null
        try { $ti = $ta | Get-ScheduledTaskInfo } catch { }
        if ($ti) {
            if (@(0, 267009, 267011) -notcontains $ti.LastTaskResult) {
                $bad += ('DesktopPage Autostart 上次运行结果 = ' + $ti.LastTaskResult + '（0 = 成功 / 267009 = 正在运行 / 267011 = 从没跑过，其余都算失败）')
            }
            if ($ti.LastRunTime -and $ti.LastRunTime.Year -gt 2000) {
                $notes += ('登录链上次运行 ' + $ti.LastRunTime.ToString('MM-dd HH:mm'))
            }
        }
    }

    if ($bad.Count -gt 0) { return @{ Status = 'warn'; Detail = (($bad -join '；') + ' —— 需人确认 / 重跑 install.ps1（见项目地图 §8-48）') } }
    $ok = '两个任务都没被禁用、触发器都开着、动作指向的文件都在、调度里没有电池限制'
    if ($notes.Count -gt 0) { $ok += '；' + ($notes -join '；') }
    $ok
} -Hint '登录启动链断了没有任何东西能救（它自己就是唯一的入口）：`Get-ScheduledTask -TaskName ''DesktopPage Autostart'' | Select State,@{n=''动作'';e={$_.Actions.Arguments}}` 看动作路径在不在，`Set-ScheduledTask` 归一调度设置，被禁用就 `Enable-ScheduledTask`；重装走 `install.ps1` 会一并归一。详见项目地图 §8-48'
