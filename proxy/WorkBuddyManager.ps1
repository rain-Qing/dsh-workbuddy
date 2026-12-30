param(
    [switch]$Status,
    [switch]$Start,
    [switch]$Stop,
    [string]$GatewayDir
)

$ErrorActionPreference = 'Stop'
$script:ProxyDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:RepoDir = Split-Path -Parent $script:ProxyDir
if ($GatewayDir) {
    $script:GwDir = $GatewayDir
} elseif ($env:WB_GATEWAY_DIR) {
    $script:GwDir = $env:WB_GATEWAY_DIR
} else {
    $script:GwDir = Join-Path (Split-Path -Parent $script:RepoDir) 'workbuddy-gateway'
}
$script:NodeExe = 'C:\Program Files\nodejs\node.exe'
if (-not (Test-Path -LiteralPath $script:NodeExe)) {
    $cmd = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($cmd) { $script:NodeExe = $cmd.Source }
}
$script:PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $script:PowerShellExe)) { $script:PowerShellExe = 'powershell.exe' }

function Test-Http {
    param([string]$Url)
    try {
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
        return @{ Reachable = $true; Status = [int]$r.StatusCode; Body = [string]$r.Content }
    } catch {
        $resp = $_.Exception.Response
        if ($null -ne $resp) {
            $code = 0
            try { $code = [int]$resp.StatusCode } catch {}
            if ($code -eq 503 -or $code -eq 200) {
                return @{ Reachable = $true; Status = $code; Body = '' }
            }
        }
        return @{ Reachable = $false; Status = 0; Body = '' }
    }
}

function Get-ListeningPid {
    param([int]$Port)
    try {
        $c = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop | Select-Object -First 1
        if ($c) { return [int]$c.OwningProcess }
    } catch {}
    return 0
}

function Get-GatewayInfo {
    $h = Test-Http 'http://127.0.0.1:7863/healthz'
    return @{
        Running = $h.Reachable
        Status  = $h.Status
        Pid     = (Get-ListeningPid 7863)
    }
}

function Get-ProxyInfo {
    $h = Test-Http 'http://127.0.0.1:7864/health'
    $info = @{
        Running   = $h.Reachable
        Status    = $h.Status
        Pid       = (Get-ListeningPid 7864)
        Remaining = $null
        Today     = $null
    }
    if ($h.Reachable) {
        $c = Test-Http 'http://127.0.0.1:7864/credits/status'
        if ($c.Reachable -and $c.Body) {
            try {
                $j = $c.Body | ConvertFrom-Json
                if ($null -ne $j.remaining) { $info.Remaining = $j.remaining }
                if ($null -ne $j.todayCredits) { $info.Today = $j.todayCredits }
            } catch {}
        }
    }
    return $info
}

