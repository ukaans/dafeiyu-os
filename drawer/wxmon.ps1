param(
    [int]$Interval = 300
)
$mtx = New-Object System.Threading.Mutex($false, 'Global\DesktopPage_wxmon')
if (-not $mtx.WaitOne(0)) { exit 0 }
$pidFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\wxmon.pid'
$hbFile  = Join-Path $env:LOCALAPPDATA 'DesktopPage\wxmon.hb'

function Write-WxHb {
    # 心跳（2026-11-24 新增，2026-12-02 提前到启动那一刻）：ensure-all 靠「pid 在 + 心跳新鲜」
    # 区分「活着」与「卡在某个调用里」（实测那次 wxmon 进程还在、wx-data.js 12 小时没写）。
    # 为什么必须在第一轮取数之前先写一次：启动要先定位 —— 系统定位 8s + 反查 6s/8s + IP 三家，
    # 全失手时能拖到 40 秒以上，这段窗口里**进程已经起来了但一份心跳都没有**，于是
    #   · verify.ps1 直接判「心跳文件不存在 → 自愈也没成功」（实测 2026-12-02 02:12，进程明明正常）；
    #   · ensure-all 的 $spAge 是 -1，两个分支都不进 —— 真卡死在首次定位里反而永远没人管。
    # 先写一次就把这两件事一起收掉：pid 还在 = 心跳至少有一份，之后每轮刷新。
    try {
        [System.IO.File]::WriteAllText($hbFile + '.tmp',
            ("ts=" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + "`r`n"),
            (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath ($hbFile + '.tmp') -Destination $hbFile -Force
    } catch { }
}
[System.IO.File]::WriteAllText($pidFile, "$PID")
Write-WxHb          # 先写心跳再出网：首次定位最长 40 秒
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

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
$outFile = Join-Path $dir 'wx-data.js'
$tmpFile = Join-Path $dir 'wx-data.tmp'

function Get-WmoText([int]$code) {
    switch ($code) {
        0  { '晴' }
        1  { '晴间多云' }
        2  { '多云' }
        3  { '阴' }
        45 { '有雾' }
        48 { '雾凇' }
        51 { '毛毛雨' }
        53 { '小雨夹雾' }
        55 { '细雨' }
        56 { '冻雨' }
        57 { '强冻雨' }
        61 { '小雨' }
        63 { '中雨' }
        65 { '大雨' }
        66 { '冻雨' }
        67 { '强冻雨' }
        71 { '小雪' }
        73 { '中雪' }
        75 { '大雪' }
        77 { '米雪' }
        80 { '阵雨' }
        81 { '强阵雨' }
        82 { '暴雨' }
        85 { '阵雪' }
        86 { '强阵雪' }
        95 { '雷阵雨' }
        96 { '雷阵雨伴冰雹' }
        99 { '强雷暴冰雹' }
        default { '未知' }
    }
}

function Get-Dress([double]$t) {
    if ($t -ge 30) { return '短袖 · 注意防晒' }
    if ($t -ge 26) { return '短袖 / 薄衫' }
    if ($t -ge 22) { return '长袖衬衫' }
    if ($t -ge 18) { return '薄外套' }
    if ($t -ge 14) { return '外套 + 长袖' }
    if ($t -ge 9)  { return '厚外套 / 毛衣' }
    if ($t -ge 3)  { return '大衣 / 加绒' }
    return '羽绒服'
}

function ConvertTo-JsString([string]$s) {
    if ($null -eq $s) { return '' }
    return ($s -replace '\\', '\\\\' -replace "'", "\'" -replace "`r", ' ' -replace "`n", ' ')
}

# ---------------------------------------------------------------
# 位置解析（2026-11-14 修复）
# 原来只在进程启动时解析一次：换城市 / 挂代理 / 开机那一刻定位失败之后，
# 城市会一直停在启动时那个（失败时甚至是写死的「北京」），天气也跟着查错地方。
# 现在：多家 HTTPS 服务按顺序兜底 → 结果缓存到 wx-loc.json（带时间戳）
#      → 每 $LOC_TTL 秒重解析一次；全部失败就保留上次结果，绝不覆盖成北京。
# ---------------------------------------------------------------
$locFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\wx-loc.json'
$wxLogFile = Join-Path $env:LOCALAPPDATA 'DesktopPage\wxmon.log'
$LOC_TTL = 900           # 位置多久重解析一次（秒）
$LOC_RETRY = 300         # 重解析失败后多久再试（秒）
$WIN_TIMEOUT = 8         # 等 Windows 定位结果的秒数
$DEFAULT_LOC = @{ city = '北京'; lat = 39.911; lon = 116.395; src = 'default' }

function Write-WxLog([string]$msg) {
    try {
        if ((Test-Path -LiteralPath $wxLogFile) -and ((Get-Item -LiteralPath $wxLogFile).Length -gt 256KB)) {
            Move-Item -LiteralPath $wxLogFile -Destination ($wxLogFile + '.1') -Force
        }
        $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $msg + "`r`n"
        [System.IO.File]::AppendAllText($wxLogFile, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}


function Get-IpLocJson([string]$url) {
    Invoke-RestMethod -TimeoutSec 12 -Uri $url -Headers @{ 'User-Agent' = 'DesktopPage/1.0' }
}

function Resolve-IpLoc {
    # 1) ipwho.is：HTTPS 免费、支持中文城市名、一次给全经纬度
    try {
        $r = Get-IpLocJson 'https://ipwho.is/?lang=zh-CN'
        if ($r.success -and $r.city -and $r.latitude -and $r.longitude) {
            return @{ city = [string]$r.city; lat = [double]$r.latitude; lon = [double]$r.longitude; src = 'ipwho.is' }
        }
    } catch { }
    # 2) ipinfo.io：英文城市名 + "lat,lon"
    try {
        $r = Get-IpLocJson 'https://ipinfo.io/json'
        if ($r.city -and $r.loc) {
            $xy = ([string]$r.loc) -split ','
            if ($xy.Count -eq 2) {
                return @{ city = [string]$r.city; lat = [double]$xy[0]; lon = [double]$xy[1]; src = 'ipinfo.io' }
            }
        }
    } catch { }
    # 3) ip-api.com 免费版只给 HTTP（HTTPS 会 403），最后兜底
    try {
        $r = Get-IpLocJson 'http://ip-api.com/json/?fields=status,city,regionName,lat,lon&lang=zh-CN'
        if ($r.status -eq 'success' -and $r.lat) {
            $c = ''
            if ($r.city) { $c = [string]$r.city }
            elseif ($r.regionName) { $c = [string]$r.regionName }
            if ($c) { return @{ city = $c; lat = [double]$r.lat; lon = [double]$r.lon; src = 'ip-api.com' } }
        }
    } catch { }
    return $null
}

function Get-WinLoc {
    # Windows 定位服务（GeoCoordinateWatcher）。比 IP 准得多（本机实测 2 秒出坐标、精度 76m），
    # 但它依赖两件事：①「设置 → 隐私 → 定位」开着；②「让桌面应用访问你的位置」= Allow
    #（本机 HKCU/HKLM 的 CapabilityAccessManager\ConsentStore\location 都是 Allow）。
    # 拿不到就返回 $null，由 IP 兜底 —— 绝不让一次失败把城市钉死在旧值上。
    try {
        if (-not ('System.Device.Location.GeoCoordinateWatcher' -as [type])) { Add-Type -AssemblyName System.Device }
        $w = New-Object System.Device.Location.GeoCoordinateWatcher
        $w.Start()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fix = $null
        while ($sw.Elapsed.TotalSeconds -lt $WIN_TIMEOUT) {
            $pos = $w.Position
            if ($pos -and $pos.Location -and -not $pos.Location.IsUnknown) { $fix = $pos.Location; break }
            Start-Sleep -Milliseconds 300
        }
        $perm = [string]$w.Permission
        $st = [string]$w.Status
        $w.Stop()
        if ($fix) {
            return @{ lat = [double]$fix.Latitude; lon = [double]$fix.Longitude; src = 'windows'; perm = $perm; status = $st }
        }
        Write-WxLog ('winloc: no fix (permission=' + $perm + ' status=' + $st + ')')
        return $null
    } catch {
        Write-WxLog ('winloc: failed ' + $_.Exception.Message)
        return $null
    }
}

function Get-CityFromNominatim([double]$la, [double]$lo) {
    # OpenStreetMap Nominatim：免费、无 key，要求带 UA、<=1 次/秒（我们最多 15 分钟一次，远低于限制）。
    # 本机实测常年不可用（2026-12-01 前一整夜连续 20+ 轮全是 12s「操作超时」），
    # 所以它只能当**第一选择**，不能当唯一选择 —— 否则下面的坐标永远换不出城市名。
    #
    # 熔断（2026-12-03）：12-01 起它在本机 **每一轮都失败**（wxmon.log 里每 15 分钟一行
    #   `reverse-geo(nominatim) failed: 操作超时`，三天一次没成）。代价是每轮白等 6 秒，
    #   还把 `weather: fetch failed` 这类真信号埋在几百行同款噪音里。
    #   连续失败 3 次 → 停 60 分钟（这段时间连请求都不发，直接返回空串，由第二家接管），
    #   到点只放**一次**探测；拿到响应就复位（哪怕解析不出城市名 —— 那是坐标的问题，
    #   不是服务的问题），网络恢复不需要重启进程。跳过的轮次不打日志。
    #   两个阈值写在函数里而不是文件头常量：STA-025 要把它整段取出来跑活体。
    if (-not $script:nomTrip) { $script:nomTrip = 3 }
    if (-not $script:nomCool) { $script:nomCool = 60 }
    if ($script:nomFails -isnot [int]) { $script:nomFails = 0 }
    if ($script:nomSkipUntil -isnot [datetime]) { $script:nomSkipUntil = [DateTime]::MinValue }
    if ((Get-Date) -lt $script:nomSkipUntil) { return '' }
    try {
        $u = "https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=$la&lon=$lo&accept-language=zh-CN&zoom=10"
        $r = Invoke-RestMethod -TimeoutSec 6 -Uri $u -Headers @{ 'User-Agent' = 'DesktopPage/1.0 (desktop drawer weather)' }
        # 能拿到响应就说明服务可达 —— 复位熔断，别让几小时前的失败继续按住它
        $script:nomFails = 0
        $script:nomSkipUntil = [DateTime]::MinValue
        $city = ''
        # 中文结果里 address.city 常是「区」（天河区），真正的市藏在 display_name（…, 广州市, 广东省, …）
        if ($r.display_name) {
            foreach ($part in ([string]$r.display_name -split ',\s*')) {
                if ($part -match '市$') { $city = $part; break }
            }
        }
        if (-not $city -and $r.address) {
            foreach ($k in @('city', 'town', 'county', 'state')) {
                $v = $r.address.$k
                if ($v) { $city = [string]$v; break }
            }
        }
        if (-not $city -and $r.name) { $city = [string]$r.name }
        if ($city) { return ($city -replace '市$', '') }
        return ''
    } catch {
        $script:nomFails = $script:nomFails + 1
        if ($script:nomFails -ge $script:nomTrip) {
            $script:nomSkipUntil = (Get-Date).AddMinutes($script:nomCool)
            Write-WxLog ('reverse-geo(nominatim) failed ' + $script:nomFails + ' in a row: ' + $_.Exception.Message + ' -- skip ' + $script:nomCool + ' min')
        } else {
            Write-WxLog ('reverse-geo(nominatim) failed: ' + $_.Exception.Message)
        }
        return ''
    }
}

function Get-CityFromBdc([double]$la, [double]$lo) {
    # BigDataCloud 的 reverse-geocode-client：无 key、不挑 UA，本机实测 0.7s 返回中文（city=广州市）。
    # 存在的理由：Nominatim 一旦不可达，「Windows 定位拿到坐标 -> 换不出城市名 -> 退回 IP 定位」
    # 就变成**永久**状态 —— 系统定位这条最准的路等于白拿，城市只能来自 IP（11-14 实测 IP=香港、
    # 系统定位=广州，差着一千多公里）。日志里只会剩一行 `winloc: got fix but reverse-geo gave no city`。
    try {
        $u = "https://api.bigdatacloud.net/data/reverse-geocode-client?latitude=$la&longitude=$lo&localityLanguage=zh"
        $r = Invoke-RestMethod -TimeoutSec 8 -Uri $u -Headers @{ 'User-Agent' = 'DesktopPage/1.0 (desktop drawer weather)' }
        $city = ''
        if ($r.city) { $city = [string]$r.city }
        elseif ($r.locality) { $city = [string]$r.locality }
        if (-not $city -and $r.principalSubdivision) { $city = [string]$r.principalSubdivision }
        if ($city) { return ($city -replace '市$', '' -replace '省$', '') }
        return ''
    } catch {
        Write-WxLog ('reverse-geo(bigdatacloud) failed: ' + $_.Exception.Message)
        return ''
    }
}

function Get-CityFromLatLon([double]$la, [double]$lo) {
    # 两家按顺序试：Nominatim（OSM 官方、覆盖最好）-> BigDataCloud（本机可用、亚秒级）。
    # 顺序不能反：Nominatim 一般能落到「市」这一级，BigDataCloud 在部分坐标上只到区/省。
    # 返回 @{ city; src } 或 $null —— src 必须诚实：日志里那行 `via …` 是排障唯一的入口，
    # 2026-12-01 之前它写死成 'windows+nominatim'，而实际可能一次都没走通 Nominatim。
    $c = Get-CityFromNominatim $la $lo
    if ($c) { return @{ city = $c; src = 'nominatim' } }
    $c = Get-CityFromBdc $la $lo
    if ($c) { return @{ city = $c; src = 'bigdatacloud' } }
    return $null
}

function Test-SamePlace($a, $b) {
    # 「同一个地方」的判据：经纬度各差 < 0.35°（约 30~40 km）。
    # 存在的理由只有一个 —— 把「换了个城市」与「同一个城市换了个名字」分开：
    # 前者必须让面板跟着变；后者只会让地名在中文/英文之间来回跳
    #（wxmon.log 2026-12-01 22:31 `北京 -> Beijing via ipinfo.io`，22:47 又 `Beijing -> 北京`）。
    if (-not $a -or -not $b) { return $false }
    try {
        $dlat = [math]::Abs([double]$a.lat - [double]$b.lat)
        $dlon = [math]::Abs([double]$a.lon - [double]$b.lon)
    } catch { return $false }
    return (($dlat -lt 0.35) -and ($dlon -lt 0.35))
}

function Merge-StableCity($old, $new) {
    # 名称稳定器（2026-12-02）：位置没变就沿用旧名，坐标与来源换成最新那一份。
    #   为什么不「一律信新名」：面板是中文界面，而 ipinfo.io 只给英文名 —— 系统定位或反查
    #   偶发失手的那些轮次里城市会被写成 Beijing，15 分钟后第一个能给中文的源又改回北京，
    #   屏幕上的地名来回跳（比一直显示英文更糟：看着像定位坏了）。
    #   为什么不「整份沿用旧值」：坐标越新越准（Windows 定位实测 76m，IP 几十公里），
    #   天气就是按坐标取的 —— 名字稳定、坐标照更新，两边的代价都最小。
    #   真换了城市（坐标差 > 0.35°）一律采纳新值：稳定器只治「换名」，不许把「搬家」按住不动。
    if (-not $new) { return $null }
    if (-not $old) { return $new }
    if ($new.city -eq $old.city) { return $new }
    if (-not (Test-SamePlace $old $new)) { return $new }
    Write-WxLog ('loc: keep ' + $old.city + ' (' + $new.city + ' via ' + $new.src + ', same place, name held)')
    $new.city = $old.city
    return $new
}

function Resolve-Loc {
    # 顺序：Windows 系统定位（准）→ IP 定位（兜底）。两边都失败返回 $null，调用方保留旧值。
    $w = Get-WinLoc
    if ($w) {
        $r = Get-CityFromLatLon $w.lat $w.lon
        if ($r) { return @{ city = $r.city; lat = $w.lat; lon = $w.lon; src = ('windows+' + $r.src) } }
        Write-WxLog 'winloc: got fix but reverse-geo gave no city, fallback to IP'
    }
    return Resolve-IpLoc
}
function Save-Loc($l) {
    try {
        $o = [ordered]@{
            ts   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            city = $l.city; lat = $l.lat; lon = $l.lon; src = $l.src
        }
        # 2026-12-20：tmp + 原子覆盖 —— 原来直写是先截空再写，撞上 Load-Loc 读到空/半截就当没缓存；
        # -ErrorAction Stop 不能省（本脚本 $ErrorActionPreference 是 SilentlyContinue）
        $tmpLoc = $locFile + '.tmp'
        [System.IO.File]::WriteAllText($tmpLoc, (ConvertTo-Json $o -Compress), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmpLoc -Destination $locFile -Force -ErrorAction Stop
    } catch { }
}

function Load-Loc {
    try {
        if (-not (Test-Path -LiteralPath $locFile)) { return $null }
        $o = [System.IO.File]::ReadAllText($locFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if (-not $o.city -or -not $o.lat -or -not $o.lon) { return $null }
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$o.ts
        # 太旧（超过 2 个周期）就当没有：宁可重解析，也不拿半年前的缓存当年底
        if ($age -lt 0 -or $age -gt ($LOC_TTL * 2)) { return $null }
        return @{ city = [string]$o.city; lat = [double]$o.lat; lon = [double]$o.lon; src = [string]$o.src }
    } catch { return $null }
}

function Get-WeatherUrl($l) {
    "https://api.open-meteo.com/v1/forecast?latitude=$($l.lat)&longitude=$($l.lon)" +
        "&current=temperature_2m,relative_humidity_2m,apparent_temperature,weather_code" +
        "&daily=precipitation_probability_max,temperature_2m_max,temperature_2m_min&forecast_days=1&timezone=Asia%2FShanghai"
}

$locPrev = Load-Loc
$loc = Resolve-Loc
$locAt = [DateTime]::UtcNow
$locFresh = [bool]$loc     # 本次启动是否真的解析成功（退回缓存 / 默认都算失败）
if ($loc) { $loc = Merge-StableCity $locPrev $loc }
if (-not $loc) {
    $loc = $locPrev
    if ($loc) {
        # 2026-12-30：启动解析失败、退回缓存这一支 —— 12-29 修 §8-68 只改了主循环那支，这里还留着两个洞：
        #   ① 重试窗口：$locAt 原来是 UtcNow，要等满 LOC_TTL=900 秒才重试，不是 LOC_RETRY=300 秒
        #      （与主循环失败分支同一判据：往回推 LOC_TTL-LOC_RETRY）；
        #   ② 日志：原来接着掉进下面「解析成功」的 else，多打一行 `loc: <城市> (lat,lon) via <源>`，
        #      和上一行 using cache 自相矛盾 —— 看日志的人会以为这次真解析成功了。
        # Save-Loc 只刷新缓存 ts（断网期间重启仍留着上次城市，不退回默认北京），不算解析成功。
        $locAt = [DateTime]::UtcNow.AddSeconds(-($LOC_TTL - $LOC_RETRY))
        Save-Loc $loc
        Write-WxLog ('loc: resolve failed at startup, using cache ' + $loc.city)
    }
}
if (-not $loc) {
    $loc = $DEFAULT_LOC
    $locAt = [DateTime]::MinValue      # 立刻在下一轮重试
    Write-WxLog 'loc: resolve failed at startup, using default; will retry'
} elseif ($locFresh) {
    Save-Loc $loc
    Write-WxLog ('loc: ' + $loc.city + ' (' + $loc.lat + ',' + $loc.lon + ') via ' + $loc.src)
}
$city = $loc.city
$weatherUrl = Get-WeatherUrl $loc

$lastOk = $null
# 启动时从上一份 wx-data.js 播种 lastOk（2026-11-13 实测教训）：
#   天气源不可达 + 进程刚重启时，lastOk 是空 → 失败分支没东西可写，
#   每一轮都静默跳过，wx-data.js 冻结在重启前的旧值上（那次冻了 35 小时）。
#   播种后失败分支照旧工作：每轮只刷新 ts、正文原样重写，upd 保持诚实（显示最后取到数据的时刻）。
#   只认自己生成的格式（头注释 + window.__WX = {），防止把别人写坏的内容当数据循环放大。
try {
    if ((Test-Path -LiteralPath $outFile) -and ((Get-Item -LiteralPath $outFile).Length -gt 0)) {
        $seed = [System.IO.File]::ReadAllText($outFile, [System.Text.Encoding]::UTF8)
        if ($seed -match '(?s)/\* generated by wxmon\.ps1 \*/\s*window\.__WX = \{') { $lastOk = $seed }
    }
} catch { }

# 写盘失败计数器 + 壁纸目录复核间隔（2026-11-30）：wxmon 300s 一轮，失败时每轮记一行就够，
# 不需要限流；目录复核是为了「Lively 换了一份副本」——旧目录还在、写还是成功的，只是没人读了。
$writeFailN = 0
# 取数失败计数器（2026-12-01）：失败分支只把 ts 刷一遍、正文原样重写 —— 这本身是对的
#（壁纸不会卡在旧值上），但它是**静默**的：天气源挂了三个小时，wxmon.log 一行不写，
# 而 wx-data.js 的 mtime 每 5 分钟照旧前进（RES-009 与 verify.ps1 都判健康），
# 屏幕上只有一个不再变化的 upd。所以：首失败必记、之后每 30 分钟记一行、恢复时记一次。
$weatherFailN = 0
$lastWxFailLog = [DateTime]::MinValue
$resolveEvery = 600
$nextResolve = (Get-Date).AddSeconds($resolveEvery)
# 启动即留痕（pid + 壁纸目录）：与 hwmon 同一套，「在往哪个目录写」不用猜
Write-WxLog ('start pid=' + $PID + ' dir=' + $dir)

while ($true) {
    # 一轮的「开工时刻」（2026-12-09 新增）：等待期睡着由下面的 wake gap 管，
    # 但「开工之后才睡着」的那一轮会把 $roundEnd 写成醒来之后的时刻，wake gap 就永远不出现 ——
    # 只有记下开工时刻，才分得清「这一轮跨过了睡眠」还是「它本来就慢」。
    $roundT0 = Get-Date
    # 壁纸目录复核：新目录必须真有 dsh.js 才切（解析兜底的 dsqq0001.ab1 在别的机器上可能不存在）
    if ((Get-Date) -ge $nextResolve) {
        $nextResolve = (Get-Date).AddSeconds($resolveEvery)
        $newDir = Resolve-WallpaperDir
        if ($newDir -and ($newDir -ne $dir) -and (Test-Path -LiteralPath (Join-Path $newDir 'dsh.js'))) {
            Write-WxLog ('dir: ' + $dir + ' -> ' + $newDir)
            $dir = $newDir
            $outFile = Join-Path $dir 'wx-data.js'
            $tmpFile = Join-Path $dir 'wx-data.tmp'
        }
    }
    # 到点重解析位置：换城市 / 挂代理 之后不用重启进程也能跟上；失败保留上次结果
    if (([DateTime]::UtcNow - $locAt).TotalSeconds -gt $LOC_TTL) {
        $nl = Resolve-Loc
        if ($nl) {
            $nl = Merge-StableCity $loc $nl
            if ($nl.city -ne $loc.city) { Write-WxLog ('loc: ' + $loc.city + ' -> ' + $nl.city + ' via ' + $nl.src) }
            $loc = $nl
            Save-Loc $loc
            $locAt = [DateTime]::UtcNow
        } else {
            # 2026-12-29：这里原来写成 AddSeconds($LOC_TTL - $LOC_RETRY)（+600）—— 把「下次再试」的
            # 时间点往后推，主循环判据 (UtcNow - locAt) > LOC_TTL 于是要等 600+900=1500 秒（约 25 分钟）
            # 才重试一次（wxmon.log 12-07 22:10:27 → 22:35:28 正好 1501s），而不是 LOC_RETRY=300 秒。
            # 往回推 $LOC_TTL - $LOC_RETRY（-600）：失败后 300 秒判据即成立，下一轮（≤300s）就重试。
            $locAt = [DateTime]::UtcNow.AddSeconds(-($LOC_TTL - $LOC_RETRY))
            Write-WxLog ('loc: resolve failed, keep ' + $loc.city)
        }
        $city = $loc.city
        $weatherUrl = Get-WeatherUrl $loc
    }

    $js = $null
    try {
        $w = Invoke-RestMethod -TimeoutSec 20 -Uri $weatherUrl
        $cur = $w.current
        $day = $w.daily
        $temp = [math]::Round([double]$cur.temperature_2m, 1)
        $feels = [math]::Round([double]$cur.apparent_temperature, 1)
        $hum = [int]$cur.relative_humidity_2m
        $code = [int]$cur.weather_code
        $cond = Get-WmoText $code
        $rain = 0
        if ($day -and $day.precipitation_probability_max) { $rain = [int]$day.precipitation_probability_max[0] }
        $tmin = $temp
        $tmax = $temp
        if ($day -and $day.temperature_2m_min) { $tmin = [math]::Round([double]$day.temperature_2m_min[0], 1) }
        if ($day -and $day.temperature_2m_max) { $tmax = [math]::Round([double]$day.temperature_2m_max[0], 1) }
        $dress = Get-Dress $feels
        $upd = (Get-Date).ToString('HH:mm')
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

        $js = "/* generated by wxmon.ps1 */`n" +
            "window.__WX = { ts: $ts, city: '$(ConvertTo-JsString $city)', temp: $temp, feels: $feels, hum: $hum, rain: $rain, cond: '$(ConvertTo-JsString $cond)', dress: '$(ConvertTo-JsString $dress)', tmin: $tmin, tmax: $tmax, upd: '$upd' };`n"
        $lastOk = $js
        if ($weatherFailN -gt 0) {
            Write-WxLog ('weather: recovered after ' + $weatherFailN + ' failed round(s)')
            $weatherFailN = 0
        }
    } catch {
        $weatherFailN++
        if ($weatherFailN -eq 1 -or ((Get-Date) - $lastWxFailLog).TotalMinutes -ge 30) {
            $lastWxFailLog = Get-Date
            Write-WxLog ('weather: fetch failed (n=' + $weatherFailN + '): ' + $_.Exception.Message + ' url=' + $weatherUrl)
        }
        # 取不到就用上次的数据重写一遍（保证 ts 变化，壁纸不会卡在旧值上）
        if ($lastOk) {
            $js = $lastOk -replace 'ts: \d+', ('ts: ' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
        } elseif ($weatherFailN -eq 1) {
            Write-WxLog 'weather: fetch failed and no cached payload - panel keeps the previous file'
        }
    }

    if ($js) {
        $wOk = $false
        try {
            [System.IO.File]::WriteAllText($tmpFile, $js, (New-Object System.Text.UTF8Encoding($false)))
            # -ErrorAction Stop 不能省：本脚本 $ErrorActionPreference 是 SilentlyContinue，
            # 不加它时 Move-Item 失败会被静默吞掉，看起来像「写成功了」（面板冻住却无一行日志）。
            Move-Item -LiteralPath $tmpFile -Destination $outFile -Force -ErrorAction Stop
            $wOk = $true
        } catch {
            Write-WxLog ('write failed: ' + $_.Exception.Message + ' file=' + $outFile)
        }
        if ($wOk) {
            if ($writeFailN -gt 0) {
                Write-WxLog ('write ok (recovered after ' + $writeFailN + ' failed round(s))')
                $writeFailN = 0
            }
        } else {
            $writeFailN++
        }
    }

    # 每轮写一次心跳（2026-11-24 新增）：ensure-all.ps1 靠「pid 在 + 心跳新鲜」区分
    # 「活着」与「卡在某个调用里」。实测那次 wxmon 进程还在、wx-data.js 12 小时没写 ——
    # 采样循环卡在一个没有超时的调用里（-TimeoutSec 管不到 DNS 解析），日志一行不写、
    # 天气面板冻在前一晚的温度上；只有心跳能让 2 分钟兜底巡检看出「它不动了」。
    Write-WxHb

    # 一轮「开工期间」机器睡了也要留痕（2026-12-09 实测）：休眠会冻结正在等的 HTTP 请求，
    # 醒来后这一轮带着超时结束，而下面的 $roundEnd 是「醒来之后」才赋的值 —— $gap 只剩几秒，
    # wake gap 那一行永远不会出现。当天 08:02 睡下、21:37 醒来那段 13.6 小时在 wxmon.log 里
    # 一个字都没有，旁边只有一条看起来像「天气源超时」的假故障。正常一轮最长约 40 秒
    #（系统定位 8s + 两家反查各 6~8s + 天气 20s），开工时长超过 120 秒就说明跨过了一次睡眠。
    $roundSpan = [int]((Get-Date) - $roundT0).TotalSeconds
    if ($roundSpan -gt 120) { Write-WxLog ('round span ' + $roundSpan + 's: machine slept mid-round, fetch failures above may be bogus') }

    # 睡到「墙钟上的截止时刻」，不再用 Start-Sleep -Seconds $Interval（2026-11-25 修复）：
    # 系统睡眠会冻结 Start-Sleep 的计时器，醒来后它还要把「剩余时间」睡完 —— 实测 00:21 睡下、
    # 12:31:49 唤醒，wx-data.js 到 12:34 才更新，天气面板在唤醒后两分半里显示的是昨晚的温度。
    # 改成每 5 秒看一眼墙钟：睡多久都不影响，唤醒后最多 5 秒就进入下一轮（RES-021 咬住）。
    $deadline = (Get-Date).AddSeconds($Interval)
    $roundEnd = Get-Date
    while ($true) {
        $left = ($deadline - (Get-Date)).TotalSeconds
        if ($left -le 0) { break }
        if ($left -gt 5) { Start-Sleep -Seconds 5 } else { Start-Sleep -Milliseconds 300 }
    }
    # 睡过头（合盖 / 睡眠 / 休眠）要留痕：否则「醒来数据是旧的」只能靠猜
    $gap = [int]((Get-Date) - $roundEnd).TotalSeconds
    if ($gap -gt ($Interval + 120)) { Write-WxLog ('wake gap ' + $gap + 's, refreshing now') }
}
