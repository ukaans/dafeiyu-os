#requires -Version 5.1
<#
  10-static.ps1 —— 静态完整性
  这一组不碰运行中的系统，只回答一个问题：
  「源码本身是不是完好、可移植、符合这套系统的编码契约？」
  它们挂了，后面所有运行时测试的结论都不可信。
#>

function Static-EncKind([string]$path) {
    $b = Read-FirstBytes $path 3
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return 'utf8bom' }
    if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return 'utf16le' }
    return 'plain'
}

function Static-Sha([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}

# 去掉 UTF-8 BOM 后的哈希：用来区分"内容真不同"和"只差一个 BOM"
function Static-ShaNoBom([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $b = [System.IO.File]::ReadAllBytes($path)
    $start = 0
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $start = 3 }
    $ms = New-Object System.IO.MemoryStream
    $ms.Write($b, $start, $b.Length - $start)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash($ms.ToArray())
    $ms.Dispose(); $sha.Dispose()
    return ([System.BitConverter]::ToString($hash) -replace '-', '')
}

# 会被 install.ps1 拷进 %LOCALAPPDATA%\DesktopPage 的文件：**从 drawer\ 目录推导**，不写死清单。
# 2026-11-13 事故：清单是硬编码的，wheel-bridge.ps1 从 11-05 诞生起就没被列进去 ——
# 于是它丢了 BOM、桥 35 小时起不来，而 STA-005 一直绿。目录推导后，新加的 .ps1 自动纳入核对。
# 排除：*.bak-*（历史备份）、components.md（文档）、*.log/*.pid/*.err/*.dat/*.txt（运行时产物）。
function Static-DeployedFiles {
    $dir = Join-Path (Get-DshRoot) 'drawer'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -File | Where-Object {
            $_.Name -notmatch '\.bak-\d+$' -and
            $_.Name -notmatch '\.(log|pid|err|dat|txt)$' -and
            $_.Name -ne 'components.md'
        } | Sort-Object Name | ForEach-Object { $_.Name })
}

Test-Case STA-001 '静态' '核心文件齐全' high {
    $root = Get-DshRoot
    $need = @(
        'drawer\DesktopPage.ahk', 'drawer\dsh-agent.ps1', 'drawer\agent-watch.ps1',
        'drawer\agent-config.ps1', 'drawer\ensure-all.ps1', 'drawer\ensure-all.vbs', 'drawer\start-all.vbs',
        'drawer\hwmon.ps1', 'drawer\wxmon.ps1', 'drawer\DesktopIcons.ps1',
        'drawer\DesktopPositions.ps1', 'drawer\Build-IconCache.ps1', 'drawer\dock-add-host.ps1',
        'drawer\AutoHotkey64.exe',
        'wallpaper\index.html', 'wallpaper\dsh.js', 'wallpaper\media.js', 'wallpaper\todo.js',
        'wallpaper\hw.js', 'wallpaper\wx.js', 'wallpaper\audit.js', 'wallpaper\audio-host.js',
        'install.ps1', 'uninstall.ps1', 'verify.ps1'
    )
    $miss = @($need | Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_)) })
    if ($miss.Count -gt 0) { throw ('缺失 ' + $miss.Count + ' 个：' + ($miss -join '、')) }
    ('全部 ' + $need.Count + ' 个核心文件在位')
} -Hint '从备份或 Git 恢复缺失文件；不建议用安装目录副本反推源码'

Test-Case STA-002 '静态' '编码契约' high {
    $root = Get-DshRoot
    $bad = @()

    # .ps1 必须 UTF-8 with BOM：PS 5.1 在 ACP=936 下读无 BOM 的 UTF-8 会按 GBK 解，中文注释会
    # 变成乱码，遇到「；」「，」这类全角字符还可能直接解析失败（历史事故：脚本语法错但看不出）。
    $ps1 = @()
    $ps1 += @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File)
    $ps1 += @(Get-ChildItem -LiteralPath (Join-Path $root 'drawer') -Filter '*.ps1' -File)
    $ps1 += @(Get-ChildItem -LiteralPath (Join-Path $root 'tests') -Filter '*.ps1' -File -Recurse)
    foreach ($f in $ps1) {
        if ((Static-EncKind $f.FullName) -ne 'utf8bom') { $bad += ($f.Name + '(PS 缺 BOM)') }
    }

    # .vbs 必须是 UTF-16LE：cscript/wscript 按 ANSI 读无 BOM 的 UTF-8，中文路径会乱码
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root 'drawer') -Filter '*.vbs' -File)) {
        if ((Static-EncKind $f.FullName) -ne 'utf16le') { $bad += ($f.Name + '(VBS 非 UTF-16LE)') }
    }

    # .ahk 必须 UTF-8 无 BOM：AHK v2 遇到 BOM 会把首行吃掉，常见表现是第一行 global 声明失效
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root 'drawer') -Filter '*.ahk' -File)) {
        if ((Static-EncKind $f.FullName) -ne 'plain') { $bad += ($f.Name + '(AHK 带了 BOM)') }
    }

    if ($bad.Count -gt 0) { throw (($bad -join '、') + ' —— 共 ' + $ps1.Count + ' 个 ps1 受检') }
    ('ps1×' + $ps1.Count + ' 带 BOM、vbs UTF-16LE、ahk 无 BOM，全部符合')
} -Hint '.ps1 用 UTF-8 with BOM 另存；.vbs 用 UTF-16LE；.ahk 用 UTF-8 无 BOM'

Test-Case STA-003 '静态' '壁纸 JS 语法' high {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return @{ Status = 'skip'; Detail = '没找到 node，跳过 JS 语法检查' } }
    $dir = Join-Path (Get-DshRoot) 'wallpaper'
    $bad = @()
    $cnt = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.js' -File)) {
        $cnt++
        $o = & $node.Source --check $f.FullName 2>&1
        if ($LASTEXITCODE -ne 0) {
            $msg = (@($o) | Select-Object -First 2) -join ' '
            $bad += ($f.Name + ' → ' + $msg)
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    ('node --check 通过 ' + $cnt + ' 个 JS')
} -Hint '语法错会让整个面板白屏；改完先 node --check 再重启 Lively'

Test-Case STA-004 '静态' 'PowerShell 语法' high {
    $root = Get-DshRoot
    $files = @()
    $files += @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File)
    $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'drawer') -Filter '*.ps1' -File)
    $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'tests') -Filter '*.ps1' -File -Recurse)
    $bad = @()
    foreach ($f in $files) {
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) {
            $bad += ($f.Name + ' (' + $errs.Count + ' 处：' + $errs[0].Message + ')')
        }
    }
    if ($bad.Count -gt 0) { throw ($bad -join '；') }
    ('Parser::ParseFile 通过 ' + $files.Count + ' 个脚本')
} -Hint '改完 .ps1 必须过 Parser::ParseFile，$errs.Count 为 0 才算写完'

Test-Case STA-005 '静态' '源工程与运行时副本一致' high {
    $root = Get-DshRoot
    $inst = Get-DshInstall
    if (-not (Test-Path -LiteralPath $inst)) { return @{ Status = 'skip'; Detail = '运行时目录不存在（还没安装）' } }
    $diff = @()
    $newer = 0; $stale = 0
    foreach ($n in (Static-DeployedFiles)) {
        $s = Join-Path (Join-Path $root 'drawer') $n
        $d = Join-Path $inst $n
        if (-not (Test-Path -LiteralPath $s)) { continue }
        if (-not (Test-Path -LiteralPath $d)) { $diff += ($n + '(运行时缺失)'); continue }
        $hs = Static-Sha $s; $hd = Static-Sha $d
        if ($hs -ne $hd) {
            $fs = Get-Item -LiteralPath $s
            $fd = Get-Item -LiteralPath $d
            $ls = $fs.Length
            $ld = $fd.Length
            $t = $fs.LastWriteTime.ToString('MM-dd HH:mm')
            # 方向比"不一致"本身更要紧（2026-11-17 的教训）：运行时那份可能比仓库**新**，
            # 因为功能是先在本机运行目录里改出来的（游戏守卫补丁就是这么来的）。
            # 老 hint 一律说"把改动拷到运行时"，照着做会把运行中的补丁整段删掉，而且不报错。
            $dirTag = ''
            if ($fd.LastWriteTime -gt $fs.LastWriteTime.AddSeconds(2)) {
                $dirTag = '，运行时较新 ' + $fd.LastWriteTime.ToString('MM-dd HH:mm')
                $newer += 1
            } elseif ($fs.LastWriteTime -gt $fd.LastWriteTime.AddSeconds(2)) {
                $dirTag = '，源码较新 ' + $t
                $stale += 1
            }
            # 只差 BOM 的情况单独标出来：扣掉 BOM 后字节一致 → 部署漏了但逻辑没变，
            # 排障优先级低于"代码真不一样"
            if ((Static-ShaNoBom $s) -eq (Static-ShaNoBom $d)) {
                $diff += ("$n(仅 BOM 差异：源码 ${ls}B/$t vs 运行时 ${ld}B$dirTag)")
            } else {
                $diff += ("$n(内容不同：源码 ${ls}B/$t vs 运行时 ${ld}B$dirTag)")
            }
        }
    }
    if ($diff.Count -gt 0) {
        $tail = ' —— 现在跑的不是仓库里这份代码'
        if ($newer -gt 0) {
            $tail += '；' + $newer + ' 个是「运行时较新」：先 diff 再决定方向，直接把源码盖过去会删掉运行目录里先改的功能'
        }
        if ($stale -gt 0) {
            $tail += '；' + $stale + ' 个是「源码较新」：拷到 %LOCALAPPDATA%\DesktopPage 后重启'
        }
        throw ('未同步 ' + $diff.Count + ' 个：' + ($diff -join '、') + $tail)
    }
    '运行时副本与源码逐字节一致'
} -Hint '先 diff 判方向：运行时较新 → 以运行时为准入库（照「拷到运行时」做会删掉正在跑的补丁）；源码较新 → 拷到 %LOCALAPPDATA%\DesktopPage 后重启；只改源工程等于没改'

Test-Case STA-006 '静态' '上游不可改文件基线' medium {
    $root = Get-DshRoot
    # 这五个文件是上游产物，改了难恢复：app.js 是压缩代码、两个 css 是上游样式、
    # 两个 exe 是运行时/截图工具。基线首次运行自动生成，之后只比对。
    $locked = @(
        'wallpaper\app.js', 'wallpaper\style.css', 'wallpaper\layout.css',
        'drawer\AutoHotkey64.exe', 'drawer\npix.exe'
    )
    $basePath = Join-Path (Join-Path (Get-DshTestsDir) 'baseline') 'locked-hashes.json'

    $now = [ordered]@{}
    foreach ($rel in $locked) {
        $p = Join-Path $root $rel
        if (Test-Path -LiteralPath $p) { $now[$rel] = Static-Sha $p }
    }

    if (-not (Test-Path -LiteralPath $basePath)) {
        $dir = Split-Path -Parent $basePath
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        ($now | ConvertTo-Json) | Set-Content -LiteralPath $basePath -Encoding UTF8
        return @{ Status = 'skip'; Detail = ('已建立基线 ' + $now.Count + ' 项：' + $basePath) }
    }

    $base = Read-Raw $basePath | ConvertFrom-Json
    $changed = @()
    foreach ($k in $now.Keys) {
        $old = [string]$base.$k
        if ($old -and $old -ne $now[$k]) { $changed += $k }
    }
    if ($changed.Count -gt 0) { throw ('上游文件被改动：' + ($changed -join '、')) }
    ('上游 ' + $now.Count + ' 个文件与基线一致')
} -Hint '要改外观请在 todo.css / index.html 里加规则，别动 app.js 与上游 css'

