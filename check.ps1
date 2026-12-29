# 軟體更新檢查工具：只讀取資訊並產生報告，不會安裝、更新或移除任何東西。
# 相容 Windows PowerShell 5.1
param([switch]$NoOpen)
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# ---------- winget 表格解析（欄位依「顯示寬度」對齊，中文字佔 2 格） ----------
function Get-CharWidth([char]$c) {
    $n = [int]$c
    if (($n -ge 0x1100 -and $n -le 0x115F) -or ($n -ge 0x2E80 -and $n -le 0xA4CF) -or
        ($n -ge 0xAC00 -and $n -le 0xD7A3) -or ($n -ge 0xF900 -and $n -le 0xFAFF) -or
        ($n -ge 0xFE30 -and $n -le 0xFE6F) -or ($n -ge 0xFF00 -and $n -le 0xFF60) -or
        ($n -ge 0xFFE0 -and $n -le 0xFFE6)) { return 2 }
    return 1
}

function Split-Columns([string]$Line, [int[]]$Starts) {
    $cols = New-Object 'string[]' $Starts.Count
    $pos = 0; $idx = 0
    foreach ($ch in $Line.ToCharArray()) {
        while ($idx + 1 -lt $Starts.Count -and $pos -ge $Starts[$idx + 1]) { $idx++ }
        $cols[$idx] += $ch
        $pos += Get-CharWidth $ch
    }
    return ,@($cols | ForEach-Object { "$_".Trim() })
}

function ConvertFrom-WingetTable([string]$Text) {
    $lines = $Text -split "[\r\n]+"
    $starts = $null
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^-{10,}\s*$' -and $i -gt 0) {
            $starts = @(); $pos = 0; $prevSpace = $true
            foreach ($ch in $lines[$i - 1].ToCharArray()) {
                $isSpace = [char]::IsWhiteSpace($ch)
                if (-not $isSpace -and $prevSpace) { $starts += $pos }
                $prevSpace = $isSpace
                $pos += Get-CharWidth $ch
            }
            continue
        }
        if (-not $starts -or $starts.Count -lt 3) { continue }
        # 下一行若是分隔線，這行是新表格的標題
        if ($i + 1 -lt $lines.Count -and $lines[$i + 1] -match '^-{10,}\s*$') { continue }
        $c = Split-Columns $line $starts
        # 說明文字（非資料列）會在識別碼或版本欄露出馬腳
        if (-not $c[0] -or $c[1] -notmatch '^\S+$' -or $c[2] -notmatch '^([<>] )?\S+$') { continue }
        ,$c
    }
}

function Invoke-Winget([string[]]$Arguments) {
    $out = & winget @Arguments 2>&1 | Out-String -Width 4096
    [pscustomobject]@{ Text = $out; Code = $LASTEXITCODE }
}

$notes = New-Object System.Collections.Generic.List[string]
$okCodes = 0, -1978335189, -1978335212   # 成功／沒有可用更新／找不到套件

# ---------- 1. 應用程式 ----------
Write-Host '[1/3] 檢查應用程式更新 (winget) ...'
$apps = @(); $known = @(); $appOk = $false; $listOk = $false
if (Get-Command winget -ErrorAction SilentlyContinue) {
    $r = Invoke-Winget @('upgrade', '--include-unknown', '--source', 'winget', '--disable-interactivity')
    $apps = @(ConvertFrom-WingetTable $r.Text | Where-Object { $_.Count -ge 4 -and $_[3] -match '\d' } | ForEach-Object {
        [pscustomobject]@{ Name = $_[0]; Id = $_[1]; Current = $_[2]; Latest = $_[3] }
    })
    $appOk = ($apps.Count -gt 0) -or ($okCodes -contains $r.Code)
    if (-not $appOk) { $notes.Add("應用程式檢查失敗（winget 代碼 $($r.Code)），可能是網路或公司政策限制。") }

    $l = Invoke-Winget @('list', '--source', 'winget', '--disable-interactivity')
    $known = @(ConvertFrom-WingetTable $l.Text | ForEach-Object { $_[0] })
    $listOk = $known.Count -gt 0
} else {
    $notes.Add('找不到 winget，無法檢查應用程式。請從 Microsoft Store 安裝或更新「應用程式安裝程式」後再試。')
}

