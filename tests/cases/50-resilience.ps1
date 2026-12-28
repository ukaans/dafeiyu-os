#requires -Version 5.1
<#
  50-resilience.ps1 —— 健壮性与容量
  这套系统是"长期常驻"的：一次泄漏不会立刻炸，但跑一周就会变成
  「面板莫名其妙不更新」「点图标排进队列」这类找不到原因的毛病。
  这一组专门看"时间维度"上的风险：日志会不会涨爆、队列会不会堵死、
  备份会不会堆成山、看门狗是不是在反复杀进程。
#>

function Res-ReadLog([string]$path, [int]$maxLines = 300) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        # start-all.log 是 UTF-16（vbs 写的），其余是 UTF-8：按 BOM 判
        $b = Read-FirstBytes $path 2
        $enc = if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { [System.Text.Encoding]::Unicode } else { [System.Text.Encoding]::UTF8 }
        # 重试：AHK 每次 FileAppend 都会短暂独占这些日志（share 权限给得很小），
        # 读的时候正撞上就是「正由另一进程使用」。撞上要重读，不能当成判据失败（2026-11-25）。
        $fs = $null
        for ($try = 0; $try -lt 8; $try++) {
            try { $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite'); break }
            catch { Start-Sleep -Milliseconds 80 }
        }
        if (-not $fs) { return @() }
        try {
            $sr = New-Object System.IO.StreamReader($fs, $enc)
            $all = $sr.ReadToEnd(); $sr.Dispose()
        } finally { $fs.Dispose() }
        $lines = @($all -split "`r?`n" | Where-Object { $_ -ne '' })
        if ($lines.Count -gt $maxLines) { $lines = @($lines[($lines.Count - $maxLines)..($lines.Count - 1)]) }
        return $lines
    } catch { return @() }
}

function Res-Size([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return -1 }
    return (Get-Item -LiteralPath $path).Length
}

# 采样进程（hwmon / wxmon）的进程年龄：<pid>.pid 里的 pid 还活着就返回秒数，否则 -1。
# 用途：分辨「数据过期是因为进程刚起、还没走完一轮」和「进程一直在、就是不动了」。
function Res-SamplerAge([string]$inst, [string]$name) {
    try {
        $pf = Join-Path $inst ($name + '.pid')
        if (-not (Test-Path -LiteralPath $pf)) { return -1 }
        $v = ([System.IO.File]::ReadAllText($pf)).Trim()
        if ($v -notmatch '^\d+') { return -1 }
        $pr = Get-Process -Id ([int](($v -split '\|')[0])) -ErrorAction SilentlyContinue
        if (-not $pr) { return -1 }
        return [int]((Get-Date) - $pr.StartTime).TotalSeconds
    } catch { return -1 }
}

function Res-KB([long]$b) { return ([math]::Round($b / 1KB, 1).ToString() + 'KB') }

Test-Case RES-001 '健壮' '无轮转的日志会无限增长' medium {
    $inst = Get-DshInstall
    $root = Get-DshRoot
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    $watch = @(
        @{ File = 'wheel.log'; Writer = 'drawer\DesktopPage.ahk' }
        @{ File = 'dsh-run.log'; Writer = 'drawer\dsh-agent.ps1' }
    )
    $rows = @()
    $big = @()
    foreach ($w in $watch) {
        $sz = Res-Size (Join-Path $inst $w.File)
        if ($sz -lt 0) { continue }
        $rows += ($w.File + '=' + (Res-KB $sz))
        if ($sz -gt 1MB) { $big += ($w.File + ' 已 ' + (Res-KB $sz)) }
    }
    # 尺寸只是"有没有爆"的证据；真正的判据是"写入方有没有轮转逻辑"——
    # 一个刚建的空日志也满足尺寸要求，但那不代表它有上限。
    $noCap = @()
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    if ($ahk -notmatch 'WPLOG_MAX') { $noCap += 'wheel.log 没有尺寸阈值（WPLOG_MAX）' }
    elseif ($ahk -notmatch 'FileMove\(wpath,\s*wpath\s*"\.1"') { $noCap += 'wheel.log 有阈值但没做 FileMove 轮转' }
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $rotDirect = ($agent -match 'Move-Item[^\r\n]*\$logFile[^\r\n]*-Force')
    $rotLoop = (($agent -match '@\(\$logFile[^\r\n]*\)') -and ($agent -match 'Move-Item[^\r\n]*\$f[^\r\n]*-Force'))
    if (-not ($rotDirect -or $rotLoop)) { $noCap += 'dsh-run.log 没有轮转（Start-Run 里缺 Move-Item $logFile .1，或循环版 @($logFile,$errFile)）' }
    if ($big.Count -gt 0) { throw ($big -join '、' + ' —— 超过 1MB，长期运行会把磁盘和读取速度拖住') }
    if ($noCap.Count -gt 0) {
        return @{ Status = 'warn'; Detail = (($rows -join '，') + ' —— ' + ($noCap -join '；')) }
    }
    if ($rows.Count -eq 0) { return '两份日志都还没生成（轮转逻辑已在位）' }
    (($rows -join '，') + ' —— 均为 256KB 轮转（超限改名 .1，不删文件）')
} -Hint '给 wheel.log / dsh-run.log 加 256KB 轮转（照 AuditLog 的写法：字节累加 + FileMove 改名）'

Test-Case RES-002 '健壮' '有上限的日志未超限' medium {
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    $bad = @()
    $rows = @()
    foreach ($c in @(
            @{ File = 'dsh-agent.log'; Limit = 262144 }
            @{ File = 'agent-watch.log'; Limit = 262144 }
            @{ File = 'ensure-all.log'; Limit = 262144 }
            @{ File = 'dock-add-host.log'; Limit = 262144 }
            @{ File = 'hwmon.log'; Limit = 262144 }
            @{ File = 'audit.log'; Limit = 2097152 }
        )) {
        $sz = Res-Size (Join-Path $inst $c.File)
        if ($sz -lt 0) { continue }
        $rows += ($c.File + '=' + (Res-KB $sz))
        if ($sz -gt $c.Limit) { $bad += ($c.File + ' ' + (Res-KB $sz) + ' > 上限 ' + (Res-KB $c.Limit)) }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '、' + ' —— 上限逻辑没生效') }
    ($rows -join '，')
} -Hint '上限判断要在每次追加前做；轮转用 FileMove 覆盖（本机安全策略会拦 Remove-Item）'

Test-Case RES-003 '健壮' '安装目录备份文件没堆成山' low {
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return (Test-DshAbort) }
    $baks = @(Get-ChildItem -LiteralPath $inst -File | Where-Object { $_.Name -match '\.bak' })
    if ($baks.Count -eq 0) { return '没有备份残留' }
    $tot = ($baks | Measure-Object -Property Length -Sum).Sum
    $names = ($baks | Sort-Object Length -Descending | Select-Object -First 3 | ForEach-Object { $_.Name }) -join '、'
    if ($baks.Count -gt 8) {
        return @{ Status = 'warn'; Detail = ($baks.Count.ToString() + ' 个备份共 ' + (Res-KB $tot) + '，最大的：' + $names + ' —— 该清理了') }
    }
    ($baks.Count.ToString() + ' 个备份共 ' + (Res-KB $tot))
} -Hint '保留最近 2 份即可；旧备份放 _backup_日期\ 而不是安装目录'

Test-Case RES-004 '健壮' '启动队列没有残留' high {
    $q = Join-Path (Get-DshInstall) 'launch-queue.txt'
    if (-not (Test-Path -LiteralPath $q)) { return '队列文件不存在（无残留）' }
    $sz = (Get-Item -LiteralPath $q).Length
    if ($sz -gt 0) {
        throw ('launch-queue.txt 有 ' + $sz + 'B 残留 —— 代理/看门狗都没在消费，用户看到的是「点图标弹已排入启动队列」')
    }
    '队列文件存在但为空（正常）'
} -Hint '队列由 ensure-all 每 2 分钟消费一次；有残留先看 agent-watch.log 是不是在反复杀代理'