Test-Case STA-007 '静态' 'app.js 依赖的节点 id 未被删' high {
    $root = Get-DshRoot
    $ids = @('#musicPanel', '#musicStatus', '#consolePanel', '#topResources', '#layoutStatus', '#taskbarStatus')
    $html = Read-Raw (Join-Path $root 'wallpaper\index.html')
    $miss = @()
    foreach ($i in $ids) {
        $bare = $i.TrimStart('#')
        $esc = [regex]::Escape($bare)
        # 单双引号各判一次，避免在单引号字符串里拼引号（PS 的 '' 转义极易写错）
        $hit1 = $html -match ('id\s*=\s*"' + $esc + '"')
        $hit2 = $html -match ("id\s*=\s*'" + $esc + "'")
        if (-not ($hit1 -or $hit2)) { $miss += $i }
    }
    if ($miss.Count -gt 0) { throw ('index.html 里少了 ' + ($miss -join '、') + ' —— app.js 会抛 null 异常，立绘/时钟全挂') }
    'app.js 依赖的 6 个节点 id 都在'
} -Hint '改 index.html 可以动结构，但这 6 个 id 必须保留（app.js 直接 getElementById）'

Test-Case STA-008 '静态' '源码无个人绝对路径' low {
    $root = Get-DshRoot
    $hits = @()
    $files = @()
    $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'drawer') -File | Where-Object { $_.Extension -in @('.ps1', '.ahk', '.vbs') })
    $files += @(Get-ChildItem -LiteralPath (Join-Path $root 'wallpaper') -File | Where-Object { $_.Extension -eq '.js' })
    $files += @(Get-ChildItem -LiteralPath $root -File | Where-Object { $_.Extension -eq '.ps1' })
    foreach ($f in $files) {
        if ($f.Name -eq 'app.js') { continue }
        $t = Read-Raw $f.FullName
        # C:\Users\Public\Desktop 是系统公共桌面，合法
        $probe = $t -replace '(?i)C:\\\\?Users\\\\?Public', 'PUBLIC'
        if ($probe -match '[A-Za-z]:\\\\?Users\\\\?[A-Za-z0-9._-]+') { $hits += $f.Name }
    }
    if ($hits.Count -gt 0) { throw ('出现个人绝对路径：' + ($hits -join '、') + '（换机器会坏）') }
    ('扫描 ' + $files.Count + ' 个文件，未发现个人绝对路径')
} -Hint '用 $env:LOCALAPPDATA / Resolve-WallpaperDir() 代替写死路径'

Test-Case STA-010 '静态' 'Write-Js 只拼一次 dbg 键' high {
    $p = Join-Path (Get-DshRoot) 'drawer\dsh-agent.ps1'
    $t = Read-Raw $p
    $n = ([regex]::Matches($t, [regex]::Escape("Append(',dbg:')"))).Count
    # 2026-11-14 离线事故：18c57d5 把 reload 那行改成 ',dbg:'，而下一行本来就是 ',dbg:'，
    # 输出 dbg:,dbg:false —— 整条赋值语法错误，__DSH_STATE 未定义，控制台永久「离线」。
    if ($n -ne 1) { throw ("Append(',dbg:') 出现 " + $n + ' 次，必须恰好 1 次') }
    # 顺带守住参数顺序：Write-Js 的形参个数与调用处实参个数必须一致
    $sig = [regex]::Match($t, 'function Write-Js\(([^)]*)\)')
    if (-not $sig.Success) { throw '找不到 Write-Js 定义' }
    $argc = @($sig.Groups[1].Value.Split(',')).Count
    $call = [regex]::Match($t, 'Write-Js\s+(\$ctx[^\r\n]*)')
    if (-not $call.Success) { throw '找不到 Write-Js 调用点' }
    $passed = @($call.Groups[1].Value.Trim().Split(' ')).Count
    if ($argc -ne $passed) { throw ('Write-Js 形参 ' + $argc + ' 个，调用传了 ' + $passed + ' 个') }
    ('dbg 键 1 处；Write-Js 形参/实参一致（' + $argc + ' 个）')
} -Hint 'JSONP 响应里任何重复键/空值都会让整条赋值语法错误；改签名必须同步改调用点'

Test-Case STA-011 '静态' '图标缓存先编译后落盘' high {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\Build-IconCache.ps1')
    $addType = $t.IndexOf('Add-Type -ReferencedAssemblies')
    $firstDel = $t.IndexOf('Remove-Item $iconDir')
    $stage = $t.IndexOf('icons.new-')
    # 00:25 事故：脚本先 Remove-Item icons\ 再 Add-Type；Low IL 下 Add-Type 失败 → 图标永久空。
    # 契约：编译必须在任何删除之前；全量模式必须走暂存目录 + 原子换入。
    if ($addType -lt 0) { throw '找不到 Add-Type' }
    if ($firstDel -ge 0 -and $firstDel -lt $addType) { throw 'Add-Type 之前就删了 icons\（失败即永久空目录）' }
    if ($stage -lt 0) { throw '全量模式没有暂存目录（icons.new-<pid>）' }
    if ($t -notmatch 'Move-Item -LiteralPath \$iconDir -Destination \$bak') { throw '没有「旧 icons 改名备份」这一步，换入失败无法回滚' }
    '编译先行 + 暂存换入 + 失败回滚 三步齐全'
} -Hint '重扫在 Low IL 抽屉里必失败；脚本必须幂等失败，绝不能毁掉现有图标'
Test-Case STA-012 '静态' '重命名框必须压在覆盖层上面' high {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\DesktopPage.ahk')
    $m = [regex]::Match($t, '(?s)RenameFolder\(f\)\s*\{(.*?)\r?\n\}')
    if (-not $m.Success) { throw '找不到 RenameFolder 函数体' }
    $b = $m.Groups[1].Value
    # 2026-11-14 用户反馈「建了文件夹之后不能重命名」：重命名框和文件夹弹窗共用 gFolderGui，
    # 覆盖层 gOverlay 是全屏 TOPMOST 点击层，不撤掉/不抬 z 序就会被压住，点了像没反应。
    if ($b -notmatch 'HideOverlay\(\)') { throw 'RenameFolder 没有先撤掉覆盖层（重命名框会被全屏点击层压住）' }
    $iShow = $b.IndexOf('.Show(')
    $iTop = $b.IndexOf('SetWindowPos')
    if ($iShow -lt 0) { throw 'RenameFolder 没有 Show 对话框' }
    if ($iTop -lt 0 -or $iTop -lt $iShow) { throw 'Show 之后没有把重命名框抬到 TOPMOST 顶端' }
    if ($b -notmatch 'HideOverlay\(\)[\s\S]*\.Show\(') { throw '先 HideOverlay 再 Show 的顺序被调换了' }
    '覆盖层先撤、对话框后抬顶'
} -Hint '重命名框点击无效的根因：全屏 TOPMOST 覆盖层在看守点击'

Test-Case STA-013 '静态' '重命名收尾要把覆盖层补回来' medium {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\DesktopPage.ahk')
    if ($t -notmatch 'AfterRenameDialog\(\)') { throw '没有 AfterRenameDialog（确定/取消都要补覆盖层）' }
    # 2026-11-14 第 11 轮：ApplyRename 变成「wrapper + ApplyRenameCore」（先用快照护栏），
    # 所以真正的函数体要在 Core 里找
    foreach ($fn in 'ApplyRenameCore', 'ApplyRename', 'CloseRename') {
        $m = [regex]::Match($t, "(?s)$fn\([^)]*\)\s*\{(.*?)\r?\n\}")
        if (-not $m.Success) { continue }
        if ($m.Groups[1].Value -notmatch 'AfterRenameDialog\(\)') {
            if ($fn -eq 'ApplyRename') { continue }   # wrapper 只负责快照
            throw "$fn 结束时没有调用 AfterRenameDialog"
        }
        $found = $true
    }
    if (-not $found) { throw 'ApplyRename/ApplyRenameCore 都没有调用 AfterRenameDialog' }
    # 文件夹弹窗身份不匹配时，FolderPopupWatch 不能把重命名框当"已关闭"来收尾
    $w = [regex]::Match($t, '(?s)FolderPopupWatch\(\)\s*\{(.*?)\r?\n\}')
    if (-not $w.Success) { throw '找不到 FolderPopupWatch' }
    # 已销毁的 Gui 不能直接摸 .Hwnd（会抛 `Gui has no window` 并让计时器永远收不了尾）
    if ($w.Groups[1].Value -notmatch 'try vis := DllCall\("IsWindowVisible"') { throw 'FolderPopupWatch 读 .Hwnd 没有 try 保护（BindOpen 销毁弹窗后会每 300ms 抛错）' }
    if ($w.Groups[1].Value -notmatch 'ObjPtr\(FOLDER_POPUP\) = ObjPtr\(gFolderGui\)') { throw 'FolderPopupWatch 没有按对象身份区分文件夹弹窗与重命名框' }
    if ($w.Groups[1].Value -notmatch 'if \(!isPopup and vis\)') { throw 'FolderPopupWatch 没有把可见的重命名框排除在外（会误判关闭并重新盖上覆盖层）' }
    '确定/取消都恢复覆盖层，监视计时器不误杀重命名框'
} -Hint '2026-11-14：重命名框借 gFolderGui 名字，监视器身份判断必须容它'
Test-Case STA-014 '静态' '点击层收尾后仍在最顶、无配对的鼠标抬起不收起抽屉' medium {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\DesktopPage.ahk')

    # 1) RestoreOverlayForDrawer 必须和 ShowDrawer 一样：最后再把覆盖层抬回最顶。
    #    点击由覆盖层接收（抽屉只是画出来的），覆盖层被压在抽屉下面就"看得见、点不动"。
    $r = [regex]::Match($t, '(?s)RestoreOverlayForDrawer\(\)\s*\{(.*?)\r?\n\}')
    if (-not $r.Success) { throw '找不到 RestoreOverlayForDrawer' }
    $body = $r.Groups[1].Value
    $iDrawer = $body.IndexOf('gDrawer.Hwnd')
    $iLast = $body.LastIndexOf('EnsureOverlay()')
    if ($iDrawer -lt 0 -or $iLast -lt 0 -or $iLast -lt $iDrawer) { throw 'RestoreOverlayForDrawer 末尾没有把覆盖层抬回最顶（重命名后点不动）' }

    # 2) OnOverUp 必须先确认本次抬起有配对的 DOWN，否则重命名框关掉时飘过来的 UP 会收起抽屉。
    $u = [regex]::Match($t, '(?s)OnOverUp\(wParam, lParam, msg, hwnd\)\s*\{(.*?)\r?\n\}')
    if (-not $u.Success) { throw '找不到 OnOverUp' }
    $up = $u.Groups[1].Value
    $iGuard = $up.IndexOf('!OVER_DOWN')
    $iHide = $up.IndexOf('HideDrawer()')
    if ($iGuard -lt 0) { throw 'OnOverUp 没有 OVER_DOWN 配对检查（改完名字抽屉会自己关）' }
    if ($iHide -ge 0 -and $iHide -lt $iGuard) { throw 'OnOverUp 在配对检查之前就 HideDrawer()' }
    '覆盖层收尾抬回最顶；无配对的抬起被忽略'
} -Hint '2026-11-14：重命名一个之后要退出抽屉再进来才能改下一个的两条根因'