# ---------- 2. Windows Update ----------
Write-Host '[2/3] 檢查 Windows Update（可能需要幾分鐘）...'
$win = @(); $winOk = $false
try {
    $session = New-Object -ComObject Microsoft.Update.Session -ErrorAction Stop
    $result = $session.CreateUpdateSearcher().Search('IsInstalled=0 and IsHidden=0')
    $win = @($result.Updates | ForEach-Object {
        $kind = '系統／軟體'; if ($_.Type -eq 2) { $kind = '驅動程式' }
        if ($_.BrowseOnly) { $kind += '（選用）' }
        [pscustomobject]@{ Title = $_.Title; Kind = $kind; Severity = "$($_.MsrcSeverity)"
            KB = (@($_.KBArticleIDs | ForEach-Object { "KB$_" }) -join ', ') }
    })
    $winOk = ($result.ResultCode -eq 2) -or ($win.Count -gt 0)
    if ($result.ResultCode -ne 2) { $notes.Add("Windows Update 查詢未完整成功（結果代碼 $($result.ResultCode)），清單可能不完整。") }
} catch {
    $notes.Add("Windows Update 檢查失敗：$($_.Exception.Message)")
}

# ---------- 3. 無法自動檢查的軟體 ----------
Write-Host '[3/3] 盤點已安裝的軟體 ...'
$keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
try { $raw = @(Get-ItemProperty $keys -ErrorAction SilentlyContinue) }
catch {
    # 有損壞的登錄項目時改為逐筆讀取，只略過壞的那幾筆
    $bad = 0
    $raw = @(foreach ($k in @(Get-Item $keys -ErrorAction SilentlyContinue)) {
        try { Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop } catch { $bad++ }
    })
    $notes.Add("有 $bad 筆軟體登錄資料損壞無法讀取，清單可能少列這些軟體。")
}
$installed = @($raw |
    Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 -and -not $_.ParentKeyName } |
    ForEach-Object { [pscustomobject]@{ Name = "$($_.DisplayName)".Trim(); Version = "$($_.DisplayVersion)"; Publisher = "$($_.Publisher)" } } |
    Sort-Object Name, Version -Unique)