function Start-GatewaySvc {
    $g = Get-GatewayInfo
    if ($g.Running) { return @{ Ok = $true; Msg = '网关已在运行。' } }
    $desktop = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '^(WorkBuddy(-app)?|WorkBuddy AI|WorkBuddyAI(-app)?)\.exe$' -and $_.CommandLine -and $_.CommandLine -notmatch '--eval|--acp'
    }
    if ($desktop) {
        return @{ Ok = $false; Msg = 'WorkBuddy 桌面客户端正在运行，请先完全退出 WorkBuddy 再启动网关。' }
    }
    $exe = Join-Path $script:GwDir 'wb2api.exe'
    $cfg = Join-Path $script:GwDir 'config.json'
    if (-not (Test-Path -LiteralPath $exe)) { return @{ Ok = $false; Msg = "找不到 $exe" } }
    if (-not (Test-Path -LiteralPath $cfg)) { return @{ Ok = $false; Msg = "找不到 $cfg" } }
    foreach ($sub in 'data', 'logs', 'auths') {
        $d = Join-Path $script:GwDir $sub
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    }
    $out = Join-Path $script:GwDir 'logs\gateway.out.log'
    $err = Join-Path $script:GwDir 'logs\gateway.err.log'
    try {
        $p = Start-Process -FilePath $exe -ArgumentList @('-config', 'config.json') -WorkingDirectory $script:GwDir `
            -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
        $p.Id | Set-Content -LiteralPath (Join-Path $script:GwDir 'data\gateway.pid') -Encoding ASCII
    } catch {
        return @{ Ok = $false; Msg = '网关启动失败：' + $_.Exception.Message }
    }
    for ($i = 0; $i -lt 16; $i++) {
        Start-Sleep -Milliseconds 500
        $g = Get-GatewayInfo
        if ($g.Running) { return @{ Ok = $true; Msg = '网关已启动。' } }
    }
    $tail = ''
    try {
        if (Test-Path -LiteralPath $err) {
            $fs = [System.IO.File]::Open($err, 'Open', 'Read', 'ReadWrite')
            try {
                $sr = New-Object System.IO.StreamReader($fs)
                $tail = $sr.ReadToEnd()
                $sr.Dispose()
            } finally { $fs.Dispose() }
            $tail = ($tail -replace '\s+', ' ').Trim()
            if ($tail.Length -gt 150) { $tail = $tail.Substring($tail.Length - 150) }
        }
    } catch {}
    return @{ Ok = $false; Msg = ('网关启动超时。' + $tail).Trim() }
}

function Start-ProxySvc {
    $p = Get-ProxyInfo
    if ($p.Running) { return @{ Ok = $true; Msg = '积分代理已在运行。' } }
    $proxyMjs = Join-Path $script:ProxyDir 'proxy.mjs'
    if (-not (Test-Path -LiteralPath $proxyMjs)) {
        return @{ Ok = $false; Msg = "找不到代理脚本：$proxyMjs" }
    }
    $logOut = Join-Path $script:ProxyDir 'proxy.log'
    $logErr = Join-Path $script:ProxyDir 'proxy.err.log'
    try {
        Start-Process -FilePath $script:NodeExe -ArgumentList @($proxyMjs) -WorkingDirectory $script:ProxyDir `
            -WindowStyle Hidden -RedirectStandardOutput $logOut -RedirectStandardError $logErr | Out-Null
    } catch {
        return @{ Ok = $false; Msg = '积分代理启动失败：' + $_.Exception.Message }
    }
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Milliseconds 400
        $p = Get-ProxyInfo
        if ($p.Running) { return @{ Ok = $true; Msg = '积分代理已启动。' } }
    }
    $tail = ''
    try {
        if (Test-Path -LiteralPath $logErr) {
            $tail = (Get-Content -LiteralPath $logErr -Raw -ErrorAction SilentlyContinue)
            if ($tail) { $tail = ($tail -replace '\s+', ' ').Trim() }
            if ($tail.Length -gt 150) { $tail = $tail.Substring($tail.Length - 150) }
        }
    } catch {}
    return @{ Ok = $false; Msg = ('积分代理启动失败。' + $tail).Trim() }
}

function Stop-ProxySvc {
    $portPid = Get-ListeningPid 7864
    if (-not $portPid) { return @{ Ok = $true; Msg = '积分代理已停止。' } }
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$portPid" -ErrorAction SilentlyContinue
    if (-not $proc) { return @{ Ok = $true; Msg = '积分代理已停止。' } }
    if ($proc.Name -notmatch '^node(\.exe)?$' -or ([string]$proc.CommandLine) -notmatch 'proxy\.mjs') {
        return @{ Ok = $false; Msg = "端口 7864 被其他进程占用（$($proc.Name) #$portPid），已跳过。" }
    }
    try {
        Stop-Process -Id $portPid -Force -ErrorAction Stop
        Start-Sleep -Milliseconds 500
        return @{ Ok = $true; Msg = '积分代理已停止。' }
    } catch {
        return @{ Ok = $false; Msg = '停止积分代理失败：' + $_.Exception.Message }
    }
}