Test-Case STA-016 '静态' '天气城市以 Windows 定位为主、IP 兜底' medium {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')

    # 1) 主路径必须是 Windows 系统定位（比 IP 准：本机实测 2s 出坐标、精度 76m，IP 却解析成香港）
    if ($t -notmatch 'GeoCoordinateWatcher') { throw 'wxmon 没接 Windows 定位服务（GeoCoordinateWatcher）' }
    if ($t -notmatch 'function Get-WinLoc') { throw '找不到 Get-WinLoc' }
    if ($t -notmatch '\$WIN_TIMEOUT') { throw '缺少 Windows 定位等待超时，定位服务卡住时会把整轮天气拖死' }

    # 2) Resolve-Loc 里 Windows 必须先于 IP
    $m = [regex]::Match($t, '(?s)function Resolve-Loc\s*\{(.*?)\r?\n\}')
    if (-not $m.Success) { throw '找不到 Resolve-Loc' }
    $body = $m.Groups[1].Value
    $iWin = $body.IndexOf('Get-WinLoc')
    $iIp = $body.IndexOf('Resolve-IpLoc')
    if ($iWin -lt 0 -or $iIp -lt 0 -or $iWin -gt $iIp) { throw 'Resolve-Loc 不是「Windows 定位 → IP 兜底」的顺序' }

    # 3) Windows 只给坐标，必须反向地理编码出城市名（否则面板只能显示经纬度）
    if ($t -notmatch 'nominatim\.openstreetmap\.org') { throw '缺少反向地理编码（坐标 → 城市名）' }
    if ($t -notmatch "DesktopPage/1\.0") { throw '反向地理编码没带 UA（Nominatim 会 403）' }

    # 4) 主循环必须走 Resolve-Loc，不能绕过 Windows 直接问 IP
    $w = [regex]::Match($t, '(?s)while \(\$true\)\s*\{(.*?)\r?\n\}')
    if (-not $w.Success) { throw '找不到主循环' }
    if ($w.Groups[1].Value -notmatch 'Resolve-Loc') { throw '主循环没走 Resolve-Loc（Windows 定位永远不会被用上）' }
    'Windows 定位优先 + Nominatim 反查城市 + IP 兜底'
} -Hint '2026-11-14：IP 解析成香港、系统定位在广州时，必须信系统定位'
Test-Case STA-015 '静态' '天气城市按 IP 定时重解析（多家兜底 + 磁盘缓存）' medium {
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')

    # 1) 不许再回到"启动只解析一次"：那就是换城市后永远显示旧城市的原因
    if ($t -match '位置只解析一次') { throw 'wxmon 又写成"位置只解析一次"了（换城市/挂代理后城市不会更新）' }

    # 2) 多家服务按顺序兜底：单家被墙/改接口/403 时不能整块退化成北京
    if ($t -notmatch 'function Resolve-IpLoc') { throw '找不到 Resolve-IpLoc' }
    foreach ($h in @('ipwho.is', 'ipinfo.io', 'ip-api.com')) {
        if ($t -notmatch [regex]::Escape($h)) { throw "Resolve-IpLoc 缺少兜底服务 $h" }
    }

    # 3) 主循环里必须按 TTL 重解析（不是只在进程启动时算一次）
    $w = [regex]::Match($t, '(?s)while \(\$true\)\s*\{(.*?)\r?\n\}')
    if (-not $w.Success) { throw '找不到主循环' }
    $body = $w.Groups[1].Value
    if ($body -notmatch 'Resolve-Loc') { throw '主循环里没有重解析位置（城市只在启动时算一次）' }
    if ($body -notmatch 'LOC_TTL') { throw '主循环里没有 TTL 判据' }
    if ($body -notmatch 'Get-WeatherUrl') { throw '位置变了但天气 URL 没重建' }

    # 4) 结果要落盘：解析服务偶发失败时用上次结果，而不是退回北京
    foreach ($k in @('wx-loc.json', 'function Save-Loc', 'function Load-Loc')) {
        if ($t -notmatch [regex]::Escape($k)) { throw "缺少位置缓存：$k" }
    }
    if ($t -notmatch '\$DEFAULT_LOC') { throw '缺少兜底默认位置定义' }
    '多家兜底 + TTL 重解析 + wx-loc.json 缓存'
} -Hint '2026-11-14：天气一直显示北京（进程启动时解析一次，之后永不更新）'
Test-Case STA-009 '静态' '壁纸文件与 Lively 运行目录一致' high {
    $root = Get-DshRoot
    $wall = Get-DshWall
    if (-not $wall -or -not (Test-Path -LiteralPath $wall)) {
        return @{ Status = 'skip'; Detail = '没解析到 Lively 壁纸目录（还没装/没应用）' }
    }
    # 生成物与 Lively 自己的元数据不参与比对：它们本来就该由采样/Lively 改写
    $skip = @(
        'hw-data.js', 'wx-data.js', 'todo-data.js',
        'LivelyInfo.json', 'project.json', 'integrity.json',
        'preview.gif', 'lively_p.gif', 'lively_t.png'
    )
    $diff = @()
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root 'wallpaper') -File)) {
        if ($f.Extension -eq '.bak' -or $f.Name -match '\.bak') { continue }
        if ($skip -contains $f.Name) { continue }
        $d = Join-Path $wall $f.Name
        if (-not (Test-Path -LiteralPath $d)) { $diff += ($f.Name + '(运行时缺失)'); continue }
        if ((Static-Sha $f.FullName) -ne (Static-Sha $d)) {
            $diff += ($f.Name + '(内容不同 ' + $f.Length + 'B/' + (Get-Item -LiteralPath $d).Length + 'B)')
        }
    }
    if ($diff.Count -gt 0) {
        throw ('壁纸未同步 ' + $diff.Count + ' 个：' + ($diff -join '、') + ' —— 屏幕上跑的还是旧页面')
    }
    ('壁纸 ' + (@(Get-ChildItem -LiteralPath (Join-Path $root 'wallpaper') -File).Count) + ' 个文件与运行时一致')
} -Hint '壁纸改了要拷到 Lively 库那份（路径见 WallpaperLayout.json 的 LivelyInfoPath），再重启 Lively'

Test-Case STA-017 '静态' '图标开关必须走代理（Low IL 本地必失败）' high {
    $root = Get-DshRoot
    $ahk = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopPage.ahk'), [Text.Encoding]::UTF8)
    # 抽屉是 Low IL（il=0x1000）：本地跑 DesktopIcons.ps1 会在 Add-Type 处「拒绝访问」，
    # 2026-11-14 用户报「显示桌面图标没反应」就是这个原因。
    if ($ahk -notmatch 'AgentIcons\(mode\)') { throw 'AHK 里没有 AgentIcons() helper' }
    $iIcon = $ahk.IndexOf('if (AgentIcons(mode) != "")')
    $iLocal = $ahk.IndexOf('local fallback mode=')
    if ($iIcon -lt 0 -or $iLocal -lt 0 -or $iIcon -gt $iLocal) { throw 'IconsScript 没有先走代理再本地兜底' }
    $q = $ahk.IndexOf('st := AgentIcons("query")')
    if ($q -lt 0) { throw 'QueryIcons 没有先问代理' }
    $ag = [IO.File]::ReadAllText((Join-Path $root 'drawer\dsh-agent.ps1'), [Text.Encoding]::UTF8)
    if ($ag -notmatch "'/icons\.gif'\s*=\s*@\{") { throw '代理没有 /icons.gif 路由' }
    if ($ag -notmatch 'function Invoke-Icons') { throw '代理没有 Invoke-Icons 处理函数' }
    $di = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopIcons.ps1'), [Text.Encoding]::UTF8)
    if ($di -notmatch 'try \{\s*Add-Type') { throw 'DesktopIcons.ps1 的 Add-Type 没有 try（失败会变成未处理异常）' }
    if ($di -notmatch 'add-type failed') { throw 'DesktopIcons.ps1 没有明确错误文案' }
    'AHK 图标开关先走代理 /icons.gif，本地兜底有日志；DesktopIcons.ps1 的 Add-Type 失败可诊断'
} -Hint 'Low IL 进程做不了 Add-Type；任何需要 P/Invoke 的动作都要交给代理（High）'

Test-Case STA-018 '静态' '重扫不许抹空 dpos：先快照、空 dpos 才重抓' high {
    $root = Get-DshRoot
    $ahk = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopPage.ahk'), [Text.Encoding]::UTF8)
    if ($ahk -notmatch 'SnapshotVisiblePositions\(\)\s*\{') { throw '没有 SnapshotVisiblePositions()' }
    $r = $ahk.IndexOf('RescanDesktop(*) {')
    if ($r -lt 0) { throw '找不到 RescanDesktop()' }
    $snap = $ahk.IndexOf('SnapshotVisiblePositions()', $r)
    # 注释里也会出现 DesktopPositions.ps1 字样，所以按「判据行」定位真正那次调用
    $guard = $ahk.IndexOf('if (POS_DESK.Count = 0)', $r)
    if ($snap -lt 0 -or $guard -lt 0 -or $snap -gt $guard) { throw 'RescanDesktop 没有在「dpos 为空才重抓」判据之前先快照' }
    if ($ahk.IndexOf('DesktopPositions.ps1', $guard) -lt 0) { throw '判据下面没有 DesktopPositions.ps1 调用' }
    $dp = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopPositions.ps1'), [Text.Encoding]::UTF8)
    if ($dp -notmatch '\.tmp-\$PID') { throw 'DesktopPositions.ps1 不是写临时文件再换入' }
    if ($dp -notmatch 'positions: 0 \(kept existing') { throw 'DesktopPositions.ps1 抓到 0 行时没有保留旧文件' }
    '重扫：先快照可见位置 → dpos 非空就跳过重抓 → 抓不到就保留旧文件'
} -Hint '2026-11-14 13:04：图标隐藏时 DesktopPositions 写出 0 行并覆盖，113 条集体回网格重排'