Test-Case RES-005 '健壮' '数据落盘使用原子替换' medium {
    $root = Get-DshRoot
    $bad = @()

    # PowerShell 侧：WriteAllText 到 *.tmp → Move-Item -Force 覆盖（Move-Item 同卷是改名，原子）
    $hw = Read-Raw (Join-Path $root 'drawer\hwmon.ps1')
    if ($hw -notmatch 'hw-data\.tmp') { $bad += 'hwmon.ps1 没写 tmp 文件' }
    elseif ($hw -notmatch 'Move-Item[^\r\n]*-Destination\s+\$outFile[^\r\n]*-Force') { $bad += 'hwmon.ps1 没把 tmp 原子覆盖到 hw-data.js' }

    $wx = Read-Raw (Join-Path $root 'drawer\wxmon.ps1')
    if ($wx -notmatch 'wx-data\.tmp') { $bad += 'wxmon.ps1 没写 tmp 文件' }
    elseif ($wx -notmatch 'Move-Item[^\r\n]*-Destination\s+\$outFile[^\r\n]*-Force') { $bad += 'wxmon.ps1 没把 tmp 原子覆盖到 wx-data.js' }

    # 2026-12-20 再补一处：wxmon 的 wx-loc.json（天气城市缓存）原来是 WriteAllText 直写 ——
    # 先截成 0 字节再补齐，撞上 Load-Loc（启动时 + 每 15 分钟缓存过期时）读到空/半截就当没缓存，退回 IP 重解析；
    # 与 wx-data.js / hw-data.js 同一套判据：必须 tmp + Move-Item -Force 原子覆盖，不许再直写 $locFile。
    if ($wx -notmatch 'Move-Item[^\r\n]*\$locFile[^\r\n]*-Force') { $bad += 'wxmon.ps1 的 Save-Loc 没把 wx-loc.json 原子覆盖（Move-Item -Force）' }
    if ($wx -match 'WriteAllText\(\s*\$locFile\b') { $bad += 'wxmon.ps1 还在直写 wx-loc.json（WriteAllText）' }

    # AHK 侧：FileAppend(tmp) → FileMove(tmp, path, 1)
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    if ($ahk -notmatch 'FileMove\(tmp,\s*path,\s*1\)') { $bad += 'DesktopPage.ahk 缺 tmp+FileMove 原子写' }

    # 代理侧三份「用户能看见的」数据：todo.txt（抽屉读）、todo-data.js（壁纸 <script> 加载）、
    # dock.txt（AHK 与代理共读）。直接 WriteAllText 会有一瞬文件是空/半个，
    # 撞上就是「待办空一片 / 快捷启动少几项」——2026-11-05 夜间补齐。
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    foreach ($pair in @(
            @{ Name = 'todo.txt'; Tmp = '\$todoTxt\s*\+\s*''\.tmp'''; Dst = 'Destination\s+\$todoTxt' }
            @{ Name = 'todo-data.js'; Tmp = '\$todoJs\s*\+\s*''\.tmp'''; Dst = 'Destination\s+\$todoJs' }
            @{ Name = 'dock.txt'; Tmp = '\$dockFile\s*\+\s*''\.tmp'''; Dst = 'Destination\s+\$dockFile' }
        )) {
        if ($agent -notmatch $pair.Tmp) { $bad += ('dsh-agent.ps1 写 ' + $pair.Name + ' 没走 tmp') }
        elseif ($agent -notmatch ('Move-Item[^\r\n]*' + $pair.Dst + '[^\r\n]*-Force')) { $bad += ('dsh-agent.ps1 写 ' + $pair.Name + ' 没做原子覆盖') }
    }

        # 2026-11-28 补：dock-add-host.ps1（快捷启动栏的「添加」宿主）也是 dock.txt 的写者。
    # 它原来是 WriteAllLines 直写 —— 先把文件截成 0 字节再补齐，而 dock.txt 被代理的 Get-Dock
    # （每次 /dock.js 都读，壁纸左侧 6 格）与 /launchpath.gif 的白名单共读，撞上就是「快捷启动少几项」；
    # dock-add.state 同理，代理每轮 /dock.js 都读它判「选择框还开着」，读到空就把 busy 判成 0。
    # （AHK 里那句「dock.txt 只有代理 Save-Dock 一个写者」在 2026-11-28 之前是错的，注释已订正。）
    $dh = Read-Raw (Join-Path $root 'drawer\dock-add-host.ps1')
    if ($dh -notmatch 'function Write-Atomic') { $bad += 'dock-add-host.ps1 没有 Write-Atomic（tmp + 原子覆盖）' }
    elseif ($dh -notmatch 'Move-Item[^\r\n]*-Destination\s+\$path[^\r\n]*-Force') { $bad += 'dock-add-host.ps1 的 Write-Atomic 没做原子覆盖（Move-Item -Force）' }
    if ($dh -match 'WriteAllLines\(\s*\$dock') { $bad += 'dock-add-host.ps1 还在直写 dock.txt（WriteAllLines）' }
    if ($dh -match 'WriteAllText\(\s*\$state') { $bad += 'dock-add-host.ps1 还在直写 dock-add.state（WriteAllText）' }

    # 活体（函数级）：把 Write-Atomic 取出来在临时目录真跑一次。
    # 静态判据只看「是不是按格式写的」，行为要真验 —— 这也是本轮改动的运行时证据：
    # 真实写入路径要先弹「选择程序」框，夜间不可能走（会惊扰用户），只能函数级验。
    $mFn = [regex]::Match($dh, '(?s)function Write-Atomic.*?\r?\n\}')
    if (-not $mFn.Success) { $bad += 'dock-add-host.ps1 里取不出 Write-Atomic 函数体（行为段无法验证）' }
    else {
        $tmpA = Join-Path $env:TEMP ('dsh_atomic_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $tmpA -Force)
        try {
            . ([scriptblock]::Create($mFn.Value))
            $fpA = Join-Path $tmpA 'dock.txt'
            [System.IO.File]::WriteAllText($fpA, "old|old|old.png`r`n", (New-Object System.Text.UTF8Encoding($false)))
            Write-Atomic $fpA "a|A|a.png`r`nb|B|b.png`r`n"
            $gotA = [System.IO.File]::ReadAllText($fpA, [System.Text.Encoding]::UTF8)
            if ($gotA -ne "a|A|a.png`r`nb|B|b.png`r`n") { $bad += ('Write-Atomic 没把内容换掉（读到 ' + $gotA.Trim() + '）') }
            if (Test-Path -LiteralPath ($fpA + '.tmp')) { $bad += 'Write-Atomic 留下了 .tmp（说明是复制而不是改名覆盖）' }
            # 目标文件不存在时也要建得出来：第一次加项时 dock.txt 可能还没有
            $fpB = Join-Path $tmpA 'dock2.txt'
            Write-Atomic $fpB "x|X|x.png`r`n"
            if (-not (Test-Path -LiteralPath $fpB)) { $bad += 'Write-Atomic 建不出新文件（dock.txt 不存在时第一次加项会丢）' }
            elseif (([System.IO.File]::ReadAllText($fpB, [System.Text.Encoding]::UTF8)) -ne "x|X|x.png`r`n") { $bad += 'Write-Atomic 建新文件时内容不对' }
        } catch { $bad += ('Write-Atomic 活体跑挂了：' + $_.Exception.Message) }
        finally { try { [System.IO.Directory]::Delete($tmpA, $true) } catch { } }
    }
    # wx-loc.json 活体（2026-12-20）：把 Save-Loc 取出来在临时目录真跑一次 —— 写得进、读得回、不留 .tmp
    $mSL = [regex]::Match($wx, '(?s)function Save-Loc\([^)]*\)\s*\{.*?\r?\n\}')
    if (-not $mSL.Success) { $bad += 'wxmon.ps1 里取不出 Save-Loc 函数体（行为段无法验证）' }
    else {
        $tmpW = Join-Path $env:TEMP ('dsh_saveloc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $tmpW -Force)
        try {
            $locF = Join-Path $tmpW 'wx-loc.json'
            $sbW = [scriptblock]::Create('$locFile = ''' + $locF + '''; ' + $mSL.Value + '; Save-Loc @{ city = ''广州''; lat = 23.1; lon = 113.3; src = ''windows+nominatim'' }')
            & $sbW
            if (-not (Test-Path -LiteralPath $locF)) { $bad += 'Save-Loc 活体没写出 wx-loc.json' }
            else {
                $jo = [System.IO.File]::ReadAllText($locF, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ($jo.city -ne '广州' -or -not $jo.ts) { $bad += ('Save-Loc 写出的内容不对：' + [System.IO.File]::ReadAllText($locF)) }
            }
            if (Test-Path -LiteralPath ($locF + '.tmp')) { $bad += 'Save-Loc 留下了 wx-loc.json.tmp（说明是复制而不是改名覆盖）' }
        } catch { $bad += ('Save-Loc 活体跑挂了：' + $_.Exception.Message) }
        finally { try { [System.IO.Directory]::Delete($tmpW, $true) } catch { } }
    }

    # 2026-12-22 补：items.tsv（抽屉图标清单）的整份重写还是 WriteAllLines 直写 ——
    # Build-IconCache 全量模式先截成 0 字节再补齐，而 AHK 的 LoadItems() / dock-add-host 的查图标
    # 都在读它；撞上就是「抽屉只剩系统项」或「加项拿不到图标名」（两处都静默不报错）。
    # 全量重写必须 tmp + Move-Item -Force；-AddPath 只追加单行、不截断整个文件，不在此列。
    $bic = Read-Raw (Join-Path $root 'drawer\Build-IconCache.ps1')
    if ($bic -match 'WriteAllLines\(\s*\$tsv\b') { $bad += 'Build-IconCache.ps1 还在直写 items.tsv（WriteAllLines）' }
    if ($bic -notmatch '\$tsvTmp\s*=\s*\$tsv\s*\+\s*''\.tmp''') { $bad += 'Build-IconCache.ps1 没写 items.tsv 的 tmp 文件' }
    elseif ($bic -notmatch 'Move-Item[^\r\n]*\$tsvTmp[^\r\n]*\$tsv[^\r\n]*-Force') { $bad += 'Build-IconCache.ps1 没把 tmp 原子覆盖到 items.tsv（Move-Item -Force）' }

    # 备用单次版选择框 dock-add.ps1（主链走 dock-add-host）也写 dock.txt，原来同样是 WriteAllLines 直写；
    # 与宿主 / Save-Dock 同一套 tmp + Move-Item -Force 原子覆盖。
    $da = Read-Raw (Join-Path $root 'drawer\dock-add.ps1')
    if ($da -match 'WriteAllLines\(\s*\$dock\s*,') { $bad += 'dock-add.ps1 还在直写 dock.txt（WriteAllLines）' }
    if ($da -notmatch 'Move-Item[^\r\n]*\$tmp[^\r\n]*\$dock[^\r\n]*-Force') { $bad += 'dock-add.ps1 没把 tmp 原子覆盖到 dock.txt（Move-Item -Force）' }

    # 2026-12-24 补：热重载令牌 page-reload.txt（Invoke-ReloadGif）还是 WriteAllText 直写；
    # 同族还扫出三处端口 / 进度生成物也是直写：代理的 agent-port.txt、media-pos.json（网易云进度），
    # 以及 install.ps1 的 agent-port.txt / port.js（§5 早就写着「变了 tmp + Move-Item」，代码只对代理侧
    # 的 port.js 做到了）。四处一起收紧：不许直写目标文件、必须 tmp + Move-Item -Force。
    $rgBody = [regex]::Match($agent, '(?s)function Invoke-ReloadGif\([^)]*\)\s*\{.*?\r?\n\}').Value
    if (-not $rgBody) { $bad += 'dsh-agent.ps1 里取不出 Invoke-ReloadGif 函数体' }
    else {
        if ($rgBody -match 'WriteAllText\(\s*\$reloadFile\s*,') { $bad += 'dsh-agent.ps1 的 Invoke-ReloadGif 还在直写 page-reload.txt（WriteAllText）' }
        if ($rgBody -notmatch '\$reloadFile\s*\+\s*''\.tmp''') { $bad += 'Invoke-ReloadGif 没写 page-reload.txt 的 tmp 文件' }
        elseif ($rgBody -notmatch 'Move-Item[^\r\n]*\$reloadFile[^\r\n]*-Force') { $bad += 'Invoke-ReloadGif 没把 tmp 原子覆盖到 page-reload.txt（Move-Item -Force）' }
    }
    if ($agent -match 'WriteAllText\(\s*\$pf\s*,\s*\$pv') { $bad += 'dsh-agent.ps1 还在直写 agent-port.txt（WriteAllText）' }
    if ($agent -notmatch 'Move-Item[^\r\n]*\$pf[^\r\n]*-Force') { $bad += 'dsh-agent.ps1 写 agent-port.txt 没做原子覆盖（Move-Item -Force）' }
    if ($agent -match 'WriteAllText\(\s*\$script:neStateFile\s*,') { $bad += 'dsh-agent.ps1 还在直写 media-pos.json（WriteAllText）' }
    if ($agent -notmatch 'Move-Item[^\r\n]*\$script:neStateFile[^\r\n]*-Force') { $bad += 'dsh-agent.ps1 写 media-pos.json 没做原子覆盖（Move-Item -Force）' }
    $inst = Read-Raw (Join-Path $root 'install.ps1')
    if ($inst -match 'WriteAllText\(\(Join-Path \$InstallDir ''agent-port\.txt''\)') { $bad += 'install.ps1 还在直写 agent-port.txt（WriteAllText）' }
    if ($inst -notmatch 'Move-Item[^\r\n]*\$portTxt[^\r\n]*-Force') { $bad += 'install.ps1 写 agent-port.txt 没做原子覆盖（Move-Item -Force）' }
    if ($inst -match 'WriteAllText\(\(Join-Path \$wallDest ''port\.js''\)') { $bad += 'install.ps1 还在直写 port.js（WriteAllText）' }
    if ($inst -notmatch 'Move-Item[^\r\n]*\$portJs[^\r\n]*-Force') { $bad += 'install.ps1 写 port.js 没做原子覆盖（Move-Item -Force）' }

    # page-reload.txt 活体（2026-12-24）：把 Invoke-ReloadGif 取出来在临时目录真跑 —— 令牌写得出、
    # 内容是有效数字、不留 .tmp、覆盖已有令牌也成立。
    if ($rgBody) {
        $tmpR = Join-Path $env:TEMP ('dsh_reloadgif_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $tmpR -Force)
        try {
            $rf = Join-Path $tmpR 'page-reload.txt'
            $fake = '$reloadFile = ''' + $rf + '''; $gif = [byte[]](1); $script:clock = [Diagnostics.Stopwatch]::StartNew(); $global:__rgLastLog = ''''; function Write-Raw($c, $b, $t) { }; function Agent-Log([string]$m) { $global:__rgLastLog = $m }; ' + $rgBody + '; Invoke-ReloadGif $null $null'
            & ([scriptblock]::Create($fake))
            if (-not (Test-Path -LiteralPath $rf)) { $bad += 'Invoke-ReloadGif 活体没写出 page-reload.txt' }
            elseif ((Read-Raw $rf).Trim() -notmatch '^\d+$') { $bad += ('Invoke-ReloadGif 写出的令牌不是数字：' + (Read-Raw $rf)) }
            if (Test-Path -LiteralPath ($rf + '.tmp')) { $bad += 'Invoke-ReloadGif 留下了 page-reload.txt.tmp' }
            if ([string]$global:__rgLastLog -notmatch 'reload: token written') { $bad += ('Invoke-ReloadGif 活体没记成功日志：' + $global:__rgLastLog) }
            Start-Sleep -Milliseconds 20
            & ([scriptblock]::Create($fake))
            if (-not (Test-Path -LiteralPath $rf)) { $bad += 'Invoke-ReloadGif 第二次覆盖后令牌文件不见了' }
            if (Test-Path -LiteralPath ($rf + '.tmp')) { $bad += 'Invoke-ReloadGif 第二次覆盖留下了 .tmp' }
        } catch { $bad += ('Invoke-ReloadGif 活体跑挂了：' + $_.Exception.Message) }
        finally { try { [System.IO.Directory]::Delete($tmpR, $true) } catch { } }
    }

    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    'hw-data / wx-data / layout / todo / todo-data / wx-loc（2026-12-20 补）七处 + dock 与 dock-add-host 两处（dock.txt / dock-add.state）+ items.tsv 与备用 dock-add.ps1（2026-12-22 补）+ page-reload.txt / media-pos.json / 端口生成物（2026-12-24 补）都是 tmp + 原子覆盖'
} -Hint '不要用「先删再写」：进程被杀就丢布局；tmp 要同盘同目录（跨盘 Move 会退化成复制+删除）'

Test-Case RES-006 '健壮' 'panel-rect 内容合法' low {
    $p = Join-Path (Get-DshInstall) 'panel-rect.txt'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = '还没上报过（壁纸没打开时正常）' } }
    $line = (Read-Raw $p).Trim()
    $parts = @($line -split '\s+' | Where-Object { $_ -ne '' })
    if ($parts.Count -ne 4) { throw ('应为 4 个整数，实际 ' + $parts.Count + ' 个：' + $line) }
    foreach ($x in $parts) {
        $n = 0
        if (-not [int]::TryParse($x, [ref]$n)) { throw ('出现非整数：' + $x) }
        if ($n -lt 0 -or $n -gt 10000) { throw ('值超出 0..10000 万分比范围：' + $x) }
    }
    ('panel-rect = ' + $line + '（有效万分比）')
} -Hint 'dsh.js reportRect() 把屏幕坐标换算成万分比；超出范围通常说明除数写错'

Test-Case RES-007 '健壮' '看门狗没有在反复重启代理' high {
    $inst = Get-DshInstall
    $lines = Res-ReadLog (Join-Path $inst 'agent-watch.log') 400
    if ($lines.Count -eq 0) { return @{ Status = 'skip'; Detail = 'agent-watch.log 为空' } }

    $now = Get-Date

    # 先把「重启」记录按时间解析出来（ok / FAILED 都算一次动手），后面的判据都用它。
    $restarts = @()
    foreach ($l in $lines) {
        $kind = $null
        if ($l -match 'restart FAILED') { $kind = 'FAILED' }
        elseif ($l -match 'restart ok') { $kind = 'ok' }
        if (-not $kind) { continue }
        $m = [regex]::Match($l, '(\d{2})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})')
        if (-not $m.Success) { continue }
        $txt = ($m.Groups[1].Value + '-' + $m.Groups[2].Value + ' ' +
            $m.Groups[3].Value + ':' + $m.Groups[4].Value + ':' + $m.Groups[5].Value)
        try {
            $dt = [datetime]::ParseExact($txt, 'MM-dd HH:mm:ss', $null)
            if ($dt -gt $now.AddDays(1)) { $dt = $dt.AddYears(-1) }   # 跨年
            if (($now - $dt).TotalHours -le 24) {
                $restarts += [pscustomobject]@{ At = $dt; Kind = $kind; Line = $l.Trim() }
            }
        } catch { }
    }
    $restarts = @($restarts | Sort-Object At)

    # 「重启失败过一次」不等于「看门狗在反复重启」——机器满载时代理冷启动要十几秒，
    # 看门狗 25 秒等不到心跳就记一条 FAILED，下一轮往往就起来了（2026-11-14 21:39~22:06
    # 就是这样一串，22:06:42 恢复后到本轮开跑 11 个小时没再动过）。
    # 原来只要末 400 行里出现过一次 FAILED 就判红，历史事件会把正常状态长期标红 —— 于是红被无视。
    # 真正要报的是「还在失败」：最近 60 分钟内失败过，或者最后一次动手失败、之后没有成功过。
    $failed = @($restarts | Where-Object { $_.Kind -eq 'FAILED' })
    if ($failed.Count -gt 0) {
        $lastFail = $failed[-1]
        $sinceFail = ($now - $lastFail.At).TotalMinutes
        if ($sinceFail -le 60) {
            throw ('最近 ' + [int]$sinceFail + ' 分钟内重启失败：' + $lastFail.Line)
        }
        $recovered = @($restarts | Where-Object { $_.Kind -eq 'ok' -and $_.At -gt $lastFail.At }).Count -gt 0
        if (-not $recovered) {
            throw ('最后一次重启失败之后再没有成功过：' + $lastFail.Line)
        }
    }
    $histNote = ''
    if ($failed.Count -gt 0) {
        $histNote = ('；历史 ' + $failed.Count + ' 次 restart FAILED（最近一次 ' +
            $failed[-1].At.ToString('MM-dd HH:mm') + '，' + [int]($now - $failed[-1].At).TotalMinutes +
            ' 分钟前），此后有成功重启 —— 判已恢复，不报红')
    }

    $times = @($restarts | ForEach-Object { $_.At })
    if ($times.Count -eq 0) { return ('末 ' + $lines.Count + ' 行无重启记录（24h 内）' + $histNote) }

    $burst = $null
    $burstEnd = $null
    for ($i = 0; $i -lt $times.Count; $i++) {
        $end = $times[$i].AddMinutes(10)
        $win = @($times | Where-Object { $_ -ge $times[$i] -and $_ -le $end })
        if ($win.Count -ge 3) {
            $burst = ($win[0].ToString('MM-dd HH:mm') + '~' + $win[-1].ToString('HH:mm') + ' 共 ' + $win.Count + ' 次')
            $burstEnd = $win[-1]
            break
        }
    }
    if ($burst) {
        # 风暴是否"还在发生"才是这条用例要回答的问题。24h 窗口里躺着的样子完全一样：
        # 昨晚调试时手动重启 5 次会留 4 小时，若只看"有过风暴"会把正常状态一直标黄，
        # 黄色一多就没人看了。判据改为：风暴窗口的最后一次在 60 分钟内 → 仍在风暴中。
        # 注意用 $burstEnd 而不是 $times[-1]：后者是「全局最后一次重启」，一次合法的
        # 单发自愈（改完代码杀代理验证之类）就会把几小时前的旧风暴重新标成"仍在发生"。
        $sinceBurst = ($now - $burstEnd).TotalMinutes
        if ($sinceBurst -le 60) {
            return @{ Status = 'warn'; Detail = ('10 分钟内连续重启：' + $burst + '，窗口最后一次在 ' + [int]$sinceBurst + ' 分钟前 —— 代理起来了又死，不是偶发' + $histNote) }
        }
        return ('历史风暴 ' + $burst + '，窗口最后一次在 ' + [int]$sinceBurst + ' 分钟前，此后无风暴 —— 判定已恢复' + $histNote)
    }
    ('24h 内重启 ' + $times.Count + ' 次，未出现 10 分钟 3 次的风暴（最近一次 ' + [int]($now - $times[-1]).TotalMinutes + ' 分钟前）' + $histNote)
} -Hint '连着重启先看心跳是否空闲不刷新、端口是否被旧实例占着（Start 有 30 次重试）、以及 dsh-agent.log 尾部'

Test-Case RES-008 '健壮' '启动链没有失败记录' high {
    $inst = Get-DshInstall
    $lines = Res-ReadLog (Join-Path $inst 'start-all.log') 300
    if ($lines.Count -eq 0) { return @{ Status = 'skip'; Detail = 'start-all.log 还没生成（没通过计划任务启动过）' } }

    # 判据必须是「最近一轮」，不能拿末尾 N 行一刀切：一轮启动只写 4~6 行，
    # 四十行窗口里能同时躺着好几轮，一次失败会连着红七八轮 —— 而红/黄一多就没人看了
    # （同一个坑 RES-007 已经踩过一次，那边也是改成"最近一次"）。
    # 所以按 "start: appDir=" 切轮次，只看最近一轮能判的：
    #   有 done            → 成功，再确认这一轮没有 STILL DOWN
    #   没 done 且 > 120s  → 卡住了（2026-11-05 的 start-all.vbs 漏 Dim 就是这样：wscript
    #                        弹了个不可见模态框，日志停在中间，计划任务一直 Running）
    #   没 done 且 ≤ 120s  → 这一轮还在跑（只跳过最新那一轮，更早的轮次照样要判）
    $rounds = @()
    $cur = $null
    foreach ($l in $lines) {
        if ($l -match 'start:\s*appDir=') { if ($cur) { $rounds += , @($cur) }; $cur = @($l) }
        elseif ($cur) { $cur += $l }
    }
    if ($cur) { $rounds += , @($cur) }
    if ($rounds.Count -eq 0) { return @{ Status = 'skip'; Detail = 'start-all.log 里没有轮次标记（start: appDir=）' } }

    # 从最新一轮往回找「第一个能判的轮次」：最新一轮若刚开始（≤120s 还没 done）就先跳过，
    # 免得把"正在进行"误报成"卡住"；更早的轮次不论有没有 done 都要判。
    $judged = $null
    for ($i = $rounds.Count - 1; $i -ge 0; $i--) {
        $r = @($rounds[$i])
        $startAt = $null
        if ($r[0] -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
            try { $startAt = [datetime]::ParseExact($matches[1], 'yyyy-MM-dd HH:mm:ss', $null) } catch { $startAt = $null }
        }
        $ageSec = 999999.0
        if ($startAt) { $ageSec = ((Get-Date) - $startAt).TotalSeconds }
        $hasDone = [bool]($r -match 'done\s*$')

        if (-not $hasDone -and $i -eq ($rounds.Count - 1) -and $ageSec -le 120) { continue }  # 还在跑，先不下结论
        $down = @($r -match 'STILL DOWN')
        if ($down.Count -gt 0) { throw ('启动链最近有 STILL DOWN：' + $down[-1]) }
        if (-not $hasDone) {
            throw ('启动链最近一轮卡住了（已 ' + [int]$ageSec + ' 秒没走到 done，计划任务会一直 Running）：' + $r[-1])
        }
        $judged = $r
        break
    }
    if (-not $judged) { return @{ Status = 'skip'; Detail = '最新一轮还在跑，窗口内没有可判的轮次' } }
    ('最近一轮启动走到 done，无 STILL DOWN（本轮 ' + $judged.Count + ' 行；窗口内共 ' + $rounds.Count + ' 轮）')
} -Hint 'STILL DOWN 说明某件套没起来；按顺序手动拉一次并看对应日志；卡住（没 done）看 wscript 有没有弹模态错误框、start-all.vbs 有没有漏 Dim'

Test-Case RES-009 '健壮' '采样进程在持续写数据' medium {
    $wall = Get-DshWall
    if (-not $wall -or -not (Test-Path -LiteralPath $wall)) { return @{ Status = 'skip'; Detail = '没解析到壁纸目录' } }
    # 「过期」有两种，2026-11-25 之前只认第一种：
    #   ①采样进程真的不动了（11-24 那次：进程在、12 小时没写盘）→ 必须红；
    #   ②机器刚睡醒 / 刚开机 —— 常驻脚本的 Start-Sleep 计时跟进程一起被冻结（实测 12:31:49
    #     唤醒时 wx-data.js 还是 00:21 的，12:34 才由 wxmon 自己补上；那轮首跑就报了 43853s）。
    # ②照旧判红，等于每天早上醒来第一条就是假红（红一多就没人看）。所以过期时再取两个证据：
    # 机器真醒着多久（Get-DshAwake）、采样进程活了多久。过期窗口里只要有一段「机器不在」
    # 或「进程不在」，说明这段空窗不是采样逻辑的错 → 降级 warn 并写清；机器全程醒着、
    # 进程也一直在，仍然 fail。
    $inst = Get-DshInstall
    $awake = Get-DshAwake
    $awakeSec = if ($awake) { [int]$awake.Seconds } else { -1 }
    # 宽限只给「一个看护周期」（900s = ensure-all 判 wxmon 假死的阈值），不按年龄放开：
    # 否则机器每醒一次就把过期全部解释掉，真卡死也能躲过去。
    $grace = 900
    $bad = @()
    $soft = @()
    $rows = @()
    foreach ($c in @(
            @{ File = 'hw-data.js'; MaxAgeSec = 15; Pid = 'hwmon' }
            @{ File = 'wx-data.js'; MaxAgeSec = 330; Pid = 'wxmon' }
        )) {
        $p = Join-Path $wall $c.File
        if (-not (Test-Path -LiteralPath $p)) { $bad += ($c.File + ' 不存在'); continue }
        $age = [int]((Get-Date) - (Get-Item -LiteralPath $p).LastWriteTime).TotalSeconds
        $rows += ($c.File + ' ' + $age + 's')
        if ($age -le $c.MaxAgeSec) { continue }
        $msg = $c.File + ' 已 ' + $age + 's 没更新（阈值 ' + $c.MaxAgeSec + 's）'
        $pAge = Res-SamplerAge $inst $c.Pid
        if ($awakeSec -ge 0 -and $awakeSec -lt $grace) {
            $soft += ($msg + '；机器 ' + $awakeSec + 's 前才恢复通电（睡眠期间计时被冻结，不足一个判据周期）')
        } elseif ($pAge -ge 0 -and $pAge -lt ($c.MaxAgeSec + 300)) {
            $soft += ($msg + '；采样进程 ' + $pAge + 's 前才启动，第一轮还没落盘')
        } else {
            $bad += $msg
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '、' + ' —— 面板会一直是 --') }
    if ($soft.Count -gt 0) { return @{ Status = 'warn'; Detail = (($soft -join '；') + '（' + ($rows -join '，') + '）') } }
    ($rows -join '，')
} -Hint 'hwmon 2s 一轮、wxmon 300s 一轮；wxmon 卡死由 ensure-all 的采样段（h* 心跳 900s）兜底。红了先看 wxmon.hb / hwmon 的 pid 与 Resolve-WallpaperDir() 解析到的目录，再看机器是不是刚从睡眠恢复'

Test-Case RES-010 '健壮' '滚轮意图队列有上限' medium {
    # scroll.dat 是「抽屉写一行、壁纸每 80ms 取走并清空」的意图队列。
    # 消费方一停（Lively 没起 / 壁纸页报错 / 页面脚本挂了），它就只增不减；
    # 而 Take-Scroll 是整份 ReadAllText —— 单线程代理会被这一条队列拖死，
    # 表现成「所有接口一起变慢」，正是铁律里最贵的那种故障。
    $root = Get-DshRoot
    $inst = Get-DshInstall
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')

    # 取某个函数的源码段（到下一个顶层 function 为止）
    $body = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }

    $gif = & $body $agent 'Invoke-ScrollGif'
    $take = & $body $agent 'Take-Scroll'
    $bad = @()
    # 判据只看"有没有上限分支"，不锁死具体写法（阈值/清空方式都可以演进）
    if ($agent -notmatch '\$script:SCROLL_MAX\s*=\s*\d+') { $bad += '没有 SCROLL_MAX 阈值定义' }
    if ($gif -notmatch 'SCROLL_MAX') { $bad += 'Invoke-ScrollGif 写入前不检查尺寸（无限追加）' }
    if ($gif -notmatch 'WriteAllText') { $bad += 'Invoke-ScrollGif 超限时没有清空动作' }
    if ($take -notmatch '1MB') { $bad += 'Take-Scroll 没有超大文件兜底（外部写入会拖死主循环）' }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    $sz = Res-Size (Join-Path $inst 'scroll.dat')
    $szTxt = if ($sz -lt 0) { '当前无残留' } else { Res-KB $sz }
    if ($sz -gt 1MB) { throw ('scroll.dat 已达 ' + (Res-KB $sz) + '，超过 1MB 兜底阈值') }
    ('写入方 64KB 截断 + 读取方 1MB 兜底都在；scroll.dat ' + $szTxt)
} -Hint 'scroll.dat 是瞬时意图队列，旧意图无重放价值；超限直接丢弃，别为了几条过期滚动拖慢整条单线程'

Test-Case RES-011 '健壮' '启动队列：删掉才算消费（否则会重复启动）' medium {
    # launch-queue.txt 是「抽屉点图标 → 代理没在 → 写一行 → 看门狗/巡检代跑」的一次性队列。
    # 原来的消费方都是 Remove-Item -Force -ErrorAction SilentlyContinue：
    #   agent-watch.ps1 的 $ErrorActionPreference 是 SilentlyContinue、ensure-all.ps1 干脆没设（默认 Continue），
    #   所以「删失败」既抛不出来也不记日志 —— 队列文件还在，下一次 tick 把同一批路径再启动一遍。
    # 看门狗是 1 秒一轮：AHK 正开着句柄追加（FileAppend）的那一瞬就能让程序被连开好几次；
    # 若被策略长期拦住，则是永远重复启动。所以判据是「先证明消费掉了，再启动」。
    $root = Get-DshRoot
    $bad = @()
    foreach ($f in @('drawer\agent-watch.ps1', 'drawer\ensure-all.ps1')) {
        $src = Read-Raw (Join-Path $root $f)
        $name = Split-Path $f -Leaf
        if ($src -match 'Remove-Item\s+\$queueFile') {
            $bad += ($name + ' 仍在用 Remove-Item 消费队列（失败时静默，队列留着会被反复重放）')
        }
        if ($src -notmatch '\[System\.IO\.File\]::Delete\(\$queueFile\)') {
            $bad += ($name + ' 没有主动删除队列')
        }
        if ($src -notmatch 'Test-Path\s+\$queueFile') {
            $bad += ($name + ' 删完不复核（删没删掉都不知道）')
        }
        if ($src -notmatch '\$consumed') {
            $bad += ($name + ' 没有 $consumed 消费闸')
        }
        if (($src -notmatch 'if\s*\(\s*-not\s+\$consumed\s*\)') -and ($src -notmatch '\$\(if\s*\(\s*\$consumed\s*\)')) {
            $bad += ($name + ' 的启动循环没被消费闸挡住')
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    $q = Join-Path (Get-DshInstall) 'launch-queue.txt'
    if (Test-Path -LiteralPath $q) {
        $sz = (Get-Item -LiteralPath $q).Length
        return @{ Status = 'warn'; Detail = ('静态判据齐全，但队列当前有 ' + $sz + 'B 残留（RES-004 会单独判）') }
    }
    'watch / ensure 两处都是「删掉才算消费，消费不了这一轮不启动」；当前无残留'
} -Hint '消费型文件（队列 / 触发文件）不能用「静默删除 + 照旧执行」：删除失败时动作会被反复重放'

Test-Case RES-012 '健壮' '信标落盘也原子替换（panel-rect / summon.cmd）' medium {
    # 这两个文件都是「代理写、另一进程每 400ms 读」的高频小文件：
    #   panel-rect.txt → AHK PanelRect()（读到空/半个就掉进兜底矩形，滚轮落点错）
    #   summon.cmd     → AHK SummonTick()（**读完无论读成什么都会删文件**，读到空 = 命令被静默吞掉）
    # 直接 WriteAllText 是「先截断成 0 字节、再补齐」；改名替换没有这个中间态。
    $root = Get-DshRoot
    $inst = Get-DshInstall
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $body = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }
    $rect = & $body $agent 'Invoke-RectGif'
    $sum = & $body $agent 'Invoke-SummonGif'
    $bad = @()

    if (-not $rect) { $bad += '找不到 Invoke-RectGif' }
    else {
        if ($rect -match 'WriteAllText\(\s*\$rectFile') { $bad += 'Invoke-RectGif 仍直写 panel-rect.txt' }
        if ($rect -notmatch '\$rt\b') { $bad += 'Invoke-RectGif 没有 tmp 变量' }
        if ($rect -notmatch 'Move-Item[^\r\n]*-Destination\s+\$rectFile[^\r\n]*-Force') { $bad += 'Invoke-RectGif 没有把 tmp 原子覆盖到 panel-rect.txt' }
    }
    if (-not $sum) { $bad += '找不到 Invoke-SummonGif' }
    else {
        if ($sum -match 'WriteAllText\(\(Join-Path \$appDir ''summon\.cmd''\)') { $bad += 'Invoke-SummonGif 仍直写 summon.cmd' }
        if ($sum -notmatch '\$st\b') { $bad += 'Invoke-SummonGif 没有 tmp 变量' }
        if ($sum -notmatch 'Move-Item[^\r\n]*-Destination\s+\$sf[^\r\n]*-Force') { $bad += 'Invoke-SummonGif 没有把 tmp 原子覆盖到 summon.cmd' }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体探针：一边连打 /rect.gif（内容取文件当前值，幂等、不改实际矩形），一边高频读文件；
    # 读到「空 / 字段不足 4 个」就说明还有保留直写的路径。
    $rp = Join-Path $inst 'panel-rect.txt'
    $samples = 0
    $badReads = 0
    if (Test-Path -LiteralPath $rp) {
        $parts = @(((Read-Raw $rp).Trim()) -split '\s+' | Where-Object { $_ -ne '' })
        if ($parts.Count -eq 4) {
            $qs = '/rect.gif?x=' + $parts[0] + '&y=' + $parts[1] + '&w=' + $parts[2] + '&h=' + $parts[3]
            for ($i = 0; $i -lt 30; $i++) {
                [void](Invoke-DshHttp -Path $qs -TimeoutMs 2000)
                for ($k = 0; $k -lt 6; $k++) {
                    $t = ''
                    try { $t = [System.IO.File]::ReadAllText($rp) } catch { continue }
                    $samples++
                    $pp = @($t.Trim() -split '\s+' | Where-Object { $_ -ne '' })
                    if ($pp.Count -ne 4) { $badReads++ }
                }
            }
        }
    }
    if ($badReads -gt 0) { throw ('并发采样 ' + $samples + ' 次，有 ' + $badReads + ' 次读到空/不完整 —— 仍有非原子写路径') }
    ('两处都是 tmp + 原子覆盖；并发采样 ' + $samples + ' 次未读到空/不完整')
} -Hint '改名替换（Move-Item -Force / FileMove）不会出现「存在但为空」；改不动就这一轮不写，别退回直写'

Test-Case RES-013 '健壮' '滚轮意图：读到≠取走，清不掉不许重复消费' medium {
    # scroll.dat 是「抽屉写一行（/scroll.gif 或 AHK AgentScroll）、壁纸每 40ms 取走」的意图队列。
    # 原来的 Take-Scroll 是「读 → File::Delete → 不管删没删掉都返回读数」：
    # 删除失败时（写方还持有句柄 / 杀软扫描 / 安全策略）同一批意图 40ms 后又被读一遍，
    # 用户感觉「滚一格跳两格」，而日志干干净净 —— 删除失败的异常被 catch 吞掉了。
    # 判据：先清后发 —— 清不掉这一轮返回 0（内容还在文件里，下一轮再取），绝不重复下发。
    $root = Get-DshRoot
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $body = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }
    $take = & $body $agent 'Take-Scroll'
    if (-not $take) { throw '找不到 Take-Scroll' }

    $bad = @()
    if ($take -notmatch '\[System\.IO\.File\]::Delete\(\$scrollDat\)') { $bad += 'Take-Scroll 不正视删除（仍指望一次读走就完事）' }
    if ($take -notmatch 'Test-Path\s+\$scrollDat') { $bad += 'Take-Scroll 删完不复核（删没删掉都不知道 → 会重复消费）' }
    if ($take -notmatch '\$cleared') { $bad += 'Take-Scroll 没有 $cleared 清空闸' }
    if ($take -notmatch 'if\s*\(\s*-not\s+\$cleared\s*\)[\s\S]*?return\s+0') { $bad += '$cleared 闸没挡住下发（清不掉时照样把读数返回）' }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体（函数级）：把 Take-Scroll 单独取出来，在临时目录里跑 ——
    # 不碰真实 scroll.dat、不占端口、不影响正在跑的代理。
    $tmp = Join-Path $env:TEMP ('dsh_scroll_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $probe = {
            param($src, $dir)
            $appDir = $dir
            function Agent-Log([string]$m) { }
            . ([scriptblock]::Create($src))
            $f = Join-Path $dir 'scroll.dat'
            # ① 正常路径：三条意图一次取走（+2+3-1=4），文件必须消失
            [System.IO.File]::WriteAllText($f, "+2`r`n+3`r`n-1`r`n")
            $a = Take-Scroll
            $gone1 = -not (Test-Path -LiteralPath $f)
            # ② 占住句柄：只允许别人读，不允许写/删（等价于「删除会失败」的那个时刻）
            [System.IO.File]::WriteAllText($f, "+5`r`n")
            $fs = [System.IO.File]::Open($f, 'Open', 'Read', 'Read')
            try {
                $b = Take-Scroll
                $c = Take-Scroll
                $still = Test-Path -LiteralPath $f
            } finally { $fs.Dispose() }
            # ③ 放开句柄：这 1 条意图只能被交付一次
            $d = Take-Scroll
            $gone2 = -not (Test-Path -LiteralPath $f)
            return [pscustomobject]@{ A = $a; Gone1 = $gone1; B = $b; C = $c; Still = $still; D = $d; Gone2 = $gone2 }
        }
        $r = & $probe $take $tmp
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    if ($r.A -ne 4) { throw ('正常路径没取到期望的增量（期望 4，实际 ' + $r.A + '）') }
    if (-not $r.Gone1) { throw '正常路径取走后 scroll.dat 还在（等于没消费）' }
    if ($r.B -ne 0 -or $r.C -ne 0) { throw ('文件清不掉时仍下发了意图（两次分别读 ' + $r.B + ' / ' + $r.C + '）—— 会被重复消费') }
    if (-not $r.Still) { throw '测试前提不成立：占住句柄期间 scroll.dat 竟然被删掉了' }
    if ($r.D -ne 5) { throw ('放开句柄后应恰好交付一次 5，实际 ' + $r.D) }
    if (-not $r.Gone2) { throw '放开句柄后意图仍没被清掉' }
    ('清不掉时 2 次轮询都返回 0、放开后恰好交付一次（' + $r.A + ' → 0/0 → ' + $r.D + '）')
} -Hint '「读到」不等于「取走」：消费型文件必须「清掉才算取走」，清不掉这一轮不发（内容留在文件里，下一轮再取）'

Test-Case RES-014 '健壮' '文件召唤：删掉才算消费（AHK SummonTick）' medium {
    # 同 RES-013 的消费端，只是换到 AHK 侧：SummonTick 每 400ms 读 summon.cmd，
    # 原来「读完 → FileDelete → 无论删没删掉都派发」。删失败时（/summon.gif 刚 Move 完、
    # 杀软在扫、策略拦删）同一条命令每 400ms 重放一次 ——
    # `show`/`hide` 幂等还看不出来，`diag` 会刷日志、`foldertest=` 会反复弹窗，
    # 最坏的是 `log=N` 反复导出。所以要求「删完复核，删不掉这一轮不派发」。
    $root = Get-DshRoot
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    $i = $ahk.IndexOf('SummonTick() {')
    if ($i -lt 0) { throw '找不到 SummonTick' }
    $j = $ahk.IndexOf("`n}", $i)
    if ($j -lt 0) { $j = $ahk.Length }
    $fn = $ahk.Substring($i, $j - $i)

    $bad = @()
    if ($fn -notmatch 'FileDelete\(SUMMON_FILE\)') { $bad += 'SummonTick 没有删除 summon.cmd' }
    # 复核必须挡在派发之前：FileDelete 之后、真正调用命令（SUMMON_CMDS 查表/前缀匹配）之前要有一道
    # 「文件还在就 return」。注意两个坑（本轮踩过）：
    #   ①函数头就有 `if !FileExist(SUMMON_FILE) return`，拿它当判据会永远是绿的；
    #   ②`if (cmd = "") return` 也在删除之后，同样会误判 —— 所以只认「FileExist 后面紧跟 return」。
    $di = $fn.IndexOf('FileDelete(SUMMON_FILE)')
    $ci = $fn.IndexOf('SUMMON_CMDS.Has')
    if ($di -lt 0 -or $ci -lt 0 -or $ci -le $di) {
        $bad += 'SummonTick 的删除不在派发之前'
    } else {
        $guard = $fn.Substring($di, $ci - $di)
        if ($guard -notmatch 'FileExist\(SUMMON_FILE\)[\s\S]{0,80}?return') {
            $bad += 'SummonTick 删不掉时没提前 return（照样派发 → 每 400ms 重放一次）'
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体：走**文件通道**写一条 diag（和 RUN-011 同一条路）。
    # 不要用 /summon.gif：那条路由只认 d=1|hide，其余一律写 show —— 深夜会把抽屉弹开。
    $inst = Get-DshInstall
    if (-not (Get-Process -Name 'AutoHotkey64' -ErrorAction SilentlyContinue)) {
        return @{ Status = 'skip'; Detail = '抽屉没在跑（AutoHotkey64 不存在），活体部分跳过；静态判据已通过' }
    }
    $log = Join-Path $inst 'wheel.log'
    $countDiag = {
        param($p)
        if (-not (Test-Path -LiteralPath $p)) { return 0 }
        $fs = $null
        # AHK 每次 FileAppend 都会独占 wheel.log 一小会儿（shared 权限只给读或干脆不给）。
        # 2026-11-25 的整轮测试就被撞上过：`RES-014` 报「正由另一进程使用，因此该进程无法访问此文件」
        # —— 那是「撞上写入」，不是判据失败。读它必须重试（与 DAT-005 快照同一条教训）。
        for ($try = 0; $try -lt 8; $try++) {
            try { $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite'); break }
            catch { Start-Sleep -Milliseconds 80 }
        }
        if (-not $fs) { throw ('连续 8 次都读不到（一直被别的进程独占）：' + $p) }
        try { $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8); $all = $sr.ReadToEnd(); $sr.Dispose() } finally { $fs.Dispose() }
        return @([regex]::Matches($all, 'diag:')).Count
    }
    $sf = Join-Path $inst 'summon.cmd'
    $before = & $countDiag $log
    $after = $before
    # 给两次机会：AHK 的 FileAppend 偶发失败（杀软在扫 / 有进程正好把 wheel.log 占住），而
    # LogWrite 的 try 没有 catch —— 那一行会被静默吞掉（2026-12-05 12:33 实测：`audit.log` 里
    # 两行 `summon cmd=diag`，`wheel.log` 只多一行；隔几分钟手写两次都正常落地）。
    # 「一次没落地」只当成需要重试的现象，两次都没落地才判红。
    for ($attempt = 0; $attempt -lt 2 -and $after -le $before; $attempt++) {
        [System.IO.File]::WriteAllText($sf, 'diag', (New-Object System.Text.UTF8Encoding($false)))
        for ($k = 0; $k -lt 12; $k++) {
            Start-Sleep -Milliseconds 250
            $after = & $countDiag $log
            if ($after -gt $before) { break }
        }
    }
    if ($after -le $before) {
        throw ('静态判据齐全，但活体 diag 两次都没落到 wheel.log（diag 行 ' + $before + ' → ' + $after + '）—— 要么复核把正常命令也挡掉了，要么抽屉的日志通道断了（先看 wheel.log 还在不在增长）')
    }
    if (Test-Path -LiteralPath $sf) { throw 'diag 落了日志，但 summon.cmd 没被消费掉（文件还在）' }
    ('SummonTick 删完复核、删不掉不派发；活体 diag 落地并被消费（diag 行 ' + $before + ' → ' + $after + '）')
} -Hint 'AHK 侧无法自动校验语法，这条只用静态文本 + 一条真实 diag 兜住「没把正常命令挡掉」'

Test-Case RES-015 '健壮' '审计轮转：三端共写，判据要对齐真实尺寸' medium {
    # audit.log 是三端共写的（[AHK ] / [API ] / [WEB ]）。实测 2331 行里 1999 行来自抽屉 ≈ 90%，
    # 代理只占 9%。轮转判据如果只累加「自己写进去的字节」，这个值就和真实尺寸脱钩：
    #   · 偏小 → 代理这辈子都到不了 2MB，它那段轮转形同虚设；
    #   · 偏大 → 别人（AHK 每 32 条会 FileGetSize 对齐）刚轮转完、文件归 0，它还以为快满，
    #            于是「提前轮转」一个很小的文件，把上一份真正的 2MB 历史 audit.log.1 覆盖掉。
    # AHK 侧一直有「每 32 条与真实尺寸对齐」；代理侧原来只有启动时取一次初值、此后只累加自己的字节。
    $root = Get-DshRoot
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $i = $agent.IndexOf('function Write-Audit')
    if ($i -lt 0) { throw '找不到 Write-Audit' }
    $j = $agent.IndexOf("`nfunction ", $i + 1)
    if ($j -lt 0) { $j = $agent.Length }
    $fn = $agent.Substring($i, $j - $i)

    $bad = @()
    if ($fn -notmatch '\$script:auditWrites') { $bad += 'Write-Audit 没有写入计数（无从判断何时该对齐）' }
    if ($fn -notmatch '%\s*32') { $bad += 'Write-Audit 没有「每 32 条对齐一次」的节奏' }
    if ($fn -notmatch '(FileInfo|Get-Item)[\s\S]{0,80}\.Length') { $bad += 'Write-Audit 从不读真实文件尺寸（只累加自己的字节 = 判据脱钩）' }

    # 另一半：AHK 侧的对齐不能被悄悄删掉（否则这条不变式只剩一边，等于没有）
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    $ai = $ahk.IndexOf('AuditLog(action, detail')
    if ($ai -lt 0) { throw '找不到 AHK 的 AuditLog' }
    $aj = $ahk.IndexOf("`n}", $ai)
    if ($aj -lt 0) { $aj = $ahk.Length }
    $afn = $ahk.Substring($ai, $aj - $ai)
    if ($afn -notmatch 'Mod\(AUDIT_WRITES,\s*32\)') { $bad += 'AHK AuditLog 丢了「每 32 条对齐」' }
    if ($afn -notmatch 'FileGetSize\(AUDIT_FILE\)') { $bad += 'AHK AuditLog 不再读真实尺寸（FileGetSize）' }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体（函数级）：把 Write-Audit 取出来在临时目录里跑 —— 不碰真实 audit.log、不占端口。
    # 造一个「本地计数器远远落后于真实尺寸」的时刻（别人写了 2.2MB，代理以为自己才写了 1KB），
    # 再补一条自己的写入：对齐过的实现必须当场轮转，没对齐的会让 2.2MB 那份继续躺着。
    $tmp = Join-Path $env:TEMP ('dsh_audit_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $r = & {
            param($src, $dir)
            $auditFile = Join-Path $dir 'audit.log'
            $script:auditEnc = New-Object System.Text.UTF8Encoding($false)
            $script:auditWrites = 31          # 下一条正好是第 32 条 → 触发对齐
            $script:auditBytes = 1000         # 陈旧值：只算自己的字节
            [System.IO.File]::WriteAllText($auditFile, ('x' * 2200000), (New-Object System.Text.UTF8Encoding($false)))
            . ([scriptblock]::Create($src))
            Write-Audit 'test' 'k=v'
            return [pscustomobject]@{
                Size   = (Get-Item -LiteralPath $auditFile).Length
                Rotated = Test-Path -LiteralPath ($auditFile + '.1')
            }
        } $fn $tmp
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }
    if (-not $r.Rotated) { throw ('真实尺寸 2.2MB 超过 2MB 上限却没轮转（audit.log 仍有 ' + $r.Size + ' 字节）—— 判据只认自己的累加值') }
    if ($r.Size -ne 0) { throw ('轮转后 audit.log 应为空文件，实际 ' + $r.Size + ' 字节') }
    '两端都按真实尺寸对齐（每 32 条）；活体：陈旧计数器遇上 2.2MB 文件仍当场轮转'
} -Hint '三端共写的文件，任何一端的轮转判据都必须定期回到「真实文件尺寸」，只累加自己写的字节早晚会脱钩'

Test-Case RES-016 '健壮' '日志轮转：改名失败不许截空（历史不能和它唯一的备份一起丢）' medium {
    # 轮转是「改名 → 截空」两步，老写法两步之间没有依赖：
    #   Move-Item … -ErrorAction SilentlyContinue    ← 失败不抛、不记、不管
    #   WriteAllText($log, '')                       ← 照样执行
    # 于是改名失败时（AHK 正持有句柄追加 audit.log / 有人把 audit.log.1 开着看 /
    # 上一轮 dsh 还活着、cmd 的 >> 句柄占着 dsh-run.log / 杀软在扫）整份历史被抹成
    # 0 字节，而 .1 里还是上一代的内容 —— 恰好在最需要这份日志的时刻丢证据，
    # 而且 dsh-agent.log、audit.log、verify.ps1 三处都不会留下任何痕迹。
    # 实测：audit.log 2680000 字节 → 0，.1 仍是 15 字节的上一代。
    # 不变式：**改名成功才许截空**；没轮转成要把计数器拉回真实尺寸并留痕（下次再试）。
    $root = Get-DshRoot
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $bad = @()

    # ---- 静态一：audit.log ----
    $i = $agent.IndexOf('function Write-Audit')
    if ($i -lt 0) { throw '找不到 Write-Audit' }
    $j = $agent.IndexOf("`nfunction ", $i + 1); if ($j -lt 0) { $j = $agent.Length }
    $fn = $agent.Substring($i, $j - $i)
    $ri = $fn.IndexOf('if ($script:auditBytes -gt 2097152)')
    if ($ri -lt 0) { throw 'Write-Audit 里找不到 2MB 轮转分支' }
    # 只看代码：注释里会原样引用旧写法（"Move-Item … SilentlyContinue / WriteAllText(…)"），
    # 不剥掉就会被自己的注释判成还没改（本轮踩过一次，RES-014 也踩过同型的坑）。
    $rot = ((($fn.Substring($ri)) -split "`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
    if ($rot -match 'Move-Item[^\r\n]*-ErrorAction\s+SilentlyContinue') { $bad += 'audit.log 轮转仍是「静默改名」（-ErrorAction SilentlyContinue），失败无从观察' }
    $trunc = $rot.IndexOf('WriteAllText($auditFile')
    $guard = $rot.IndexOf('if ($moved')
    if ($trunc -lt 0) { $bad += 'Write-Audit 的轮转分支里找不到截空（WriteAllText($auditFile）' }
    if ($guard -lt 0) { $bad += 'audit.log 轮转没有「改名成功」的闸（截空与改名之间无依赖）' }
    elseif ($guard -gt $trunc) { $bad += 'audit.log 的截空写在闸之前（改名失败照样截空 = 历史归零）' }
    if ($rot -notmatch 'Agent-Log') { $bad += 'audit.log 轮转失败不留痕（失败必须写一行 dsh-agent.log，否则又是静默失败）' }
    if ($rot -notmatch '(FileInfo|Get-Item)[\s\S]{0,80}\.Length') { $bad += 'audit.log 轮转失败后没把计数器拉回真实尺寸（下次一写就判空）' }

    # ---- 静态二：dsh-run.log / dsh-run.err.log ----
    $si = $agent.IndexOf('function Start-Run')
    if ($si -lt 0) { throw '找不到 Start-Run' }
    $sj = $agent.IndexOf("`nfunction ", $si + 1); if ($sj -lt 0) { $sj = $agent.Length }
    $srun = ((($agent.Substring($si, $sj - $si)) -split "`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
    if ($srun -match 'Move-Item[^\r\n]*-ErrorAction\s+SilentlyContinue') { $bad += 'dsh-run.log 轮转仍是「静默改名」，上一轮 cmd 的 >> 句柄占着时失败照样截空' }
    $st = $srun.IndexOf('WriteAllText($f')
    $sg = $srun.IndexOf('if ($rotOk')
    if ($st -ge 0 -and ($sg -lt 0 -or $sg -gt $st)) { $bad += 'dsh-run.log 的截空没有「改名成功」的闸（$rotOk）' }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # ---- 活体（函数级）：把 Write-Audit 取到临时目录里跑，不碰真实 audit.log、不占端口 ----
    # A 段：有人正开着 .1（只读句柄）→ 改名必然失败 → audit.log 必须原样留着
    # B 段：放开句柄再写一条 → 必须真的轮转（说明失败后还会重试）
    $tmp = Join-Path $env:TEMP ('dsh_rot_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $r = & {
            param($src, $dir)
            $auditFile = Join-Path $dir 'audit.log'
            $script:auditEnc = New-Object System.Text.UTF8Encoding($false)
            $script:auditWrites = 32          # 这一条正好触发「与真实尺寸对齐」
            $script:auditBytes = 3000000      # 已超 2MB 上限
            $script:auditRotSkipAt = [long]0
            $enc = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($auditFile, ('y' * 2680000), $enc)
            $bak = $auditFile + '.1'
            [System.IO.File]::WriteAllText($bak, 'OLD-GENERATION', $enc)
            $bakBefore = (Get-Item -LiteralPath $bak).Length
            . ([scriptblock]::Create($src))
            $lock = [System.IO.File]::Open($bak, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            try { Write-Audit 'probe' 'k=1' } catch { }
            $kept = (Get-Item -LiteralPath $auditFile).Length
            $bakKept = (Get-Item -LiteralPath $bak).Length
            $lock.Dispose()
            Write-Audit 'probe' 'k=2'
            return [pscustomobject]@{
                Kept      = $kept
                BakKept   = $bakKept
                BakBefore = $bakBefore
                Size      = (Get-Item -LiteralPath $auditFile).Length
                Bak       = (Get-Item -LiteralPath $bak).Length
            }
        } $fn $tmp
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }
    if ($r.Kept -lt 2680000) { throw ('改名失败时 audit.log 被截空了（' + $r.Kept + ' 字节，2.68MB 历史归零）—— 轮转两步之间没有依赖') }
    if ($r.BakKept -ne $r.BakBefore) { throw ('改名失败时 .1 也被动了（' + $r.BakKept + ' 字节，应为 ' + $r.BakBefore + '）') }
    if ($r.Bak -lt 2600000) { throw ('放开句柄后再写一条仍没轮转（.1 = ' + $r.Bak + ' 字节）—— 失败后不会重试') }
    if ($r.Size -ne 0) { throw ('轮转后 audit.log 应为空文件，实际 ' + $r.Size + ' 字节') }
    '两端都是「改名成功才截空」；活体：.1 被占用时 2.68MB 历史原样留着，放开后重试当场轮转'
} -Hint '轮转是「改名 + 截空」两步，第一步失败时第二步绝不能执行 —— 否则历史与它唯一的备份一起没了，而且哪儿都不报错'

Test-Case RES-017 '健壮' '审计轮转互斥：两个写者不能同时把 .1 覆盖成小文件' medium {
    # P2（2026-11-11）：audit.log 有两个轮转者（AHK AuditLog / 代理 Write-Audit）。
    # 两端同时越过 2MB 时，后一个 FileMove 会把对方刚写好的 .1 覆盖成一个很小的新文件，
    # 真正的 2MB 历史只剩内存里的旧计数 —— 静默丢证据。约定：共用命名互斥体，
    # 抢到锁后必须复检真实尺寸（等锁期间对方可能已经轮转完）。
    $root = Get-DshRoot
    $agent = Read-Raw (Join-Path $root 'drawer\dsh-agent.ps1')
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    $bad = @()

    if ($agent -notmatch 'Global\\DesktopPage_audit') { $bad += '代理没有用 Global\DesktopPage_audit 互斥体' }
    $i = $agent.IndexOf('function Write-Audit')
    if ($i -lt 0) { throw '找不到 Write-Audit' }
    $j = $agent.IndexOf("`nfunction ", $i + 1); if ($j -lt 0) { $j = $agent.Length }
    $wb = $agent.Substring($i, $j - $i)
    if ($wb -notmatch 'auditMtx[\s\S]{0,160}WaitOne\(') { $bad += '代理轮转前没有在 auditMtx 上 WaitOne' }
    if ($wb -notmatch 'ReleaseMutex') { $bad += '代理轮转后没有 ReleaseMutex（异常一次就永久占锁）' }
    if ($wb -notmatch 'WaitOne\([\s\S]{0,500}FileInfo[\s\S]{0,100}\.Length') { $bad += '代理抢锁后没有复检真实尺寸' }

    if ($ahk -notmatch 'Global\\DesktopPage_audit') { $bad += 'AHK 没有用同一个互斥体名' }
    if ($ahk -notmatch 'CreateMutexW') { $bad += 'AHK 没有 CreateMutexW' }
    if ($ahk -notmatch 'WaitForSingleObject') { $bad += 'AHK 轮转前没有 WaitForSingleObject' }
    if ($ahk -notmatch 'ReleaseMutex') { $bad += 'AHK 轮转后没有 ReleaseMutex' }
    if ($ahk -notmatch 'WaitForSingleObject[\s\S]{0,500}FileGetSize\(AUDIT_FILE\)') { $bad += 'AHK 抢锁后没有复检 FileGetSize' }
    if ($ahk -notmatch 'FileMove\(AUDIT_FILE, AUDIT_FILE "\.1", 1\)') { $bad += 'AHK 的轮转改名不在锁内或写法变了' }

    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    '两个轮转者共用 Global\DesktopPage_audit；抢锁后复检尺寸，不会再互覆盖 .1'
} -Hint 'P2（2026-11-11）：AHK 与代理同时越过 2MB 时，后一个会把 .1 覆盖成刚建的小文件，前一个 2MB 历史丢失'

Test-Case RES-018 '健壮' 'AHK 滚动写入有 64KB 上限；桥日志改名成功才截空' medium {
    # P3：AgentScroll 只追加不设上限，代理假死时 scroll.dat 能涨到几百 MB，下一次读盘卡住。
    # P2：wheel-bridge 的 C# 轮转原来是 File.Copy + 截空，两步之间崩掉会留下两份，
    # 主文件被截空后唯一完整的历史只剩 .1。改成 File.Replace/Move 后再建空。
    $root = Get-DshRoot
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    $i = $ahk.IndexOf('AgentScroll(delta)')
    if ($i -lt 0) { throw '找不到 AgentScroll' }
    $j = $ahk.IndexOf("`n}", $i); if ($j -lt 0) { $j = $ahk.Length }
    $ab = $ahk.Substring($i, $j - $i)
    if ($ab -notmatch 'FileGetSize\(SCROLL_FILE\)\s*>\s*65536') { throw 'AgentScroll 没有 64KB 上限检查' }
    if ($ab -notmatch 'FileOpen\(SCROLL_FILE,\s*"w"') { throw 'AgentScroll 超限后没有截空' }

    $bridge = Read-Raw (Join-Path $root 'drawer\wheel-bridge.ps1')
    if ($bridge -match 'File\.Copy\(') { throw '桥日志轮转还是 File.Copy + 截空（非原子）' }
    if ($bridge -notmatch 'File\.Replace\(_logPath') { throw '桥日志轮转没有 File.Replace' }
    if ($bridge -notmatch 'File\.Move\(_logPath') { throw '桥日志轮转没有 File.Move 兜底' }
    $li = $bridge.IndexOf('public static void Log(string s)')
    if ($li -lt 0) { throw '找不到桥的 Log 函数' }
    $lj = $bridge.IndexOf('static void ReadTarget', $li); if ($lj -lt 0) { $lj = $bridge.Length }
    $lb = $bridge.Substring($li, $lj - $li)
    $iMove = $lb.IndexOf('File.Move(_logPath')
    $iTrunc = $lb.IndexOf('File.WriteAllText(_logPath, string.Empty)')
    if ($iTrunc -lt 0) { throw '桥日志轮转没有建空文件' }
    if ($iMove -ge 0 -and $iTrunc -lt $iMove) { throw '桥日志截空写在改名之前（改名失败就丢历史）' }
    '滚动文件 64KB 闸 + 桥日志改名成功才截空'
} -Hint 'P2/P3（2026-11-11）：scroll.dat 无上限会被假死代理撑爆；桥日志 File.Copy 非原子'

Test-Case RES-019 '健壮' '代理重启只有一个动手者（看门狗杀+拉，巡检只补缺失）' medium {
    # 2026-11-14 21:39~22:06 的重启风暴里，agent-watch.ps1（5s）与 ensure-all.ps1（2min）交替
    # taskkill + 拉起，日志里 `watch: restart FAILED` 与 `ensure: agent restart FAILED` 混着出现。
    # 两边都动手时，任何一次「刚拉起、还没绑端口」都会被另一方判死 —— 机器越忙越刹不住。
    # 2026-11-15 定：唯一权威是看门狗；ensure-all 只在「进程根本不在」时补起一个，
    # 「在但不健康」只记一行、交回看门狗。判据两边都咬住，防止以后又长出第二个动手者。
    # 先剥整行注释再匹配：注释里常引用旧写法（本文件 2026-11-15 的注释就写了旧文案），
    # 不剥会把「解释历史」当成「还在这么干」——RES-016 当年就踩过同一个坑。
    $root = Get-DshRoot
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $ens = (($ens -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($ens -match 'taskkill\.exe /PID \$agentPid') { throw 'ensure-all 还在 taskkill 代理（第二个动手者会让重启风暴复发）' }
    if ($ens -match 'ensure: agent restart ') { throw 'ensure-all 还在走「重启代理」分支（旧文案 ensure: agent restart 仍在）' }
    if ($ens -notmatch 'if \(-not \(ProcAlive \$agentPid\)\)') { throw 'ensure-all 没有「进程不在才补起」的分支' }
    if ($ens -notmatch 'ensure: agent missing') { throw 'ensure-all 的补起分支没写清是「缺失」' }
    if ($ens -notmatch 'left to watch') { throw 'ensure-all 遇到「在但不健康」没有交回看门狗（会变成静默不管）' }

    $watch = Read-Raw (Join-Path $root 'drawer\agent-watch.ps1')
    $watch = (($watch -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($watch -notmatch 'taskkill\.exe /PID \$pid2') { throw '看门狗不再杀不健康代理（权威方缺失，两边都不动手）' }
    if ($watch -notmatch 'watch: restart ') { throw '看门狗没有 restart 结论行（失败时无从判断是进程死了还是没起来）' }
    'ensure-all 只补缺失（不 taskkill、不健康交回看门狗）；杀 + 拉起只有 agent-watch 一处'
} -Hint '同一件事有两个动手者时，先定权威再写判据（2026-11-14 重启风暴的教训）'

Test-Case RES-020 '健壮' '采样进程看护：缺失才补、心跳老了才杀' medium {
    # 2026-11-24 加的「3b) 采样进程段」此前只有手测证据（把 wxmon.hb 改老 20 分钟再手跑
    # ensure-all 看日志），没有任何用例咬住 —— 而它正是「进程在、循环不动」这类静默故障的
    # 唯一自动恢复手段。2026-11-26 起这段从「只管 wxmon」改成表驱动（wxmon + hwmon），
    # 用例也跟着两个采样进程各验一遍；沙箱里跑三种形态，不碰真实进程。
    $root = Get-DshRoot
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $wx  = Read-Raw (Join-Path $root 'drawer\wxmon.ps1')
    $hw  = Read-Raw (Join-Path $root 'drawer\hwmon.ps1')

    $s = $ens.IndexOf('# 3b) 采样进程')
    $e = $ens.IndexOf('# 4) 启动队列')
    if ($s -lt 0 -or $e -le $s) { throw 'ensure-all 里找不到「3b) 采样进程」段（wxmon 假死后没人管）' }
    $seg = $ens.Substring($s, $e - $s)

    # 阈值必须与各自周期挂钩：wxmon 300s 一轮 × 3 = 900s；hwmon 2s 一轮，取 180s（90 轮）
    if ($wx -notmatch '\$Interval\s*=\s*300') { throw 'wxmon.ps1 的默认 Interval 不再是 300s（ensure-all 的 900s 阈值要跟着改）' }
    if ($seg -notmatch "name = 'wxmon';.*maxAge = 900") { throw '采样段的 wxmon 阈值不是 900s（3 个周期）—— 杀早了会把正常出网的一轮当成卡死' }
    if ($seg -notmatch "name = 'hwmon';.*maxAge = 180") { throw '采样段没有把 hwmon 纳进来，或它的阈值不是 180s（2s 一轮 × 90 轮）' }
    if ($seg -notmatch 'wxmon\.hb') { throw '采样段没有看 wxmon.hb 心跳（只判 pid 在不在，看不出「进程在但不动」）' }
    if ($seg -notmatch 'hwmon\.hb') { throw '采样段没有看 hwmon.hb 心跳（hwmon 死了硬件面板会冻在最后一帧，没人补）' }
    if ($seg -notmatch 'taskkill\.exe /PID \$spPid') { throw '采样段判卡死后没有定点杀（会一直拉起新实例，互斥体把它们全挡掉）' }
    if ($seg -notmatch "' missing \(pid='") { throw '采样段没有「pid 不在才补起」的分支' }
    if ($seg -notmatch "' hung \(no heartbeat '") { throw '采样段卡死时没留痕（事后不知道它被谁杀过）' }
    if ($seg -notmatch 'heartbeat refreshed') { throw '采样段没有「复核后心跳前进了就放走」的分支（机器刚唤醒时心跳本来就是旧的，照旧杀会误杀正在跑的采样）' }
    # 2026-12-19：复核判据必须是「心跳文件 mtime 真的前进了」（比 LastWriteTimeUtc），
    # 不能比两次各自算出来的年龄 —— 唤醒后 w32time 把时钟回拨 5.2 秒，文件没动也会得出
    # $recheck < $spAge，真卡死的采样进程被当成 refreshed 放走（RES-020 形态二当场报红）。
    $segCode = (($seg -split "\r?\n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($segCode -notmatch 'LastWriteTimeUtc -gt \$spMtime') { throw '采样段复核「心跳前进了」不是比文件 mtime（比两次年龄会被时钟回拨骗过）' }
    if ($segCode -match '\$recheck\s*-lt\s*\$spAge') { throw '采样段还在用两次年龄相减判「心跳前进了」（时钟回拨会让卡死进程被当成 refreshed）' }

    # 阈值还有一个副本在 verify.ps1（人手跑自检时要能看见这两个采样进程）。两处必须同源 ——
    # 同一常量写两处是本仓库的老病（端口写过九处、summon 命令表写过四处）：改了一处忘了另一处，
    # 自检要么按旧阈值放过真卡死，要么按新阈值把正常的一轮当成卡死。
    $vrf = Read-Raw (Join-Path $root 'verify.ps1')
    if ($vrf -notmatch '@\{ Name = ''hwmon''; Limit = 180;') { throw 'verify.ps1 的采样自检里 hwmon 阈值不是 180s（与 ensure-all 的 180s 必须一致）' }
    if ($vrf -notmatch '@\{ Name = ''wxmon''; Limit = 900;') { throw 'verify.ps1 的采样自检里 wxmon 阈值不是 900s（与 ensure-all 的 900s 必须一致）' }
    if ($vrf -notmatch [regex]::Escape('$nm + ''.hb''')) { throw 'verify.ps1 的采样自检没看心跳文件（只判 pid 会放过「进程在但不动」）' }

    # 心跳必须是 tmp + 原子覆盖：直接 WriteAllText 会让读到空文件的 ensure-all 判错
    if ($wx -notmatch "WriteAllText\(\`$hbFile \+ '\.tmp'") { throw 'wxmon 的心跳不是先写 .tmp' }
    if ($wx -notmatch "Move-Item -LiteralPath \(\`$hbFile \+ '\.tmp'") { throw 'wxmon 的心跳没有原子覆盖（Move-Item -Force）' }
    if ($hw -notmatch "WriteAllText\(\`$hbFile \+ '\.tmp'") { throw 'hwmon 的心跳不是先写 .tmp' }
    if ($hw -notmatch "Move-Item -LiteralPath \(\`$hbFile \+ '\.tmp'") { throw 'hwmon 的心跳没有原子覆盖（Move-Item -Force）' }

    # 行为：把采样段取到沙箱，用桩函数跑三种形态。pid 取一个真实探测过不存在的号，
    # 这样段里的 taskkill.exe /PID 打的是空靶（绝不碰真实进程）。
    $fakePid = 999999
    while (Get-Process -Id $fakePid -ErrorAction SilentlyContinue) { $fakePid = $fakePid - 7 }
    $tmp = Join-Path $env:TEMP ('dsh_wxwd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $out = Join-Path $tmp 'calls.txt'
        [IO.File]::WriteAllText((Join-Path $tmp 'wxmon.ps1'), '# stub')
        [IO.File]::WriteAllText((Join-Path $tmp 'hwmon.ps1'), '# stub')
        $wxHb = Join-Path $tmp 'wxmon.hb'
        $hwHb = Join-Path $tmp 'hwmon.hb'
        $wxPf = Join-Path $tmp 'wxmon.pid'
        $hwPf = Join-Path $tmp 'hwmon.pid'
        $headRaw = @'
$appDir = '__SAND__'
$fakePid = __FAKE__
$ErrorActionPreference = 'SilentlyContinue'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function ReadPid([string]$p) { if (Test-Path -LiteralPath $p) { return $fakePid } return 0 }
function ProcAlive([int]$q) { return ($q -eq $fakePid) }
function StartHidden([string]$exe, [string[]]$argv) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return -1 }   # 唤醒档：-1 = 查不到，这几条用例验的是别的分支
$__clock = @{ n = 0; back = __BACK__ }
function Get-Date {
    $__clock.n = $__clock.n + 1
    if ($__clock.back -and $__clock.n -gt 1) { return ([datetime]::Now).AddSeconds(-10) }
    return [datetime]::Now
}
$__sleepHook = __HOOK__
function Start-Sleep {
    param([int]$Milliseconds = 0, [int]$Seconds = 0)
    if ($__sleepHook) { & $__sleepHook }
}
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out -replace '__FAKE__', "$fakePid"
        $head = $headRaw.Replace('__BACK__', '$false').Replace('__HOOK__', '$null')
        $runner = [scriptblock]::Create($head + "`n" + $seg)
        $runnerClock = [scriptblock]::Create($headRaw.Replace('__BACK__', '$true').Replace('__HOOK__', '$null') + "`n" + $seg)
        $touchHook = "{ (Get-Item -LiteralPath '" + ($wxHb.Replace("'", "''")) + "').LastWriteTime = (Get-Date) }"
        $runnerTouch = [scriptblock]::Create($headRaw.Replace('__BACK__', '$false').Replace('__HOOK__', $touchHook) + "`n" + $seg)

        # 形态一：两个 pid 都不在 → 各恰好补起一次
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c1 = [IO.File]::ReadAllText($out)
        if (([regex]::Matches($c1, '(?m)^start$')).Count -ne 2) { throw ('采样进程都缺失时没有各补起一次：' + $c1) }
        if ($c1 -notmatch 'wxmon missing' -or $c1 -notmatch 'hwmon missing') { throw ('缺失时没记 missing 日志：' + $c1) }

        # 形态二：两个都在、wxmon 心跳 2000s 前、hwmon 心跳新鲜 → 只杀重拉 wxmon
        [IO.File]::WriteAllText($wxPf, "$fakePid")
        [IO.File]::WriteAllText($hwPf, "$fakePid")
        [IO.File]::WriteAllText($wxHb, 'ts=1')
        [IO.File]::WriteAllText($hwHb, 'ts=1')
        (Get-Item -LiteralPath $wxHb).LastWriteTime = (Get-Date).AddSeconds(-2000)
        (Get-Item -LiteralPath $hwHb).LastWriteTime = (Get-Date).AddSeconds(-2)
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c2 = [IO.File]::ReadAllText($out)
        if ($c2 -notmatch 'wxmon hung') { throw ('wxmon 心跳老化时没有判卡死：' + $c2) }
        if ($c2 -match 'hwmon hung') { throw ('hwmon 心跳新鲜时也被判成卡死（会把正在采样的进程杀掉）：' + $c2) }
        if (([regex]::Matches($c2, '(?m)^start$')).Count -ne 1) { throw ('只有 wxmon 该重拉，实际启动次数不对：' + $c2) }

        # 形态三：两个心跳都新鲜 → 一个动作都不许有
        (Get-Item -LiteralPath $wxHb).LastWriteTime = (Get-Date).AddSeconds(-5)
        (Get-Item -LiteralPath $hwHb).LastWriteTime = (Get-Date).AddSeconds(-2)
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c3 = [IO.File]::ReadAllText($out)
        if ($c3 -match '(?m)^start$') { throw ('心跳新鲜时仍然重拉了采样进程（会把正在采样的进程杀掉）：' + $c3) }
        if ($c3 -match 'hung') { throw ('心跳新鲜时被判成卡死：' + $c3) }
        if ($c3 -match 'refreshed') { throw ('心跳新鲜时仍走到复核分支：' + $c3) }

        # 形态四（2026-12-19 真机）：复核窗口里系统时钟被回拨（唤醒后 w32time 实测 -5.2 秒）→
        # 文件 mtime 一动不动也必须判卡死。旧判据用两次年龄相减（1990 < 2000）会把卡死当成 refreshed。
        (Get-Item -LiteralPath $wxHb).LastWriteTime = (Get-Date).AddSeconds(-2000)
        (Get-Item -LiteralPath $hwHb).LastWriteTime = (Get-Date).AddSeconds(-2)
        [IO.File]::WriteAllText($out, '')
        & $runnerClock
        $c4 = [IO.File]::ReadAllText($out)
        if ($c4 -match 'refreshed') { throw ('时钟回拨被当成「心跳前进了」（卡死采样会被放走）：' + $c4) }
        if ($c4 -notmatch 'wxmon hung') { throw ('时钟回拨时没有判 wxmon 卡死：' + $c4) }
        if (([regex]::Matches($c4, '(?m)^start$')).Count -ne 1) { throw ('时钟回拨形态下启动次数不对：' + $c4) }

        # 形态五：复核窗口里心跳文件真的被写了一次（mtime 前进）→ 记 refreshed 放走、零重拉
        (Get-Item -LiteralPath $wxHb).LastWriteTime = (Get-Date).AddSeconds(-2000)
        (Get-Item -LiteralPath $hwHb).LastWriteTime = (Get-Date).AddSeconds(-2)
        [IO.File]::WriteAllText($out, '')
        & $runnerTouch
        $c5 = [IO.File]::ReadAllText($out)
        if ($c5 -notmatch 'wxmon heartbeat refreshed') { throw ('心跳真的前进时没有记 refreshed：' + $c5) }
        if ($c5 -match '(?m)^start$') { throw ('心跳真的前进时仍杀了采样进程：' + $c5) }
        if ($c5 -match 'wxmon hung') { throw ('心跳真的前进时仍判卡死：' + $c5) }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    'wxmon 900s / hwmon 180s 心跳老了才杀 + 当场重拉；pid 缺失才补；心跳新鲜时零动作（静态 + 沙箱活体五形态，含时钟回拨 / 心跳真前进）'
} -Hint '这段是「进程在但循环不动」唯一的自动恢复手段（2026-11-24 wxmon 12 小时不写盘）；改 ensure-all 时别把它删了，也别把 hwmon 拿掉'

Test-Case RES-021 '健壮' '睡眠恢复后采样不拖延（排程按墙钟，不按 Start-Sleep）' medium {
    # 2026-11-25 实测：00:21 睡下、12:31:49 唤醒，wxmon 还在把剩下的 300 秒睡完 ——
    # 天气面板在唤醒后两分半里显示的是昨晚的温度（wx-data.js 直到 12:34 才更新）。
    # 根因是 Start-Sleep 的计时随系统睡眠一起被冻结，而它醒来后要继续睡完「剩余时间」。
    # 改法：睡到墙钟上的截止时刻（每 5 秒看一眼 Get-Date），唤醒后最多 5 秒进入下一轮。
    $root = Get-DshRoot
    $wx = Read-Raw (Join-Path $root 'drawer\wxmon.ps1')

    if ($wx -match '(?m)^\s*Start-Sleep -Seconds \$Interval\s*$') {
        throw 'wxmon 主循环还在用 Start-Sleep -Seconds $Interval（睡眠会冻结它的计时，唤醒后仍要睡完剩余时间）'
    }
    if ($wx -notmatch '\$deadline\s*=\s*\(Get-Date\)\.AddSeconds\(\$Interval\)') {
        throw 'wxmon 没有按墙钟算截止时刻（$deadline = (Get-Date).AddSeconds($Interval)）'
    }
    if ($wx -notmatch '\$left\s*=\s*\(\$deadline - \(Get-Date\)\)\.TotalSeconds') {
        throw 'wxmon 的等待循环没有用墙钟判断剩余时间'
    }
    # 轮询粒度必须够细：唤醒后要几秒内就重采，而不是再等一整轮
    if ($wx -notmatch 'Start-Sleep -Seconds 5') { throw 'wxmon 的墙钟轮询粒度不是 5 秒（醒来后可能白等几十秒）' }
    # 睡过头要留痕：否则「醒来数据是旧的」只能靠猜
    if ($wx -notmatch 'wake gap') { throw 'wxmon 睡过头没有留痕（wake gap …）' }
    # 2026-12-09 补：上面那行只覆盖「等待期间」睡着。若睡眠从一轮的「开工之后」开始（休眠会冻结
    # 正在等的 HTTP 请求），醒来后这一轮带着超时结束、$roundEnd 变成醒来后的时刻，
    # wake gap 永远不出现 —— 当天 08:02 睡下、21:37 醒来那段 13.6 小时在 wxmon.log 里
    # 一个字都没有，旁边只有一条看起来像「天气源超时」的假故障。判据先剥整行注释再匹配
    #（这段解释本身就写在注释里，不剥会自己判自己）。
    $wxCode = (($wx -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($wxCode -notmatch '\$roundT0\s*=\s*Get-Date') { throw 'wxmon 没有记录一轮的开工时刻（$roundT0），「开工后才睡着」那一轮跨睡眠就查不出来' }
    if ($wxCode -notmatch 'round span') { throw 'wxmon 没有「一轮开工期间睡着」的留痕（round span …）—— wake gap 只在等待期睡着时才写得出来' }
    if ($wxCode -notmatch '\$roundSpan -gt 120') { throw 'wxmon 的跨睡眠判据没有 120 秒边界（正常一轮最长约 40 秒，边界太松等于把这条关掉）' }

    # 对照：hwmon 2s 一轮，睡眠冻结 2 秒可以忽略，不该跟着改（避免为了统一而引入新风险）
    $hw = Read-Raw (Join-Path $root 'drawer\hwmon.ps1')
    if ($hw -match '\$deadline\s*=\s*\(Get-Date\)') { throw 'hwmon 也改成了墙钟排程：它 2 秒一轮，睡眠冻结可忽略，不必冒这个险' }

    'wxmon 按墙钟排程（5 秒粒度）+ 睡过头留痕（等待期 wake gap / 开工期 round span 两种）；hwmon 保持 2 秒直睡'
} -Hint '症状：合盖/睡眠唤醒后天气面板显示昨晚的天气，几分钟后自己变对。这条一旦退回 Start-Sleep，睡醒延迟就回来了'

Test-Case RES-022 '健壮' '代理看护：不健康时既不许杀也不许补起（沙箱活体）' medium {
    # RES-019 只做静态文本断言（有没有 taskkill、有没有 left to watch 那行）。「文本对、行为错」
    # 的变异能躲过它：在 elseif (-not (AgentHealthy)) 分支里补一句 StartHidden，文本上仍然干净
    # （没有 taskkill、left to watch 也还在），行为却变成「每 2 分钟拉起一个新代理」——
    # 正是 2026-11-14 那场重启风暴的另一半形状。所以这条把代理段取到沙箱里，只看行为。
    # 与 RES-020（采样段）、STA-022（守卫段）同一套手法：段内 taskkill 用真探测过不存在的 pid 打空靶。
    $root = Get-DshRoot
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $s = $ens.IndexOf('# 3) 代理')
    $e = $ens.IndexOf('# 3b) 采样进程')
    if ($s -lt 0 -or $e -le $s) { throw 'ensure-all 里找不到「3) 代理」段（代理只看 pid 在不在，不健康就没人管了）' }
    $seg = $ens.Substring($s, $e - $s)
    # 3b 之前的这一段必须真的走到「不健康 → 交回看门狗」分支，否则沙箱里三种形态都验不出意义
    if ($seg -notmatch 'left to watch') { throw '「3) 代理」段里没有 left to watch 分支（取了错段，或收敛被改回去了）' }

    $fakePid = 999999
    while (Get-Process -Id $fakePid -ErrorAction SilentlyContinue) { $fakePid = $fakePid - 7 }
    $tmp = Join-Path $env:TEMP ('dsh_agentwd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $out = Join-Path $tmp 'calls.txt'
        [IO.File]::WriteAllText((Join-Path $tmp 'dsh-agent.ps1'), '# stub')
        $pidF = Join-Path $tmp 'dsh-agent.pid'
        $head = @'
$appDir = '__SAND__'
$fakePid = __FAKE__
$ErrorActionPreference = 'SilentlyContinue'
$agentPidF   = Join-Path $appDir 'dsh-agent.pid'
$agentHbF    = Join-Path $appDir 'dsh-agent.hb'
$agentScript = Join-Path $appDir 'dsh-agent.ps1'
$AgentPort   = 1
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function ReadPid([string]$p) { if (Test-Path -LiteralPath $p) { return $fakePid } return 0 }
function ProcAlive([int]$q) { return ($q -eq $fakePid) }
function AgentHealthy { return [bool]$global:__dshHealthy }
function StartHidden([string]$exe, [string[]]$argv) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return -1 }   # 唤醒档：-1 = 查不到，这几条用例验的是别的分支
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out -replace '__FAKE__', "$fakePid"
        $runner = [scriptblock]::Create($head + "`n" + $seg)

        # 形态一：pid 不在 → 恰好补起一次
        if (Test-Path -LiteralPath $pidF) { [IO.File]::Delete($pidF) }
        $global:__dshHealthy = $true
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c1 = [IO.File]::ReadAllText($out)
        if (([regex]::Matches($c1, '(?m)^start$')).Count -ne 1) { throw ('代理缺失时没有恰好补起一次：' + $c1) }
        if ($c1 -notmatch 'agent missing') { throw ('代理缺失时没记 missing 日志：' + $c1) }

        # 形态二：pid 在、但不健康 → 一行 left to watch，不许拉、不许杀
        [IO.File]::WriteAllText($pidF, "$fakePid")
        $global:__dshHealthy = $false
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c2 = [IO.File]::ReadAllText($out)
        if ($c2 -match '(?m)^start$') { throw ('代理活着但不健康时又拉起了一个（第二个动手者，重启风暴就是这么来的）：' + $c2) }
        if ($c2 -notmatch 'left to watch') { throw ('代理不健康时没有交回看门狗（变成静默不管）：' + $c2) }

        # 形态三：pid 在、健康 → 一个动作、一行日志都不许有
        $global:__dshHealthy = $true
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c3 = [IO.File]::ReadAllText($out)
        if ($c3.Trim() -ne '') { throw ('代理健康时仍然动手了（每 2 分钟一次无谓动作）：' + $c3) }
    } finally {
        $global:__dshHealthy = $null
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '代理段只补缺失：pid 不在恰好起一次、不健康只记 left to watch、健康时零动作（沙箱活体三形态）'
} -Hint '2026-11-15「重启权收敛成一个」的行为级护栏：ensure-all 一旦又开始拉/杀不健康的代理，重启风暴就会复发'

Test-Case RES-023 '健壮' '快捷启动栏宿主有看护：互斥体不在就拉起' low {
    # 2026-11-26 挂账：ensure-all 管着抽屉 / 代理 / 看门狗 / 桥 / 两个采样 / 游戏守卫，
    # 唯独 dock-add-host.ps1（快捷启动栏的「添加」宿主）没人管 —— 它只在登录时被拉起一次。
    # 挂掉以后表现极安静：点「＋」→ 代理写 dock-add.trigger → 无人消费 → 「点了没反应」，
    # 而且那条 trigger 会一直留着，下次登录宿主一上来就自己弹出选择框。
    # 判活只看互斥体（不扫命令行：探针命令会误匹配，11-14 桥就是这么误判的），
    # 所以两边写的互斥体名必须逐字一致 —— 错一个字符就变成「每 2 分钟拉一个、每个都立刻退」。
    $root = Get-DshRoot
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $host_ = Read-Raw (Join-Path $root 'drawer\dock-add-host.ps1')

    $mHost = [regex]::Match($host_, 'New-Object System\.Threading\.Mutex\(\$false,\s*''([^'']+)''\)')
    if (-not $mHost.Success) { throw 'dock-add-host.ps1 里找不到它申请互斥体那一行（判活依据消失了）' }
    $mtxHost = $mHost.Groups[1].Value

    $s = $ens.IndexOf('# 4b) 快捷启动栏')
    $e = $ens.IndexOf('# >>> SessionGuard patch B >>>')
    if ($s -lt 0 -or $e -le $s) { throw 'ensure-all 里找不到「4b) 快捷启动栏」段（宿主挂了没人补）' }
    $seg = $ens.Substring($s, $e - $s)

    $mEns = [regex]::Match($seg, "Test-Mutex '([^']+)'")
    if (-not $mEns.Success) { throw 'ensure-all 的宿主看护段没有用 Test-Mutex 判活（扫命令行会误匹配探针）' }
    if ($mEns.Groups[1].Value -ne $mtxHost) {
        throw ('两边的互斥体名不一致（宿主申请 [' + $mtxHost + ']，巡检等 [' + $mEns.Groups[1].Value + ']）—— 会每 2 分钟拉起一个立刻退出的进程')
    }
    if ($seg -notmatch 'dock-add-host\.ps1') { throw '看护段没有指向 dock-add-host.ps1' }
    if ($seg -notmatch "dock-add-host missing") { throw '拉起宿主时没有留痕（事后不知道它被谁拉起来过）' }
    if ($seg -notmatch 'StartHidden') { throw '看护段没有真正拉起宿主（只记日志不补）' }

    # 宿主挂了原本零痕迹（没有 pid、没有心跳、没有日志），只能翻 ensure-all.log 反推它被补起过。
    # 2026-11-29 起它自己写 dock-add-host.log —— 下面几条咬住「看得见」这件事本身：
    # 文件落在安装目录、Add-Type 失败（最常见的「起来就退」）要留痕、超限要改名而不是截空。
    if ($host_ -notmatch '\$logFile\s*=\s*Join-Path\s+\$root\s+''dock-add-host\.log''') {
        throw 'dock-add-host.ps1 没有把日志落到安装目录的 dock-add-host.log（挂了就又回到零痕迹）'
    }
    if ($host_ -notmatch 'function Log\(') { throw 'dock-add-host.ps1 没有 Log() 函数' }
    if ($host_ -notmatch 'Add-Type FAILED') { throw 'Add-Type 失败时没留痕 —— 那正是「起来就退」最常见的一种，缺它就只看到 ensure-all 每 2 分钟拉一次' }
    if ($host_ -notmatch 'host: start pid=') { throw '启动成功没留痕（看不出它到底起来过没有）' }
    if ($host_ -notmatch '256KB') { throw '宿主日志没有尺寸阈值（常驻进程的日志会无限长大）' }
    if ($host_ -notmatch 'Move-Item[^\r\n]*\$logFile[^\r\n]*\.1') { throw '宿主日志超限时没有改名成 .1（截空会把唯一的历史抹掉）' }

    # 第三个地方也写着这个互斥体名：verify.ps1（自检里判「宿主在不在」）。三处必须逐字一致 ——
    # 只改宿主与巡检、漏了自检，自检就永远报「宿主没在跑」（那是 info，不挡退出码，慢慢就没人信了）。
    $vfy = Read-Raw (Join-Path $root 'verify.ps1')
    $iV = $vfy.IndexOf('快捷启动栏宿主')
    if ($iV -lt 0) { throw 'verify.ps1 没有「快捷启动栏宿主」这一段（宿主挂了自检看不见，只能翻 ensure-all.log）' }
    $mV = [regex]::Match($vfy.Substring($iV), "OpenExisting\('([^']+)'\)")
    if (-not $mV.Success) { throw 'verify.ps1 判宿主存活没有走互斥体（OpenExisting），扫命令行或看 pid 都会误判' }
    if ($mV.Groups[1].Value -ne $mtxHost) { throw ('verify.ps1 的互斥体名与宿主不一致（宿主 [' + $mtxHost + ']，自检 [' + $mV.Groups[1].Value + ']）—— 自检会永远说「宿主没在跑」') }

    # 行为：互斥体在 → 一个动作都不许有；不在 → 恰好拉起一次
    $tmp = Join-Path $env:TEMP ('dsh_dockwd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $out = Join-Path $tmp 'calls.txt'
        [IO.File]::WriteAllText((Join-Path $tmp 'dock-add-host.ps1'), '# stub')
        $head = @'
$appDir = '__SAND__'
$ErrorActionPreference = 'SilentlyContinue'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function Test-Mutex([string]$n) { return [bool]$global:__dshMtx }
function StartHidden([string]$exe, [string[]]$argv) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return -1 }   # 唤醒档：-1 = 查不到，这几条用例验的是别的分支
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out
        $runner = [scriptblock]::Create($head + "`n" + $seg)

        $global:__dshMtx = $true
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c1 = [IO.File]::ReadAllText($out)
        if ($c1.Trim() -ne '') { throw ('宿主还在跑时仍然动手了（每 2 分钟拉一个多余进程）：' + $c1) }

        $global:__dshMtx = $false
        [IO.File]::WriteAllText($out, '')
        & $runner
        $c2 = [IO.File]::ReadAllText($out)
        if (([regex]::Matches($c2, '(?m)^start$')).Count -ne 1) { throw ('宿主不在时没有恰好拉起一次：' + $c2) }
        if ($c2 -notmatch 'dock-add-host missing') { throw ('宿主不在时没记日志：' + $c2) }
    } finally {
        $global:__dshMtx = $null
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    ('宿主互斥体 ' + $mtxHost + ' 三处（宿主 / ensure-all / verify.ps1）逐字一致；互斥体在零动作、不在恰好拉起一次（静态 + 沙箱活体）')
} -Hint '症状：抽屉里点「＋」没反应，而 /adddock.gif 明明回了 GIF。查 ensure-all.log 有没有 dock-add-host missing；改互斥体名要两边一起改'


Test-Case RES-024 '健壮' '采样写盘失败要留痕（心跳新鲜 ≠ 数据写进去了）' medium {
    # 2026-11-30：两个采样脚本的写盘分支原来都是 try { … } catch { }。壁纸目录被换掉 / 权限变了 /
    # 文件被占住时异常被吞掉，而心跳（hwmon.hb / wxmon.hb）照旧每轮刷新 —— 于是 ensure-all 判
    # 「它在转」、verify 判「心跳新鲜」、RUN-014/15 也全绿，面板却冻在最后一帧；只有 RES-009 会报，
    # 而它还会被「机器刚睡醒」的宽限解释成 warn。这条把「失败要说出来」钉住：
    #   ①静态：两个脚本必须把写盘失败记进自己的日志；Move-Item 必须带 -ErrorAction Stop
    #     （本仓库常驻脚本的 $ErrorActionPreference 都是 SilentlyContinue，不加它函数会把失败
    #     当成成功，正是这次要修的病）；
    #   ②静态：verify.ps1 在心跳之外必须再看一眼壁纸目录里那份数据文件的 mtime；
    #   ③活体：把 hwmon.ps1 拷进沙箱（互斥体改名 + LOCALAPPDATA 改指沙箱 + 目录复核间隔 1 秒），
    #     先用一个同名目录挡住 hw-data.tmp → 必须写失败、留痕、心跳照旧；再把障碍移开 →
    #     必须自己恢复；最后把沙箱壁纸目录「搬走」→ 必须自己跟到新目录（dir: 行）。
    #     全程不碰真实采样进程（真 hwmon 持有的是另一个互斥体）。
    $root = Get-DshRoot
    $hw = Read-Raw (Join-Path $root 'drawer\hwmon.ps1')
    $wx = Read-Raw (Join-Path $root 'drawer\wxmon.ps1')
    $vfy = Read-Raw (Join-Path $root 'verify.ps1')

    if ($hw -notmatch "'DesktopPage\\hwmon\.log'") { throw 'hwmon.ps1 没把日志落到 hwmon.log（写盘失败仍然零痕迹）' }
    if ($hw -notmatch 'write failed') { throw 'hwmon.ps1 写盘失败时没留痕（面板冻住时看不出是「没写进去」）' }
    if ($hw -notmatch '\$lastFailLog') { throw 'hwmon.ps1 写盘失败的日志没有限流（2 秒一轮会把日志刷爆）' }
    if ($hw -notmatch 'write ok \(recovered') { throw 'hwmon.ps1 写盘恢复后没有留痕（看不出它是从什么时候好起来的）' }
    if ($hw -notmatch 'Move-Item[^\r\n]*\$outFile[^\r\n]*-Force[^\r\n]*-ErrorAction Stop') {
        throw 'hwmon.ps1 的 Move-Item 没有 -ErrorAction Stop（$ErrorActionPreference=SilentlyContinue 下失败会被当成成功）'
    }
    if ($hw -notmatch "\$resolveEvery = 600") { throw 'hwmon.ps1 没有壁纸目录复核间隔（Lively 换了一份副本后它永远不知道）' }
    if ($hw -notmatch "Write-HwLog \('dir: '") { throw 'hwmon.ps1 换壁纸目录时没留痕（静默搬走没人看得出来）' }
    if ($hw -notmatch "'start pid='") { throw 'hwmon.ps1 启动时没留痕（「它到底在往哪个壁纸目录写」只能靠猜）' }

    if ($wx -notmatch 'write failed') { throw 'wxmon.ps1 写盘失败时没留痕（wx-data.js 冻住而日志干净）' }
    if ($wx -notmatch 'write ok \(recovered') { throw 'wxmon.ps1 写盘恢复后没有留痕' }
    if ($wx -notmatch 'Move-Item[^\r\n]*\$outFile[^\r\n]*-Force[^\r\n]*-ErrorAction Stop') {
        throw 'wxmon.ps1 的 Move-Item 没有 -ErrorAction Stop（失败会被静默吞掉）'
    }
    if ($wx -notmatch "Write-WxLog \('dir: '") { throw 'wxmon.ps1 换壁纸目录时没留痕' }
    if ($wx -notmatch "'start pid='") { throw 'wxmon.ps1 启动时没留痕（看不出它在写哪个壁纸目录）' }

    if ($vfy -notmatch 'hw-data\.js') { throw 'verify.ps1 的采样段没看 hw-data.js（心跳新鲜但数据没落盘就报不出来）' }
    if ($vfy -notmatch 'wx-data\.js') { throw 'verify.ps1 的采样段没看 wx-data.js' }
    if ($vfy -notmatch '心跳却还在刷') { throw 'verify.ps1 没把「心跳在刷但数据没更新」说成写盘失败（人看了不知道往哪查）' }

    # ---- 活体：沙箱里跑一遍「失败 → 留痕 → 恢复 → 跟随新目录」
    $tmp = Join-Path $env:TEMP ('dsh_hwwrite_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $wallA = Join-Path $tmp 'wallA'
    $appDir = Join-Path $tmp 'DesktopPage'
    [void](New-Item -ItemType Directory -Path $wallA -Force)
    [void](New-Item -ItemType Directory -Path $appDir -Force)
    $oldWall = $env:DSH_WALLPAPER
    $p = $null
    try {
        # 沙箱壁纸目录只需要 index.html（Resolve-WallpaperDir 的第一档判据）
        [IO.File]::WriteAllText((Join-Path $wallA 'index.html'), '<html></html>')
        # 障碍：hw-data.tmp 做成目录 → WriteAllText 必抛。不依赖 ACL，也不用改权限。
        [void](New-Item -ItemType Directory -Path (Join-Path $wallA 'hw-data.tmp') -Force)

        # 沙箱副本：互斥体改名（真 hwmon 在跑时它才拿得到）、LOCALAPPDATA 指向沙箱（pid/hb/log
        # 全落沙箱）、目录复核间隔 1 秒（否则要等 10 分钟才看得到跟随行为）
        $sand = $hw.Replace('Global\DesktopPage_hwmon', ('Global\DesktopPage_hwmon_SANDBOX' + $PID))
        $sand = $sand.Replace('$env:LOCALAPPDATA', ("'" + $tmp + "'"))
        $sand = $sand.Replace('$resolveEvery = 600', '$resolveEvery = 1')
        $sandFile = Join-Path $tmp 'hwmon_sandbox.ps1'
        [IO.File]::WriteAllText($sandFile, $sand, (New-Object System.Text.UTF8Encoding($true)))

        $logF = Join-Path $appDir 'hwmon.log'
        $hbF = Join-Path $appDir 'hwmon.hb'
        $env:DSH_WALLPAPER = $wallA
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $sandFile + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)

        # 形态一：写不进去 → 必须留痕，而且心跳还在刷（这正是「看不见」的那种组合）
        $deadline = (Get-Date).AddSeconds(30)
        $seen = $false
        while ((Get-Date) -lt $deadline) {
            if ((Test-Path -LiteralPath $logF) -and ([IO.File]::ReadAllText($logF) -match 'write failed')) { $seen = $true; break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $seen) { throw '沙箱里写盘失败后 hwmon.log 没有任何记录（真机上就是「面板冻住、日志干净」）' }
        # 心跳在失败日志之后几毫秒才落盘（同一轮的先后顺序就是这样），
        # 原来这里紧跟一句 Test-Path，撞上竞态就假红一次（2026-12-01 全量复跑踩到）。给 3 秒窗口。
        $hbDeadline = (Get-Date).AddSeconds(3)
        while (-not (Test-Path -LiteralPath $hbF) -and (Get-Date) -lt $hbDeadline) { Start-Sleep -Milliseconds 100 }
        if (-not (Test-Path -LiteralPath $hbF)) { throw '写盘失败时心跳也没写 —— 那就分不清「没写进去」与「进程不动」了' }
        $dataA = Join-Path $wallA 'hw-data.js'
        if (Test-Path -LiteralPath $dataA) { throw '障碍还在却写成功了（沙箱不成立，判据会变成假绿）' }

        # 形态二：障碍移开 → 自己恢复并落盘，日志要有 recovered 行
        [System.IO.Directory]::Delete((Join-Path $wallA 'hw-data.tmp'))
        $deadline = (Get-Date).AddSeconds(25)
        $rec = $false
        while ((Get-Date) -lt $deadline) {
            if (([IO.File]::ReadAllText($logF) -match 'write ok \(recovered') -and (Test-Path -LiteralPath $dataA)) { $rec = $true; break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $rec) { throw '障碍移开后没有恢复（既不落盘也没有 write ok (recovered) 行）' }

        # 形态三：沙箱壁纸目录「搬走」→ 必须自己跟到含 dsh.js 的新目录并留 dir: 行
        $lib = Join-Path $tmp 'Lively Wallpaper\Library\wallpapers\wallB'
        [void](New-Item -ItemType Directory -Path $lib -Force)
        [IO.File]::WriteAllText((Join-Path $lib 'dsh.js'), '// sandbox')
        [System.IO.File]::Delete((Join-Path $wallA 'index.html'))
        $deadline = (Get-Date).AddSeconds(25)
        $moved = $false
        while ((Get-Date) -lt $deadline) {
            if (([IO.File]::ReadAllText($logF) -match 'dir: ') -and (Test-Path -LiteralPath (Join-Path $lib 'hw-data.js'))) { $moved = $true; break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $moved) { throw '壁纸目录换了之后没有跟过去（会一直往没人读的旧目录写，面板永久冻住）' }
    } finally {
        if ($oldWall) { $env:DSH_WALLPAPER = $oldWall } else { [System.Environment]::SetEnvironmentVariable('DSH_WALLPAPER', $null, 'Process') }
        if ($p -and -not $p.HasExited) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { } }
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '两个采样都留痕（write failed / recovered / dir:），Move-Item 带 -ErrorAction Stop；verify 看数据文件 mtime；沙箱活体三形态（失败留痕 / 恢复 / 跟随新目录）'
} -Hint '症状：硬件或天气面板冻在最后一帧，而 hwmon.hb / wxmon.hb 是新鲜的（ensure-all 与 verify 都说它在转）。先看 hwmon.log / wxmon.log 的 write failed 与 dir: 行'


Test-Case RES-025 '健壮' '天气取数失败要留痕（源挂了不许只剩一个不动的 upd）' medium {
    # 失败分支的姿势本身是对的（沿用上次正文 + 只刷 ts，壁纸不会卡在旧值上），
    # 但它是静默的：天气源连续挂三个小时，wxmon.log 一行不写，而 wx-data.js 的 mtime
    # 每 5 分钟照旧前进 —— RES-009 与 verify.ps1 都判健康，屏幕上只有一个不再变化的 upd。
    # 这与 11-24「进程活着但不动」、11-30「心跳新鲜但写盘失败」是同一族洞：安静地降级。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')

    # 1) 静态：失败要记、恢复要记、要有计数器 + 限流（300s 一轮，不能刷屏）
    if ($t -notmatch 'weather: fetch failed') { throw '取数失败不留痕（源挂了 wxmon.log 一行都没有）' }
    if ($t -notmatch 'weather: recovered after') { throw '恢复时不记（看不出「刚才那段时间是不准的」）' }
    if ($t -notmatch '\$weatherFailN\+\+') { throw '没有失败计数器（限流与恢复都无从谈起）' }
    if ($t -notmatch 'TotalMinutes\s+-ge\s+\d+') { throw '失败日志没有限流（300s 一轮会刷满日志）' }
    # catch 分支必须真的写日志（只在注释里写不算）
    # 2026-12-03：这里原来直接 IndexOf('weather: fetch failed') —— 而 wxmon.ps1 的**注释**
    # 也会引用这行日志（本轮就在 Nominatim 熔断那段里引了一次），于是锚点落在注释上，
    # LastIndexOf('} catch {') 抓到的是上游另一个 catch，chunk 里自然没有计数器，判据自己假红。
    # 改成：先剥掉整行注释，再锚在**带引号的字符串字面量**上（注释里引用日志名不算代码）。
    $codeOnly = (($t -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
    $ci = $codeOnly.IndexOf("'weather: fetch failed")
    if ($ci -lt 0) { throw '找不到取数失败的日志行（代码里没有这条日志）' }
    $cs = $codeOnly.LastIndexOf('} catch {', $ci)
    if ($cs -lt 0) { throw '取数失败的日志不在 catch 分支里' }
    $chunk = $codeOnly.Substring($cs, [Math]::Min(1500, $codeOnly.Length - $cs))
    if ($chunk -notmatch 'weatherFailN\+\+') { throw '取数失败分支里没有计数器自增' }
    if ($chunk -notmatch 'Write-WxLog') { throw '取数失败分支里没有 Write-WxLog（还是静默的）' }

    # 2) 活体（沙箱）：脚本拷到临时目录、互斥体换名、所有外网主机换成必然连不上的地址，
    #    种一份 wx-data.js 看「沿用上次正文 + 刷新 ts」还在不在。
    #    不碰真实 wx-data.js、不抢真实互斥体、不影响正在跑的 wxmon。
    $tmp = Join-Path $env:TEMP ('dsh_wxfail_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $app = Join-Path $tmp 'DesktopPage'
    $wall = Join-Path $tmp 'wall'
    [void](New-Item -ItemType Directory -Path $app -Force)
    [void](New-Item -ItemType Directory -Path $wall -Force)
    $child = $null
    try {
        [System.IO.File]::WriteAllText((Join-Path $wall 'index.html'), '<html></html>')
        [System.IO.File]::WriteAllText((Join-Path $wall 'dsh.js'), '//probe')
        $seedJs = "/* generated by wxmon.ps1 */`nwindow.__WX = { ts: 1, city: '广州', temp: 22.2, feels: 22.2, hum: 60, rain: 0, cond: '晴', dress: '长袖衬衫', tmin: 20, tmax: 25, upd: '00:00' };`n"
        [System.IO.File]::WriteAllText((Join-Path $wall 'wx-data.js'), $seedJs)

        $code = $t -replace [regex]::Escape('Global\DesktopPage_wxmon'), ('Global\DesktopPage_wxmon_SBX' + $PID)
        foreach ($h in @('api.open-meteo.com', 'nominatim.openstreetmap.org', 'api.bigdatacloud.net', 'ipwho.is', 'ipinfo.io', 'ip-api.com')) {
            $code = $code -replace [regex]::Escape($h), '127.0.0.1:9'
        }
        $sbx = Join-Path $tmp 'wxmon.ps1'
        [System.IO.File]::WriteAllText($sbx, $code, (New-Object System.Text.UTF8Encoding($true)))

        $wrap = Join-Path $tmp 'run.ps1'
        $wrapCode = '$env:LOCALAPPDATA = ' + "'" + $tmp + "'" + "`r`n" +
                    '$env:DSH_WALLPAPER = ' + "'" + $wall + "'" + "`r`n" +
                    '& ' + "'" + $sbx + "'" + ' -Interval 2' + "`r`n"
        [System.IO.File]::WriteAllText($wrap, $wrapCode, (New-Object System.Text.UTF8Encoding($true)))

        $child = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $wrap)

        $logPath = Join-Path $app 'wxmon.log'
        $log = ''
        # 等第一条失败日志（定位那段在沙箱里也是必然失败，整体几秒到十几秒）
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 1
            if (Test-Path -LiteralPath $logPath) {
                $log = [System.IO.File]::ReadAllText($logPath, [System.Text.Encoding]::UTF8)
                if ($log -match 'weather: fetch failed') { break }
            }
        }
        if ($log -notmatch 'start pid=') { throw '沙箱 wxmon 没有启动留痕（进程根本没跑起来）' }
        if ($log -notmatch 'weather: fetch failed') { throw '天气源连不上时一行日志都没有（还是静默降级）' }
        # 再等 6 秒（3 轮），限流生效的话不该出现第二行
        Start-Sleep -Seconds 6
        $log = [System.IO.File]::ReadAllText($logPath, [System.Text.Encoding]::UTF8)
        $hits = ([regex]::Matches($log, 'weather: fetch failed')).Count
        if ($hits -gt 1) { throw ('失败日志没限流：几秒内记了 ' + $hits + ' 行（300s 一轮时会把日志刷满）') }

        $after = [System.IO.File]::ReadAllText((Join-Path $wall 'wx-data.js'), [System.Text.Encoding]::UTF8)
        if ($after -notmatch "city: '广州'") { throw '取数失败时把上次的正文弄丢了（面板会显示空/错城市）' }
        if ($after -notmatch 'temp: 22.2') { throw '取数失败时把上次的数值弄丢了' }
        if ($after -notmatch 'ts: (\d+)') { throw '取数失败时没刷新 ts（壁纸不会再拉新文件）' }
        if ([long]$Matches[1] -le 1) { throw '取数失败时 ts 没前进' }
    } finally {
        if ($child) { try { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue } catch { } }
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '失败首条必记 + 限流 30 分钟 + 恢复留痕；沙箱活体：连不上时只记 1 行，上次正文原样保留、ts 照旧前进'
} -Hint '症状：天气面板的温度一整天不动，但 wx-data.js 的 mtime 是新的、wxmon.hb 也是新鲜的（自检说它健康）。看 wxmon.log 有没有 weather: fetch failed'

Test-Case RES-026 '健壮' '采样进程刚起时不许误报「心跳不存在」' medium {
    # 2026-12-02 02:12 实测：手动重启 wxmon 后 6 秒跑 verify.ps1，报
    #   [FAIL] wxmon 不健康（心跳文件不存在）—— 自愈也没成功，面板会冻在最后一帧
    # 而进程完全正常 —— 它正卡在首次定位上（系统定位 8s + 反查 6s/8s + IP 三家，全失手时
    # 40 秒以上），这段窗口里一份心跳都还没写。同一个洞还有第二面：ensure-all 的采样段对
    # 「pid 在、心跳文件不在」是零动作（$spAge=-1，两个分支都不进）—— 真卡死在首次定位里，
    # 反而永远没人管。修法：pid 落盘那一刻就先写一份心跳，之后每轮照旧刷新。
    $root = Get-DshRoot
    $wx = Read-Raw (Join-Path $root 'drawer\wxmon.ps1')
    $vrf = Read-Raw (Join-Path $root 'verify.ps1')

    # 1) 静态：第一次心跳必须在 Resolve-Loc 之前（写晚了那 10~40 秒照样是空窗），循环里还要继续刷
    $iFn = $wx.IndexOf('function Write-WxHb')
    if ($iFn -lt 0) { throw 'wxmon.ps1 里没有 Write-WxHb（心跳还只写在循环里，启动窗口一份都没有）' }
    $iPid = $wx.IndexOf('[System.IO.File]::WriteAllText($pidFile, "$PID")')
    if ($iPid -lt 0) { throw '找不到写 wxmon.pid 的那一行（判据要按它定位第一次心跳）' }
    $iFirst = $wx.IndexOf('Write-WxHb', $iPid)
    $iRes = $wx.IndexOf('$loc = Resolve-Loc')
    if ($iFirst -lt 0 -or $iRes -lt 0) { throw '找不到第一次心跳调用，或找不到 Resolve-Loc' }
    if ($iFirst -lt $iPid) { throw '第一次心跳写在了 pid 落盘之前（判活的一方那时还看不到这个进程）' }
    if ($iFirst -gt $iRes) { throw '第一次心跳不在「pid 落盘之后、Resolve-Loc 之前」（写晚了：首次定位那 10~40 秒仍是「没心跳」的窗口）' }
    if (([regex]::Matches($wx, 'Write-WxHb')).Count -lt 3) { throw '心跳只剩一处调用（应当有：定义 + 启动那一刻 + 每轮）' }

    # 2) 静态：verify 要认「刚起」这回事，而且宽限必须有上界
    if ($vrf -notmatch '还没写第一份心跳') { throw 'verify.ps1 对「pid 在、心跳文件不在」仍然直接判 FAIL（那正是误报现场）' }
    if ($vrf -notmatch 'StartTime') { throw 'verify.ps1 没看进程启动时间（判不出「刚起」与「真的不动」）' }
    if ($vrf -notmatch '\$procAge\s+-le\s+300') { throw 'verify.ps1 的「刚起」宽限没有上界（超过 300 秒就该判 FAIL，否则心跳永远没有也能全绿）' }
    $iInfo = $vrf.IndexOf('还没写第一份心跳')
    $iBad = $vrf.IndexOf('Bad ($nm + " 不健康')
    if ($iBad -lt 0) { throw 'verify.ps1 里找不到采样段的 Bad 调用（判据取错了段）' }
    if ($iInfo -gt $iBad) { throw '「刚起」分支写在判 FAIL 之后（等于没生效）' }

    # 3) 活体 A：把沙箱副本的启动路径「卡住」（Resolve-Loc 换成 sleep），心跳必须在这之前落盘。
    #    不依赖网络，也不碰真实 wxmon（互斥体加 _HB 后缀）。
    $tmp = Join-Path $env:TEMP ('dsh_hbearly_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $app = Join-Path $tmp 'DesktopPage'
    $wall = Join-Path $tmp 'wall'
    [void](New-Item -ItemType Directory -Path $app -Force)
    [void](New-Item -ItemType Directory -Path $wall -Force)
    $child = $null
    try {
        [System.IO.File]::WriteAllText((Join-Path $wall 'index.html'), '<html></html>')
        [System.IO.File]::WriteAllText((Join-Path $wall 'dsh.js'), '//probe')
        if (([regex]::Matches($wx, [regex]::Escape('$loc = Resolve-Loc'))).Count -lt 1) { throw '副本里找不到 Resolve-Loc（无法模拟慢启动）' }
        $code = $wx -replace [regex]::Escape('Global\DesktopPage_wxmon'), ('Global\DesktopPage_wxmon_HB' + $PID)
        $code = $code.Replace('$loc = Resolve-Loc', 'Start-Sleep -Seconds 25')
        $sbx = Join-Path $tmp 'wxmon.ps1'
        [System.IO.File]::WriteAllText($sbx, $code, (New-Object System.Text.UTF8Encoding($true)))
        $wrap = Join-Path $tmp 'run.ps1'
        $wrapCode = '$env:LOCALAPPDATA = ' + "'" + $tmp + "'" + "`r`n" +
                    '$env:DSH_WALLPAPER = ' + "'" + $wall + "'" + "`r`n" +
                    '& ' + "'" + $sbx + "'" + ' -Interval 2' + "`r`n"
        [System.IO.File]::WriteAllText($wrap, $wrapCode, (New-Object System.Text.UTF8Encoding($true)))
        $child = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $wrap)
        $hb = Join-Path $app 'wxmon.hb'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt 8) {
            if (Test-Path -LiteralPath $hb) { break }
            Start-Sleep -Milliseconds 200
        }
        if (-not (Test-Path -LiteralPath $hb)) {
            throw ('启动路径被卡住时 8 秒内没有心跳（实测 ' + [int]$sw.Elapsed.TotalSeconds + 's）—— 那 10~40 秒窗口里 verify 会报「心跳文件不存在」')
        }
    } finally {
        if ($child) { try { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue } catch { } }
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    # 4) 活体 B：真跑一遍 verify.ps1（-InstallDir 指沙箱），伪造「pid 在、心跳文件不在」两形态
    $tmp2 = Join-Path $env:TEMP ('dsh_vfyhb_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp2 -Force)
    $young = $null
    try {
        $young = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -PassThru `
            -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 120')
        Start-Sleep -Milliseconds 500
        [System.IO.File]::WriteAllText((Join-Path $tmp2 'wxmon.pid'), "$($young.Id)")
        $o1 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'verify.ps1') -InstallDir $tmp2 2>&1 | Out-String
        $txt1 = (($o1 -split "`r?`n" | Where-Object { $_ -match 'wxmon ' }) -join ' / ')
        if ($txt1 -notmatch '还没写第一份心跳') { throw ('刚起的采样进程没有被认成「刚起」（应当只记 info）：' + $txt1) }
        if ($txt1 -match '\[FAIL\]') { throw ('刚起的采样进程被判 FAIL：' + $txt1) }

        # 宽限必须有上界：老进程 + 没有心跳 → 必须仍然 FAIL
        $boot = -1
        try { $boot = [int]((Get-Date) - (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime).TotalSeconds } catch { $boot = -1 }
        $oldProc = Get-Process | Where-Object { try { ((Get-Date) - $_.StartTime).TotalSeconds -gt 600 } catch { $false } } | Select-Object -First 1
        if ($boot -gt 1200 -and $oldProc) {
            [System.IO.File]::WriteAllText((Join-Path $tmp2 'wxmon.pid'), "$($oldProc.Id)")
            $o2 = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'verify.ps1') -InstallDir $tmp2 2>&1 | Out-String
            $txt2 = (($o2 -split "`r?`n" | Where-Object { $_ -match 'wxmon ' }) -join ' / ')
            if ($txt2 -notmatch '\[FAIL\]') { throw ('老进程丢了心跳却仍不报错（宽限没有上界，心跳永远没有也能全绿）：' + $txt2) }
        }
    } finally {
        if ($young) { try { Stop-Process -Id $young.Id -Force -ErrorAction SilentlyContinue } catch { } }
        try { [System.IO.Directory]::Delete($tmp2, $true) } catch { }
    }

    'pid 落盘即写第一份心跳（沙箱里把首次定位卡住 25 秒，8 秒内仍看到心跳）；verify 对「刚起」只记 info、对老进程照旧 FAIL'
} -Hint '症状：刚重启采样进程那半分钟里跑 verify.ps1，报「wxmon 不健康（心跳文件不存在）—— 自愈也没成功」，而进程其实在正常跑首次定位'
Test-Case RES-027 '健壮' '常驻日志按「改名」轮转，不原地截空（历史不会在需要它的时候被抹成 0 字节）' medium {
    # 2026-12-04：dsh-agent.log / agent-watch.log / ensure-all.log 三份一直是
    # 「超 256KB 就 WriteAllText('')」，而同一套系统里 wheel.log / audit.log / hwmon.log /
    # wxmon.log / dock-add-host.log 早就都是「改名成 .1」才轮转。实测代价：代理进程从
    # 11-26 14:31 一直运行到现在（7.5 天），dsh-agent.log 里却只剩 12-03 22:15 起的
    # 3.8 小时（1269 行 / 97KB）—— 每约 10 小时被静默抹一次，且不留 .1：想问
    # 「昨晚三点代理为什么重启」，答案已经被它自己删掉了。
    # 这是 RES-016 那条不变式的姊妹项：轮转只许改名，不许原地截空
    # （截空一旦与改名脱钩，历史和它唯一的备份就会一起没）。
    $root = Get-DshRoot
    $targets = @(
        @{ File = 'drawer\dsh-agent.ps1';   Sig = 'function Agent-Log'; Fn = 'Agent-Log'; Var = 'agentLog'; Log = 'dsh-agent.log' }
        @{ File = 'drawer\agent-watch.ps1'; Sig = 'function Watch-Log'; Fn = 'Watch-Log'; Var = 'logFile';  Log = 'agent-watch.log' }
        @{ File = 'drawer\ensure-all.ps1';  Sig = 'function Log';       Fn = 'Log';       Var = 'logFile';  Log = 'ensure-all.log' }
    )
    $bad = @()
    $blocks = @()
    foreach ($t in $targets) {
        $src = Read-Raw (Join-Path $root $t.File)
        $i = $src.IndexOf($t.Sig)
        if ($i -lt 0) { $bad += ($t.File + ' 里找不到 ' + $t.Sig); continue }
        $j = $src.IndexOf("`n}", $i); if ($j -lt 0) { $j = $src.Length }
        $body = if ($j -lt 0) { $src.Substring($i) } else { $src.Substring($i, $j - $i + 2) }
        # 只判代码：注释里会引用旧写法（本轮注释就写了「不改名就截空」），不剥会自己判自己。
        $code = (($body -split "`r?`n") | Where-Object { $_.TrimStart() -notmatch '^#' }) -join "`n"
        $v = [regex]::Escape('$' + $t.Var)
        if ($code -match ('WriteAllText\(' + $v + ",\s*''\)")) { $bad += ($t.Log + ' 还在原地截空（WriteAllText 空串 = 历史凭空消失，且没有 .1）') }
        if ($code -notmatch ('Move-Item[^\r\n]*' + $v + "[^\r\n]*\.1'")) { $bad += ($t.Log + ' 没有把文件改名成 .1（缺 Move-Item … .1）') }
        if ($code -notmatch 'Move-Item[^\r\n]*-Force') { $bad += ($t.Log + ' 的改名没带 -Force（.1 已存在时改名会失败）') }
        if ($code -notmatch 'Move-Item[^\r\n]*-ErrorAction\s+Stop') { $bad += ($t.Log + ' 的改名没带 -ErrorAction Stop（脚本里 $ErrorActionPreference 是 SilentlyContinue，失败会被当成成功）') }
        $blocks += @{ T = $t; Body = $body }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体（函数级）：整段取出 Log 函数在临时目录里跑，不碰真实日志。
    # A 段 300KB 老日志 + 写一条 → 老内容进 .1、新文件只留新这一行；
    # B 段 占住 .1（只读共享句柄）→ 改名必失败 → 历史必须原样留着（不许截空）；
    # C 段 放开句柄再写 → 必须当场轮转（说明失败后会重试，不是永久哑火）。
    $big = 'y' * 300000
    $enc = New-Object System.Text.UTF8Encoding($false)
    $rows = @()
    foreach ($b in $blocks) {
        $tmp = Join-Path $env:TEMP ('dsh_logrot_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $tmp -Force)
        try {
            $r = & {
                param($fnSrc, $dir, $varName, $fnName, $bigText, $encObj)
                $logPath = Join-Path $dir 'probe.log'
                [System.IO.File]::WriteAllText($logPath, $bigText, $encObj)
                Set-Variable -Name $varName -Value $logPath
                . ([scriptblock]::Create($fnSrc))
                & $fnName 'PROBE-A'
                $after = (Get-Item -LiteralPath $logPath).Length
                $bak = $logPath + '.1'
                $bakSize = 0; if (Test-Path -LiteralPath $bak) { $bakSize = (Get-Item -LiteralPath $bak).Length }
                $hasNew = ([System.IO.File]::ReadAllText($logPath, $encObj)).Contains('PROBE-A')

                [System.IO.File]::WriteAllText($logPath, $bigText, $encObj)
                $lock = [System.IO.File]::Open($bak, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                try { & $fnName 'PROBE-B' } catch { }
                $kept = (Get-Item -LiteralPath $logPath).Length
                $lock.Dispose()

                & $fnName 'PROBE-C'
                $bak3 = (Get-Item -LiteralPath $bak).Length
                [pscustomobject]@{ After = $after; Bak = $bakSize; HasNew = $hasNew; Kept = $kept; Bak3 = $bak3 }
            } $b.Body $tmp $b.T.Var $b.T.Fn $big $enc
        } finally {
            try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
        }
        if ($r.After -gt 4000) { throw ($b.T.Log + ' 轮转后主文件还有 ' + $r.After + ' 字节（老内容没被搬走，只是又追加了一遍）') }
        if ($r.Bak -lt 299000) { throw ($b.T.Log + ' 轮转后 .1 只有 ' + $r.Bak + ' 字节（300KB 历史没进备份）') }
        if (-not $r.HasNew) { throw ($b.T.Log + ' 轮转后主文件里找不到刚写的那一行') }
        if ($r.Kept -lt 299000) { throw ($b.T.Log + ' 改名失败时历史被截空了（' + $r.Kept + ' 字节，应为 30 万级）—— 又是「历史与备份一起丢」') }
        if ($r.Bak3 -lt 299000) { throw ($b.T.Log + ' 放开句柄后再写一条仍没轮转（.1 = ' + $r.Bak3 + ' 字节）—— 失败后不会重试') }
        $rows += ($b.T.Log + ' ok')
    }
    ('三份日志都是「改名成 .1」；活体三形态（轮转 / 改名失败保历史 / 放开后重试）全过：' + ($rows -join '、'))
} -Hint '症状：想知道昨晚代理为什么反复重启，翻 dsh-agent.log 却只有最近几小时（进程明明已经跑了几天）—— 它超 256KB 时是原地清空，顺手把历史抹掉且不留 .1'
Test-Case RES-028 '健壮' '采样进程刚起时不许把「上一辈子」的心跳当成卡死（心跳比进程还老 = 放过）' medium {
    # 2026-12-05 12:21 实测：机器 12:20:09 开机，start-all 12:21:03 拉起 hwmon（pid 9296），
    # 2 分钟巡检 12:21:07 读到的 hwmon.hb 还是上一次开机留下的（age 42850s），复核 2.1 秒没等到
    # 刷新就把这个刚起 4 秒的正常进程杀了重拉 —— hwmon.log 里 08 秒内连着两条 start，而它其实
    # 只是第一轮采样还没跑完（Get-CimInstance + CPU 计数器 + nvidia-smi，冷启动 3~10 秒）。
    # 两处补：①hwmon 启动即写一次心跳（与 wxmon 的 Write-WxHb 同构）—— 冷启动窗口里巡检能看见
    # 「pid 在 = 心跳至少有一份」；②巡检段多一条**可证伪**的判据：心跳比进程本身活得还久，
    # 那份心跳就必然不是它写的（上一个实例 / 上一次开机留下的），此时不许判卡死。
    $root = Get-DshRoot
    $hw  = Read-Raw (Join-Path $root 'drawer\hwmon.ps1')
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')

    # ---- 静态：hwmon 必须在第一轮采样之前先写心跳，且心跳仍是 tmp + 原子覆盖 ----
    $defIx = $hw.IndexOf('function Write-HwHb')
    $sampleIx = $hw.IndexOf('$proc = Get-CimInstance Win32_Processor')
    if ($defIx -lt 0) { throw 'hwmon.ps1 没有 Write-HwHb（心跳还散在循环里，第一轮采样之前写不出来）' }
    if ($sampleIx -lt 0) { throw 'hwmon.ps1 找不到第一轮采样的锚点（$proc = Get-CimInstance Win32_Processor）' }
    $callIx = $hw.IndexOf('Write-HwHb', $defIx + 10)
    if ($callIx -lt 0 -or $callIx -gt $sampleIx) { throw 'hwmon.ps1 没有在第一轮采样之前先写一次心跳（冷启动 3~10 秒里巡检读到的是上一次开机那份，会把它杀了重拉）' }
    if (([regex]::Matches($hw, "WriteAllText\(\`$hbFile \+ '\.tmp'")).Count -ne 1) { throw 'hwmon 的心跳写入不止一处（应该只有 Write-HwHb 一份，散在别处就会有人漏掉原子覆盖）' }
    if ($hw -notmatch "Move-Item -LiteralPath \(\`$hbFile \+ '\.tmp'\)") { throw 'hwmon 的心跳没有原子覆盖（Move-Item -Force）' }

    # ---- 静态：巡检段的「心跳比进程还老」宽限，且不许把杀路径关掉 ----
    $s = $ens.IndexOf('# 3b) 采样进程')
    $e = $ens.IndexOf('# 4) 启动队列')
    if ($s -lt 0 -or $e -le $s) { throw 'ensure-all 里找不到「3b) 采样进程」段' }
    $seg = $ens.Substring($s, $e - $s)
    foreach ($needle in @('$spPidAge', '$spFromPrev', 'just started', 'predates it')) {
        if ($seg -notmatch [regex]::Escape($needle)) { throw ('采样段没有「心跳比进程还老 → 放过」这条判据（缺 ' + $needle + '）') }
    }
    if ($seg -notmatch '\$spPidAge\s*-lt\s*300') { throw '「刚起」宽限不是 300 秒口径（与 verify.ps1 的「刚起 300 秒内只记 info」必须一致）' }
    if ($seg -notmatch '\$spAge\s*-gt\s*\$spPidAge') { throw '采样段没有把「心跳比进程还老」当成判据（只按 pid 年龄放过会把真卡死也放过）' }
    if ($seg.IndexOf('$spFromPrev') -gt $seg.IndexOf('taskkill.exe /PID $spPid')) { throw '宽限写在杀之后（等于没写）' }
    if ($seg -notmatch 'taskkill\.exe /PID \$spPid') { throw '加了宽限却把定点杀删了（真卡死时没人管）' }

    # ---- 活体一：hwmon 第一轮被卡住 6 秒，启动心跳仍必须在 3.5 秒内出现 ----
    $tmp = Join-Path $env:TEMP ('dsh_hwhb_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $child = $null
    $helper = $null
    try {
        [void](New-Item -ItemType Directory -Path (Join-Path $tmp 'DesktopPage') -Force)
        $tag = [guid]::NewGuid().ToString('N').Substring(0, 6)
        $src = [IO.File]::ReadAllText((Join-Path $root 'drawer\hwmon.ps1'), [Text.Encoding]::UTF8)
        $src2 = $src.Replace("'Global\DesktopPage_hwmon'", ("'Global\DesktopPage_hwmon_sbx" + $tag + "'"))
        if ($src2 -eq $src) { throw 'hwmon.ps1 的互斥体名变了，沙箱副本没改成独立互斥体（会与真进程抢锁直接 exit 0）' }
        $anchor = '    $proc = Get-CimInstance Win32_Processor'
        if ($src2.IndexOf($anchor) -lt 0) { throw 'hwmon.ps1 第一轮采样的锚点变了' }
        $src3 = $src2.Replace($anchor, ('    Start-Sleep -Seconds 6' + [char]13 + [char]10 + $anchor))
        $proxy = Join-Path $tmp 'hwmon.ps1'
        [IO.File]::WriteAllText($proxy, $src3, (New-Object Text.UTF8Encoding($true)))

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $proxy + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        [void]$psi.EnvironmentVariables.Remove('LOCALAPPDATA')
        $psi.EnvironmentVariables['LOCALAPPDATA'] = $tmp
        $child = [System.Diagnostics.Process]::Start($psi)

        $hb = Join-Path $tmp 'DesktopPage\hwmon.hb'
        $t0 = Get-Date
        $found = $false
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Milliseconds 300
            if (Test-Path $hb) { $found = $true; break }
        }
        $elapsed = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
        if (-not $found) { throw ('hwmon 起 3.5 秒还没有心跳（第一轮被卡住 6 秒时进度巡检会把它当卡死杀掉）：elapsed=' + $elapsed + 's') }
        if ($elapsed -gt 3.5) { throw ('hwmon 的启动心跳来得太晚：' + $elapsed + 's（应远早于第一轮采样跑完）') }
        $dataWritten = @(Get-ChildItem -Path $tmp -Recurse -Filter 'hw-data.js' -ErrorAction SilentlyContinue).Count
        if ($dataWritten -ne 0) { throw '沙箱里居然写出了 hw-data.js（说明第一轮没有被卡住，这条活体验的不是启动心跳）' }

        # ---- 活体二：巡检面对「刚起的进程 + 上一次开机留下的心跳」必须放过 ----
        $calls = Join-Path $tmp 'calls.txt'
        [IO.File]::WriteAllText((Join-Path $tmp 'wxmon.ps1'), '# stub')
        [IO.File]::WriteAllText((Join-Path $tmp 'hwmon.ps1'), '# stub')
        $hpsi = New-Object System.Diagnostics.ProcessStartInfo
        $hpsi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $hpsi.Arguments = '-NoProfile -Command "Start-Sleep 30"'
        $hpsi.UseShellExecute = $false
        $hpsi.CreateNoWindow = $true
        $helper = [System.Diagnostics.Process]::Start($hpsi)
        Start-Sleep -Milliseconds 600

        $wxHb = Join-Path $tmp 'wxmon.hb'
        $wxPf = Join-Path $tmp 'wxmon.pid'
        [IO.File]::WriteAllText($wxHb, 'ts=1')
        [IO.File]::WriteAllText((Join-Path $tmp 'hwmon.hb'), 'ts=1')
        [IO.File]::WriteAllText($wxPf, "$($helper.Id)")
        [IO.File]::WriteAllText((Join-Path $tmp 'hwmon.pid'), "$($helper.Id)")
        (Get-Item -LiteralPath $wxHb).LastWriteTime = (Get-Date).AddSeconds(-2000)
        (Get-Item -LiteralPath (Join-Path $tmp 'hwmon.hb')).LastWriteTime = (Get-Date).AddSeconds(-2)

        $head = @'
$appDir = '__SAND__'
$fakePid = __FAKE__
$ErrorActionPreference = 'SilentlyContinue'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function ReadPid([string]$p) { if (Test-Path -LiteralPath $p) { return $fakePid } return 0 }
function ProcAlive([int]$q) { return ($q -eq $fakePid) }
function StartHidden([string]$exe, [string[]]$argv) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return -1 }   # RES-029 的唤醒档：未知 = -1，这条用例验的是「刚起」那一档
'@ -replace '__SAND__', $tmp -replace '__OUT__', $calls -replace '__FAKE__', "$($helper.Id)"
        $runner = [scriptblock]::Create($head + [char]10 + $seg)
        [IO.File]::WriteAllText($calls, '')
        & $runner
        $c1 = [IO.File]::ReadAllText($calls)
        if ($c1 -notmatch 'just started') { throw ('巡检没有认出「心跳比这个进程还老」（刚起的进程被当成卡死）：' + $c1) }
        if ($c1 -match '(?m)^start$') { throw ('刚起的采样进程被重拉了（真机上就是每开机一次白杀一次）：' + $c1) }
        if ($c1 -match 'hung') { throw ('刚起的采样进程被判成卡死：' + $c1) }
    } finally {
        if ($child -and -not $child.HasExited) { try { & taskkill.exe /PID $child.Id /T /F 2>&1 | Out-Null } catch { } }
        if ($helper -and -not $helper.HasExited) { try { & taskkill.exe /PID $helper.Id /T /F 2>&1 | Out-Null } catch { } }
        Start-Sleep -Milliseconds 400
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    'hwmon 启动即写心跳（第一轮被卡 6 秒时 0.6 秒就有心跳）+ 巡检对「心跳比进程还老」不再判卡死；杀路径与 300 秒口径都在（静态 + 两形态活体）'
} -Hint '症状：每次开机/重启后 hwmon.log 里连着两条 start（第一条刚起来 4 秒就被巡检杀了）；看 ensure-all.log 有一行「hwmon hung (no heartbeat 42850s)」，而那个心跳是上一次开机留下的'
Test-Case RES-029 '健壮' '睡眠唤醒后不许白杀采样进程、自检也不许因此假红（心跳比「距上次唤醒」还老 = 放过）' medium {
    # 2026-12-07 实测：机器 13:27:36 从睡眠恢复（Power-Troubleshooter Id=1），13:27:45 巡检就把 wxmon 杀了 ——
    # ensure-all.log 落「wxmon hung (no heartbeat 54746s), killed pid=13844, restarted」，54746 秒正是这一觉
    # 的长度（心跳停在睡前那一轮），而进程完全正常：唤醒后 5 秒它就进下一轮，那一轮要先把系统定位 + 两家
    # 反查 + 天气跑完（本机全失手 40 秒以上）。同一时刻人跑 verify.ps1 也是假红 —— 它的第一档宽限看
    # LastBootUpTime（只记开机、不记唤醒），那时开机时长 59471 秒，早过了 900 秒。
    # 本轮两处补：①巡检段加「唤醒」这一档 —— 心跳的年龄比「距上次唤醒」还大 ⇒ 它必然写在机器醒来之前；
    # ②verify.ps1 的宽限改用「清醒时长」= min(开机时长, 距上次唤醒)。与 RES-028 同族（都是「心跳的老
    # 不能用来说明进程现在不动」），但那一条只管开机、管不到睡眠唤醒。
    $root = Get-DshRoot
    $ens = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $ver = Read-Raw (Join-Path $root 'verify.ps1')

    # ---- 静态：巡检段必须能算出「唤醒年龄」，且判据是「心跳比唤醒还老」 ----
    if ($ens.IndexOf('function Get-ResumeAgeSec') -lt 0) { throw 'ensure-all 没有 Get-ResumeAgeSec（只看 LastBootUpTime 的话，睡眠唤醒后永远算「早该杀了」）' }
    if ($ens -notmatch "Power-Troubleshooter'; Id = 1") { throw 'Get-ResumeAgeSec 没读睡眠唤醒事件（Power-Troubleshooter Id=1）' }
    if ($ens -notmatch "Kernel-Power'; Id = 107") { throw 'Get-ResumeAgeSec 没读恢复事件（Kernel-Power Id=107）' }
    $s = $ens.IndexOf('# 3b) 采样进程')
    $e = $ens.IndexOf('# 4) 启动队列')
    if ($s -lt 0 -or $e -le $s) { throw 'ensure-all 里找不到「3b) 采样进程」段' }
    $seg = $ens.Substring($s, $e - $s)
    foreach ($needle in @('$spWakeAge', '$spWoke', 'predates the wake')) {
        if ($seg -notmatch [regex]::Escape($needle)) { throw ('采样段没有「唤醒」这一档（缺 ' + $needle + '）') }
    }
    if ($seg -notmatch '\$spWakeAge\s*-lt\s*600') { throw '唤醒宽限不是 600 秒口径（唤醒后 5 秒就进下一轮，600 秒是它的余量；改太小会白杀、改太大真卡死没人管）' }
    if ($seg -notmatch '\$spAge\s*-gt\s*\$spWakeAge') { throw '采样段没有把「心跳比唤醒还老」当判据（只按唤醒年龄放过，会把唤醒后真卡死的进程也放过）' }
    if ($seg.IndexOf('$spWoke') -gt $seg.IndexOf('taskkill.exe /PID $spPid')) { throw '唤醒宽限写在杀之后（等于没写）' }
    if ($seg -notmatch 'taskkill\.exe /PID \$spPid') { throw '加了唤醒宽限却把定点杀删了（真卡死时没人管）' }

    # ---- 静态：verify.ps1 的宽限必须用「清醒时长」，而不是「开机多久」 ----
    if ($ver.IndexOf('$awakeAge') -lt 0) { throw 'verify.ps1 没有 $awakeAge（宽限还在按 LastBootUpTime 算，睡眠唤醒后必假红）' }
    if ($ver -notmatch "Power-Troubleshooter") { throw 'verify.ps1 没读睡眠唤醒事件（唤醒后清醒时长仍按开机算）' }
    if ($ver -notmatch '\$wakeAge\s*-lt\s*\$awakeAge') { throw 'verify.ps1 没把「清醒时长」取成 min(开机时长, 距上次唤醒)' }
    if ($ver -notmatch '\$awakeAge\s*-ge\s*0\s*-and\s*\$awakeAge\s*-le\s*900') { throw 'verify.ps1 的宽限分支没用 $awakeAge（或阈值不是 900 秒）' }
    if ($ver -notmatch '\$staleAge\s*-gt\s*\$awakeAge') { throw 'verify.ps1 的唤醒宽限少了可证伪的那一半（只看「清醒不足 900 秒」会把「心跳文件根本不存在」也遮掉，RES-026 咬的就是那种）' }
    if ($ver -notmatch '\$noEvidence') { throw 'verify.ps1 没有「心跳与数据都没有」的单独一档（刚装 / 刚开机与「唤醒后真卡死」被混成同一档）' }

    # ---- 活体：巡检段对着「心跳 20000s 前 + 机器刚醒 30 秒」必须放过，且这条宽限有边界 ----
    $tmp = Join-Path $env:TEMP ('dsh_wake_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $helper = $null
    try {
        [IO.File]::WriteAllText((Join-Path $tmp 'wxmon.ps1'), '# stub')
        [IO.File]::WriteAllText((Join-Path $tmp 'hwmon.ps1'), '# stub')
        $hpsi = New-Object System.Diagnostics.ProcessStartInfo
        $hpsi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $hpsi.Arguments = '-NoProfile -Command "Start-Sleep 60"'
        $hpsi.UseShellExecute = $false
        $hpsi.CreateNoWindow = $true
        $helper = [System.Diagnostics.Process]::Start($hpsi)
        Start-Sleep -Milliseconds 600

        $headRaw = @'
$appDir = '__SAND__'
$fakePid = __FAKE__
$ErrorActionPreference = 'SilentlyContinue'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function ReadPid([string]$p) { if (Test-Path -LiteralPath $p) { return $fakePid } return 0 }
function ProcAlive([int]$q) { return ($q -eq $fakePid) }
function StartHidden([string]$exe, [string[]]$argv) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return __WAKE__ }
'@
        $runs = @(
            @{ tag = 'woke';  wake = 30;   out = (Join-Path $tmp 'calls_woke.txt') },
            @{ tag = 'stale'; wake = 5000; out = (Join-Path $tmp 'calls_stale.txt') }
        )
        foreach ($r in $runs) {
            foreach ($nm in @('wxmon', 'hwmon')) {
                [IO.File]::WriteAllText((Join-Path $tmp ($nm + '.hb')), 'ts=1')
                [IO.File]::WriteAllText((Join-Path $tmp ($nm + '.pid')), "$($helper.Id)")
                (Get-Item -LiteralPath (Join-Path $tmp ($nm + '.hb'))).LastWriteTime = (Get-Date).AddSeconds(-20000)
            }
            $head = $headRaw.Replace('__SAND__', $tmp).Replace('__FAKE__', "$($helper.Id)").Replace('__WAKE__', "$($r.wake)").Replace('__OUT__', $r.out)
            [IO.File]::WriteAllText($r.out, '')
            $sb = [scriptblock]::Create($head.Replace('__SAND__', $tmp) + [char]10 + $seg)
            & $sb
        }
        $woke = [IO.File]::ReadAllText($runs[0].out)
        $stale = [IO.File]::ReadAllText($runs[1].out)
        if ($woke -notmatch 'predates the wake') { throw ('机器刚醒 30 秒时巡检没认出「心跳写在醒来之前」（真机上就是每次唤醒白杀一次 wxmon）：' + $woke) }
        if ($woke -match '(?m)^start$') { throw ('唤醒后正常采样进程被重拉了：' + $woke) }
        if ($woke -match 'hung') { throw ('唤醒后正常采样进程被判成卡死：' + $woke) }
        if ($stale -match 'predates the wake') { throw ('唤醒宽限没有边界：距上次唤醒 5000 秒了还在放过（真卡死就没人管了）：' + $stale) }
    } finally {
        if ($helper -and -not $helper.HasExited) { try { & taskkill.exe /PID $helper.Id /T /F 2>&1 | Out-Null } catch { } }
        Start-Sleep -Milliseconds 300
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '巡检对「心跳写在醒来之前」放过且零重拉、这条宽限有 600 秒边界；verify.ps1 的宽限改用「清醒时长」（静态 + 两形态活体）'
} -Hint '症状：每次睡眠唤醒后 ensure-all.log 有一行「wxmon hung (no heartbeat 5xxxxs), killed …」，面板空窗几十秒；紧接着跑 verify.ps1 还报「自愈也没成功」。两个数字（54746s 心跳 / 59471s 开机）都是「睡了多久」，不是「卡了多久」'
Test-Case RES-030 '健壮' '睡眠唤醒后不许白杀代理（计数器也不许带过睡眠）' medium {
    # 2026-12-10：整条自愈链里最后一个「唤醒后还会白杀组件」的地方是看门狗 ——
    # ensure-all 的采样段（2026-12-07）有唤醒档、verify.ps1 同一时刻改成看「清醒时长」，
    # 而唯一会 taskkill 代理的是 agent-watch.ps1，它 5 秒一轮、连输两次就杀：
    # ①唤醒后第一轮检查常常早于代理进程被调度（代理心跳 250ms 一刷，也得先拿到 CPU），
    #   于是读到的是睡前那份心跳（本轮真机 22.3 小时前，wxmon 记 wake gap 80217s）；
    # ②更硬的一条：$fails 是跨轮次的计数器 —— 机器在 fails=1 那一刻睡下去，醒来第一轮
    #   就是 fails=2，当场杀，中间没有任何复核。与 wxmon 2026-12-09 修掉的「只看得见
    #   等待期、看不见开工期」同型，这次盲区在「计数器」上。
    $root = Get-DshRoot
    $watchRaw = Read-Raw (Join-Path $root 'drawer\agent-watch.ps1')
    $watch = (($watchRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    if ($watch.IndexOf('function Get-AwakeAgeSec {') -lt 0) { throw '看门狗没有 Get-AwakeAgeSec（只看心跳新不新鲜，睡眠唤醒后第一轮必然判死）' }
    if ($watch -notmatch "Power-Troubleshooter'; Id = 1") { throw 'Get-AwakeAgeSec 没读睡眠唤醒事件（Power-Troubleshooter Id=1）' }
    if ($watch -notmatch "Kernel-Power'; Id = 107") { throw 'Get-AwakeAgeSec 没读恢复事件（Kernel-Power Id=107）' }
    if ($watch -notmatch '(?m)^\$script:wakeGraceSec\s*=\s*60\s*$') { throw '唤醒宽限不是 60 秒口径（看门狗 5 秒一轮、60 秒=12 轮；改太小照样白杀，改太大真卡死没人管）' }
    if ($watch -notmatch '(?m)^\$script:sleepGapSec\s*=\s*120\s*$') { throw '没有 120 秒的跨睡眠判据（正常一轮是 1 秒）' }
    if ($watch -notmatch 'predates the wake') { throw '唤醒宽限没有留痕（放过时不写一行，事后无从判断这一轮为什么没杀）' }
    if ($watch -notmatch 'counters reset') { throw '跨睡眠时没有重置计数器的留痕（与 wxmon 的 wake gap / round span 同一个用途）' }
    $iSleep = $watch.IndexOf('counters reset')
    $iReset = $watch.LastIndexOf('$fails = 0', $iSleep)
    if ($iReset -lt 0 -or ($iSleep - $iReset) -gt 400) { throw '跨睡眠分支没有把 $fails 归零（睡前 fails=1，醒来第一轮就是 fails=2 当场杀）' }
    if ($watch -notmatch '\$hbAge\s*-gt\s*\$awakeAge') { throw '唤醒宽限少了可证伪的那一半（心跳文件时间戳必须早于醒来那一刻，否则醒来后真卡死也被放过）' }
    if ($watch.IndexOf('predates the wake') -gt $watch.IndexOf('taskkill.exe /PID $pid2')) { throw '唤醒宽限写在杀之后（等于没写）' }
    if ($watch -notmatch 'taskkill\.exe /PID \$pid2') { throw '加了唤醒宽限却把定点杀删了（真卡死时没人管）' }

    # ---- 活体三形态：全部在沙箱里跑整脚本，真代理 / 真看门狗都不碰 ----
    # woke  = 刚醒 30 秒 + 心跳 20000 秒前（= 睡前那份）→ 必须放过、零杀
    # awake = 醒着 5000 秒 + 同样陈旧的心跳   → 宽限必须失效、照旧杀（真卡死有人管）
    # slept = 醒着 5000 秒，但每一轮都跨过「睡眠」（把 120 秒边界当成 0）→ 计数器归零、零杀
    $tmp = Join-Path $env:TEMP ('dsh_watch_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $sbxPort = 17491
    $pwshExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $dummy = $null
    $procs = @()
    try {
        $startDummy = {
            $dsi = New-Object System.Diagnostics.ProcessStartInfo
            $dsi.FileName = $pwshExe
            $dsi.Arguments = '-NoProfile -Command "Start-Sleep 180"'
            $dsi.UseShellExecute = $false
            $dsi.CreateNoWindow = $true
            return [System.Diagnostics.Process]::Start($dsi)
        }
        $dummy = & $startDummy
        Start-Sleep -Milliseconds 500

        # 看门狗「重拉」时跑的 stub 代理：写 pid + 心跳，并真的监听端口（否则 45 秒等待循环会把用例拖死）
        $stub = @'
$hb = '__SAND__\dsh-agent.hb'
$pf = '__SAND__\dsh-agent.pid'
[IO.File]::WriteAllText($pf, [string]$PID)
$l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, __PORT__)
try { $l.Start() } catch { }
$t0 = Get-Date
while (((Get-Date) - $t0).TotalSeconds -lt 25) {
    try { [IO.File]::WriteAllText($hb, '1') } catch { }
    Start-Sleep -Milliseconds 300
}
'@
        $stubTxt = $stub.Replace('__SAND__', $tmp).Replace('__PORT__', "$sbxPort")
        [IO.File]::WriteAllText((Join-Path $tmp 'dsh-agent.ps1'), $stubTxt, (New-Object System.Text.UTF8Encoding($true)))

        $runs = @(
            @{ tag = 'woke';  wake = '30';   gap = '120' },
            @{ tag = 'awake'; wake = '5000'; gap = '120' },
            @{ tag = 'slept'; wake = '5000'; gap = '0'   }
        )
        foreach ($r in $runs) {
            # 每形态都从干净沙箱开始：只清自己有过的几个文件（别动 stub dsh-agent.ps1）
            foreach ($fn in @('agent-watch.log', 'agent-watch.pid', 'dsh-agent.pid', 'dsh-agent.hb')) {
                $fp = Join-Path $tmp $fn
                try { if (Test-Path -LiteralPath $fp) { [IO.File]::Delete($fp) } } catch { }
            }
            $hbPath = Join-Path $tmp 'dsh-agent.hb'
            $pfPath = Join-Path $tmp 'dsh-agent.pid'
            [IO.File]::WriteAllText($hbPath, '1')
            (Get-Item -LiteralPath $hbPath).LastWriteTime = (Get-Date).AddSeconds(-20000)
            [IO.File]::WriteAllText($pfPath, "$($dummy.Id)")

            # 沙箱看门狗 = 真源码，只改四处：落盘目录 / 互斥体名 / 跨睡眠边界 / 唤醒年龄（不读事件日志，按形态注入）
            $wv = $watchRaw.Replace('Join-Path $env:LOCALAPPDATA ''DesktopPage''', ('''' + $tmp + ''''))
            $wv = $wv.Replace('Global\DesktopPage_agentwatch', ('Global\DesktopPage_agentwatch_SBX' + $PID))
            $wv = $wv.Replace('$script:sleepGapSec = 120', ('$script:sleepGapSec = ' + $r.gap))
            $wv = $wv.Replace('    $now = Get-Date', '    return [int]$env:DSH_FAKE_WAKE')
            $wpath = Join-Path $tmp ('watch_' + $r.tag + '.ps1')
            [IO.File]::WriteAllText($wpath, $wv, (New-Object System.Text.UTF8Encoding($true)))

            $wpsi = New-Object System.Diagnostics.ProcessStartInfo
            $wpsi.FileName = $pwshExe
            $wpsi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $wpath + '" -IntervalSec 1 -MaxHbAgeSec 45 -Port ' + $sbxPort
            $wpsi.UseShellExecute = $false
            $wpsi.CreateNoWindow = $true
            $wpsi.EnvironmentVariables['DSH_FAKE_WAKE'] = $r.wake
            $wp = [System.Diagnostics.Process]::Start($wpsi)
            $procs += $wp
            Start-Sleep -Seconds 5
            try { & taskkill.exe /PID $wp.Id /T /F 2>&1 | Out-Null } catch { }
            Start-Sleep -Milliseconds 400

            $logTxt = ''
            $logPath = Join-Path $tmp 'agent-watch.log'
            if (Test-Path -LiteralPath $logPath) { $logTxt = [IO.File]::ReadAllText($logPath) }
            $killed = ($logTxt -match 'watch: kill pid=')

            if ($r.tag -eq 'woke') {
                if ($logTxt -notmatch 'predates the wake') { throw ('刚醒 30 秒、心跳是睡前那份时，看门狗没认出「时间线断了」（真机表现就是每次唤醒白杀一次代理）：' + $logTxt) }
                if ($killed) { throw ('唤醒后把正常代理杀了：' + $logTxt) }
            }
            if ($r.tag -eq 'awake') {
                if (-not $killed) { throw ('醒着 5000 秒、心跳照样陈旧时没杀（唤醒宽限失了边界，真卡死就没人管了）：' + $logTxt) }
            }
            if ($r.tag -eq 'slept') {
                if ($logTxt -notmatch 'counters reset') { throw ('跨睡眠没有重置计数器（睡前 fails=1 会带过时间线）：' + $logTxt) }
                if ($killed) { throw ('计数器没归零：跨过睡眠后照样连输两次把代理杀了：' + $logTxt) }
            }

            # 清掉这一形态可能被拉起的 stub（它占着端口、还会一直刷心跳，会污染下一形态）
            $vp = 0
            try { if (Test-Path -LiteralPath $pfPath) { $vp = [int](("" + [IO.File]::ReadAllText($pfPath)).Trim()) } } catch { }
            if ($vp -gt 0 -and $vp -ne $dummy.Id) { try { & taskkill.exe /PID $vp /T /F 2>&1 | Out-Null } catch { } }
            Start-Sleep -Milliseconds 400

            if ($dummy.HasExited) {
                # awake 形态会真杀 dummy —— 后一形态需要它重新活着
                $dummy = & $startDummy
                Start-Sleep -Milliseconds 500
            }
        }
    } finally {
        foreach ($p in $procs) { if ($p -and -not $p.HasExited) { try { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } catch { } } }
        if ($dummy -and -not $dummy.HasExited) { try { & taskkill.exe /PID $dummy.Id /T /F 2>&1 | Out-Null } catch { } }
        try {
            $pf2 = Join-Path $tmp 'dsh-agent.pid'
            if (Test-Path -LiteralPath $pf2) {
                $vp2 = [int](("" + [IO.File]::ReadAllText($pf2)).Trim())
                if ($vp2 -gt 0) { & taskkill.exe /PID $vp2 /T /F 2>&1 | Out-Null }
            }
        } catch { }
        Start-Sleep -Milliseconds 300
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '唤醒后心跳比醒来还老 → 放过且零杀；醒着 5000 秒 → 宽限失效照旧杀；跨睡眠的那一轮 → $fails 归零、不带过时间线（静态 + 沙箱三形态）'
} -Hint '症状：每次睡眠唤醒后 agent-watch.log 里有 watch: kill pid=… + restart，而代理只是心跳被冻在睡前；或睡前刚读到一次 port=False（fails=1），醒来第一轮直接连输两次'

Test-Case RES-031 '健壮' '睡眠唤醒后不许白杀滚轮桥与游戏守卫（巡检里最后两处杀进程）' medium {
    # 2026-12-11：唤醒档此前只加在采样段（12-07）与看门狗（12-10），而 ensure-all 里还剩两处
    # 「心跳老了就杀」没有任何唤醒判据 —— 1b 滚轮桥（beat >180s → taskkill 桥）与守卫段
    # （guard-heartbeat >60s → 杀 SessionGuard 重拉）。机器睡多久这两份 beat 就停多久，唤醒后
    # 读到的必然是睡前那份，日志却写成「hung」/「heartbeat stale」，其实是机器一直在睡。
    # 而且 2026-12-08 起「DesktopPage Ensure」带 StartWhenAvailable：睡过去的轮次会在唤醒那一刻
    # 立刻补跑，正好落在「所有 beat 都还是睡前那份」的窗口里（12-07 13:27:45 采样段就这么白杀过一次）。
    $root = Get-DshRoot
    $ensRaw = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $ens = (($ensRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    if ($ens.IndexOf('function Test-PredatesWake') -lt 0) { throw 'ensure-all 没有唤醒宽限的统一判据 Test-PredatesWake（两处杀进程还在按心跳年龄一刀切）' }
    if ($ens -notmatch '\$age\s*-gt\s*\$wakeAge') { throw 'Test-PredatesWake 少了可证伪的那一半（心跳年龄必须大于「距上次唤醒」，否则醒来后真卡死也被放过）' }
    if ($ens -notmatch '\$wakeAge\s*-ge\s*\$graceSec') { throw 'Test-PredatesWake 没有宽限上界（宽限常开 = 真卡死永远没人管）' }
    if ($ens -notmatch '(?m)^\$killWakeGraceSec\s*=\s*180\s*$') { throw '唤醒宽限不是 180 秒口径（桥与守卫都是 5 秒一档的 beat，180 = 36 档；改太小照样白杀，改太大真卡死没人管）' }

    $bS = $ensRaw.IndexOf('$bridgeScript = Join-Path')
    $bE = $ensRaw.IndexOf('# 2) 看门狗')
    if ($bS -lt 0 -or $bE -le $bS) { throw 'ensure-all 里找不到 1b) 滚轮桥段' }
    $bSegRaw = $ensRaw.Substring($bS, $bE - $bS)
    $bSeg = (($bSegRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($bSeg -notmatch 'predates the wake') { throw '滚轮桥段没有唤醒留痕（心跳停在睡前时会被当「hung」杀掉）' }
    if ($bSeg.IndexOf('predates the wake') -gt $bSeg.IndexOf('taskkill.exe /PID $bp')) { throw '滚轮桥的唤醒宽限写在杀之后（等于没写）' }
    if ($bSeg -notmatch 'taskkill\.exe /PID \$bp') { throw '加了唤醒宽限却把滚轮桥的定点杀删了（真卡死没人管）' }
    if ($bSeg -notmatch 'Test-PredatesWake') { throw '滚轮桥段没走统一判据（自己又写了一份，两处判据迟早漂）' }

    $gS = $ensRaw.IndexOf('# >>> SessionGuard patch B >>>')
    $gE = $ensRaw.IndexOf('# <<< SessionGuard patch B <<<')
    if ($gS -lt 0 -or $gE -le $gS) { throw 'ensure-all 里找不到游戏守卫自愈段（patch B）' }
    $gSegRaw = $ensRaw.Substring($gS, $gE - $gS)
    $gSeg = (($gSegRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($gSeg -notmatch 'predates the wake') { throw '守卫段没有唤醒留痕（心跳停在睡前时会被当「heartbeat stale」杀掉重拉）' }
    if ($gSeg.IndexOf('predates the wake') -gt $gSeg.IndexOf('Stop-Process -Id $gp.Id')) { throw '守卫的唤醒宽限写在杀之后（等于没写）' }
    if ($gSeg -notmatch 'Stop-Process -Id \$gp\.Id') { throw '加了唤醒宽限却把守卫的定点杀删了（真卡死没人管）' }
    if ($gSeg -notmatch 'Test-PredatesWake') { throw '守卫段没走统一判据' }

    # ---- 活体：把两段取到沙箱里跑，只看行为（文本对、行为错 是这一族的常见形态） ----
    # 判据函数从源码里原样抽出来（不在用例里另写一份），宽限值也从源码里取
    $hi = $ensRaw.IndexOf('function Test-PredatesWake')
    $depth = 0; $he = -1; $seen = $false
    for ($i = $hi; $i -lt $ensRaw.Length; $i++) {
        $ch = $ensRaw[$i]
        if ($ch -eq '{') { $depth++; $seen = $true }
        elseif ($ch -eq '}') { $depth--; if ($seen -and $depth -eq 0) { $he = $i; break } }
    }
    if ($he -lt 0) { throw 'Test-PredatesWake 花括号不配对（抽不出来就没法验行为）' }
    $helper = $ensRaw.Substring($hi, $he - $hi + 1)

    $gm = [regex]::Match($ensRaw, '(?m)^\$killWakeGraceSec\s*=\s*(\d+)\s*$')
    if (-not $gm.Success) { throw '取不到 $killWakeGraceSec 的值' }
    $graceVal = [int]$gm.Groups[1].Value

    $tmp = Join-Path $env:TEMP ('dsh_enswake_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $guardDir = Join-Path $tmp 'SessionGuard'
    [void](New-Item -ItemType Directory -Path $guardDir -Force)
    $guardExe = Join-Path $guardDir 'SessionGuard.exe'
    # 守卫拿 ping.exe 的副本冒充：进程名叫 SessionGuard、路径对得上（能被定点杀），
    # 重拉时无参数启动会立刻自己退出（不会留下挂着的窗口或等 stdin 的进程）
    Copy-Item (Join-Path $env:SystemRoot 'System32\PING.EXE') $guardExe -Force
    [IO.File]::WriteAllText((Join-Path $tmp 'wheel-bridge.ps1'), '# stub')
    $out = Join-Path $tmp 'calls.txt'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $bridgeDummy = $null
    $guardDummy = $null
    $started = @()

    # 真守卫（库外那个反作弊）不在本用例的射程内：先记下来，收尾必须还在
    $realGuard = @()
    foreach ($rp in @(Get-Process -Name 'SessionGuard' -ErrorAction SilentlyContinue)) {
        try { if ($rp.Path -and ($rp.Path -ne $guardExe)) { $realGuard += $rp.Id } } catch { }
    }

    $startSleep = {
        $si = New-Object System.Diagnostics.ProcessStartInfo
        $si.FileName = $psExe
        $si.Arguments = '-NoProfile -Command "Start-Sleep 300"'
        $si.UseShellExecute = $false
        $si.CreateNoWindow = $true
        return [System.Diagnostics.Process]::Start($si)
    }
    $startGuard = {
        $si = New-Object System.Diagnostics.ProcessStartInfo
        $si.FileName = $guardExe
        $si.Arguments = '-n 300 127.0.0.1'
        $si.UseShellExecute = $false
        $si.CreateNoWindow = $true
        return [System.Diagnostics.Process]::Start($si)
    }

    try {
        $head = @'
$appDir = '__SAND__'
$ErrorActionPreference = 'SilentlyContinue'
$killWakeGraceSec = __GRACE__
$global:__mutex = $true
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', $m + "`n") }
function ReadPid([string]$p) { $t = ''; try { if (Test-Path -LiteralPath $p) { $t = (([IO.File]::ReadAllText($p))).Trim() } } catch { }; if ($t -match '^\d+') { return [int]$t } return 0 }
function ProcAlive([int]$q) { if ($q -le 0) { return $false }; return [bool](Get-Process -Id $q -ErrorAction SilentlyContinue) }
function Test-Mutex([string]$n) { return [bool]$global:__mutex }
function StartHiddenCmd([string]$cmd) { [IO.File]::AppendAllText('__OUT__', 'startcmd' + "`n"); return $true }
function Get-ResumeAgeSec { return [int]$global:__wake }
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out -replace '__GRACE__', "$graceVal"

        $gSegSbx = $gSegRaw.Replace('Join-Path $env:LOCALAPPDATA ''SessionGuard\SessionGuard.exe''', ('''' + $guardExe + ''''))
        if ($gSegSbx -notmatch [regex]::Escape($guardExe)) { throw '守卫段没换到沙箱路径（这段改写过，用例得跟着调）' }
        $runner = [scriptblock]::Create($head + "`n" + $helper + "`n" + $bSegRaw + "`n" + $gSegSbx)

        $forms = @(
            @{ tag = 'woke';  wake = 30   },   # 刚醒 30 秒 + 两份 beat 都是 3000 秒前 → 只许放过
            @{ tag = 'awake'; wake = 5000 }    # 醒着 5000 秒 + 同样陈旧的 beat  → 宽限必须失效照旧杀
        )
        $global:__wake = 30
        foreach ($f in $forms) {
            [IO.File]::WriteAllText($out, '')
            $beatF = Join-Path $tmp 'wheel-bridge.log'
            [IO.File]::WriteAllText($beatF, 'beat stub')
            (Get-Item -LiteralPath $beatF).LastWriteTime = (Get-Date).AddSeconds(-3000)
            $ghbF = Join-Path $guardDir 'guard-heartbeat.txt'
            [IO.File]::WriteAllText($ghbF, 'stub')
            (Get-Item -LiteralPath $ghbF).LastWriteTime = (Get-Date).AddSeconds(-3000)

            if (-not $bridgeDummy -or $bridgeDummy.HasExited) { $bridgeDummy = & $startSleep; Start-Sleep -Milliseconds 500 }
            if (-not $guardDummy -or $guardDummy.HasExited) { $guardDummy = & $startGuard; Start-Sleep -Milliseconds 600 }
            [IO.File]::WriteAllText((Join-Path $tmp 'wheel-bridge.pid'), "$($bridgeDummy.Id)")

            $global:__wake = $f.wake   # 注入唤醒年龄（沙箱头的默认值已删，必须显式设）
            $global:__mutex = $true
            & $runner
            Start-Sleep -Milliseconds 500

            $logTxt = [IO.File]::ReadAllText($out)
            $bridgeAlive = -not $bridgeDummy.HasExited
            $guardAlive = -not $guardDummy.HasExited

            if ($f.tag -eq 'woke') {
                if ($bridgeAlive -eq $false) { throw ('刚醒 30 秒、桥的 beat 是睡前那份，巡检照样把桥杀了（白杀）：' + $logTxt) }
                if ($logTxt -notmatch 'wheel-bridge beat \d+s predates the wake') { throw ('滚轮桥的唤醒档没生效或没留痕（雪崩前的一行日志就是唯一线索）：' + $logTxt) }
                if ($logTxt -match 'startcmd') { throw ('唤醒宽限生效了却还是把桥重拉了（滚轮会哑几秒 + 钩子重装）：' + $logTxt) }
                if ($guardAlive -eq $false) { throw ('刚醒 30 秒、守卫心跳是睡前那份，巡检照样把反作弊守卫杀了（白杀，8 秒空窗）：' + $logTxt) }
                if ($logTxt -notmatch 'SessionGuard heartbeat \d+s predates the wake') { throw ('守卫段的唤醒档没生效或没留痕：' + $logTxt) }
            }
            if ($f.tag -eq 'awake') {
                if ($bridgeAlive) { throw ('醒着 5000 秒、beat 照样陈旧时没杀桥（唤醒宽限失了边界，真卡死就没人管了）：' + $logTxt) }
                if ($logTxt -notmatch 'wheel-bridge hung') { throw ('桥被杀了却没有 hung 留痕（事后看不出是谁动的手）：' + $logTxt) }
                if ($logTxt -match 'predates the wake') { throw ('宽限窗口之外还在按「刚睡醒」解释陈旧 beat（宽限常开 = 真卡死永远没人管）：' + $logTxt) }
                if ($guardAlive) { throw ('守卫心跳陈旧、机器醒着 5000 秒时没杀（真卡死没人管）：' + $logTxt) }
                if ($logTxt -notmatch 'SessionGuard (restarted|start FAILED)') { throw ('守卫被杀了却没有重拉/失败留痕：' + $logTxt) }
            }
        }
    } finally {
        foreach ($p in @($bridgeDummy, $guardDummy)) {
            if ($p -and -not $p.HasExited) { try { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null } catch { } }
        }
        # 收尾把沙箱那份 exe 起出来的残留也清掉（只认路径，绝不碰真的守卫）
        foreach ($rp in @(Get-Process -Name 'SessionGuard' -ErrorAction SilentlyContinue)) {
            try { if ($rp.Path -eq $guardExe) { & taskkill.exe /PID $rp.Id /T /F 2>&1 | Out-Null } } catch { }
        }
        Start-Sleep -Milliseconds 400
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    # 用例不许误伤库外那个真守卫
    foreach ($pid0 in $realGuard) {
        if (-not (Get-Process -Id $pid0 -ErrorAction SilentlyContinue)) { throw ('用例把真正的反作弊守卫（pid=' + $pid0 + '）杀掉了 —— 判据认错了进程名/路径') }
    }

    '刚醒 30 秒 + beat 停在睡前 → 桥与守卫都只记一行放过、零杀零重拉；醒着 5000 秒 + 同样陈旧 → 宽限失效、照旧杀并留痕（静态 + 沙箱两形态）'
} -Hint '症状：每次睡眠唤醒后 ensure-all.log 里出现 wheel-bridge hung (no beat Ns) 或 SessionGuard restarted (heartbeat stale Ns)，而 N 正好是这一觉的长度 —— 机器在睡，不是组件卡死'

Test-Case RES-032 '健壮' '自检（verify.ps1）的守卫段跨睡眠不许假红（绝对年龄里含着机器睡觉的时间）' medium {
    # 2026-12-12：verify.ps1 的「游戏守卫」段是这一族里最后一块没有唤醒档的判据 —— 它拿
    # guard-heartbeat.txt 的**绝对年龄**比 600 秒，而机器睡多久这份心跳就停多久：一觉醒来
    # $gStale 是 78,000 秒，立刻判「已 78,000 秒没恢复，自愈也失败过」，可那时 ensure-all 的
    # 唤醒宽限（2026-12-11，180 秒）正故意不动它，守卫醒后还要一两分钟才刷心跳。
    # 真机证据（本轮的 21.8 小时长睡）：机器 12-12 01:06:39 睡下、22:53:36 醒，
    # guard-heartbeat.txt 到 22:56 才更新 —— 中间那 2.4 分钟里这一段必报红。
    # 判据：标记写在睡之前时（$gStale -gt $awakeAge），「多久没恢复」只算醒来之后那一段；
    # 可证伪的那一半必须留着 —— 醒来之后才写的心跳照旧判过期，真卡死照旧红。
    $root = Get-DshRoot
    $vRaw = Read-Raw (Join-Path $root 'verify.ps1')
    $vS = $vRaw.IndexOf('$guardExe = Join-Path $env:LOCALAPPDATA')
    $vE = $vRaw.IndexOf('Write-Host "== HTTP 接口', [Math]::Max($vS, 0))
    if ($vS -lt 0 -or $vE -le $vS) { throw 'verify.ps1 里找不到「游戏守卫」段（锚点变了，用例得跟着调）' }
    $blkRaw = $vRaw.Substring($vS, $vE - $vS)
    $blk = (($blkRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    # ---- 静态：形状对不对 ----
    if ($blk.IndexOf('$awakeAge') -lt 0) { throw '守卫段没有看「机器清醒多久」（跨睡眠后按绝对年龄判必假红）' }
    if ($blk -notmatch '\$gStale\s+-gt\s+\$awakeAge') { throw '守卫段少了可证伪的那一半（心跳要比「距上次唤醒」还老才算写在睡之前，否则醒来后真卡死也被放过）' }
    if ($blk.IndexOf('$gJudge = $awakeAge') -lt 0) { throw '标记写在睡之前时没有把判据换成「醒来之后那一段」（宽限只是句注释）' }
    if ($blk.IndexOf('$gJudge = $awakeAge') -gt $blk.IndexOf('if ($gJudge -gt 600)')) { throw '换判据写在比阈值之后（等于没换，还是拿 78,000 秒判红）' }
    if ($blk -notmatch '\$gJudge\s+-gt\s+600') { throw '守卫段的 10 分钟阈值没落在「醒来之后那一段」上（有人改回 $gStale 了？）' }
    if ($blk.IndexOf('guard.pid') -lt 0) { throw '守卫段把 guard.pid 兜底删了（心跳文件从没写过时看不出卡死）' }
    if ($blk.IndexOf('Bad (') -lt 0) { throw '守卫段没有真卡死的 FAIL 路径（宽限常开 = 真卡死永远没人管）' }
    if ($blk -notmatch '停在睡之前') { throw '守卫段没有「心跳停在睡之前」的留痕 —— 人看到 78,000 秒仍然会以为守卫坏了' }

    # ---- 活体：把整段取到沙箱里跑，只看行为 ----
    # 沙箱路径由 head 注入；$awakeAge 从 $global:__awake 每次运行时读（head 里不许写默认值，
    # 否则第二次形态永远读到那个默认值 —— 12-11 的坑）。
    $tmp = Join-Path $env:TEMP ('dsh_vguard_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $guardDir = Join-Path $tmp 'SessionGuard'
    [void](New-Item -ItemType Directory -Path $guardDir -Force)
    $guardExe = Join-Path $guardDir 'SessionGuard.exe'
    [IO.File]::WriteAllText($guardExe, '')   # 只要「装过」这个事实，不启动它
    $beatF = Join-Path $guardDir 'guard-heartbeat.txt'
    $out = Join-Path $tmp 'calls.txt'
    try {
        $head = @'
$ErrorActionPreference = 'SilentlyContinue'
$InstallDir = '__SAND__'
$awakeAge = [int]$global:__awake
function Ok([string]$m)   { [IO.File]::AppendAllText('__OUT__', 'OK|' + $m + "`n") }
function Bad([string]$m)  { [IO.File]::AppendAllText('__OUT__', 'BAD|' + $m + "`n") }
function Info([string]$m) { [IO.File]::AppendAllText('__OUT__', 'INFO|' + $m + "`n") }
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out
        $sbx = $blkRaw.Replace('Join-Path $env:LOCALAPPDATA ''SessionGuard\SessionGuard.exe''', ('''' + $guardExe + ''''))
        if ($sbx -notmatch [regex]::Escape($guardDir)) { throw '守卫段没换到沙箱路径（这段改写过，用例得跟着调）' }
        $runner = [scriptblock]::Create($head + "`n" + $sbx)

        $forms = @(
            @{ tag = 'woke';       wake = 40;   age = 78000 },
            @{ tag = 'awake';      wake = 5000; age = 78000 },
            @{ tag = 'afterWake';  wake = 5000; age = 900   },
            @{ tag = 'noEvidence'; wake = -1;   age = 900   }
        )
        foreach ($f in $forms) {
            [IO.File]::WriteAllText($beatF, 'stub')
            (Get-Item -LiteralPath $beatF).LastWriteTime = (Get-Date).AddSeconds(-1 * $f.age)
            [IO.File]::WriteAllText($out, '')
            $global:__awake = $f.wake
            & $runner
            $logTxt = ''
            try { $logTxt = [IO.File]::ReadAllText($out) } catch { }
            $badLines = @([regex]::Matches($logTxt, '(?m)^BAD\|.*$'))
            $hasSleepNote = [bool]($logTxt -match '停在睡之前')

            if ($f.tag -eq 'woke') {
                # 刚醒 40 秒、心跳停在 21.7 小时前 → 只许 info 放过
                if ($badLines.Count -gt 0) { throw ('刚醒 40 秒、心跳是睡前那份，自检照样判「自愈也失败」（唤醒后 2 分钟的假红）：' + $logTxt) }
                if (-not $hasSleepNote) { throw ('守卫段没把「心跳停在睡之前」说出来 —— 人只看到 78,000 秒会以为守卫坏了：' + $logTxt) }
            }
            if ($f.tag -eq 'awake') {
                # 醒着 5000 秒、心跳照样陈旧 → 宽限必须失效
                if ($badLines.Count -eq 0) { throw ('醒着 5000 秒、心跳 78,000 秒没更新时没红（宽限常开 = 真卡死永远没人管）：' + $logTxt) }
                if ($logTxt -notmatch '醒来后已') { throw ('红是红了，但没说清「醒来后多久」—— 排障时看不出这是跨睡眠的那一段：' + $logTxt) }
            }
            if ($f.tag -eq 'afterWake') {
                # 心跳比「距上次唤醒」新 = 醒来之后才写的 → 不许被宽限遮住
                if ($badLines.Count -eq 0) { throw ('心跳是醒来之后写的（900s < 清醒 5000s），却被当成跨睡眠放过 —— 可证伪的那一半丢了：' + $logTxt) }
            }
            if ($f.tag -eq 'noEvidence') {
                # 拿不到唤醒事件（$awakeAge = -1）→ 不许放宽，照旧按绝对年龄判
                if ($badLines.Count -eq 0) { throw ('拿不到「距上次唤醒」（$awakeAge = -1）时判据被放宽了 —— 换机 / 事件日志缺项就再也抓不到真卡死：' + $logTxt) }
            }
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '标记写在睡之前时只算「醒来之后那一段」（刚醒 40 秒 + 心跳 21.7 小时前 → 只 info 且留痕）；醒着 5000 秒仍陈旧 → 照旧红；醒来后才写的心跳与拿不到唤醒事件两种情形都不许被宽限遮住（静态 + 沙箱四形态）'
} -Hint '症状：睡眠唤醒后立刻跑 verify.ps1，报「游戏守卫已 78000 秒没恢复，自愈也失败过」，而 guard-heartbeat.txt 过一两分钟就自己刷新了 —— 78000 是这一觉的长度，不是守卫卡死'

Test-Case RES-033 '健壮' '自检（verify.ps1）的启动链段只判最新一轮，被睡眠打断的那一轮不许判「卡住」' medium {
    # 2026-12-13：启动链段是「判据只覆盖一半时间窗」这条线剩下的最后一处，两个毛病挨在一起：
    #   ① 起点是**绝对年龄**：$ageSec 从 start 行算到「现在」，而机器睡多久这一段就白涨多久。
    #      一轮启动链要跑 15~45 秒（等 explorer 4s + 等抽屉最多 30s），睡眠正好落在中间时
    #      start 写了、done 没写，醒来 ageSec 是「这一觉的长度」→ 判「卡住了」。
    #   ② 最新一轮没 done 且 ≤120 秒时用 continue 跳到**上一条**轮次，再把它当成「最近一轮」
    #      下结论 —— 上一条留着 STILL DOWN 就当场报红，而上一条早被这一轮取代了。
    #      「建完任务顺手跑一次自检」正好落在这 120 秒里，所以②会真的咬人。
    # 判据：只判最新一轮；最新一轮没 done 且起点比「距上次唤醒」还老 ⇒ 被睡眠打断，不下结论。
    # 可证伪的那一半必须留着：醒着的时间比这一轮还长、又过了 120 秒仍没 done 的照旧判卡住；
    # 时间戳解析不出来（日志格式坏了）也不许吃这个宽限；最新一轮自己带 STILL DOWN 照旧报红。
    $root = Get-DshRoot
    $vRaw = Read-Raw (Join-Path $root 'verify.ps1')
    $vS = $vRaw.IndexOf('$sal = Join-Path $InstallDir ''start-all.log''')
    $vE = $vRaw.IndexOf('$awl = Join-Path $InstallDir')
    if ($vS -lt 0 -or $vE -le $vS) { throw 'verify.ps1 里找不到「启动链」段（锚点变了，用例得跟着调）' }
    $blkRaw = $vRaw.Substring($vS, $vE - $vS)
    $blk = (($blkRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    # ---- 静态：形状对不对 ----
    if ($blk.IndexOf('$rounds[-1]') -lt 0) { throw '启动链段没有「只判最新一轮」——拿旧轮次下结论就是「把历史当现在」' }
    if ($blk.IndexOf('$i -eq ($rounds.Count - 1)') -ge 0) { throw '启动链段还留着「最新一轮在跑就 continue 到上一条」的回退（会把上一条的结论写成「最近一轮」）' }
    if ($blk.IndexOf('$awakeAge') -lt 0) { throw '启动链段没有看「机器清醒多久」（跨睡眠后按绝对年龄判必假红）' }
    if ($blk -notmatch '\$ageSec\s+-gt\s+\$awakeAge') { throw '启动链段少了可证伪的那一半（起点要比「距上次唤醒」还老才算跨过睡眠）' }
    if ($blk -notmatch '\$roundSlept\s*=\s*\(\s*\$ageKnown') { throw '跨睡眠宽限没有先要求「时间戳解析成功」（日志格式一坏，真卡死会永久变成 info）' }
    if ($blk -notmatch '\$ageSec\s+-le\s+120') { throw '「这一轮还在跑」的 120 秒闸没了（启动链要跑 15~45 秒，没有这闸每轮都报卡住）' }
    if ($blk.IndexOf('启动链路最近一轮卡住了') -lt 0) { throw '没有真卡死的 FAIL 路径（宽限常开 = 真卡死永远没人管）' }
    if ($blk.IndexOf('跨过了一次睡眠') -lt 0) { throw '没有「被睡眠打断」的留痕 —— 人看到一串旧轮次仍然会以为启动链坏了' }

    # ---- 活体：整段取到沙箱里跑，只看行为（$awakeAge 由 head 每次从注入值读，head 里不许写默认值） ----
    $tmp = Join-Path $env:TEMP ('dsh_salchain_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $logf = Join-Path $tmp 'start-all.log'
    $out = Join-Path $tmp 'calls.txt'
    try {
        $head = @'
$ErrorActionPreference = 'SilentlyContinue'
$InstallDir = '__SAND__'
$awakeAge = [int]$global:__awake
function Ok([string]$m)   { [IO.File]::AppendAllText('__OUT__', 'OK|' + $m + "`n") }
function Bad([string]$m)  { [IO.File]::AppendAllText('__OUT__', 'BAD|' + $m + "`n") }
function Info([string]$m) { [IO.File]::AppendAllText('__OUT__', 'INFO|' + $m + "`n") }
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out
        $runner = [scriptblock]::Create($head + "`n" + $blkRaw)
        $now = Get-Date
        $enc = New-Object System.Text.UTF8Encoding($false)
        $T = { param([int]$s, [string]$x) $now.AddSeconds(-1 * $s).ToString('yyyy-M-d H:mm:ss') + '  ' + $x }

        $forms = @(
            # 刚醒 40 秒，最新一轮起点在 10 小时前、没 done、也没有 STILL DOWN
            @{ tag = 'woke'; awake = 40; lines = @((& $T 36900 'start: appDir=C:\x'), (& $T 36880 'lively: already running')) },
            # 同一条日志，但机器已经醒着 99999 秒（比这一轮还老）→ 宽限必须失效
            @{ tag = 'hung'; awake = 99999; lines = @((& $T 36900 'start: appDir=C:\x'), (& $T 36880 'lively: already running')) },
            # 最新一轮在跑（30 秒前），上一条是 10 分钟前那轮且留着 STILL DOWN — 不许拿上一条下结论
            @{ tag = 'inflight'; awake = 99999; lines = @((& $T 600 'start: appDir=C:\x'), (& $T 595 'drawer: STILL DOWN after start'), (& $T 590 'agent: up'), (& $T 590 'done'), (& $T 30 'start: appDir=C:\x'), (& $T 28 'lively: already running')) },
            # 正常一轮
            @{ tag = 'done'; awake = 99999; lines = @((& $T 600 'start: appDir=C:\x'), (& $T 598 'lively: already running'), (& $T 596 'drawer: already running'), (& $T 594 'agent: already up'), (& $T 594 'done')) },
            # 时间戳解析不出来 → 不许吃跨睡眠宽限
            @{ tag = 'badstamp'; awake = 40; lines = @('XXXX-1-1 99:99:99  start: appDir=C:\x', 'XXXX-1-1 99:99:99  lively: already running') },
            # 最新一轮自己带 STILL DOWN（真失败）→ 不许被「还在跑」吞掉
            @{ tag = 'downNewest'; awake = 99999; lines = @((& $T 30 'start: appDir=C:\x'), (& $T 20 'drawer: STILL DOWN after start')) }
        )
        foreach ($f in $forms) {
            [IO.File]::WriteAllLines($logf, [string[]]$f.lines, $enc)
            [IO.File]::WriteAllText($out, '')
            $global:__awake = $f.awake
            & $runner
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($out) } catch { }
            $bad = @([regex]::Matches($txt, '(?m)^BAD\|.*$'))

            if ($f.tag -eq 'woke') {
                if ($bad.Count -gt 0) { throw ('刚醒 40 秒、最新一轮起点在睡之前，自检照样判「启动链路卡住了」：' + $txt) }
                if ($txt -notmatch '跨过了一次睡眠') { throw ('没把「被睡眠打断」说出来 —— 人只看到一串旧轮次会以为启动链坏了：' + $txt) }
            }
            if ($f.tag -eq 'hung') {
                if ($bad.Count -eq 0) { throw ('醒着 99999 秒、最新一轮 36900 秒还没 done 时没红（宽限常开 = 真卡死永远没人管）：' + $txt) }
                if ($txt -notmatch '卡住了') { throw ('红是红了，但没说是「卡住」：' + $txt) }
            }
            if ($f.tag -eq 'inflight') {
                if ($bad.Count -gt 0) { throw ('最新一轮正在跑，却拿上一条轮次的 STILL DOWN 报了红：' + $txt) }
                if ($txt -match '走到 done') { throw ('最新一轮还在跑，结论里却说「最近一轮走到 done」—— 那是上一条轮次：' + $txt) }
                if ($txt -notmatch '还在跑') { throw ('没有说清「最新一轮还在跑」：' + $txt) }
            }
            if ($f.tag -eq 'done') {
                if ($bad.Count -gt 0) { throw ('正常一轮（走完 done）被判失败：' + $txt) }
                if ($txt -notmatch '^OK\|启动链路最近一轮走到 done') { throw ('正常一轮没报 Ok：' + $txt) }
            }
            if ($f.tag -eq 'badstamp') {
                if ($bad.Count -eq 0) { throw ('时间戳解析不出来时判据被放宽了（日志格式坏掉就再也抓不到卡死）：' + $txt) }
            }
            if ($f.tag -eq 'downNewest') {
                if ($bad.Count -eq 0) { throw ('最新一轮自己带着 STILL DOWN，却被「还在跑」吞掉：' + $txt) }
                if ($txt -notmatch 'STILL DOWN') { throw ('红了但没带 STILL DOWN 原文：' + $txt) }
            }
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '只判最新一轮（上一条的 STILL DOWN 不再冒充「最近一轮」）；起点早于唤醒时刻 → 只 info 并留痕；醒够久仍没 done / 时间戳坏掉 / 最新一轮自己 STILL DOWN 三种照旧红（静态 + 沙箱六形态）'
} -Hint '症状：建完任务 15 秒内跑 verify.ps1，报「启动链路最近一轮卡住了」或「有 STILL DOWN」，可那一刻启动链正在跑；或睡眠落在启动链中间，醒来报「卡住」而 ensure-all 早已把四件套补齐'

Test-Case RES-034 '健壮' '延迟红线认得「机器刚醒」：冷 I/O 不算代理抖动，醒够了照旧判红' medium {
    # 2026-12-13：本轮唯一的真失败是 RUN-007（最慢 218ms / 复跑一次 278ms，红线 200ms）。
    # 查 dsh-agent.log 后不是代理里多了同步慢调用，而是**唤醒后的冷 I/O**：
    #   12-12 22:53:36 唤醒 → 22:53:50 那次 /state.js 11875ms
    #   12-13 11:32:21 唤醒 → 11:32:32 6922ms、11:32:56 9484ms，之后 1422→672→203→… 逐轮衰减
    # 慢的那几次 cache=0 列表里 web / bal 有的有、有的没有 → 与「余额探测」「3080 探测」无关，
    # 整机页面要重新从休眠文件换回来。这与 §8-47/50/51/52 是同一族：判据不认识刚醒。
    # 判据：红线不动（200ms 不动），只在「醒着不到 900 秒」时把结论降成 warn 并写清「刚醒 N 秒」；
    # 醒满 900 秒还超线、或拿不到唤醒信息（$null）⇒ 照旧 fail —— 这三条必须留着，否则宽限常开。
    $root = Get-DshRoot
    $runRaw = Read-Raw (Join-Path $root 'tests\cases\40-runtime.ps1')
    $libRaw = Read-Raw (Join-Path $root 'tests\lib\DshTest.ps1')

    # ---- 静态：宽限的边界与接线 ----
    if ($libRaw -notmatch '\$script:DshLatencyGraceSec\s*=\s*900') { throw '延迟宽限没有 900 秒常量（写死在别处就没人能核）' }
    if ($libRaw -notmatch '\$script:DshLatencyGraceSec\s+-gt\s+0') { throw '宽限常量没被函数读到（改成 0 也挡不住，等于常开）' }
    if ($libRaw -notmatch '\$script:DshLatencyLimitMs\s*=\s*200(?![0-9])') { throw '延迟红线没有单一常量 200（2026-12-15 起：改阈值只该改这一处）' }
    if ($libRaw -match '\[int\]\$limit\s*=\s*200') { throw 'Get-DshLatencyVerdict 的默认值还写死 200（改常量漏这里等于白改）' }
    if ($libRaw.IndexOf('$limit = $script:DshLatencyLimitMs') -lt 0) { throw 'Get-DshLatencyVerdict 没读共享的 200ms 常量（默认值还是自己写死的）' }
    if ($libRaw.IndexOf('function Get-DshLatencyVerdict') -lt 0) { throw '没有 Get-DshLatencyVerdict（判据散落在各个用例里，改一处漏两处）' }
    foreach ($id in @('RUN-004', 'RUN-007')) {
        $s = $runRaw.IndexOf('Test-Case ' + $id + ' ')
        if ($s -lt 0) { throw ($id + ' 不见了') }
        $e = $runRaw.IndexOf('Test-Case ', $s + 20)
        if ($e -le $s) { $e = $runRaw.Length }
        $blk = $runRaw.Substring($s, $e - $s)
        if ($blk.IndexOf('Get-DshLatencyVerdict') -lt 0) { throw ($id + ' 没用统一判据（还在一刀切 >200ms 就红）') }
        if ($blk -notmatch '-limit\s+\$(script:DshLatencyLimitMs|latLimit)') { throw ($id + ' 没用共享的延迟红线常量（-limit 又写死成字面量，改阈值会漏）') }
        if ($blk -match '-gt\s+200\b') { throw ($id + ' 又把 200 写成字面量比较了（应读 $script:DshLatencyLimitMs）') }
        if ($blk -notmatch '\$lv\.Status\s+-eq\s+''fail''') { throw ($id + ' 的 FAIL 路径没走判据（自己另比一次 >200ms 就等于宽限白加）') }
        $badThrow = @(($blk -split "`r?`n") | Where-Object { $_ -match 'throw' -and $_ -match '-gt\s*200' })
        if ($badThrow.Count -gt 0) { throw ($id + ' 还有一行是「>200ms 就直接 throw」（判据接线被绕过去了）：' + $badThrow[0].Trim()) }
        if ($blk.IndexOf('throw') -lt 0) { throw ($id + ' 没有 FAIL 路径（宽限常开 = 真抖动永远没人管）') }
    }

    # ---- 活体：纯函数六形态（宽限的两侧边界都要咬住） ----
    $cases = @(
        @{ tag = '快';            ms = 150; awake = @{ Seconds = 40 };   want = 'ok' },
        @{ tag = '正好 200';      ms = 200; awake = @{ Seconds = 40 };   want = 'ok' },
        @{ tag = '刚醒 40 秒';    ms = 201; awake = @{ Seconds = 40 };   want = 'warn' },
        @{ tag = '刚醒 899 秒';   ms = 201; awake = @{ Seconds = 899 };  want = 'warn' },
        @{ tag = '醒满 900 秒';   ms = 201; awake = @{ Seconds = 900 };  want = 'fail' },
        @{ tag = '醒着 5000 秒';  ms = 201; awake = @{ Seconds = 5000 }; want = 'fail' },
        @{ tag = '拿不到唤醒';    ms = 201; awake = $null;               want = 'fail' }
    )
    foreach ($c in $cases) {
        $v = Get-DshLatencyVerdict -ms $c.ms -limit 200 -awake $c.awake -what '/t.js'
        if ($v.Status -ne $c.want) {
            throw ('「' + $c.tag + '」被判成 ' + $v.Status + '（应为 ' + $c.want + '）：' + $v.Why)
        }
    }
    $w = Get-DshLatencyVerdict -ms 500 -limit 200 -awake @{ Seconds = 120 }
    if ($w.Why -notmatch '刚醒 120 秒') { throw ('warn 里没说清「刚醒多久」—— 人还是分不出冷 I/O 与真抖动：' + $w.Why) }
    # 2026-12-15：默认红线也必须还是 200ms（不传 -limit 时读单一常量）
    $d1 = Get-DshLatencyVerdict -ms 200 -awake @{ Seconds = 5000 }
    if ($d1.Status -ne 'ok') { throw ('默认红线不是 200ms（200ms 应判 ok）：' + $d1.Status + ' ' + $d1.Why) }
    $d2 = Get-DshLatencyVerdict -ms 201 -awake @{ Seconds = 5000 }
    if ($d2.Status -ne 'fail') { throw ('默认红线不是 200ms（201ms 应判 fail）：' + $d2.Status + ' ' + $d2.Why) }

    '超线 + 醒着 <900 秒 ⇒ warn 且写明「刚醒 N 秒」；200ms 单一常量、醒满 900 秒 / 拿不到唤醒信息照旧 fail；RUN-004 与 RUN-007 都接了这条判据（静态 + 七形态活体 + 默认红线双侧）'
} -Hint '症状：昨晚跑夜间自检报「state.js 最慢 218ms（明细 218,190,13,13,12）」，而 dsh-agent.log 里同一时段的慢请求全在唤醒后十几分钟内、cache=0 列表里没有共同的那一项 —— 是机器刚从休眠回来，不是代理多了同步慢调用'
Test-Case RES-035 '健壮' '自检（verify.ps1）的「代理心跳与端口」段认睡眠唤醒：醒来十几秒内不许报「连不上」' medium {
    # 2026-12-14：这一族（判据把绝对年龄 / 绝对可达当成「现在」）最后一段没人管的就是
    # verify.ps1 的「代理心跳与端口」—— 心跳 `$hbAge -le 45` 一刀切、端口 `Test-Tcp 600` 一刀切。
    # 真机证据（本轮自动化就是在唤醒后 13 秒起跑的）：12-13 23:20:32 睡下、12-14 21:07:23 醒，
    #   agent-watch.log 21:07:36（+13 秒）记 `agent unhealthy #1 pid=13240 alive=True hb=True port=False`
    #   —— 进程在、心跳新鲜，400ms 的 TCP 探测就是打不住；dsh-agent.log 同一时刻第一次
    #   /state.js 6516ms，到 21:08:13 才回到 46ms。旧写法落在这个窗口里必报
    #   「127.0.0.1:17433 连不上（代理没监听）」→ 退出码 1，而代理完全正常。
    # 判据：①静态 —— 段里必须看 $awakeAge；必须有可证伪的那一半（$hbAge -gt $awakeAge ⇒
    #   心跳必然写在醒来之前）；宽限必须有 120 秒边界；端口宽限必须同时要求「进程在」
    #   （$agentAlive）；两条真 FAIL 路径（心跳过期 / 连不上）都不许删。
    #   ②沙箱七形态（整段抽出来跑，$awakeAge / $agentAlive / Test-Tcp 由 sandbox 注入、心跳现造）。
    $root = Get-DshRoot
    $vRaw = Read-Raw (Join-Path $root 'verify.ps1')
    $vS = $vRaw.IndexOf('$hbFresh = $false')
    $vE = $vRaw.IndexOf('Write-Host "== 游戏守卫')
    if ($vS -lt 0 -or $vE -le $vS) { throw 'verify.ps1 里找不到「代理心跳与端口」段（锚点变了，用例得跟着调）' }
    $blkRaw = $vRaw.Substring($vS, $vE - $vS)
    $blk = (($blkRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    # ---- 静态：宽限的形状 ----
    if ($blk.IndexOf('$awakeAge') -lt 0) { throw '「代理心跳与端口」段没看「机器清醒多久」（跨睡眠后按绝对年龄判必假红）' }
    if ($blk -notmatch '\$hbAge\s+-gt\s+\$awakeAge') { throw '心跳宽限少了可证伪的那一半（心跳要比「距上次唤醒」还老才算写在睡之前）' }
    if ($blk -notmatch '\$awakeAge\s+-le\s+120') { throw '宽限没有 120 秒边界（常开 = 真假死永远被 info 吞掉）' }
    if ($blk.IndexOf('$agentAlive') -lt 0) { throw '端口宽限没要求「代理进程在」（进程死了也照样放过）' }
    if ($blk.IndexOf('心跳过期') -lt 0) { throw '心跳的真 FAIL 路径没了（宽限常开 = 真假死没人管）' }
    if ($blk.IndexOf('连不上（代理没监听）') -lt 0) { throw '端口的真 FAIL 路径没了（宽限常开 = 真没监听没人管）' }
    if ($blk.IndexOf('$tcpOk') -lt 0) { throw '端口探测结果没落到变量上（拿不到结果就分不出该红还是该放过）' }

    # ---- 活体：整段取到沙箱里跑，只看行为 ----
    $tmp = Join-Path $env:TEMP ('dsh_agenthb_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $hbf = Join-Path $tmp 'dsh-agent.hb'
    $out = Join-Path $tmp 'calls.txt'
    try {
        $head = @'
$ErrorActionPreference = 'SilentlyContinue'
$InstallDir = '__SAND__'
$AgentPort = 17433
$awakeAge = [int]$global:__awake
$agentAlive = [bool]$global:__alive
function Test-Tcp([int]$p, [int]$ms = 400) { return [bool]$global:__tcp }
function Ok([string]$m)   { [IO.File]::AppendAllText('__OUT__', 'OK|' + $m + "`n") }
function Bad([string]$m)  { [IO.File]::AppendAllText('__OUT__', 'BAD|' + $m + "`n") }
function Info([string]$m) { [IO.File]::AppendAllText('__OUT__', 'INFO|' + $m + "`n") }
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out
        $runner = [scriptblock]::Create($head + "`n" + $blkRaw)

        $forms = @(
            @{ tag = 'ok';          hb = 5;     awake = 99999; alive = $true;  tcp = $true },
            @{ tag = 'wokehb';      hb = 30000; awake = 40;    alive = $true;  tcp = $true },
            @{ tag = 'hungHB';      hb = 300;   awake = 99999; alive = $true;  tcp = $true },
            @{ tag = 'portwoke';    hb = 5;     awake = 40;    alive = $true;  tcp = $false },
            @{ tag = 'portdead';    hb = 5;     awake = 40;    alive = $false; tcp = $false },
            @{ tag = 'portexpired'; hb = 5;     awake = 5000;  alive = $true;  tcp = $false },
            @{ tag = 'portnoawake'; hb = 5;     awake = -1;    alive = $true;  tcp = $false }
        )
        $enc = New-Object System.Text.UTF8Encoding($false)
        foreach ($f in $forms) {
            [IO.File]::WriteAllText($hbf, 'x', $enc)
            (Get-Item $hbf).LastWriteTime = (Get-Date).AddSeconds(-1 * $f.hb)
            [IO.File]::WriteAllText($out, '')
            $global:__awake = $f.awake
            $global:__alive = $f.alive
            $global:__tcp = $f.tcp
            & $runner
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($out) } catch { }
            $bad = @([regex]::Matches($txt, '(?m)^BAD\|.*$'))

            if ($f.tag -eq 'ok') {
                if ($bad.Count -gt 0) { throw ('心跳 5 秒前、端口通，却报了失败：' + $txt) }
                if ($txt -notmatch '(?m)^OK\|心跳新鲜') { throw ('正常态没报「心跳新鲜」：' + $txt) }
                if ($txt -notmatch '(?m)^OK\|127\.0\.0\.1:17433 可连接') { throw ('端口通却没报可连接：' + $txt) }
            }
            if ($f.tag -eq 'wokehb') {
                if ($bad.Count -gt 0) { throw ('刚醒 40 秒、心跳停在睡之前，自检照样判「心跳过期」：' + $txt) }
                if ($txt -notmatch '停在睡之前') { throw ('没把「心跳停在睡之前」说出来，人还是分不出冷启动与假死：' + $txt) }
            }
            if ($f.tag -eq 'hungHB') {
                if ($bad.Count -eq 0) { throw ('醒着 99999 秒、心跳 300 秒没更新时没红（宽限常开 = 真假死没人管）：' + $txt) }
                if ($txt -notmatch '心跳过期') { throw ('红了但没说是心跳过期：' + $txt) }
            }
            if ($f.tag -eq 'portwoke') {
                if ($bad.Count -gt 0) { throw ('刚醒 40 秒、进程在且心跳新鲜，端口一次没连上就判失败（真机 +13 秒正是这个形状）：' + $txt) }
                if ($txt -notmatch '连不上，但机器才醒') { throw ('放过端口失败时没说清原因：' + $txt) }
            }
            if ($f.tag -eq 'portdead') {
                if ($bad.Count -eq 0) { throw ('代理进程已死、端口连不上，却被唤醒宽限吞掉：' + $txt) }
            }
            if ($f.tag -eq 'portexpired') {
                if ($bad.Count -eq 0) { throw ('醒着 5000 秒、端口还是连不上，宽限必须失效：' + $txt) }
            }
            if ($f.tag -eq 'portnoawake') {
                if ($bad.Count -eq 0) { throw ('拿不到唤醒事件（$awakeAge=-1）时判据被放宽了：' + $txt) }
            }
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '心跳停在睡之前只 info 并留痕；端口在「刚醒 120 秒内 + 进程在 + 心跳有证据」时放过；醒过 120 秒 / 进程已死 / 拿不到唤醒事件三种照旧红（静态 7 条 + 沙箱七形态）'
} -Hint '症状：从睡眠唤醒后十几秒内跑 verify.ps1（夜间自动化正是这个时机），报「127.0.0.1:17433 连不上（代理没监听）」或「心跳过期（几万秒）」，而 agent-watch.log 同一时刻记的是 alive=True hb=True port=False —— 进程在、心跳新鲜，只是冷启动的头几十秒打不住 600ms 探测'

Test-Case RES-036 '健壮' '测试自己的 HTTP 超时也认「刚醒」：唤醒窗口内抬高，醒够了照旧用原超时' medium {
    # 2026-12-16：延迟红线（RES-034）已经认「刚醒」，但测试自己发请求用的超时还是热态值 ——
    # Test-DshApiUp 1200ms、RUN-004 3000ms、RUN-013 5000ms。真机数据：12-14 唤醒后第一次 /state.js
    # 6516ms（超过 3000ms 超时），12-16 唤醒后 20:54:33 /scroll.js 2515ms、20:54:38~50 各个
    # /state.js 890~1156ms。全量跑时前面静态用例会把代理暖起来所以少见，但 `-Case RUN-004` 单独跑
    # 在刚醒时会直接报「请求失败：操作已超时」—— 与 RES-034/035 同一族：判据拿热态假设套唤醒窗口。
    # 判据：①静态 —— 常量 DshHttpWakeTimeoutMs=15000、函数 Get-DshHttpTimeoutMs 必须读共享的
    #   DshLatencyGraceSec；Invoke-DshHttp 必须把 Timeout / ReadWriteTimeout 都接到有效超时上，
    #   不许还剩直用 $TimeoutMs 的两行；②纯函数七形态 —— 刚醒时小超时抬到 15000、更大的请求不被
    #   压低；醒满 900 秒 / 拿不到唤醒信息 / 醒 5000 秒一律原样返回。
    $root = Get-DshRoot
    $libRaw = Read-Raw (Join-Path $root 'tests\lib\DshTest.ps1')
    if ($libRaw -notmatch '\$script:DshHttpWakeTimeoutMs\s*=\s*15000(?![0-9])') { throw '唤醒窗口的 HTTP 超时抬手常量不是 15000' }
    if ($libRaw.IndexOf('function Get-DshHttpTimeoutMs') -lt 0) { throw '没有 Get-DshHttpTimeoutMs（超时抬手逻辑散在各调用点就没法验）' }
    $fs = $libRaw.IndexOf('function Get-DshHttpTimeoutMs')
    $fe = $libRaw.IndexOf('function ', $fs + 30)
    if ($fe -le $fs) { $fe = $libRaw.Length }
    $fblk = $libRaw.Substring($fs, $fe - $fs)
    if ($fblk.IndexOf('$script:DshLatencyGraceSec') -lt 0) { throw 'HTTP 超时抬手没读共享的 DshLatencyGraceSec（与延迟宽限脱钩会变成两套窗口）' }
    if ($fblk -notmatch '\$awake\.Seconds\s+-lt\s+\$script:DshLatencyGraceSec') { throw 'HTTP 超时抬手少了「清醒秒数 < 宽限」这一半（会常开）' }
    if ($fblk -notmatch '\$requested\s+-lt\s+\$script:DshHttpWakeTimeoutMs') { throw 'HTTP 超时抬手会把更大的调用方超时压低（只能抬，不能降）' }
    $is = $libRaw.IndexOf('function Invoke-DshHttp')
    if ($is -lt 0) { throw 'Invoke-DshHttp 不见了' }
    $ie = $libRaw.IndexOf('# ---------------------------------------------------------------- 用例注册', $is)
    if ($ie -le $is) { $ie = $libRaw.Length }
    $iblk = $libRaw.Substring($is, $ie - $is)
    if ($iblk.IndexOf('Get-DshHttpTimeoutMs') -lt 0) { throw 'Invoke-DshHttp 没调用 Get-DshHttpTimeoutMs（算出来的有效超时没人用）' }
    if ($iblk -notmatch '\$req\.Timeout\s*=\s*\$effTimeout') { throw 'Invoke-DshHttp 的 Timeout 没接到有效超时上' }
    if ($iblk -notmatch '\$req\.ReadWriteTimeout\s*=\s*\$effTimeout') { throw 'Invoke-DshHttp 的 ReadWriteTimeout 没接到有效超时上' }
    if ($iblk -match '\$req\.(Timeout|ReadWriteTimeout)\s*=\s*\$TimeoutMs\b') { throw 'Invoke-DshHttp 里还有一处直接用 $TimeoutMs（改漏了）' }

    $forms = @(
        @{ tag = '刚醒 40s / Test-DshApiUp 1200'; req = 1200;  awake = @{ Seconds = 40 };   want = 15000 },
        @{ tag = '刚醒 40s / RUN-004 3000';       req = 3000;  awake = @{ Seconds = 40 };   want = 15000 },
        @{ tag = '刚醒 899s / RUN-013 5000';      req = 5000;  awake = @{ Seconds = 899 };  want = 15000 },
        @{ tag = '刚醒 40s / 请求 20000 不压低';   req = 20000; awake = @{ Seconds = 40 };   want = 20000 },
        @{ tag = '醒满 900s 原样 3000';           req = 3000;  awake = @{ Seconds = 900 };  want = 3000 },
        @{ tag = '醒着 5000s 原样 1200';          req = 1200;  awake = @{ Seconds = 5000 }; want = 1200 },
        @{ tag = '拿不到唤醒 原样 3000';           req = 3000;  awake = $null;              want = 3000 }
    )
    foreach ($f in $forms) {
        $got = Get-DshHttpTimeoutMs -requested $f.req -awake $f.awake
        if ($got -ne $f.want) { throw ('「' + $f.tag + '」得到 ' + $got + '（应为 ' + $f.want + '）') }
    }

    '刚醒窗口内 1200/3000/5000 → 15000，请求更大时不被压低；醒满 900 秒 / 无唤醒信息照旧原超时；Invoke-DshHttp 两个超时都已接线（静态 8 条 + 七形态）'
} -Hint '症状：刚唤醒就单跑 RUN-004（或全量开头的活体组）报「请求失败：操作已超时 / 无法连接到远程服务器」，而 dsh-agent.log 同一时刻是第一次请求在换回内存（真机 6516ms）—— 与延迟红线是同一族的冷 I/O，不是代理没监听'
Test-Case RES-037 '健壮' '沙箱互斥体名按测试进程隔离（两个 Run-Tests 并发跑时不许互相撞死）' low {
    # 2026-12-17 实测：22:39「大肥鱼 每日巡检」StartWhenAvailable 补跑并启动了自己的 Run-Tests，
    # 与本轮的全量复跑重叠；两边几乎同时跑到 RES-025，沙箱 wxmon 用的是固定互斥体名
    # Global\DesktopPage_wxmon_SBX —— 先到的那份拿锁，后到的那份 WaitOne(0) 失败直接 exit 0，
    # 于是「沙箱 wxmon 没有启动留痕（进程根本没跑起来）」→ RES-025 假红（中危），同一窗口
    # RUN-007 也因两份测试争抢整机而报抖动 warn。沙箱目录是 GUID 的、端口是动态的，
    # 唯独互斥体名写死了后缀 —— 只要两个测试进程并行就会撞。
    # 判据（静态）：每个沙箱互斥体改名点都必须带进程唯一后缀（$PID 或 guid 的 $tag）。
    $tAll = Read-Raw (Join-Path (Get-DshRoot) 'tests\cases\50-resilience.ps1')
    $iSelf = $tAll.IndexOf('Test-Case RES-037')
    if ($iSelf -lt 0) { throw '找不到 RES-037 自身（判据要按它切掉自引用）' }
    $t = $tAll.Substring(0, $iSelf)
    $sec = Read-Raw (Join-Path (Get-DshRoot) 'tests\cases\30-security.ps1')
    $bad = @()
    $check = @(
        @{ name = 'Global\DesktopPage_hwmon_SANDBOX';   txt = $t },
        @{ name = 'Global\DesktopPage_wxmon_SBX';      txt = $t },
        @{ name = 'Global\DesktopPage_wxmon_HB';       txt = $t },
        @{ name = 'Global\DesktopPage_hwmon_sbx';      txt = $t },
        @{ name = 'Global\DesktopPage_agentwatch_SBX'; txt = $t },
        @{ name = 'Local\DesktopPage_dshagent_SEC008'; txt = $sec }
    )
    foreach ($c in $check) {
        $hit = @(($c.txt -split "`r?`n") | Where-Object { $_ -match [regex]::Escape($c.name) })
        if ($hit.Count -eq 0) { $bad += ($c.name + ' 不见了（沙箱互斥体的改名点被删了？）'); continue }
        foreach ($ln in $hit) {
            if ($ln -notmatch '\$PID|\$tag') { $bad += ($c.name + ' 仍是固定名字（并发跑两个 Run-Tests 会撞互斥体）') }
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    '6 个沙箱互斥体改名点全部带进程唯一后缀（$PID 或 guid 的 $tag）；并发跑两份测试不再互撞'
} -Hint '症状：每日巡检与本轮全量重叠时 RES-025 报「沙箱 wxmon 没有启动留痕（进程根本没跑起来）」—— 不是产品 bug，是两个 Run-Tests 撞了固定沙箱互斥体名'
Test-Case RES-038 '健壮' '自检（verify.ps1）的「HTTP 接口」段认睡眠唤醒：冷 I/O 窗口内不许逐条报「GET /state.js 失败」' medium {
    # 2026-12-18：verify.ps1 的「HTTP 接口」段是全脚本最后一处固定超时 —— 7 条 GET 全用
    # -TimeoutSec 6、失败一律 Bad，与 RES-034/035/036 同一族：判据拿热态假设套唤醒窗口。
    # 真机 dsh-agent.log：12-13 11:32:32（唤醒后 11 秒）/state.js 6922ms、11:32:56 9484ms；
    # 12-14 21:07:44（+21 秒）6516ms；12-15 21:46:50 10781ms、21:48:42 41781ms。
    # 旧写法落在这个窗口里会逐条报「GET /state.js 失败：操作已超时」→ 退出码 ≥1，而代理完全正常。
    # 判据：①静态 —— 段里必须看 $awakeAge；默认 6 秒、唤醒窗内放宽到 15 秒且有 900 秒边界；
    #   Invoke-WebRequest 必须接有效超时、不许还剩写死的 -TimeoutSec 6；失败宽限必须同时要求
    #   「代理进程在」与「心跳有证据」；真 FAIL 路径（Bad "GET $ep 失败：）不许删。
    #   ②沙箱七形态（整段取出来跑，Invoke-WebRequest 由 sandbox 桩掉并记录用了多少秒超时）。
    $root = Get-DshRoot
    $vRaw = Read-Raw (Join-Path $root 'verify.ps1')
    $vS = $vRaw.IndexOf('$httpTimeoutSec = 6')
    $vE = $vRaw.IndexOf('Write-Host "== 壁纸回传"')
    if ($vS -lt 0 -or $vE -le $vS) { throw 'verify.ps1 里找不到「HTTP 接口」段（锚点变了，用例得跟着调）' }
    $blkRaw = $vRaw.Substring($vS, $vE - $vS)
    $blk = (($blkRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    # ---- 静态：唤醒档的形状 ----
    if ($blk.IndexOf('$awakeAge') -lt 0) { throw '「HTTP 接口」段没看「机器清醒多久」（跨睡眠后按固定 6 秒超时判必假红）' }
    if ($blk -notmatch '\$httpTimeoutSec\s*=\s*6(?![0-9])') { throw '默认超时不是 6 秒（热态基线口径被改了）' }
    if ($blk -notmatch '\$httpTimeoutSec\s*=\s*15(?![0-9])') { throw '唤醒窗口内没把超时放宽到 15 秒' }
    if ($blk -notmatch '\$awakeAge\s+-le\s+900') { throw '超时放宽没有 900 秒边界（常开 = 真假死也不超时）' }
    if ($blk -notmatch '-TimeoutSec\s+\$httpTimeoutSec\b') { throw 'Invoke-WebRequest 没接有效超时（算了不用）' }
    if ($blk -match '-TimeoutSec\s+6\b') { throw '段里还留着写死的 -TimeoutSec 6（改漏了）' }
    if ($blk.IndexOf('$agentAlive') -lt 0) { throw '失败宽限没要求「代理进程在」（进程死了也照放）' }
    if ($blk -notmatch '\$hbFresh\s+-or\s+\$hbSlept') { throw '失败宽限没要求心跳有证据（无证据也放过 = 真假死被吞）' }
    if ($blk.IndexOf('Bad ("GET $ep 失败：') -lt 0) { throw 'HTTP 失败的真 FAIL 路径没了（宽限常开 = 真故障没人管）' }

    # ---- 活体：整段取到沙箱里跑 ----
    $tmp = Join-Path $env:TEMP ('dsh_verifyhttp_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $out = Join-Path $tmp 'calls.txt'
    try {
        $head = @'
$ErrorActionPreference = 'SilentlyContinue'
$AgentPort = 17433
$awakeAge = [int]$global:__awake
$agentAlive = [bool]$global:__alive
$hbFresh = [bool]$global:__hbf
$hbSlept = [bool]$global:__hbs
function Ok([string]$m)   { [IO.File]::AppendAllText('__OUT__', 'OK|' + $m + "`n") }
function Bad([string]$m)  { [IO.File]::AppendAllText('__OUT__', 'BAD|' + $m + "`n") }
function Info([string]$m) { [IO.File]::AppendAllText('__OUT__', 'INFO|' + $m + "`n") }
function Invoke-WebRequest {
    param([string]$Uri, [int]$TimeoutSec, [switch]$UseBasicParsing)
    [IO.File]::AppendAllText('__OUT__', 'CALL|' + $TimeoutSec + '|' + $Uri + "`n")
    if ($global:__fail -and $Uri.EndsWith($global:__fail)) { throw '操作已超时。' }
    return [pscustomobject]@{ StatusCode = 200; Content = 'window.__X="ok";' }
}
'@ -replace '__OUT__', $out
        $runner = [scriptblock]::Create($head + "`n" + $blkRaw)

        $forms = @(
            @{ tag = 'normal';  awake = 99999; alive = $true;  hbf = $true;  hbs = $false; fail = '';          wantBad = $false; wantTo = '6' },
            @{ tag = 'woke';    awake = 40;    alive = $true;  hbf = $false; hbs = $true;  fail = '/state.js'; wantBad = $false; wantTo = '15' },
            @{ tag = 'fresh';   awake = 899;   alive = $true;  hbf = $true;  hbs = $false; fail = '/log.js';   wantBad = $false; wantTo = '15' },
            @{ tag = 'noevid';  awake = 40;    alive = $true;  hbf = $false; hbs = $false; fail = '/state.js'; wantBad = $true;  wantTo = '15' },
            @{ tag = 'dead';    awake = 40;    alive = $false; hbf = $true;  hbs = $false; fail = '/state.js'; wantBad = $true;  wantTo = '15' },
            @{ tag = 'expired'; awake = 5000;  alive = $true;  hbf = $true;  hbs = $true;  fail = '/state.js'; wantBad = $true;  wantTo = '6' },
            @{ tag = 'noawake'; awake = -1;    alive = $true;  hbf = $true;  hbs = $true;  fail = '/state.js'; wantBad = $true;  wantTo = '6' }
        )
        foreach ($f in $forms) {
            [IO.File]::WriteAllText($out, '')
            $global:__awake = $f.awake
            $global:__alive = $f.alive
            $global:__hbf = $f.hbf
            $global:__hbs = $f.hbs
            $global:__fail = $f.fail
            & $runner
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($out) } catch { }
            $bad = @([regex]::Matches($txt, '(?m)^BAD\|.*$'))
            $calls = @([regex]::Matches($txt, '(?m)^CALL\|\d+\|'))
            if ($calls.Count -ne 7) { throw ('「' + $f.tag + '」应该逐条试 7 个接口，实际 ' + $calls.Count + ' 次：' + $txt) }
            if ($txt -notmatch ('(?m)^CALL\|' + $f.wantTo + '\|')) { throw ('「' + $f.tag + '」用的超时不是 ' + $f.wantTo + ' 秒：' + $txt) }
            if ($f.wantBad) {
                if ($bad.Count -eq 0) { throw ('「' + $f.tag + '」该判失败却被宽限吞了：' + $txt) }
            } else {
                if ($bad.Count -gt 0) { throw ('「' + $f.tag + '」不该报失败：' + $txt) }
            }
            if ($f.tag -eq 'woke' -and $txt -notmatch '唤醒窗口内超时') { throw ('真超时被放过但没说清原因：' + $txt) }
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '唤醒窗口内单条超时 6→15 秒；真超时只在「刚醒 ≤900 秒 + 进程在 + 心跳有证据」时降为 info；醒够久 / 进程已死 / 无心跳证据 / 拿不到唤醒事件照旧红（静态 9 条 + 沙箱七形态）'
} -Hint '症状：从睡眠唤醒后十几秒内跑 verify.ps1，报「GET /state.js 失败：操作已超时」，而 dsh-agent.log 同一时刻记的是第一次请求 6516~12078ms —— 冷 I/O 未预热，不是代理没监听'

Test-Case RES-039 '健壮' 'ensure-all 守卫段拉起复核改比 mtime 前进（时钟跳一下不再把已拉起的守卫记成 start FAILED）' low {
    # 2026-12-20：守卫段（patch B）拉起 SessionGuard 之后用「$a2 = now - mtime < 10 秒」确认，
    # 这是单次年龄阈值 —— 系统时钟一旦往前跳（>10 秒，比如唤醒后 NTP 步进 / 校时），
    # 新守卫明明刚写了心跳也会算出 >10 秒，日志写成「SessionGuard start FAILED … no fresh heartbeat in 8s」，
    # 于是 ensure-all 每 2 分钟再拉一次（守卫有单实例互斥体不会多开，但日志每轮一条、真失败反而被噪音埋住）。
    # 判据改成比文件 mtime 前进（先存 $gMtime0 = LastWriteTimeUtc，复核只看它有没有变大），与 RES-020 同一口径。
    $root = Get-DshRoot
    $ensRaw = Read-Raw (Join-Path $root 'drawer\ensure-all.ps1')
    $gS = $ensRaw.IndexOf('# >>> SessionGuard patch B >>>')
    $gE = $ensRaw.IndexOf('# <<< SessionGuard patch B <<<')
    if ($gS -lt 0 -or $gE -le $gS) { throw 'ensure-all 里找不到游戏守卫自愈段（patch B）' }
    $gSegRaw = $ensRaw.Substring($gS, $gE - $gS)
    $gSeg = (($gSegRaw -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"

    # ---- 静态：形状对不对 ----
    if ($gSeg.IndexOf('LastWriteTimeUtc -gt $gMtime0') -lt 0) { throw '守卫段拉起复核不是比 mtime 前进（$a2 单次年龄阈值会受时钟跳动影响）' }
    if ($gSeg -match '\$a2\s*-lt\s*10') { throw '守卫段还留着 $a2 -lt 10 的单次年龄阈值（改漏了）' }
    $iCap = $gSeg.IndexOf('$gMtime0 = (Get-Item -LiteralPath $guardBeatF).LastWriteTimeUtc')
    $iStart = $gSeg.IndexOf('[void][System.Diagnostics.Process]::Start($psi)')
    if ($iCap -lt 0 -or $iStart -lt 0 -or $iCap -gt $iStart) { throw '$gMtime0 没在拉起守卫之前记下来（起点比完没意义）' }
    if ($gSeg.IndexOf('LastWriteTimeUtc -gt $gMtime0') -gt $gSeg.IndexOf('$up = $true')) { throw '比 mtime 写在置 $up 之后（等于没判）' }
    if ($gSeg -notmatch 'start FAILED') { throw '守卫拉起的真失败路径（start FAILED）被删了' }

    # ---- 活体：整段取到沙箱里跑，Start 换成桩（只验拉起后的复核判据） ----
    $tmp = Join-Path $env:TEMP ('dsh_guardconf_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $guardDir = Join-Path $tmp 'SessionGuard'
    [void](New-Item -ItemType Directory -Path $guardDir -Force)
    $guardExe = Join-Path $guardDir 'SessionGuard.exe'
    [IO.File]::WriteAllText($guardExe, '')
    $hbF = Join-Path $guardDir 'guard-heartbeat.txt'
    $out = Join-Path $tmp 'calls.txt'
    try {
        $head = @'
$ErrorActionPreference = 'SilentlyContinue'
$appDir = '__SAND__'
$global:__hbFile = '__HB__'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', $m + "`n") }
function Get-Process { param([string[]]$Name, [int[]]$Id, $ErrorAction) return @() }
function Test-PredatesWake { return $false }
function Get-ResumeAgeSec { return 30 }
$global:__onStartHook = {
    if ($global:__hbMode -eq 'fresh') {
        [IO.File]::WriteAllText($global:__hbFile, 'beat')
    } elseif ($global:__hbMode -eq 'jump') {
        [IO.File]::WriteAllText($global:__hbFile, 'beat')
        (Get-Item -LiteralPath $global:__hbFile).LastWriteTime = (Get-Date).AddSeconds(-60)
    }
}
'@ -replace '__SAND__', $tmp -replace '__OUT__', $out -replace '__HB__', $hbF

        $gSegSbx = $gSegRaw.Replace('Join-Path $env:LOCALAPPDATA ''SessionGuard\SessionGuard.exe''', ('''' + $guardExe + ''''))
        if ($gSegSbx -notmatch [regex]::Escape($guardExe)) { throw '守卫段没换到沙箱路径（这段改写过，用例得跟着调）' }
        $gSegSbx = $gSegSbx.Replace('[void][System.Diagnostics.Process]::Start($psi)', '& $global:__onStartHook')
        if ($gSegSbx -notmatch '__onStartHook') { throw '守卫段的 Start 没被桩替换（拉起代码改动过，用例得跟着调）' }
        $gSegSbx = $gSegSbx.Replace('-lt 8000', '-lt 1500').Replace('Start-Sleep -Milliseconds 300', 'Start-Sleep -Milliseconds 100')
        $runner = [scriptblock]::Create($head + "`n" + $gSegSbx)

        $forms = @(
            @{ tag = 'fresh';   mode = 'fresh'; wantOk = $true  },
            @{ tag = 'jump';    mode = 'jump';  wantOk = $true  },
            @{ tag = 'noWrite'; mode = 'none';  wantOk = $false }
        )
        foreach ($f in $forms) {
            [IO.File]::WriteAllText($out, '')
            [IO.File]::WriteAllText($hbF, 'old')
            (Get-Item -LiteralPath $hbF).LastWriteTime = (Get-Date).AddSeconds(-3000)
            $global:__hbMode = $f.mode
            & $runner
            $txt = ''
            try { $txt = [IO.File]::ReadAllText($out) } catch { }
            if ($f.wantOk) {
                if ($txt -notmatch 'SessionGuard restarted \(.*\), heartbeat ok') { throw ('「' + $f.tag + '」新守卫写了心跳（mtime 前进）却被记成失败：' + $txt) }
                if ($txt -match 'start FAILED') { throw ('「' + $f.tag + '」同时出现 start FAILED：' + $txt) }
            } else {
                if ($txt -notmatch 'SessionGuard start FAILED') { throw ('「' + $f.tag + '」心跳文件没人写过却没判失败：' + $txt) }
                if ($txt -match 'heartbeat ok') { throw ('「' + $f.tag + '」没写心跳却报 heartbeat ok：' + $txt) }
            }
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '新守卫写了心跳（mtime 前进）→ 报心跳 ok，即使墙钟跳了 60 秒（年龄 >10s）也一样；心跳没人写 → 照旧判 start FAILED（静态 + 沙箱三形态）'
} -Hint '症状：ensure-all.log 里 SessionGuard 每隔 2 分钟一条 start FAILED … no fresh heartbeat in 8s，而守卫进程其实一直在跑（单实例互斥体挡掉了重复拉起）'
