#requires -Version 5.1
<#
  60-data.ps1 —— 数据完整性
  抽屉不查数据库，它查这几份纯文本：布局、图标索引、隐藏名单、真实桌面坐标、快捷启动。
  格式一歪，AHK 的解析会静默跳过整行（不报错），表现就是"图标少了几个"或"分组没了"。
  这一组逐份验格式 + 验引用是否还能落地。
#>

function Data-Lines([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $t = Read-Raw $path
    # 调用点一律 @(Data-Lines <file>) 包一层：只有一行时 PowerShell 会把单元素数组拆成字符串，
    # 后面 $lines[0].Trim() 就会变成对 [char] 调用 Trim 而报错（DAT-001 假失败）。
    return @($t -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
}

Test-Case DAT-001 '数据' 'layout.dat 格式合法' medium {
    $p = Join-Path (Get-DshInstall) 'layout.dat'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = 'layout.dat 不存在（还没拖过图标）' } }
    $lines = @(Data-Lines $p)
    if ($lines.Count -eq 0) { throw 'layout.dat 是空的（抽屉会重扫桌面，用户自定义布局丢失）' }
    if ($lines[0].Trim() -ne 'V2') { throw ('首行应为 V2，实际「' + $lines[0] + '」—— 版本头不对会整份不认') }

    $bad = @()
    $pCnt = 0; $fCnt = 0
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $cols = $lines[$i] -split "`t"
        switch ($cols[0]) {
            'P' { $pCnt++; if ($cols.Count -lt 4) { $bad += ('第 ' + ($i + 1) + ' 行 P 项字段不足：' + $lines[$i]) } }
            'F' {
                $fCnt++
                if ($cols.Count -lt 6) { $bad += ('第 ' + ($i + 1) + ' 行 F 项字段不足（需 6 列）：' + $lines[$i]) }
                elseif ($cols[5] -eq '') { $bad += ('第 ' + ($i + 1) + ' 行 F 项没有成员') }
            }
            default { $bad += ('第 ' + ($i + 1) + ' 行前缀不认识：' + $cols[0]) }
        }
    }
    if ($bad.Count -gt 0) { throw (($bad | Select-Object -First 3) -join '；') }
    ('V2 头正确，' + $pCnt + ' 个图标 + ' + $fCnt + ' 个分组')
} -Hint '格式见项目地图 §5：P\t路径\tx\ty、F\tid\t名称\tx\ty\t成员1|成员2；坏行会被静默跳过'

Test-Case DAT-002 '数据' 'items.tsv 路径可落地' medium {
    $p = Join-Path (Get-DshInstall) 'items.tsv'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = 'items.tsv 不存在（图标缓存没建过）' } }
    $lines = @(Data-Lines $p)
    if ($lines.Count -eq 0) { throw 'items.tsv 是空的（抽屉里会一个图标都没有）' }
    $badCol = 0; $checked = 0; $missing = @()
    foreach ($l in $lines) {
        $cols = $l -split "`t"
        if ($cols.Count -lt 4) { $badCol++; continue }
        $checked++
        if ($cols[1] -and -not (Test-Path -LiteralPath $cols[1])) { $missing += $cols[0] }
    }
    if ($badCol -gt 0) { throw ($badCol.ToString() + ' 行列数不足 4（名称\t路径\t图标\t类型）') }
    $rate = if ($checked -gt 0) { [int](100 - ($missing.Count * 100 / $checked)) } else { 100 }
    if ($rate -lt 80) {
        throw ('有效路径仅 ' + $rate + '%（' + $missing.Count + '/' + $checked + ' 个已失效，例：' + (($missing | Select-Object -First 3) -join '、') + '）')
    }
    if ($missing.Count -gt 0) {
        return @{ Status = 'warn'; Detail = ($missing.Count.ToString() + ' 个路径已失效（' + $rate + '% 有效），抽屉里会留死图标') }
    }
    ($checked.ToString() + ' 个图标路径全部有效')
} -Hint '删了桌面文件后要 --rescan 重扫；死图标点下去没反应，最容易被当成"程序坏了"'