Test-Case STA-019 '静态' '改布局前先拍快照、抛错自动回滚' high {
    $root = Get-DshRoot
    $ahk = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopPage.ahk'), [Text.Encoding]::UTF8)
    foreach ($need in @('SnapshotLayout(reason) {', 'PruneLayoutSnapshots() {', 'RollbackLayout(reason) {', 'LayoutOp(reason, fn) {')) {
        if ($ahk.IndexOf($need) -lt 0) { throw "缺 $need" }
    }
    $op = $ahk.IndexOf('LayoutOp(reason, fn) {')
    $snap = $ahk.IndexOf('SNAP_LAST := SnapshotLayout(reason)', $op)
    $call = $ahk.IndexOf('fn.Call()', [Math]::Max($op, $snap))
    if ($ahk.IndexOf('if (LAYOUT_OP != "")', $op) -lt 0) { throw 'LayoutOp 没有嵌套守卫（Core 里再调会重复拍快照）' }
    $rb   = $ahk.IndexOf('RollbackLayout(reason)', $op)
    if ($snap -lt 0 -or $call -lt 0 -or $snap -gt $call) { throw 'LayoutOp 没有在跑操作之前先拍快照' }
    if ($rb -lt 0 -or $rb -lt $call) { throw 'LayoutOp 的 catch 里没有回滚' }
    # 每个会改写 layout.dat 的入口都必须是「wrapper + Core」，且 wrapper 里带上自己的 reason
    $pairs = @(
        @('FinishDrag(d, cx, cy) {', 'drag'),
        @('RescanDesktop(*) {', 'rescan'),
        @('ApplyRename(f, ed, g, *) {', 'rename'),
        @('DissolveFolder(f) {', 'dissolve'),
        @('RemoveFromFolder(path) {', 'unfolder'),
        @('RemoveItemFromDrawer(path) {', 'remove'),
        @('HideSystemItem(it) {', 'hide')
    )
    foreach ($pr in $pairs) {
        $i = $ahk.IndexOf($pr[0])
        if ($i -lt 0) { throw "缺入口 $($pr[0])" }
        $seg = $ahk.Substring($i, [Math]::Min(400, $ahk.Length - $i))
        if ($seg.IndexOf('LayoutOp("' + $pr[1] + '"') -lt 0) { throw "$($pr[0]) 没有包 LayoutOp($($pr[1]))" }
        if ($seg.IndexOf('Core(') -lt 0) { throw "$($pr[0]) 后面没有 *Core 实现" }
    }
    if ($ahk -notmatch 'StrCompare\(arr\[j\], arr\[j \+ 1\]\)') { throw 'SortNames 用了 > 比文件名（AHK v2 会报 Expected a Number）' }
    '七个改布局入口都先拍快照；抛错回滚；快照按名字排序、只留最近 40 份'
} -Hint '2026-11-14 用户要求：改布局前留快照，失败回滚'

Test-Case STA-020 '静态' '拖文件夹时只藏被拖的那一个' high {
    $root = Get-DshRoot
    $ahk = [IO.File]::ReadAllText((Join-Path $root 'drawer\DesktopPage.ahk'), [Text.Encoding]::UTF8)
    if ($ahk -notmatch 'global FOLDER_CTRL_OF := Map\(\)') { throw '没有 FOLDER_CTRL_OF 映射' }
    $rf = $ahk.IndexOf('RenderFolders() {')
    if ($rf -lt 0) { throw '找不到 RenderFolders()' }
    if ($ahk.IndexOf('FOLDER_CTRL_OF[f["id"]] := mine', $rf) -lt 0) { throw 'RenderFolders 没有按文件夹收集自己的控件' }
    $dm = $ahk.IndexOf('DragMove(x, y) {')
    if ($dm -lt 0) { throw '找不到 DragMove()' }
    $seg = $ahk.Substring($dm, [Math]::Min(1600, $ahk.Length - $dm))
    if ($seg.IndexOf('for c in FOLDER_CTRLS') -ge 0) { throw 'DragMove 还在整片隐藏 FOLDER_CTRLS（其它文件夹会消失）' }
    if ($seg.IndexOf('FOLDER_CTRL_OF[FOLDERS[fi]["id"]]') -lt 0) { throw 'DragMove 没有改成只藏被拖的文件夹' }
    '拖文件夹只隐藏自己那一组控件，其它合成文件夹保持可见'
} -Hint '2026-11-14 用户反馈：拖文件夹时其它文件夹会消失，松手才回来'