function Stop-GatewaySvc {
    $stopped = $false
    $portPid = Get-ListeningPid 7863
    if ($portPid) {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$portPid" -ErrorAction SilentlyContinue
        if ($proc -and $proc.Name -eq 'wb2api.exe') {
            try { Stop-Process -Id $portPid -Force -ErrorAction Stop; $stopped = $true }
            catch { return @{ Ok = $false; Msg = '停止网关失败：' + $_.Exception.Message } }
        } elseif ($proc) {
            return @{ Ok = $false; Msg = "端口 7863 被其他进程占用（$($proc.Name) #$portPid），已跳过。" }
        }
    }
    $pidFile = Join-Path $script:GwDir 'data\gateway.pid'
    if (Test-Path -LiteralPath $pidFile) {
        $stored = ''
        try { $stored = (Get-Content -LiteralPath $pidFile -Raw -ErrorAction SilentlyContinue) } catch {}
        if ($stored -and $stored.Trim() -match '^\d+$') {
            $sp = Get-Process -Id ([int]$stored.Trim()) -ErrorAction SilentlyContinue
            if ($sp -and $sp.ProcessName -eq 'wb2api') {
                try { Stop-Process -Id $sp.Id -Force -ErrorAction Stop; $stopped = $true } catch {}
            }
        }
        Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    }
    if ($stopped) { Start-Sleep -Milliseconds 500 }
    return @{ Ok = $true; Msg = '网关已停止。' }
}

function Start-AllServices {
    $g = Start-GatewaySvc
    if (-not $g.Ok) { return $g }
    $p = Start-ProxySvc
    if (-not $p.Ok) { return $p }
    return @{ Ok = $true; Msg = 'WorkBuddy 服务已启动。' }
}

function Stop-AllServices {
    $p = Stop-ProxySvc
    $g = Stop-GatewaySvc
    if (-not $p.Ok) { return $p }
    if (-not $g.Ok) { return $g }
    return @{ Ok = $true; Msg = 'WorkBuddy 服务已停止。' }
}

function Show-StatusText {
    $g = Get-GatewayInfo
    $p = Get-ProxyInfo
    if ($g.Running) {
        Write-Output "网关(7863): 运行中  PID=$($g.Pid)  HTTP=$($g.Status)"
    } else {
        Write-Output '网关(7863): 已停止'
    }
    if ($p.Running) {
        $extra = ''
        if ($null -ne $p.Remaining) { $extra += "  剩余积分=$($p.Remaining)" }
        if ($null -ne $p.Today) { $extra += "  今日消耗=$($p.Today)" }
        Write-Output "积分代理(7864): 运行中  PID=$($p.Pid)  HTTP=$($p.Status)$extra"
    } else {
        Write-Output '积分代理(7864): 已停止'
    }
}

if ($Status) {
    Show-StatusText
    exit 0
}
if ($Start) {
    $r = Start-AllServices
    if (-not $r.Ok) { Write-Error $r.Msg; exit 1 }
    Write-Output $r.Msg
    Show-StatusText
    exit 0
}
if ($Stop) {
    $r = Stop-AllServices
    if (-not $r.Ok) { Write-Error $r.Msg; exit 1 }
    Write-Output $r.Msg
    Show-StatusText
    exit 0
}

# ---------------- GUI ----------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Busy = $false
$script:ColorText = [System.Drawing.Color]::FromArgb(15, 23, 42)
$script:ColorMuted = [System.Drawing.Color]::FromArgb(100, 116, 139)
$script:ColorGreen = [System.Drawing.Color]::FromArgb(22, 163, 74)
$script:ColorRed = [System.Drawing.Color]::FromArgb(220, 38, 38)
$script:ColorBlue = [System.Drawing.Color]::FromArgb(37, 99, 235)
$script:ColorCard = [System.Drawing.Color]::White
$script:ColorBg = [System.Drawing.Color]::FromArgb(246, 248, 251)
$script:ColorLine = [System.Drawing.Color]::FromArgb(226, 232, 240)