Test-Case DAT-003 '数据' 'hidden.dat 没有孤儿条目' low {
    $p = Join-Path (Get-DshInstall) 'hidden.dat'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = 'hidden.dat 不存在（没有隐藏过图标）' } }
    $lines = @(Data-Lines $p)
    if ($lines.Count -eq 0) { return '隐藏名单为空' }
    $orphan = @($lines | Where-Object { -not (Test-Path -LiteralPath $_) })
    if ($orphan.Count -gt 0) {
        return @{ Status = 'warn'; Detail = ($orphan.Count.ToString() + '/' + $lines.Count + ' 条已失效，例：' + (($orphan | Select-Object -First 2) -join '、')) }
    }
    ($lines.Count.ToString() + ' 条隐藏记录全部仍指向存在的文件')
} -Hint '孤儿条目无害但会让"恢复"操作找不回东西；--restore 可清空名单'

Test-Case DAT-004 '数据' 'dock.txt 不超上限且路径有效' medium {
    $p = Join-Path (Get-DshInstall) 'dock.txt'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = 'dock.txt 不存在（没加过快捷启动）' } }
    $lines = @(Data-Lines $p)
    if ($lines.Count -gt 6) { throw ($lines.Count.ToString() + ' 行，超过面板上限 6 行（第 7 项起画不出来）') }
    $bad = @(); $dead = @()
    foreach ($l in $lines) {
        $cols = $l -split '\|'
        if ($cols.Count -lt 2) { $bad += $l; continue }
        if ($cols[0] -and -not (Test-Path -LiteralPath $cols[0])) { $dead += $cols[1] }
    }
    if ($bad.Count -gt 0) { throw ('格式应为 路径|显示名|图标：' + ($bad -join '、')) }
    if ($dead.Count -gt 0) { return @{ Status = 'warn'; Detail = ('失效项：' + ($dead -join '、') + '（面板上点了没反应）') } }
    ($lines.Count.ToString() + ' 项，格式与路径都正常')
} -Hint 'dock.txt 由 dock-add-host.ps1 写；上限在写入端拦，别指望前端裁剪'

Test-Case DAT-005 '数据' '生成物 JS 语法合法' medium {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return @{ Status = 'skip'; Detail = '没找到 node' } }
    $wall = Get-DshWall
    if (-not $wall -or -not (Test-Path -LiteralPath $wall)) { return @{ Status = 'skip'; Detail = '没解析到壁纸目录' } }
    $bad = @()
    $n = 0
    $snap = Join-Path $env:TEMP ('dsh_dat005_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.js')
    try {
        foreach ($f in @('hw-data.js', 'wx-data.js', 'todo-data.js')) {
            $p = Join-Path $wall $f
            # 先快照再验：hwmon 每 2s 用「写 tmp + Move-Item -Force」覆盖 hw-data.js，而 Windows 上
            # 覆盖式移动是「先删目标再改名」—— 存在一个目标文件不存在的窗口（整机忙时会被拉长到几十毫秒）。
            # 原来这里先用单次 Test-Path 判「缺失」、再进快照重试循环，等于把那个窗口判成了「文件不在」：
            # 2026-12-09 07:54 与 07:56 两轮全量就这么各红了一次（单跑 3 次全绿，文件其实一直在）。
            # 现在「在不在」也走同一个重试窗口：5 × 120ms 内出现过就算在，5 次都没见到才是真缺失。
            $copied = $false
            $seen = $false
            for ($k = 0; $k -lt 5 -and -not $copied; $k++) {
                if (Test-Path -LiteralPath $p) { $seen = $true }
                else { Start-Sleep -Milliseconds 120; continue }
                try { [System.IO.File]::Copy($p, $snap, $true); $copied = $true }
                catch { Start-Sleep -Milliseconds 120 }
            }
            if (-not $copied) {
                if (-not $seen) { $bad += ($f + ' 缺失（5 × 120ms 都没见到，不是替换窗口）') }
                else { $bad += ($f + ' → 连续 5 次读不到（采样进程正在写？）') }
                continue
            }
            $n++
            $o = & $node.Source --check $snap 2>&1
            if ($LASTEXITCODE -ne 0) {
                # node 的报错开头是内部栈（node:internal/process/promises），真错误在末尾
                $hit = @($o) | Where-Object { $_ -match 'Error|error' } | Select-Object -First 1
                if (-not $hit) { $hit = @($o) | Select-Object -Last 1 }
                $bad += ($f + ' → ' + ([string]$hit).Trim())
            }
        }
    } finally {
        try { [System.IO.File]::Delete($snap) } catch { }
    }
    if ($bad.Count -gt 0) { throw ('生成物语法错（壁纸整页脚本会挂）：' + ($bad -join '；')) }
    ($n.ToString() + ' 份生成物语法正常（hw/wx/todo-data.js）')
} -Hint '生成物是 window.__XXX = {...}; 采集中断可能写出半个对象 —— 写之前先在内存里拼完'