Test-Case STA-021 '静态' '桥存活走互斥体、启动失败留痕' high {
    $root = Get-DshRoot
    $ens = [IO.File]::ReadAllText((Join-Path $root 'drawer\ensure-all.ps1'), [Text.Encoding]::UTF8)
    $wb = [IO.File]::ReadAllText((Join-Path $root 'drawer\wheel-bridge.ps1'), [Text.Encoding]::UTF8)
    if ($ens -match 'CommandLine[^\r\n]*wheel-bridge\.ps1') { throw 'ensure-all 还在用命令行匹配判桥存活（探针/自检会误匹配成"活着"）' }
    if ($ens.IndexOf("Test-Mutex 'Local\DshWheelBridge'") -lt 0) { throw 'ensure-all 没有用桥自己的互斥体 Local\DshWheelBridge 判存活' }
    if ($ens.IndexOf('wheel-bridge-launch.err') -lt 0) { throw 'ensure-all 没有把桥的 stderr 重定向留痕（解析级死亡时这是唯一线索）' }
    if ($ens.IndexOf('wheel-bridge FAILED to start') -lt 0) { throw 'ensure-all 拉起桥后没有复查是否真起来并记录失败' }
    if ($ens.IndexOf('died before its first line') -lt 0) { throw 'ensure-all 没有区分「死在第一行之前」与「起来后崩」' }
    if ($ens.IndexOf('no beat ') -lt 0) { throw 'ensure-all 没有按心跳判卡死' }
    if ($wb.IndexOf('wheel-bridge-boot.log') -lt 0) { throw 'wheel-bridge 没有写 boot 标记（无法区分解析级死亡与运行期崩溃）' }
    if ($wb.IndexOf('Add-Type failed') -lt 0) { throw 'wheel-bridge 的 Add-Type 失败没有留痕' }
    if ($wb.IndexOf('wheel-bridge" + _id + ".pid') -lt 0) { throw 'wheel-bridge 没有写 pid 文件（卡死时无法定位进程）' }
    '桥用互斥体判存活；启动失败有 stderr + boot 阶段留痕；卡死按 pid 文件 + 心跳处理'
} -Hint '2026-11-13 事故：桥解析级死亡 35 小时无人知，ensure-all 每 2 分钟"正确地拉起一个必死的桥"'
Test-Case STA-022 '静态' '游戏守卫在跑时不补抽屉（SessionGuard 热补丁已入库）' high {
    $root = Get-DshRoot
    $ens = [IO.File]::ReadAllText((Join-Path $root 'drawer\ensure-all.ps1'), [Text.Encoding]::UTF8)

    # 判据一律「按大括号配对取整块」，不按字符窗口猜：注释里引用旧文案、相邻语句里出现同名字符串都不算数
    function Get-Block([string]$text, [int]$startIdx) {
        $open = $text.IndexOf('{', $startIdx)
        if ($open -lt 0) { throw '找不到代码块起始的 {' }
        $depth = 0
        for ($i = $open; $i -lt $text.Length; $i++) {
            $c = $text[$i]
            if ($c -eq '{') { $depth++ }
            elseif ($c -eq '}') { $depth--; if ($depth -eq 0) { return $text.Substring($open, $i - $open + 1) } }
        }
        throw '大括号不配对'
    }

    # ① 守卫标记的陈旧阈值必须是 120 秒（守卫崩了不许把抽屉永久锁死）
    if ($ens -notmatch 'if\s*\(\s*\$guardAge\s+-lt\s+120\s*\)\s*\{\s*\$guardActive\s*=\s*\$true\s*\}') {
        throw '守卫标记的陈旧判据不是「$guardAge -lt 120 → $guardActive = $true」：守卫死后抽屉会永久不被补起'
    }

    # ①b 睡眠唤醒（2026-12-21）：游戏开着睡过去时标记停在睡前（>120s），醒来 ensure-all 若抢在
    # 守卫下一次刷标记之前跑，不许把「游戏还在跑」当成「守卫已死」去补抽屉（反作弊连坐）。
    # 判据与其余唤醒宽限同构：只认「标记年龄 > 距上次唤醒」这一可证伪的半边 + 180 秒上界；
    # 没有唤醒证据（-1）或醒来已超过上界仍陈旧 → 不许宽限（守卫真死了抽屉要能自愈）。
    $gA = $ens.IndexOf('# >>> SessionGuard patch A >>>')
    $gB = $ens.IndexOf('# <<< SessionGuard patch A <<<')
    if ($gA -lt 0 -or $gB -le $gA) { throw '找不到 patch A 段（守卫判据被整段删了？）' }
    $segA = $ens.Substring($gA, $gB - $gA)
    $segACode = (($segA -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    if ($segACode -notmatch 'Get-ResumeAgeSec') { throw '守卫标记判据没认睡眠唤醒（醒来若抢在守卫刷新前跑，会把游戏中的抽屉补起来）' }
    if ($segACode -notmatch 'Test-PredatesWake\s+\(\[int\]\$guardAge\)\s+\$guardWakeAge\s+\$killWakeGraceSec') { throw '守卫标记的唤醒宽限没走统一判据 / 没叠 180 秒上界' }
    $pIdx = $segACode.IndexOf('Test-PredatesWake')
    $pAfter = $segACode.Substring($pIdx, [Math]::Min(400, $segACode.Length - $pIdx))
    if ($pAfter -notmatch '\$guardActive\s*=\s*\$true') { throw '唤醒宽限分支里没有把 $guardActive 置真（补了判据却没生效）' }
    if ($segACode -notmatch 'predates the wake') { throw '守卫标记的唤醒宽限没有留痕（事后看不出这轮为什么没补抽屉）' }

    # ② 守卫分支里只许记日志；拉起抽屉的代码必须在它之后的 elseif 里
    $act = $ens.IndexOf('if ($guardActive)')
    if ($act -lt 0) { throw 'ensure-all 没有 $guardActive 分支（守卫在跑时仍会把 AutoHotkey 拉起来）' }
    $blk = Get-Block $ens $act
    if ($blk.IndexOf('game guard active, skipped') -lt 0) { throw '守卫活跃时没有记 skipped 日志' }
    if ($blk.IndexOf('StartHidden') -ge 0) { throw '拉起抽屉的代码落在守卫分支里：守卫激活时照样会起 AutoHotkey' }
    $rest = $ens.Substring($ens.IndexOf('{', $act) + $blk.Length)
    if (-not ($rest -match '^\s*elseif\s*\(\s*-not\s*\(DrawerAlive\)\s*\)')) { throw '守卫分支之后没有紧跟 elseif (-not (DrawerAlive))：抽屉不再自愈' }

    # ③ 守卫自愈整段必须在 Test-Path 之内（没装守卫的机器不许每轮空转）
    $tp = $ens.IndexOf('if (Test-Path -LiteralPath $guardExe)')
    if ($tp -lt 0) { throw 'ensure-all 没有守卫自愈段（守卫崩掉 / 睡眠假死后没人拉回来）' }
    $blk2 = Get-Block $ens $tp
    if ($blk2.IndexOf('guard-heartbeat.txt') -lt 0) { throw '守卫自愈没有按心跳判活（只判进程在不在，睡眠后就拉不回来）' }
    if ($blk2 -notmatch '\$guardAge\s+-gt\s+60') { throw '守卫心跳的假死阈值不是 60 秒' }
    if ($blk2.IndexOf('Stop-Process') -lt 0) { throw '守卫假死时没有先杀掉旧进程就重拉' }
    if ($blk2.IndexOf('SessionGuard start FAILED') -lt 0) { throw '守卫重拉失败没有留痕' }

    # ④ 行为：把 patch A 段取出来，用桩函数在沙箱里跑（不碰真实进程、不碰真实记号文件）；
    # 判据函数与宽限值从源码里原样抽，不在用例里另写一份。
    $mA = $ens.IndexOf('# >>> SessionGuard patch A >>>')
    $mB = $ens.IndexOf('# <<< SessionGuard patch A <<<')
    if ($mA -lt 0 -or $mB -le $mA) { throw '找不到 patch A 段（守卫判据被整段删了？）' }
    $seg = $ens.Substring($mA, $mB - $mA)
    $hi = $ens.IndexOf('function Test-PredatesWake')
    if ($hi -lt 0) { throw '找不到 Test-PredatesWake（守卫标记的唤醒宽限没处验行为）' }
    $depth = 0; $he = -1; $seen = $false
    for ($i = $hi; $i -lt $ens.Length; $i++) {
        $ch = $ens[$i]
        if ($ch -eq '{') { $depth++; $seen = $true }
        elseif ($ch -eq '}') { $depth--; if ($seen -and $depth -eq 0) { $he = $i; break } }
    }
    if ($he -lt 0) { throw 'Test-PredatesWake 花括号不配对（抽不出来就没法验行为）' }
    $helper = $ens.Substring($hi, $he - $hi + 1)
    $gm = [regex]::Match($ens, '(?m)^\$killWakeGraceSec\s*=\s*(\d+)\s*$')
    if (-not $gm.Success) { throw '取不到 $killWakeGraceSec 的值' }
    $graceVal = [int]$gm.Groups[1].Value
    $tmp = Join-Path $env:TEMP ('dsh_guard_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    try {
        $out = Join-Path $tmp 'calls.txt'
        [IO.File]::WriteAllText((Join-Path $tmp 'stub.exe'), '')
        [IO.File]::WriteAllText((Join-Path $tmp 'stub.ahk'), '')
        $head = @'
$appDir = '__SAND__'
function Log([string]$m) { [IO.File]::AppendAllText('__OUT__', 'log:' + $m + "`n") }
function DrawerAlive { return $false }
function StartHidden([string]$exe, $a) { [IO.File]::AppendAllText('__OUT__', 'start' + "`n") }
function Get-ResumeAgeSec { return [int]$global:__dshGuardWake }
$killWakeGraceSec = __GRACE__
$ahkExe = Join-Path $appDir 'stub.exe'
$ahkScript = Join-Path $appDir 'stub.ahk'
__HELPER__
'@
        $head = $head.Replace('__SAND__', $tmp).Replace('__OUT__', $out).Replace('__GRACE__', [string]$graceVal).Replace('__HELPER__', $helper)
        $runner = [scriptblock]::Create($head + $seg)
        try {
            # 情形一：守卫在跑（标记新鲜）→ 一次都不许启动，只记 skipped
            $global:__dshGuardWake = 30
            [IO.File]::WriteAllText((Join-Path $tmp 'game-guard.on'), '')
            & $runner
            $c1 = [IO.File]::ReadAllText($out)
            if ($c1 -match '(?m)^start$') { throw ('守卫标记新鲜时仍然启动了抽屉：' + $c1) }
            if ($c1 -notmatch 'game guard active, skipped') { throw ('守卫活跃时没有记 skipped 日志：' + $c1) }

            # 情形一b：标记停在睡前（5000s 前）+ 刚醒 30 秒 → 仍须按守卫在跑处理、零启动（反作弊）
            $global:__dshGuardWake = 30
            $gmF = Join-Path $tmp 'game-guard.on'
            (Get-Item -LiteralPath $gmF).LastWriteTime = (Get-Date).AddSeconds(-5000)
            [IO.File]::WriteAllText($out, '')
            & $runner
            $c1b = [IO.File]::ReadAllText($out)
            if ($c1b -match '(?m)^start$') { throw ('睡眠唤醒后标记停在睡前仍补起了抽屉（游戏中会被反作弊连坐）：' + $c1b) }
            if ($c1b -notmatch 'predates the wake') { throw ('唤醒宽限没留痕（看不出这轮为何没补抽屉）：' + $c1b) }
            if ($c1b -notmatch 'game guard active, skipped') { throw ('唤醒宽限置了 $guardActive 却没走 skipped 分支：' + $c1b) }

            # 情形一c：醒够久（5000 秒）标记仍陈旧 → 宽限必须有上界，照旧补起一次（守卫真死了要能自愈）
            $global:__dshGuardWake = 5000
            [IO.File]::WriteAllText($out, '')
            & $runner
            $c1c = [IO.File]::ReadAllText($out)
            if (([regex]::Matches($c1c, '(?m)^start$')).Count -ne 1) { throw ('醒够久后守卫标记仍陈旧却没有补起抽屉（守卫真死了抽屉永远不回）：' + $c1c) }
            if ($c1c -match 'predates the wake') { throw ('醒够久后还在吃宽限（宽限没有上界）：' + $c1c) }

            # 情形一d：拿不到唤醒证据（-1）→ 不许宽限（可证伪的那一半），照旧补起一次
            $global:__dshGuardWake = -1
            [IO.File]::WriteAllText($out, '')
            & $runner
            $c1d = [IO.File]::ReadAllText($out)
            if (([regex]::Matches($c1d, '(?m)^start$')).Count -ne 1) { throw ('拿不到唤醒证据时被宽限遮住了（真守卫死了没人管）：' + $c1d) }

            # 情形二：守卫已死（标记不在）→ 必须恰好补起一次
            $global:__dshGuardWake = 30
            [IO.File]::Delete($gmF)
            [IO.File]::WriteAllText($out, '')
            & $runner
            $c2 = [IO.File]::ReadAllText($out)
            if (([regex]::Matches($c2, '(?m)^start$')).Count -ne 1) { throw ('守卫不在时没有恰好补起一次抽屉：' + $c2) }
        } finally {
            Remove-Variable -Name __dshGuardWake -Scope Global -ErrorAction SilentlyContinue
        }
    } finally {
        try { [System.IO.Directory]::Delete($tmp, $true) } catch { }
    }

    '守卫新鲜时 0 次启动、只记 skipped；守卫不在时恰好补起 1 次；睡眠唤醒后标记停在睡前时按仍在守卫处理（不补抽屉），醒够久 / 无唤醒证据仍照旧自愈；自愈按 60s 心跳判假死且在 Test-Path 闸内（静态 + 沙箱五形态）'
} -Hint '2026-11-15 13:32 写进运行目录的热补丁没进仓库；这段一旦丢了，玩游戏时 AutoHotkey 会被反作弊连坐（2026-11-17 入库并加锁）'

Test-Case STA-023 '静态' '反查城市有第二家兜底（Nominatim 常年超时不再一票否决）' medium {
    # 2026-12-01 实测：Nominatim 在本机连续 20+ 轮全是「操作超时」（12 秒打满、一次没成），
    # 而 Get-CityFromLatLon 只有这一家 —— 「Windows 定位拿到坐标」这条最准的路**永久**换不出城市名，
    # 每一轮都退回 IP 定位（11-14 实测 IP=香港 / 系统定位=广州，差一千多公里）；
    # 日志还照样写 `via windows+nominatim`，看日志的人会以为系统定位生效了。
    # 判据：两家按顺序兜底 + Nominatim 超时收敛 + src 诚实 + 函数级活体三形态。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')
    $grab = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }
    $nom = & $grab $t 'Get-CityFromNominatim'
    $bdc = & $grab $t 'Get-CityFromBdc'
    $both = & $grab $t 'Get-CityFromLatLon'
    $rl = & $grab $t 'Resolve-Loc'
    if (-not $nom) { throw '找不到 Get-CityFromNominatim' }
    if (-not $bdc) { throw '找不到 Get-CityFromBdc（Nominatim 不通时就没有第二家，城市永远只能来自 IP）' }
    if (-not $both) { throw '找不到 Get-CityFromLatLon' }
    if (-not $rl) { throw '找不到 Resolve-Loc' }

    # 1) 顺序：先 Nominatim 再 BigDataCloud（反了会退化成只到区/省）
    $i1 = $both.IndexOf('Get-CityFromNominatim')
    $i2 = $both.IndexOf('Get-CityFromBdc')
    if ($i1 -lt 0 -or $i2 -lt 0 -or $i1 -gt $i2) { throw 'Get-CityFromLatLon 不是「Nominatim → BigDataCloud」的顺序' }

    # 2) 两家都必须带超时；Nominatim 常年不通，超时得收敛（原来 12s 每轮白等）
    if ($nom -notmatch 'TimeoutSec\s+(\d+)') { throw 'Nominatim 没带 -TimeoutSec' }
    if ([int]$Matches[1] -gt 8) { throw ('Nominatim 超时 ' + $Matches[1] + 's 太长：它本机常年不通，每一轮都要白等这么久') }
    if ($bdc -notmatch 'TimeoutSec\s+(\d+)') { throw 'BigDataCloud 没带 -TimeoutSec' }
    if ($bdc -notmatch 'reverse-geocode-client') { throw '第二家不是 BigDataCloud 的反查接口' }
    if ($bdc -notmatch 'localityLanguage') { throw '第二家没要求中文（面板会显示英文城市名）' }

    # 3) src 必须诚实：不许再写死 'windows+nominatim'
    if ($both -notmatch "src\s*=\s*'nominatim'") { throw 'Get-CityFromLatLon 没告诉调用方走的是哪一家' }
    if ($both -notmatch "src\s*=\s*'bigdatacloud'") { throw 'Get-CityFromLatLon 没给 BigDataCloud 打 src' }
    # 注释里提到旧写法是正常的（本轮就写在了注释里）—— 判据只看剥掉整行注释后的代码
    $codeOnly = (($t -split '?
') | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
    if ($codeOnly -match "'windows\+nominatim'") { throw "src 又写死成 'windows+nominatim' 了（走 BigDataCloud 时日志会撒谎）" }
    if ($rl -notmatch [regex]::Escape("'windows+' +")) { throw 'Resolve-Loc 没把 provider 拼进 src' }
    if ($rl -notmatch [regex]::Escape('$r.src')) { throw 'Resolve-Loc 没引用 provider 字段' }

    # 活体（函数级）：桩掉 Invoke-RestMethod，看它到底会不会换到第二家 ——
    # 三个形态都是「文本全对、行为错」能躲过静态判据的地方。
    $probe = {
        param($fNom, $fBdc, $fBoth)
        $calls = New-Object System.Collections.ArrayList
        function Write-WxLog([string]$m) { }
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec, $Headers)
            [void]$calls.Add([string]$Uri)
            if ([string]$Uri -match 'nominatim') { throw '操作超时。' }
            if ([string]$Uri -match 'bigdatacloud') {
                return [pscustomobject]@{ city = '广州市'; locality = '天河區'; principalSubdivision = '广东省' }
            }
            throw 'unexpected url'
        }
        . ([scriptblock]::Create($fNom))
        . ([scriptblock]::Create($fBdc))
        . ([scriptblock]::Create($fBoth))
        # ① Nominatim 超时 → 必须换到第二家，且城市要剥掉「市」
        $a = Get-CityFromLatLon 23.1994 113.3529
        $callsA = @($calls)
        # ② 两家都不通 → 必须是 $null（调用方靠它退回 IP），不许拿空串冒充成功
        $calls.Clear()
        function Invoke-RestMethod { param($Uri, $TimeoutSec, $Headers) [void]$calls.Add([string]$Uri); throw 'no route to host' }
        $b = Get-CityFromLatLon 23.1994 113.3529
        # ③ Nominatim 恢复 → 只许打第一家（第二家不许被顺带调用）
        $calls.Clear()
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec, $Headers)
            [void]$calls.Add([string]$Uri)
            if ([string]$Uri -match 'nominatim') {
                return [pscustomobject]@{ display_name = '天河区, 广州市, 广东省, 中国'; address = [pscustomobject]@{ city = '广州市' } }
            }
            throw 'should not reach second provider'
        }
        $c = Get-CityFromLatLon 23.1994 113.3529
        $callsC = @($calls)
        [pscustomobject]@{ A = $a; CallsA = $callsA; B = $b; C = $c; CallsC = $callsC }
    }
    $r = & $probe $nom $bdc $both

    if (-not $r.A) { throw 'Nominatim 超时时没有换到第二家（城市还是拿不到）' }
    if ($r.A.city -ne '广州') { throw ('第二家没剥掉「市」字：' + $r.A.city) }
    if ($r.A.src -ne 'bigdatacloud') { throw ('src 没指向第二家：' + $r.A.src) }
    if (@($r.CallsA).Count -ne 2) { throw ('Nominatim 失败时应当恰好试两家（实际 ' + @($r.CallsA).Count + ' 次）') }
    if ($r.C -and $r.C.city -ne '广州') { throw ('Nominatim 可用时没取到市名：' + $r.C.city) }
    if ($r.C -and $r.C.src -ne 'nominatim') { throw ('第一家有结果时 src 应当是 nominatim：' + $r.C.src) }
    if (@($r.CallsC).Count -ne 1) { throw ('第一家有结果时不该再打第二家（实际 ' + @($r.CallsC).Count + ' 次）') }
    if ($null -ne $r.B) { throw '两家都不通时应当返回 $null（否则 Resolve-Loc 会把「空城市」当成功）' }

    '两家按顺序兜底（Nominatim → BigDataCloud），超时收敛到 8s 内，src 诚实；三形态活体验过'
} -Hint '症状：天气面板城市常年停在 IP 解析出来的那个，wxmon.log 每 15 分钟一行 reverse-geo(nominatim) failed。Nominatim 不通时它是唯一来源'