$fontName = 'Microsoft YaHei UI'
try {
    $testFont = New-Object System.Drawing.Font($fontName, 9)
    $testFont.Dispose()
} catch {
    $fontName = 'Segoe UI'
}
function New-UIFont {
    param([single]$Size, [bool]$Bold = $false)
    $style = if ($Bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    return New-Object System.Drawing.Font($fontName, $Size, $style)
}

$script:FontTitle = New-UIFont 14 $true
$script:FontSub = New-UIFont 8.5 $false
$script:FontRow = New-UIFont 10 $true
$script:FontStatus = New-UIFont 9.5 $true
$script:FontDetail = New-UIFont 8.5 $false
$script:FontButton = New-UIFont 9.5 $true
$script:FontMsg = New-UIFont 8.5 $false

$form = New-Object System.Windows.Forms.Form
$form.Text = 'WorkBuddy 服务管理'
$form.ClientSize = New-Object System.Drawing.Size(430, 296)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
$form.MaximizeBox = $false
$form.BackColor = $script:ColorBg
$form.Font = New-UIFont 9 $false
$form.ImeMode = [System.Windows.Forms.ImeMode]::Disable
$form.ShowIcon = $true

$script:ReallyExit = $false
$script:InTrayHintShown = $false
$script:Restoring = $false
$script:Notify = New-Object System.Windows.Forms.NotifyIcon
$script:Notify.Icon = [System.Drawing.SystemIcons]::Application
$script:Notify.Text = 'WorkBuddy 服务管理'
$script:TrayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$itemOpen = $script:TrayMenu.Items.Add('打开主窗口')
$itemOpen.Add_Click({ & $script:ShowWindow })
$itemRefresh = $script:TrayMenu.Items.Add('刷新状态')
$itemRefresh.Add_Click({
    if ($script:Busy) { return }
    try { Update-View } catch {}
})
[void]$script:TrayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$itemExit = $script:TrayMenu.Items.Add('退出管理窗口（服务继续运行）')
$itemExit.Add_Click({
    $script:ReallyExit = $true
    try { $script:Notify.Visible = $false } catch {}
    $form.Close()
})
$script:Notify.ContextMenuStrip = $script:TrayMenu
$script:Notify.Add_DoubleClick({ & $script:ShowWindow })
$script:Notify.Visible = $true

$script:ShowWindow = {
    $script:Restoring = $true
    try {
        $form.ShowInTaskbar = $true
        if (-not $form.Visible) { $form.Show() }
        $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
        $form.Activate()
        $form.BringToFront()
        try { $form.ActiveControl = $null } catch {}
    } finally {
        $script:Restoring = $false
    }
    if (-not $script:Busy) { try { Update-View } catch {} }
}

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = 'WorkBuddy 服务'
$lblTitle.Font = $script:FontTitle
$lblTitle.ForeColor = $script:ColorText
$lblTitle.AutoSize = $true
$lblTitle.Location = New-Object System.Drawing.Point(22, 16)
$form.Controls.Add($lblTitle)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Text = '本地模型网关 + 积分代理 · 手动管理，不设开机自启'
$lblSub.Font = $script:FontSub
$lblSub.ForeColor = $script:ColorMuted
$lblSub.AutoSize = $true
$lblSub.Location = New-Object System.Drawing.Point(24, 46)
$form.Controls.Add($lblSub)

$pnlCard = New-Object System.Windows.Forms.Panel
$pnlCard.Location = New-Object System.Drawing.Point(20, 76)
$pnlCard.Size = New-Object System.Drawing.Size(390, 116)
$pnlCard.BackColor = $script:ColorCard
$pnlCard.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
$form.Controls.Add($pnlCard)

$lblGw = New-Object System.Windows.Forms.Label
$lblGw.Text = 'WorkBuddy 网关'
$lblGw.Font = $script:FontRow
$lblGw.ForeColor = $script:ColorText
$lblGw.AutoSize = $true
$lblGw.Location = New-Object System.Drawing.Point(14, 12)
$pnlCard.Controls.Add($lblGw)

$lblGwPort = New-Object System.Windows.Forms.Label
$lblGwPort.Text = '127.0.0.1:7863'
$lblGwPort.Font = $script:FontDetail
$lblGwPort.ForeColor = $script:ColorMuted
$lblGwPort.AutoSize = $true
$lblGwPort.Location = New-Object System.Drawing.Point(152, 15)
$pnlCard.Controls.Add($lblGwPort)

$lblGwStatus = New-Object System.Windows.Forms.Label
$lblGwStatus.Text = '● 检测中'
$lblGwStatus.Font = $script:FontStatus
$lblGwStatus.ForeColor = $script:ColorMuted
$lblGwStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$lblGwStatus.AutoSize = $false
$lblGwStatus.Size = New-Object System.Drawing.Size(110, 22)
$lblGwStatus.Location = New-Object System.Drawing.Point(264, 11)
$pnlCard.Controls.Add($lblGwStatus)

$lblGwDetail = New-Object System.Windows.Forms.Label
$lblGwDetail.Text = '正在检查…'
$lblGwDetail.Font = $script:FontDetail
$lblGwDetail.ForeColor = $script:ColorMuted
$lblGwDetail.AutoSize = $false
$lblGwDetail.AutoEllipsis = $true
$lblGwDetail.Size = New-Object System.Drawing.Size(356, 18)
$lblGwDetail.Location = New-Object System.Drawing.Point(14, 34)
$pnlCard.Controls.Add($lblGwDetail)

$line = New-Object System.Windows.Forms.Label
$line.AutoSize = $false
$line.BackColor = $script:ColorLine
$line.Size = New-Object System.Drawing.Size(360, 1)
$line.Location = New-Object System.Drawing.Point(14, 57)
$pnlCard.Controls.Add($line)

$lblPx = New-Object System.Windows.Forms.Label
$lblPx.Text = '积分代理'
$lblPx.Font = $script:FontRow
$lblPx.ForeColor = $script:ColorText
$lblPx.AutoSize = $true
$lblPx.Location = New-Object System.Drawing.Point(14, 66)
$pnlCard.Controls.Add($lblPx)

$lblPxPort = New-Object System.Windows.Forms.Label
$lblPxPort.Text = '127.0.0.1:7864'
$lblPxPort.Font = $script:FontDetail
$lblPxPort.ForeColor = $script:ColorMuted
$lblPxPort.AutoSize = $true
$lblPxPort.Location = New-Object System.Drawing.Point(152, 69)
$pnlCard.Controls.Add($lblPxPort)

$lblPxStatus = New-Object System.Windows.Forms.Label
$lblPxStatus.Text = '● 检测中'
$lblPxStatus.Font = $script:FontStatus
$lblPxStatus.ForeColor = $script:ColorMuted
$lblPxStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleRight
$lblPxStatus.AutoSize = $false
$lblPxStatus.Size = New-Object System.Drawing.Size(110, 22)
$lblPxStatus.Location = New-Object System.Drawing.Point(264, 65)
$pnlCard.Controls.Add($lblPxStatus)

$lblPxDetail = New-Object System.Windows.Forms.Label
$lblPxDetail.Text = '正在检查…'
$lblPxDetail.Font = $script:FontDetail
$lblPxDetail.ForeColor = $script:ColorMuted
$lblPxDetail.AutoSize = $false
$lblPxDetail.AutoEllipsis = $true
$lblPxDetail.Size = New-Object System.Drawing.Size(356, 18)
$lblPxDetail.Location = New-Object System.Drawing.Point(14, 88)
$pnlCard.Controls.Add($lblPxDetail)

$lblMsg = New-Object System.Windows.Forms.Label
$lblMsg.Text = ''
$lblMsg.Font = $script:FontMsg
$lblMsg.ForeColor = $script:ColorMuted
$lblMsg.AutoSize = $false
$lblMsg.AutoEllipsis = $true
$lblMsg.Size = New-Object System.Drawing.Size(390, 20)
$lblMsg.Location = New-Object System.Drawing.Point(22, 264)
$form.Controls.Add($lblMsg)

function Set-Msg {
    param([string]$Text, [string]$Kind = 'info')
    $lblMsg.Text = $Text
    $lblMsg.ForeColor = switch ($Kind) {
        'ok'    { $script:ColorGreen }
        'error' { $script:ColorRed }
        default { $script:ColorMuted }
    }
}

function Set-Buttons {
    $g = Get-GatewayInfo
    $p = Get-ProxyInfo
    $btnStart.Enabled = (-not $script:Busy) -and (-not ($g.Running -and $p.Running))
    $btnStop.Enabled = (-not $script:Busy) -and ($g.Running -or $p.Running)
    $btnRefresh.Enabled = (-not $script:Busy)
}

function Update-View {
    $g = Get-GatewayInfo
    $p = Get-ProxyInfo
    if ($g.Running) {
        $lblGwStatus.Text = '● 运行中'
        $lblGwStatus.ForeColor = $script:ColorGreen
        $lblGwDetail.Text = if ($g.Pid -gt 0) { "PID $($g.Pid) · 端口 7863 响应正常" } else { '端口 7863 响应正常' }
    } else {
        $lblGwStatus.Text = '● 已停止'
        $lblGwStatus.ForeColor = $script:ColorRed
        $lblGwDetail.Text = '端口 7863 未响应'
    }
    if ($p.Running) {
        $lblPxStatus.Text = '● 运行中'
        $lblPxStatus.ForeColor = $script:ColorGreen
        $bits = @()
        if ($p.Pid -gt 0) { $bits += "PID $($p.Pid)" }
        if ($null -ne $p.Remaining) { $bits += "剩余 $($p.Remaining) 积分" }
        if ($null -ne $p.Today) { $bits += "今日消耗 $($p.Today)" }
        $lblPxDetail.Text = ($bits -join ' · ')
        if (-not $lblPxDetail.Text) { $lblPxDetail.Text = '端口 7864 响应正常' }
    } else {
        $lblPxStatus.Text = '● 已停止'
        $lblPxStatus.ForeColor = $script:ColorRed
        $lblPxDetail.Text = '端口 7864 未响应'
    }
    if (-not $script:Busy) {
        $btnStart.Enabled = -not ($g.Running -and $p.Running)
        $btnStop.Enabled = $g.Running -or $p.Running
        $btnRefresh.Enabled = $true
    }
}

function New-ActionButton {
    param([string]$Text, [System.Drawing.Point]$Location, [System.Drawing.Size]$Size, [System.Drawing.Color]$Back, [System.Drawing.Color]$Fore)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Font = $script:FontButton
    $b.Location = $Location
    $b.Size = $Size
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $Back
    $b.ForeColor = $Fore
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    $b.ImeMode = [System.Windows.Forms.ImeMode]::Disable
    $b.TabStop = $false
    return $b
}

$btnStart = New-ActionButton '启动全部' (New-Object System.Drawing.Point(20, 208)) (New-Object System.Drawing.Size(112, 38)) $script:ColorBlue ([System.Drawing.Color]::White)
$form.Controls.Add($btnStart)

$btnStop = New-ActionButton '停止全部' (New-Object System.Drawing.Point(142, 208)) (New-Object System.Drawing.Size(112, 38)) ([System.Drawing.Color]::FromArgb(226, 232, 240)) $script:ColorText
$form.Controls.Add($btnStop)

$btnRefresh = New-ActionButton '刷新状态' (New-Object System.Drawing.Point(264, 208)) (New-Object System.Drawing.Size(112, 38)) ([System.Drawing.Color]::White) $script:ColorText
$btnRefresh.FlatAppearance.BorderSize = 1
$btnRefresh.FlatAppearance.BorderColor = $script:ColorLine
$form.Controls.Add($btnRefresh)

$btnStart.Add_Click({
    if ($script:Busy) { return }
    $script:Busy = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $btnStart.Enabled = $false; $btnStop.Enabled = $false; $btnRefresh.Enabled = $false
    Set-Msg '正在启动 WorkBuddy 服务…' 'info'
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $r = Start-AllServices
        if ($r.Ok) { Set-Msg $r.Msg 'ok' }
        else {
            Set-Msg $r.Msg 'error'
            [System.Windows.Forms.MessageBox]::Show($r.Msg, 'WorkBuddy 服务管理', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        }
    } catch {
        Set-Msg ('启动出错：' + $_.Exception.Message) 'error'
    } finally {
        $script:Busy = $false
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        Update-View
    }
})

$btnStop.Add_Click({
    if ($script:Busy) { return }
    $script:Busy = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $btnStart.Enabled = $false; $btnStop.Enabled = $false; $btnRefresh.Enabled = $false
    Set-Msg '正在停止 WorkBuddy 服务…' 'info'
    [System.Windows.Forms.Application]::DoEvents()
    try {
        $r = Stop-AllServices
        if ($r.Ok) { Set-Msg $r.Msg 'ok' }
        else {
            Set-Msg $r.Msg 'error'
            [System.Windows.Forms.MessageBox]::Show($r.Msg, 'WorkBuddy 服务管理', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
        }
    } catch {
        Set-Msg ('停止出错：' + $_.Exception.Message) 'error'
    } finally {
        $script:Busy = $false
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        Update-View
    }
})

$btnRefresh.Add_Click({
    if ($script:Busy) { return }
    $script:Busy = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    Set-Msg ('已刷新状态（' + (Get-Date -Format 'HH:mm:ss') + '）') 'info'
    [System.Windows.Forms.Application]::DoEvents()
    try { Update-View } finally {
        $script:Busy = $false
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
})

$form.Add_Resize({
    if ($script:ReallyExit -or $script:Restoring) { return }
    if ($form.Visible -and $form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
        $form.Hide()
        $form.ShowInTaskbar = $false
        if (-not $script:InTrayHintShown) {
            $script:InTrayHintShown = $true
            try {
                $script:Notify.ShowBalloonTip(1500, 'WorkBuddy 服务管理', '已最小化到系统托盘，服务继续运行。', [System.Windows.Forms.ToolTipIcon]::Info)
            } catch {}
        }
    }
})
$form.Add_Shown({
    try { $form.ActiveControl = $null } catch {}
    try { Update-View } catch {}
})
$form.Add_FormClosed({
    try { $script:Notify.Visible = $false; $script:Notify.Dispose() } catch {}
    try { $script:TrayMenu.Dispose() } catch {}
})

if ($env:WB_MANAGER_AUTOCLOSE_MS -match '^\d+$' -and [int]$env:WB_MANAGER_AUTOCLOSE_MS -gt 0) {
    $script:TestTimer = New-Object System.Windows.Forms.Timer
    $script:TestTimer.Interval = [int]$env:WB_MANAGER_AUTOCLOSE_MS
    $script:TestTimer.Add_Tick({
        $script:TestTimer.Stop()
        $form.Close()
    })
    $script:TestTimer.Start()
}

if ($env:WB_MANAGER_TRAY_TEST_MS -match '^\d+$' -and [int]$env:WB_MANAGER_TRAY_TEST_MS -gt 0) {
    $script:TrayTestStage = 0
    $script:TrayTestLog = [string]$env:WB_MANAGER_TRAY_TEST_LOG
    $script:TrayTestTimer = New-Object System.Windows.Forms.Timer
    $script:TrayTestTimer.Interval = [int]$env:WB_MANAGER_TRAY_TEST_MS
    $script:TrayTestTimer.Add_Tick({
        $script:TrayTestTimer.Stop()
        if ($script:TrayTestStage -eq 0) {
            $script:TrayTestStage = 1
            $form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
            $script:TrayTestTimer.Interval = 900
            $script:TrayTestTimer.Start()
            return
        }
        if ($script:TrayTestStage -eq 1) {
            $script:TrayTestStage = 2
            $line = "tray: formVisible=$($form.Visible) taskbarVisible=$($form.ShowInTaskbar) state=$($form.WindowState) notifyVisible=$($script:Notify.Visible)"
            if ($script:TrayTestLog) { [System.IO.File]::AppendAllText($script:TrayTestLog, $line + "`r`n") }
            & $script:ShowWindow
            $line2 = "restored: formVisible=$($form.Visible) state=$($form.WindowState) taskbarVisible=$($form.ShowInTaskbar)"
            if ($script:TrayTestLog) { [System.IO.File]::AppendAllText($script:TrayTestLog, $line2 + "`r`n") }
            $script:TrayTestTimer.Interval = 900
            $script:TrayTestTimer.Start()
            return
        }
        $form.Close()
    })
    $script:TrayTestTimer.Start()
}

[System.Windows.Forms.Application]::Run($form)