Test-Case DAT-006 '数据' 'desktop_positions.tsv 格式合法' low {
    $p = Join-Path (Get-DshInstall) 'desktop_positions.tsv'
    if (-not (Test-Path -LiteralPath $p)) { return @{ Status = 'skip'; Detail = 'desktop_positions.tsv 不存在（没同步过真实桌面）' } }
    $lines = @(Data-Lines $p)
    if ($lines.Count -eq 0) { throw '文件为空' }
    $bad = 0
    foreach ($l in $lines) {
        $cols = $l -split "`t"
        if ($cols.Count -lt 3) { $bad++; continue }
        $x = 0; $y = 0
        if (-not [int]::TryParse($cols[1], [ref]$x) -or -not [int]::TryParse($cols[2], [ref]$y)) { $bad++ }
    }
    if ($bad -gt 0) { throw ($bad.ToString() + ' 行格式错（应为 路径\tx\ty）') }
    ($lines.Count.ToString() + ' 行坐标格式正常')
} -Hint '这份由 DesktopPositions.ps1 跨进程读 LVM_GETITEMPOSITION 生成；失败会返回 error: 且退出码 1'

Test-Case DAT-007 '数据' '图标缓存没有大面积缺失' low {
    $inst = Get-DshInstall
    $itemsP = Join-Path $inst 'items.tsv'
    $iconDir = Join-Path $inst 'icons'
    if (-not (Test-Path -LiteralPath $itemsP) -or -not (Test-Path -LiteralPath $iconDir)) {
        return @{ Status = 'skip'; Detail = '图标缓存还没建（items.tsv 或 icons\ 不存在）' }
    }
    $lines = @(Data-Lines $itemsP)
    $ref = @()
    foreach ($l in $lines) {
        $c = $l -split "`t"
        if ($c.Count -ge 3 -and $c[2]) { $ref += (Split-Path -Leaf $c[2]) }
    }
    if ($ref.Count -eq 0) { return @{ Status = 'skip'; Detail = 'items.tsv 没引用图标文件' } }
    $miss = @($ref | Where-Object { -not (Test-Path -LiteralPath (Join-Path $iconDir $_)) })
    if ($miss.Count -gt 0) {
        $pct = [int](100 - ($miss.Count * 100 / $ref.Count))
        if ($pct -lt 90) { throw ($miss.Count.ToString() + '/' + $ref.Count + ' 个图标文件缺失（仅 ' + $pct + '% 可用），抽屉会显示空白格') }
        return @{ Status = 'warn'; Detail = ($miss.Count.ToString() + ' 个图标缺失，例：' + (($miss | Select-Object -First 3) -join '、')) }
    }
    ($ref.Count.ToString() + ' 个图标引用全部命中缓存文件')
} -Hint 'Build-IconCache.ps1 全量模式会清空 icons\；-AddPath 是追加模式，只补不删'