Test-Case STA-024 '静态' '城市名不跟着语言抖（同一地点沿用旧名，真搬城市照旧跟随）' medium {
    # 2026-12-01 夜里的现象：wxmon.log 里 22:31 `loc: 北京 -> Beijing via ipinfo.io`、
    # 22:47 又 `loc: Beijing -> 北京 via windows+bigdatacloud` —— 位置一直没动，只是那一轮
    # 系统定位 + 两家反查同时失手、退回 ipinfo.io 拿了英文名，15 分钟后中文源回来了又改回去。
    # 面板是中文界面，地名在「北京 / Beijing」之间来回跳，看着像定位坏了。
    # 判据：位置没变（经纬度各差 < 0.35°）就沿用旧名，坐标与 src 换成最新那份；
    #      真换了城市必须采纳新值（稳定器只治「换名」，不许把「搬家」按住）。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')
    $grab = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }
    $same = & $grab $t 'Test-SamePlace'
    $merge = & $grab $t 'Merge-StableCity'
    if (-not $same) { throw '找不到 Test-SamePlace（没有「同一个地方」的判据，稳定器只能靠猜）' }
    if (-not $merge) { throw '找不到 Merge-StableCity（城市名仍会中文/英文来回跳）' }

    # 1) 两处都必须接线：启动那一次 + 每 15 分钟重解析那一次（只接一处等于没接）
    if ($t -notmatch 'Merge-StableCity \$locPrev \$loc') { throw '启动路径没有接名称稳定器（重启后第一轮就会闪英文名）' }
    if ($t -notmatch 'Merge-StableCity \$loc \$nl') { throw '每 15 分钟重解析那一轮没有接名称稳定器（那正是昨夜抖动发生的地方）' }
    # 2) 启动路径必须先读缓存（名称记忆），否则「重启后闪英文名」这条路依旧开着
    $iPrev = $t.IndexOf('$locPrev = Load-Loc')
    $iRes = $t.IndexOf('$loc = Resolve-Loc')
    if ($iPrev -lt 0) { throw '启动路径没有先读 wx-loc.json 当名称记忆' }
    if ($iPrev -gt $iRes) { throw '名称记忆读得太晚（必须在 Resolve-Loc 之前才用得上）' }
    # 3) 判据本身：经纬度两个方向都要比（只看纬度时，同纬度的两个城市会被当成一个）
    if ($same -notmatch '\$dlat') { throw 'Test-SamePlace 没有比较纬度' }
    if ($same -notmatch '\$dlon') { throw 'Test-SamePlace 没有比较经度' }
    # 阈值要落在「几十公里」这个量级：太小 → 稳定器从不生效（英文名照样闪）；
    # 太大 → 搬了城市也被按住（面板永远显示旧城市，比抖动更糟）
    $thr = @([regex]::Matches($same, '\d+\.\d+') | ForEach-Object { [double]$_.Value })
    if ($thr.Count -eq 0) { throw 'Test-SamePlace 没有阈值（没有阈值就是「永远算同一地点」，换城市也不动）' }
    $thrMax = ($thr | Measure-Object -Maximum).Maximum
    if ($thrMax -lt 0.05 -or $thrMax -gt 2) { throw ('Test-SamePlace 的阈值不在 0.05~2 度之间（' + $thrMax + '）：太大换城市也被按住，太小等于没有稳定器') }

    # 活体（函数级）：两个函数取到临时作用域里跑四形态 —— 纯文本断言看不出「按住了坐标」这种错
    $probe = {
        param($fSame, $fMerge)
        $logs = New-Object System.Collections.ArrayList
        function Write-WxLog([string]$m) { [void]$logs.Add([string]$m) }
        . ([scriptblock]::Create($fSame))
        . ([scriptblock]::Create($fMerge))
        $bj = @{ city = '北京'; lat = 39.8970209; lon = 116.4644713; src = 'windows+bigdatacloud' }
        # ① 同一地点、英文名 → 沿用旧名，坐标/src 取新的，且恰好一行日志
        $a = Merge-StableCity $bj @{ city = 'Beijing'; lat = 39.9075; lon = 116.3972; src = 'ipinfo.io' }
        $logsA = @($logs); $logs.Clear()
        # ② 真换城市（北京 → 上海，差 800 多公里）→ 必须换名，不许被「稳定」按住
        $b = Merge-StableCity $bj @{ city = 'Shanghai'; lat = 31.2304; lon = 121.4737; src = 'ipinfo.io' }
        $logsB = @($logs); $logs.Clear()
        # ③ 名字相同 → 直接采纳新值（坐标更新），不该记 keep
        $c = Merge-StableCity $bj @{ city = '北京'; lat = 39.9075; lon = 116.3972; src = 'ipinfo.io' }
        $logsC = @($logs); $logs.Clear()
        # ④ 首次解析（无旧值）/ 解析失败（新值为空）→ 原样返回，不许拿空名冒充
        $d = Merge-StableCity $null @{ city = 'Guangzhou'; lat = 23.13; lon = 113.26; src = 'ipwho.is' }
        $e = Merge-StableCity $bj $null
        [pscustomobject]@{ A = $a; B = $b; C = $c; D = $d; E = $e; LogsA = $logsA; LogsB = $logsB; LogsC = $logsC }
    }
    $r = & $probe $same $merge

    if (-not $r.A) { throw '同一地点换语言时返回了空值（调用方会退回 IP 定位）' }
    if ($r.A.city -ne '北京') { throw ('同一地点被英文名覆盖了：' + $r.A.city) }
    if ([math]::Abs([double]$r.A.lat - 39.9075) -gt 0.0001) { throw '稳定器把坐标也按住了（应当用最新那份：Windows 定位比 IP 准得多）' }
    if ($r.A.src -ne 'ipinfo.io') { throw ('稳定器把 src 也按住了（应当如实反映这一轮走的哪一家）：' + $r.A.src) }
    if (@($r.LogsA).Count -ne 1) { throw ('沿用旧名时应当恰好记一行（实际 ' + @($r.LogsA).Count + ' 行）') }
    if ($r.LogsA[0] -notmatch 'keep') { throw '沿用旧名那行日志里没有 keep（事后分不清「没变」与「本轮拿的是同一个名字」）' }

    if (-not $r.B) { throw '换城市时返回了空值' }
    if ($r.B.city -ne 'Shanghai') { throw ('换城市被稳定器按住了：' + $r.B.city + '（稳定器只治「换名」，不许把「搬家」按住）') }
    if (@($r.LogsB).Count -ne 0) { throw '换城市时不该记 keep（那说明判成了同一地点）' }

    if ($r.C.city -ne '北京' -or [math]::Abs([double]$r.C.lat - 39.9075) -gt 0.0001) { throw '名字相同时没有采纳新坐标' }
    if (@($r.LogsC).Count -ne 0) { throw '名字没变却记了日志（每 15 分钟一行噪音）' }

    if (-not $r.D -or $r.D.city -ne 'Guangzhou') { throw '第一次解析（没有旧值）时没有原样返回' }
    if ($null -ne $r.E) { throw '解析失败（新值为 $null）时应当返回 $null，调用方靠它保留旧值' }

    '同一地点沿用旧名（坐标/src 照更新）、换城市照旧跟随、名字没变不记日志；四形态活体验过'
} -Hint '症状：天气面板的城市名在「北京 / Beijing」之间来回跳，而位置根本没动。wxmon.log 里能看到 `loc: 北京 -> Beijing via ipinfo.io` 与反向那一行'