$manual = @()
if ($listOk) {
    $manual = @($installed | Where-Object {
        $n = $_.Name; $hit = $false
        foreach ($k in $known) {
            if ($k.EndsWith([string][char]0x2026)) {
                if ($n.StartsWith($k.Substring(0, $k.Length - 1), [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; break }
            } elseif ($n -eq $k) { $hit = $true; break }
        }
        -not $hit
    })
} else { $notes.Add('無法取得 winget 已安裝清單，因此沒有列出「需人工確認」的軟體。') }

# ---------- 報告 ----------
function E($s) { [System.Net.WebUtility]::HtmlEncode("$s") }
$now = Get-Date
$appNum = '無法檢查'; if ($appOk) { $appNum = $apps.Count }
$winNum = '無法檢查'; if ($winOk) { $winNum = $win.Count }
$manNum = '無法檢查'; if ($listOk) { $manNum = $manual.Count }

$appRows = ($apps | Sort-Object Name | ForEach-Object {
    $box = '無法勾選'; $idText = '識別碼不完整，請在軟體內更新'
    if ($_.Id -match '^[A-Za-z0-9][A-Za-z0-9._+-]{1,127}$') {
        # 目前版本不明的軟體，winget 需要加上 --include-unknown 才肯更新
        $unk = ''; if ($_.Current -notmatch '\d') { $unk = '1' }
        $box = "<input type=checkbox class=pick value=`"$($_.Id)`" data-unk=`"$unk`" aria-label=`"更新 $(E $_.Name)`">"
        $idText = "<code>$($_.Id)</code>"
    }
    "<tr><td>$box</td><td>$(E $_.Name)</td><td>$(E $_.Current)</td><td><b>$(E $_.Latest)</b></td><td>$idText</td></tr>" }) -join "`n"
if (-not $appRows) { $t = '沒有可更新的應用程式'; if (-not $appOk) { $t = '無法檢查，請看上方說明' }; $appRows = "<tr><td colspan=5>$t</td></tr>" }
$winRows = ($win | ForEach-Object { "<tr><td>$(E $_.Title)</td><td>$(E $_.Kind)</td><td>$(E $_.Severity)</td><td>$(E $_.KB)</td></tr>" }) -join "`n"
if (-not $winRows) { $t = '沒有待安裝的更新'; if (-not $winOk) { $t = '無法檢查，請看上方說明' }; $winRows = "<tr><td colspan=4>$t</td></tr>" }
$manRows = ($manual | ForEach-Object { "<tr><td>$(E $_.Name)</td><td>$(E $_.Version)</td><td>$(E $_.Publisher)</td></tr>" }) -join "`n"
$noteHtml = ''
if ($notes.Count) { $noteHtml = '<div class=note>' + (($notes | ForEach-Object { "<p>$(E $_)</p>" }) -join '') + '</div>' }

$js = @'
<script>{
const $ = i => document.getElementById(i), P = [...document.querySelectorAll('.pick')];
const cmd = b => 'winget upgrade --id ' + b.value + ' -e --source winget' + (b.dataset.unk ? ' --include-unknown' : '') +
  ($('silent').checked ? ' --silent' : '') + ($('agree').checked ? ' --accept-package-agreements --accept-source-agreements' : '');
const sel = () => P.filter(b => b.checked);
function draw() {
  const L = sel();
  $('gen').hidden = !L.length; $('cnt').textContent = '已勾選 ' + L.length + ' 套軟體'; $('msg').textContent = '';
  $('out').value = L.map(cmd).join('\n');
  $('all').checked = L.length > 0 && L.length === P.length; $('all').indeterminate = L.length > 0 && L.length < P.length;
}
// 批次檔只用英數字，避免不同語系的命令提示字元出現亂碼
function batch() {
  const L = sel(), o = ['@echo off', 'setlocal', 'set "FAILED="'];
  L.forEach((b, i) => o.push('echo.', 'echo [' + (i + 1) + '/' + L.length + '] ' + b.value, cmd(b),
    'if not "%errorlevel%"=="0" set "FAILED=%FAILED% ' + b.value + '"'));
  o.push('echo.', 'if defined FAILED (echo Not updated:%FAILED%) else (echo All updates completed.)', 'pause', '');
  return o.join('\r\n');
}
P.forEach(b => { b.onchange = draw; }); $('silent').onchange = $('agree').onchange = draw;
$('all').disabled = !P.length;
$('all').onchange = () => { const v = $('all').checked; P.forEach(b => { b.checked = v; }); draw(); };
$('copy').onclick = async () => {
  try { await navigator.clipboard.writeText($('out').value); }
  catch { $('out').select(); document.execCommand('copy'); }
  $('msg').textContent = '已複製，可貼到「終端機」執行';
};
$('save').onclick = () => {
  const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([batch()], { type: 'application/octet-stream' }));
  a.download = 'update-selected.bat'; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
  $('msg').textContent = '已產生 update-selected.bat，請到下載資料夾雙擊執行';
};
draw();
}</script>
'@

$html = @"
<!DOCTYPE html><html lang="zh-Hant"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>軟體更新檢查報告</title><style>
:root{color-scheme:light dark}
body{font:16px/1.6 "Microsoft JhengHei UI","Microsoft JhengHei",sans-serif;max-width:1080px;margin:32px auto;padding:0 20px;background:light-dark(#fff,#1b1d20);color:light-dark(#1d2329,#e6e8ea)}
h1{font-size:26px;margin:0}h2{font-size:19px;margin:36px 0 8px}.sub{color:light-dark(#5b6570,#a3abb3)}
.sum{display:flex;gap:40px;flex-wrap:wrap;margin:24px 0}.sum b{display:block;font-size:30px;line-height:1.2}
.wrap{overflow-x:auto}table{width:100%;border-collapse:collapse;font-size:15px}
th,td{text-align:left;padding:8px 12px 8px 0;border-bottom:1px solid light-dark(#dfe3e7,#3a3f45);vertical-align:top}
code{font-family:Consolas,monospace;font-size:14px;user-select:all}
.note{background:light-dark(#fff3d6,#4a3a12);padding:8px 16px;border-radius:6px}.note p{margin:4px 0}summary{cursor:pointer}
[hidden]{display:none!important}input[type=checkbox]{width:18px;height:18px;vertical-align:-3px;accent-color:#1f6feb}
#gen{margin-top:20px;padding:16px 20px;border:1px solid light-dark(#c5ccd3,#4a5057);border-radius:6px}#gen h3{margin:0 0 8px;font-size:17px}#gen label{display:block;margin:6px 0}
textarea{width:100%;box-sizing:border-box;margin:8px 0;padding:10px;font:14px/1.6 Consolas,monospace;white-space:pre;overflow-x:auto}
.btns{display:flex;flex-wrap:wrap;gap:10px;align-items:center}button{font:inherit;padding:8px 18px;border-radius:5px;border:1px solid light-dark(#8b949e,#6b737c);background:transparent;color:inherit;cursor:pointer}.main{background:#1f6feb;border-color:#1f6feb;color:#fff}
</style></head><body>
<h1>軟體更新檢查報告</h1><div class=sub>$(E $env:COMPUTERNAME)　$($now.ToString('yyyy-MM-dd HH:mm'))</div>
<div class=sum><div><b>$appNum</b>應用程式可更新</div><div><b>$winNum</b>Windows 更新待安裝</div><div><b>$manNum</b>需人工確認</div></div>
$noteHtml
<h2>應用程式</h2><p class=sub>勾選要更新的軟體，下方會自動產生對應的指令。</p>
<div class=wrap><table><tr><th><input type=checkbox id=all aria-label="全部勾選"><th>名稱<th>目前版本<th>最新版本<th>識別碼</tr>$appRows</table></div>
<div id=gen hidden><h3 id=cnt aria-live=polite></h3>
<label><input type=checkbox id=silent checked> 靜默安裝，盡量不顯示安裝畫面</label>
<label><input type=checkbox id=agree> 我同意所選軟體的授權條款，執行時不再逐一詢問</label>
<textarea id=out readonly rows=6 aria-label="更新指令"></textarea>
<div class=btns><button id=save class=main>下載批次檔</button><button id=copy>複製指令</button><span id=msg role=status></span></div>
<p class=sub>執行前請先存檔並關閉要更新的程式。過程中若出現「使用者帳戶控制」視窗，按「是」才會繼續。</p></div>
<h2>Windows Update</h2><p class=sub>到「設定 → Windows Update」安裝。</p>
<div class=wrap><table><tr><th>更新項目<th>類型<th>重要性<th>編號</tr>$winRows</table></div>
<h2>需人工確認</h2><p class=sub>這些軟體不在 winget 資料庫，或名稱對不上，無法判斷是否為最新版。請在軟體內或廠商網站確認。</p>
<details><summary>顯示清單</summary><div class=wrap><table><tr><th>名稱<th>目前版本<th>發行者</tr>$manRows</table></div></details>
$js
</body></html>
"@

$name = '更新報告_' + $now.ToString('yyyyMMdd_HHmmss')
$dir = Join-Path $PSScriptRoot '報告'
try { New-Item -ItemType Directory -Force $dir -ErrorAction Stop | Out-Null }
catch { $dir = [System.IO.Path]::GetTempPath() }
$htmlPath = Join-Path $dir "$name.html"
[System.IO.File]::WriteAllText($htmlPath, $html, (New-Object System.Text.UTF8Encoding $true))

$csv = @()
$csv += $apps | ForEach-Object { [pscustomobject]@{ 類別 = '應用程式可更新'; 名稱 = $_.Name; 目前版本 = $_.Current; 最新版本 = $_.Latest; 識別 = $_.Id } }
$csv += $win | ForEach-Object { [pscustomobject]@{ 類別 = 'Windows 更新'; 名稱 = $_.Title; 目前版本 = ''; 最新版本 = ''; 識別 = $_.KB } }
$csv += $manual | ForEach-Object { [pscustomobject]@{ 類別 = '需人工確認'; 名稱 = $_.Name; 目前版本 = $_.Version; 最新版本 = ''; 識別 = $_.Publisher } }
$csvText = (@($csv | Where-Object { $_ } | ConvertTo-Csv -NoTypeInformation) -join "`r`n")
[System.IO.File]::WriteAllText((Join-Path $dir "$name.csv"), $csvText, (New-Object System.Text.UTF8Encoding $true))

Write-Host ''
Write-Host "應用程式可更新：$appNum　Windows 更新：$winNum　需人工確認：$manNum"
Write-Host "報告位置：$htmlPath"
if (-not $NoOpen) { Invoke-Item $htmlPath }