Test-Case DAT-008 '数据' '待办生成物整份替换（先删再写会把它写坏）' medium {
    # todo-data.js 有两个写者：代理的 Save-TodoItems（tmp + Move-Item，原子）和抽屉的 SyncTodoFile。
    # 后者原来是「FileDelete(TODO_JS) → FileAppend(js)」，两个洞：
    #   ① 删成功、追加失败（被杀 / 磁盘满 / 杀软锁）→ 壁纸每 10 秒热加载正好读到「文件不存在」，
    #      待办面板空一片；本地缓存比文件新时 todo.js 还会把本地那份当权威盖回来；
    #   ② 删失败被 catch 吞掉 → 直接追加在旧内容后面 → 文件里出现两份 __TODO_TS / __TODO，
    #      之后每次同步再叠一份，只增不减，而 node --check 照样通过（静默劣化）。
    # 判据：整份替换（tmp + FileMove 覆盖），且不许在对目标文件的写入路径上出现 FileDelete。
    $root = Get-DshRoot
    $ahk = Read-Raw (Join-Path $root 'drawer\DesktopPage.ahk')
    $i = $ahk.IndexOf('SyncTodoFile() {')
    if ($i -lt 0) { throw '找不到 SyncTodoFile' }
    $j = $ahk.IndexOf("`n}", $i)
    if ($j -lt 0) { $j = $ahk.Length }
    $fn = $ahk.Substring($i, $j - $i)

    $bad = @()
    if ($fn -match 'FileDelete\(TODO_JS\)') { $bad += 'SyncTodoFile 还在先删目标文件（删成功后有「文件不存在」的空窗，删失败则会追加成两份）' }
    if ($fn -notmatch 'WriteFileAtomic\(TODO_JS') { $bad += 'SyncTodoFile 没走原子写（WriteFileAtomic）' }
    if ($fn -notmatch 'UTF-8-RAW') { $bad += 'SyncTodoFile 的编码和代理侧不一致（应为 UTF-8-RAW，别给生成物加 BOM）' }
    # 共用的原子写助手本身也要成立，否则上面那条只是换了个名字
    $hi = $ahk.IndexOf('WriteFileAtomic(path, text')
    if ($hi -lt 0) { $bad += '找不到 WriteFileAtomic 助手' }
    else {
        $hj = $ahk.IndexOf("`n}", $hi)
        if ($hj -lt 0) { $hj = $ahk.Length }
        $helper = $ahk.Substring($hi, $hj - $hi)
        if ($helper -notmatch 'path\s+"\.tmp"') { $bad += 'WriteFileAtomic 不写临时文件' }
        if ($helper -notmatch 'FileMove\(tmp,\s*path,\s*1\)') { $bad += 'WriteFileAtomic 没用 FileMove(…, 1) 覆盖' }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }

    # 活体：看一眼真实生成物 —— 整份替换成立时，文件里只能有一份定义。
    # 两份 = 曾经在「删不掉」的时刻追加过，且会随每次同步继续膨胀。
    $wall = Get-DshWall
    $tj = Join-Path $wall 'todo-data.js'
    if (-not (Test-Path -LiteralPath $tj)) { return '静态判据通过；todo-data.js 还没生成（活体部分跳过）' }
    $txt = Read-Raw $tj
    $tsCnt = ([regex]::Matches($txt, 'window\.__TODO_TS')).Count
    $arCnt = ([regex]::Matches($txt, 'window\.__TODO\s*=')).Count
    if ($tsCnt -ne 1 -or $arCnt -ne 1) {
        throw ('todo-data.js 里有 ' + $tsCnt + ' 份 __TODO_TS / ' + $arCnt + ' 份 __TODO —— 整份替换失效，每次同步都在往后追加')
    }
    ('整份替换（tmp+FileMove，UTF-8-RAW）；生成物 1 份定义，' + (Get-Item -LiteralPath $tj).Length + ' 字节')
} -Hint '生成物一律「先写 .tmp 再 FileMove 覆盖」；不要先 Delete 再 Append —— 空窗期读者看到的是「文件不存在」'