Test-Case STA-025 '静态' 'Nominatim 连续失败要熔断（不再每 15 分钟白等 6 秒、把日志刷满）' medium {
    # 2026-12-03 现状：wxmon.log 从 12-01 到 12-03 每 15 分钟一行
    #   `reverse-geo(nominatim) failed: 操作超时`，一次没成 —— 每轮白等 6 秒（`-TimeoutSec 6`），
    #   一天 ~96 行同款噪音，把 `weather: fetch failed`（真正的信号）埋在中间。
    # 第二家 BigDataCloud 一直能接住，所以城市不受影响；亏的只是时间与可读性。
    # 判据：①失败计数 + 跳过截止时间两个状态；②跳过判断必须在 `Invoke-RestMethod` **之前**
    #       （写在后面等于照旧白等 6 秒）；③阈值与冷却落在合理区间；④拿到响应必须复位；
    #       ⑤函数级活体五形态：失败两次不熔断 / 第三次熔断并留痕 / 熔断期内零请求 /
    #       冷却到点只放一次探测 / 恢复后计数归零且日志退回普通一行。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')
    $grab = {
        param($code, $fn)
        $i = $code.IndexOf('function ' + $fn)
        if ($i -lt 0) { return '' }
        $j = $code.IndexOf("`nfunction ", $i + 1)
        if ($j -lt 0) { $j = $code.Length }
        return $code.Substring($i, $j - $i)
    }
    $nom = & $grab $t 'Get-CityFromNominatim'
    if (-not $nom) { throw '找不到 Get-CityFromNominatim' }

    # 1) 两个状态：失败计数 + 跳过到什么时候
    if ($nom -notmatch '\$script:nomFails') { throw '没有失败计数（熔断没有判据）' }
    if ($nom -notmatch '\$script:nomSkipUntil') { throw '没有「跳过到什么时候」（只写开关不记时间，就永远醒不过来）' }

    # 2) 跳过判断必须在请求之前 —— 这是「省下那 6 秒」的唯一位置
    $iSkip = $nom.IndexOf('if ((Get-Date) -lt $script:nomSkipUntil)')
    $iReq = $nom.IndexOf('Invoke-RestMethod')
    if ($iSkip -lt 0) { throw '找不到「熔断中直接返回」的那一行' }
    if ($iReq -lt 0) { throw '找不到 Invoke-RestMethod' }
    if ($iSkip -gt $iReq) { throw '熔断判断写在了请求之后（那 6 秒照样白等，等于没熔断）' }

    # 3) 阈值区间：太小一次抖动就停一小时；太大等于没有
    if ($nom -notmatch 'nomTrip\s*=\s*(\d+)') { throw '没有「连续失败几次算挂」的阈值' }
    $trip = [int]$Matches[1]
    if ($trip -lt 2 -or $trip -gt 10) { throw ('熔断阈值 ' + $trip + ' 不在 2~10 之间（太小一次抖动就停，太大等于没有）') }
    if ($nom -notmatch 'nomCool\s*=\s*(\d+)') { throw '没有冷却时长' }
    $cool = [int]$Matches[1]
    if ($cool -lt 10 -or $cool -gt 240) { throw ('冷却 ' + $cool + ' 分钟不在 10~240 之间（太短等于没停，太长网络恢复了也接不回来）') }

    # 4) 拿到响应必须复位（否则服务恢复后要等重启才发现）
    $iReset = $nom.LastIndexOf('$script:nomFails = 0')
    if ($iReset -lt $iReq) { throw '拿到响应后没有把失败计数清零（网络恢复了它还停在那儿）' }
    if ($nom -notmatch 'in a row') { throw '熔断那一行日志没写「连续几次」（事后看不出是抖动还是服务挂了）' }
    if ($nom -notmatch 'nomFails -ge \$script:nomTrip') { throw '找不到「达到阈值就熔断」的分支' }

    # 活体（函数级）：桩掉 Invoke-RestMethod 数请求次数 —— 熔断的全部价值就在「少发几次请求」，
    # 纯文本断言看不出「判断写的位置对不对」。
    $probe = {
        param($fNom)
        $logs = New-Object System.Collections.ArrayList
        $calls = New-Object System.Collections.ArrayList
        function Write-WxLog([string]$m) { [void]$logs.Add([string]$m) }
        $script:nomFails = 0
        $script:nomSkipUntil = [DateTime]::MinValue
        $script:nomTrip = 3
        $script:nomCool = 60
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec, $Headers)
            [void]$calls.Add([string]$Uri)
            throw '操作超时。'
        }
        . ([scriptblock]::Create($fNom))
        # ① 连续两次失败：各发一次请求、各记一行，不许熔断
        $null = Get-CityFromNominatim 39.9 116.4
        $n1 = @($calls).Count; $l1 = @($logs).Count
        $null = Get-CityFromNominatim 39.9 116.4
        $n2 = @($calls).Count; $l2 = @($logs).Count
        $trippedEarly = ($script:nomSkipUntil -gt (Get-Date))
        # ② 第三次失败：熔断，并留痕
        $null = Get-CityFromNominatim 39.9 116.4
        $n3 = @($calls).Count; $l3 = @($logs).Count
        $lastTrip = [string]$logs[$logs.Count - 1]
        $skipMinutes = ($script:nomSkipUntil - (Get-Date)).TotalMinutes
        # ③ 熔断期内再调两次：一次请求都不许发、一行日志都不许记
        $null = Get-CityFromNominatim 39.9 116.4
        $null = Get-CityFromNominatim 39.9 116.4
        $n4 = @($calls).Count; $l4 = @($logs).Count
        # ④ 冷却到点：只放一次探测（又失败 → 重新熔断）
        $script:nomSkipUntil = (Get-Date).AddMinutes(-1)
        $null = Get-CityFromNominatim 39.9 116.4
        $n5 = @($calls).Count
        # ⑤ 服务恢复：计数归零，下一次失败只记普通一行
        $script:nomSkipUntil = [DateTime]::MinValue
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec, $Headers)
            [void]$calls.Add([string]$Uri)
            return [pscustomobject]@{ display_name = '天河区, 广州市, 广东省, 中国' }
        }
        $ok = Get-CityFromNominatim 23.19 113.35
        $resetFails = $script:nomFails
        function Invoke-RestMethod {
            param($Uri, $TimeoutSec, $Headers)
            [void]$calls.Add([string]$Uri)
            throw 'no route to host'
        }
        $logs.Clear()
        $null = Get-CityFromNominatim 39.9 116.4
        $after = @($logs)
        [pscustomobject]@{
            N1 = $n1; N2 = $n2; N3 = $n3; N4 = $n4; N5 = $n5
            L1 = $l1; L2 = $l2; L3 = $l3; L4 = $l4
            TrippedEarly = $trippedEarly; LastTrip = $lastTrip; SkipMinutes = $skipMinutes
            Ok = $ok; ResetFails = $resetFails; After = $after
        }
    }
    $r = & $probe $nom

    if ($r.N1 -ne 1 -or $r.N2 -ne 2) { throw ('前两次失败应当各发一次请求（实际 N1=' + $r.N1 + ' N2=' + $r.N2 + '）') }
    if ($r.TrippedEarly) { throw '第一次失败就熔断了（一次抖动停一小时，比白等 6 秒更糟）' }
    if ($r.N3 -ne 3) { throw ('第三次失败应当照旧发请求（实际 ' + $r.N3 + ' 次）') }
    if ($r.L3 -ne 3) { throw ('三次失败应当三行日志（实际 ' + $r.L3 + ' 行）') }
    if ($r.SkipMinutes -lt 50 -or $r.SkipMinutes -gt 70) { throw ('冷却不是 60 分钟量级：' + [math]::Round($r.SkipMinutes, 1)) }
    if ($r.LastTrip -notmatch 'in a row') { throw ('熔断那行日志没写连续次数：' + $r.LastTrip) }
    if ($r.N4 -ne $r.N3) { throw ('熔断期内又发了请求（那一轮还是白等超时）：' + $r.N3 + ' -> ' + $r.N4) }
    if ($r.L4 -ne $r.L3) { throw ('熔断期内还在刷日志（熔断的意义一半是止噪）：' + $r.L3 + ' -> ' + $r.L4) }
    if ($r.N5 -ne ($r.N3 + 1)) { throw ('冷却到点应当只放一次探测（实际多发了 ' + ($r.N5 - $r.N3) + ' 次）') }
    if (-not $r.Ok -or $r.Ok -ne '广州') { throw ('服务恢复后没取到城市名：' + $r.Ok) }
    if ($r.ResetFails -ne 0) { throw ('拿到响应后失败计数没归零：' + $r.ResetFails) }
    if (@($r.After).Count -ne 1) { throw ('复位后一次失败应当只记一行（实际 ' + @($r.After).Count + ' 行）') }
    if ($r.After[0] -match 'in a row') { throw ('复位后还在按「连续失败」记日志（说明计数没真的清零）') }

    '三次失败熔断 60 分钟、熔断期零请求零日志、到点只放一次探测、恢复即复位；五形态活体验过'
} -Hint '症状：wxmon.log 每小时 4 行 `reverse-geo(nominatim) failed: 操作超时`，真正的 `weather: fetch failed` 被埋在中间；每 15 分钟白等 6 秒'

Test-Case STA-026 '静态' '位置重解析失败后的重试间隔是 LOC_RETRY，不是反过来推到 LOC_TTL+LOC_RETRY' low {
    # 2026-12-29：wxmon.ps1 位置重解析失败分支原来写的是
    #   $locAt = [DateTime]::UtcNow.AddSeconds($LOC_TTL - $LOC_RETRY)   # 正向 +600
    # 而主循环判据是 ([DateTime]::UtcNow - $locAt).TotalSeconds -gt $LOC_TTL（900）：
    #   偏移 +600 把「重试窗口」推到失败后 600+900=1500 秒（约 25 分钟）才打开，
    #   而不是注释/设计的「失败后 LOC_RETRY=300 秒再试」。真机证据：wxmon.log
    #   2026-12-07 22:10:27 loc: resolve failed → 22:35:28 又一条，间隔正好 1501 秒。
    # 判据：
    #   ① 静态 —— 失败分支里重算 $locAt 的那一行必须存在（锚点：下一行是 loc: resolve failed 日志），
    #      且不许再是原来的正向偏移 $LOC_TTL - $LOC_RETRY；
    #   ② 活体 —— 把那一行的 AddSeconds(...) 实参抽出来，代入 LOC_TTL/LOC_RETRY 常量真求值，
    #      再按主循环判据模拟：偏移必须为负（往回推），重试窗口要在 LOC_RETRY 秒内打开，
    #      且不能靠「推到过去很远」让条件恒成立（窗口要在 0 秒之后才打开）。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')
    if ($t -notmatch '\$LOC_TTL\s*=\s*(\d+)') { throw '找不到 LOC_TTL 常量' }
    $ttl = [int]$Matches[1]
    if ($t -notmatch '\$LOC_RETRY\s*=\s*(\d+)') { throw '找不到 LOC_RETRY 常量' }
    $retry = [int]$Matches[1]
    if ($ttl -le 0 -or $retry -le 0 -or $retry -ge $ttl) { throw ('LOC_TTL=' + $ttl + ' / LOC_RETRY=' + $retry + ' 不合理（重试必须早于正常 TTL）') }

    $m = [regex]::Match($t, '(?m)^\s*\$locAt\s*=\s*\[DateTime\]::UtcNow\.AddSeconds\((.+)\)\s*\r?\n\s*Write-WxLog\s*\(\s*''loc: resolve failed, keep')
    if (-not $m.Success) { throw '找不到「位置重解析失败」分支里重算 $locAt 的那一行（锚点：下一行是 loc: resolve failed, keep 日志）' }
    $expr = $m.Groups[1].Value.Trim()
    if ($expr -match '^\$LOC_TTL\s*-\s*\$LOC_RETRY$') {
        throw ('失败后的 $locAt 被往后推（AddSeconds(' + $expr + ') = +' + ($ttl - $retry) + 's）：重试窗口要等 ' + ($ttl + $ttl - $retry) + ' 秒才打开，不是 LOC_RETRY=' + $retry + ' 秒')
    }

    # 活体：代入常量求偏移，再按主循环判据 (> LOC_TTL) 推「重试窗口什么时候才打开」
    $sb = [scriptblock]::Create('$LOC_TTL = ' + $ttl + '; $LOC_RETRY = ' + $retry + '; return (' + $expr + ')')
    $off = [double](& $sb)
    if ($off -ge 0) { throw ('失败后的 $locAt 没有往回推（偏移 ' + $off + 's）—— 重试会被推到 TTL 之后') }
    $windowAt = $ttl + $off
    if ($windowAt -gt $retry) { throw ('重试窗口在失败后 ' + $windowAt + ' 秒才打开（应不超过 LOC_RETRY=' + $retry + ' 秒）；偏移 ' + $off + 's') }
    if ($windowAt -le 0) { throw ('偏移 ' + $off + 's 把窗口推到了 0 秒以前 —— 判据恒成立，等于每轮都重解析') }
    '失败后重试窗口约 ' + $windowAt + ' 秒打开（LOC_RETRY=' + $retry + 's / 偏移 ' + $off + 's）'
} -Hint '2026-12-29：位置重解析失败一次要等约 25 分钟（LOC_TTL+LOC_RETRY=1500s）才重试，而不是 LOC_RETRY=300s'

Test-Case STA-027 '静态' '启动解析失败退回缓存：重试按 LOC_RETRY、不再补打一行成功日志' low {
    # 2026-12-30：12-29 只修了主循环失败分支（STA-026）。启动路径还有同族两处：
    #   ① 启动 Resolve-Loc 失败、退回 wx-loc.json 缓存时 $locAt 仍是 UtcNow → 要等满 LOC_TTL=900 秒才重试，
    #      而不是 LOC_RETRY=300 秒；
    #   ② 退回缓存后 $loc 非空，接着掉进「解析成功」的 else，多打一行 `loc: <城市> (lat,lon) via <源>`，
    #      与上一行 `using cache` 自相矛盾（日志会让人以为这次真解析成功了）。
    # 判据：静态（启动段里缓存分支必须重算 $locAt 为负偏移；成功 else 必须被「本次解析成功」闸住）
    #      + 活体（把启动段整段取出来、用桩函数跑三形态：解析失败退回缓存 / 解析成功 / 全失败退回默认）。
    $t = Read-Raw (Join-Path (Get-DshRoot) 'drawer\wxmon.ps1')
    if ($t -notmatch '\$LOC_TTL\s*=\s*(\d+)') { throw '找不到 LOC_TTL 常量' }
    $ttl = [int]$Matches[1]
    if ($t -notmatch '\$LOC_RETRY\s*=\s*(\d+)') { throw '找不到 LOC_RETRY 常量' }
    $retry = [int]$Matches[1]

    # 启动段：$locPrev = Load-Loc … 到成功日志那一行所在 if 的收尾 }
    $mb = [regex]::Match($t, '(?s)\$locPrev = Load-Loc.*?Write-WxLog \(''loc: '' \+ \$loc\.city \+ '' \('' \+ \$loc\.lat \+ '','' \+ \$loc\.lon \+ ''\) via '' \+ \$loc\.src\)\r?\n\}')
    if (-not $mb.Success) { throw '找不到 wxmon.ps1 启动位置解析段（$locPrev = Load-Loc … via …）' }
    $block = $mb.Value

    # 静态①：缓存分支里 $locAt 必须是负偏移表达式（锚点：using cache 日志）
    $m2 = [regex]::Match($block, '(?m)^\s*\$locAt\s*=\s*\[DateTime\]::UtcNow\.AddSeconds\((.+)\)\s*\r?\n\s*(?:Save-Loc \$loc\s*\r?\n\s*)?Write-WxLog\s*\(\s*''loc: resolve failed at startup, using cache')
    if (-not $m2.Success) { throw '启动失败退回缓存分支里没找到重算 $locAt 的负偏移（锚点：using cache 日志）' }
    $expr = $m2.Groups[1].Value.Trim()
    $sb = [scriptblock]::Create('$LOC_TTL = ' + $ttl + '; $LOC_RETRY = ' + $retry + '; return (' + $expr + ')')
    $off = [double](& $sb)
    $windowAt = $ttl + $off
    if ($off -ge 0) { throw ('启动失败退回缓存后的 $locAt 没有往回推（偏移 ' + $off + 's）—— 重试要等满 TTL') }
    if ($windowAt -gt $retry) { throw ('启动失败退回缓存后重试窗口在 ' + $windowAt + ' 秒才打开（应不超过 LOC_RETRY=' + $retry + ' 秒）') }
    if ($windowAt -le 0) { throw ('偏移 ' + $off + 's 把窗口推到了 0 秒以前 —— 判据恒成立') }

    # 静态②：成功分支要由「本次解析成功」闸住
    if ($block -notmatch '\$locFresh\s*=\s*\[bool\]\$loc') { throw '缺 $locFresh 赋值（应在 Resolve-Loc 之后立刻记下本次是否解析成功）' }
    if ($block -notmatch '(?m)^\s*\}\s*elseif\s*\(\s*\$locFresh\s*\)\s*\{') { throw '成功分支（Save-Loc + loc: … via …）没有被「本次解析成功」闸住（elseif ($locFresh)）—— 退回缓存时会多打一行成功日志' }

    # 活体：三种形态（桩函数，不碰网络、不碰真实 wx-loc.json）
    $probe = [scriptblock]::Create(@'
param([string]$codeBlock, [string]$cacheCity, [string]$resolveCity, [int]$ttl, [int]$retry)
$script:logs = @(); $script:saved = @()
function Write-WxLog([string]$m) { $script:logs += $m }
function Save-Loc($l) { $script:saved += [string]$l.city }
function Load-Loc { if ($cacheCity) { return @{ city = $cacheCity; lat = 30.1; lon = 120.2; src = 'windows+bigdatacloud' } } else { return $null } }
function Resolve-Loc { if ($resolveCity) { return @{ city = $resolveCity; lat = 23.1; lon = 113.3; src = 'windows+nominatim' } } else { return $null } }
function Merge-StableCity($prev, $cur) { return $cur }
$LOC_TTL = $ttl; $LOC_RETRY = $retry
$DEFAULT_LOC = @{ city = '北京'; lat = 39.911; lon = 116.395; src = 'default' }
Invoke-Expression $codeBlock
return [pscustomobject]@{ Loc = $loc.city; LocAt = $locAt; Logs = @($script:logs); Saved = @($script:saved) }
'@)

    $rA = & $probe $block '深圳' '' $ttl $retry
    if (@($rA.Logs).Count -ne 1) { throw ('形态一（解析失败退回缓存）日志不是 1 行（实际 ' + @($rA.Logs).Count + ' 行：' + (@($rA.Logs) -join ' | ') + '）') }
    if ($rA.Logs[0] -notmatch 'using cache') { throw ('形态一日志不是 using cache：' + $rA.Logs[0]) }
    if ($rA.Loc -ne '深圳') { throw ('形态一没保留缓存城市：' + $rA.Loc) }
    if (@($rA.Saved).Count -ne 1) { throw ('形态一应当刷新一次缓存 ts（Save-Loc 调了 ' + @($rA.Saved).Count + ' 次）') }
    $ageA = ([DateTime]::UtcNow - $rA.LocAt).TotalSeconds
    if ($ageA -gt $ttl) { throw ('形态一 $locAt 落到判据之外（age ' + [math]::Round($ageA, 1) + 's > TTL ' + $ttl + 's）—— 下一轮就会立刻重解析') }
    $winA = $ttl - $ageA
    if ($winA -gt $retry + 2 -or $winA -le 0) { throw ('形态一重试窗口约 ' + [math]::Round($winA, 1) + ' 秒才打开（应约 LOC_RETRY=' + $retry + ' 秒）') }

    $rB = & $probe $block '北京' '广州' $ttl $retry
    if (@($rB.Logs).Count -ne 1) { throw ('形态二（解析成功）日志不是 1 行（实际 ' + @($rB.Logs).Count + ' 行：' + (@($rB.Logs) -join ' | ') + '）') }
    if ($rB.Logs[0] -notmatch '^loc: 广州 \(.*\) via windows\+nominatim$') { throw ('形态二没打成功日志（带真实城市与来源）：' + $rB.Logs[0]) }
    if ($rB.Loc -ne '广州') { throw ('形态二没采用新解析的城市：' + $rB.Loc) }
    if (@($rB.Saved).Count -ne 1) { throw ('形态二应当 Save-Loc 一次（实际 ' + @($rB.Saved).Count + ' 次）') }
    $ageB = ([DateTime]::UtcNow - $rB.LocAt).TotalSeconds
    if ($ageB -lt 0 -or $ageB -gt 5) { throw ('形态二 $locAt 不是本次启动时刻（age ' + [math]::Round($ageB, 1) + 's）—— 正常轮到 TTL 后再解析') }

    $rC = & $probe $block '' '' $ttl $retry
    if (@($rC.Logs).Count -ne 1) { throw ('形态三（全失败退回默认）日志不是 1 行（实际 ' + @($rC.Logs).Count + ' 行：' + (@($rC.Logs) -join ' | ') + '）') }
    if ($rC.Logs[0] -notmatch 'using default') { throw ('形态三日志不是 using default：' + $rC.Logs[0]) }
    if ($rC.Loc -ne '北京') { throw ('形态三没退回默认城市：' + $rC.Loc) }
    if ($rC.LocAt -ne [DateTime]::MinValue) { throw '形态三 $locAt 应当保持 MinValue（下一轮立刻重试）' }
    if (@($rC.Saved).Count -ne 0) { throw ('形态三不该 Save-Loc 默认值（实际 ' + @($rC.Saved).Count + ' 次）') }

    '静态两条 + 活体三形态：失败退回缓存时 300 秒后重试且不打成功日志、解析成功照旧记 via、全失败退回默认并立刻重试'
} -Hint '2026-12-30：启动时位置解析失败退回缓存后，日志里 using cache 紧跟一行 loc: … via …（像成功了），重试也要等满 900 秒'