Test-Case DAT-009 '数据' '图标重建失败时不毁旧图标' high {
    # 00:25 事故的机制：全量模式先删 icons\ 再 Add-Type；抽屉是 Low IL，Add-Type（csc 写 %TEMP%）
    # 抛「拒绝访问」→ 目录已空、脚本中断 → 所有格子建不出控件，热键/滚轮/按钮全废。
    # 这里在临时副本上把 Add-Type 换成必抛异常，验证「失败 → 非 0 退出 + 旧图标原样保留」。
    $src = Join-Path (Get-DshRoot) 'drawer\Build-IconCache.ps1'
    $tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('dsh-iconcache-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    try { [void](New-Item -ItemType Directory -Path $tmpRoot -Force) } catch { }
    $srcText = Read-Raw $src
    $srcText = $srcText.Replace('Add-Type -AssemblyName System.Drawing', "throw 'simulated add-type failure'")
    [System.IO.File]::WriteAllText((Join-Path $tmpRoot 'Build-IconCache.ps1'), $srcText, (New-Object System.Text.UTF8Encoding($true)))
    $icons = Join-Path $tmpRoot 'icons'
    [void](New-Item -ItemType Directory -Path $icons -Force)
    $sentinel = Join-Path $icons 'keep-me.png'
    [System.IO.File]::WriteAllBytes($sentinel, [byte[]](0x89, 0x50, 0x4E, 0x47))
    [System.IO.File]::WriteAllText((Join-Path $tmpRoot 'items.tsv'), "keep`tC:\keep.png`ticons\keep-me.png`tfile`r`n", (New-Object System.Text.UTF8Encoding($false)))

    # 注意：不能用 & powershell 2>&1 —— 测试库里 $ErrorActionPreference='Stop'，
    # 子进程写到 stderr 的每一行都会变成终止性错误，脚本会直接在这里炸掉。
    # 也不能用 Start-Process -RedirectStandard*：本机 PS 5.1 的重定向分支会抛
    # 「已添加项。字典中的关键字:“path”所添加的关键字:“Path”」（与脚本无关，
    # 单独一行 Start-Process -FilePath cmd -RedirectStandardOutput 就能复现），
    # 于是这条用例会以「测试手法坏了」的形状报红，看起来像产品缺陷。
    # 改用 ProcessStartInfo + 异步读流：不写中间文件，也不依赖 Start-Process 的重定向。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        ('"' + (Join-Path $tmpRoot 'Build-IconCache.ps1') + '"')) -join ' ')
    $psi.WorkingDirectory = $tmpRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $child = [System.Diagnostics.Process]::Start($psi)
    $outTask = $child.StandardOutput.ReadToEndAsync()
    $errTask = $child.StandardError.ReadToEndAsync()
    if (-not $child.WaitForExit(120000)) {
        try { $child.Kill() } catch { }
        throw '子进程 120 秒未退出（Build-IconCache 卡住了）'
    }
    $rc = $child.ExitCode
    $errText = ''
    try { $errText = $errTask.Result } catch { }
    try { [void]$outTask.Result } catch { }
    $kept = Test-Path -LiteralPath $sentinel
    $stageLeft = @(Get-ChildItem -LiteralPath $tmpRoot -Directory -Filter 'icons.new-*' -ErrorAction SilentlyContinue).Count
    try { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }

    if ($rc -eq 0) { throw 'Add-Type 失败时脚本仍然返回 0（调用方会以为重建成功）' }
    if (-not $kept) { throw 'Add-Type 失败后旧图标被删掉了 —— 这正是 00:25 图标全空的成因' }
    if ($stageLeft -gt 0) { throw ('失败后留下 ' + $stageLeft + ' 个 icons.new-* 暂存目录（应清理）') }
    if ($errText -notmatch 'add-type failed') { throw ('stderr 里没有明确的 add-type failed 提示：' + $errText.Trim()) }
    ('add-type 失败 → exit=' + $rc + '，旧图标保留，暂存目录已清理')
} -Hint '重扫在 Low IL 抽屉里必失败；脚本必须失败得干净，绝不能先删后建'
