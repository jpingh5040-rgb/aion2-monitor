# AION2 掉线监控 + 微信推送 + 截图识别 (Server酱) v3
# v3: 去掉本地弹窗和响铃, 只微信推送; 启动时和每30分钟从 GitHub 检查更新, 有新版自动下载、备份旧版并重启。sendkey.txt 不会被覆盖。
# 截图识别: 窗口需平铺可见、不要最小化。画面长时间不动或长时间黑屏 = 疑似断线弹窗/登录界面/卡住。
# 用法: 先把所有 AION2 窗口开好, 再双击 start-monitor.bat
# 第一次运行会让你粘贴 SendKey, 只保存在本机同目录 sendkey.txt, 不要发给别人。切勿把 sendkey.txt 上传到 GitHub。
param(
  [int]$ExpectedCount = 0,
  [int]$IntervalSeconds = 20,
  [int]$AlertCooldownSeconds = 300,
  [switch]$NoAutoUpdate
)
$ScriptVersion = "3.0.0"
$UpdateUrl = "https://raw.githubusercontent.com/jpingh5040-rgb/aion2-monitor/main/AION2-monitor.ps1"
$UpdateCheckSeconds = 1800
$ErrorActionPreference = "SilentlyContinue"
$LogFile = Join-Path $PSScriptRoot "AION2-monitor.log"
$KeyFile = Join-Path $PSScriptRoot "sendkey.txt"
function Write-Log($msg) {
  $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
  Write-Host $line
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
}
# 读取或询问 SendKey
$SendKey = ""
if (Test-Path $KeyFile) { $SendKey = (Get-Content $KeyFile -Raw).Trim() }
if (-not $SendKey) {
  Write-Host "第一次运行: 请粘贴你的 Server酱 SendKey (以 SCT 开头), 然后按回车:"
  $SendKey = (Read-Host "SendKey").Trim()
  if ($SendKey) { Set-Content -Path $KeyFile -Value $SendKey -Encoding ASCII -NoNewline }
}
function Send-WeChat($title, $desp) {
  if (-not $SendKey) { Write-Log "没有 SendKey, 跳过微信推送"; return }
  try {
    $uri = "https://sctapi.ftqq.com/$SendKey.send"
    $body = @{ title = $title; desp = $desp }
    $r = Invoke-RestMethod -Uri $uri -Method Post -Body $body -TimeoutSec 15
    Write-Log "微信推送已发送: $title"
  } catch {
    Write-Log "微信推送失败: $($_.Exception.Message)"
  }
}
function Get-Aion2 {
  Get-Process | Where-Object {
    $_.ProcessName -match "AION2" -or $_.MainWindowTitle -match "AION2"
  }
}
function Send-Alert($msg, $title = "AION2 可能掉线") {
  # v3 起只微信推送, 不弹窗、不响铃 (远程查看)
  Write-Log "ALERT: $msg"
  Send-WeChat $title $msg
}

# ---- 自动更新 ----
$script:LastUpdateCheck = [DateTime]::MinValue
function Invoke-AutoUpdate {
  if ($NoAutoUpdate) { return }
  $script:LastUpdateCheck = Get-Date
  $tmpFile = "$PSCommandPath.new"
  try {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
    Invoke-WebRequest -Uri $UpdateUrl -OutFile $tmpFile -UseBasicParsing -TimeoutSec 20 -Headers @{ "Cache-Control" = "no-cache" }
    $content = Get-Content -Path $tmpFile -Raw -Encoding UTF8
    if (-not $content -or $content.Length -lt 2000) { throw "下载内容太短" }
    if ($content -notmatch 'AION2' -or $content -notmatch 'Send-WeChat') { throw "下载内容不像监控脚本" }
    if ($content -notmatch '\$ScriptVersion\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"') { throw "下载内容里没有版本号" }
    $remoteVersion = $Matches[1]
    if ([version]$remoteVersion -le [version]$ScriptVersion) {
      Write-Log "自动更新: 已是最新版 v$ScriptVersion"
      Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
      return
    }
    Write-Log "自动更新: 发现新版 v$remoteVersion (当前 v$ScriptVersion), 正在更新..."
    Copy-Item $PSCommandPath "$PSCommandPath.bak" -Force
    Move-Item $tmpFile $PSCommandPath -Force
    Send-WeChat "AION2 监控已自动更新" "已从 v$ScriptVersion 更新到 v$remoteVersion, 正在重启监控。电脑: $env:COMPUTERNAME"
    $args = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"", "-ExpectedCount", "$ExpectedCount", "-IntervalSeconds", "$IntervalSeconds", "-AlertCooldownSeconds", "$AlertCooldownSeconds")
    Start-Process powershell.exe -ArgumentList $args
    exit 0
  } catch {
    Write-Log "自动更新检查失败 (不影响监控, 下次再试): $($_.Exception.Message)"
    Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
  }
}

# ---- 截图识别 ----
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class WinRect {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
}
"@
$script:PrevSample = @{}   # PID -> 上次采样
$script:StaticCount = @{}  # PID -> 画面不动连续次数
$script:BlackCount = @{}   # PID -> 黑屏连续次数
$script:ShotAlertAt = @{}  # PID -> 上次截图告警时间
function Get-WindowSample($proc) {
  $h = $proc.MainWindowHandle
  if ($h -eq 0 -or [WinRect]::IsIconic($h)) { return $null }
  $rect = New-Object WinRect+RECT
  if (-not [WinRect]::GetWindowRect($h, [ref]$rect)) { return $null }
  $w = $rect.Right - $rect.Left; $hh = $rect.Bottom - $rect.Top
  if ($w -lt 100 -or $hh -lt 100) { return $null }
  $bmp = New-Object System.Drawing.Bitmap($w, $hh)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $g.CopyFromScreen($rect.Left, $rect.Top, 0, 0, (New-Object System.Drawing.Size($w, $hh)))
    # 只采窗口中间区域 (避开标题栏), 48x27 网格
    $samples = New-Object System.Collections.ArrayList
    $black = 0; $total = 0
    for ($iy = 0; $iy -lt 27; $iy++) {
      for ($ix = 0; $ix -lt 48; $ix++) {
        $x = [int]($w * (0.05 + 0.90 * $ix / 47))
        $y = [int]($hh * (0.08 + 0.87 * $iy / 26))
        $c = $bmp.GetPixel($x, $y)
        $v = [int]$c.R + [int]$c.G + [int]$c.B
        [void]$samples.Add($v)
        if ($v -lt 45) { $black++ }
        $total++
      }
    }
    return @{ Samples = $samples; BlackRatio = ($black / $total) }
  } catch { return $null } finally { $g.Dispose(); $bmp.Dispose() }
}
function Test-Screenshots($procs) {
  foreach ($proc in $procs) {
    $pid2 = $proc.Id
    $cur = Get-WindowSample $proc
    if ($null -eq $cur) { continue }
    # 黑屏判断
    if ($cur.BlackRatio -gt 0.85) { $script:BlackCount[$pid2] = 1 + [int]$script:BlackCount[$pid2] }
    else { $script:BlackCount[$pid2] = 0 }
    # 画面不动判断
    $prev = $script:PrevSample[$pid2]
    if ($null -ne $prev -and $prev.Count -eq $cur.Samples.Count) {
      $diff = 0.0
      for ($i = 0; $i -lt $cur.Samples.Count; $i++) { $diff += [Math]::Abs($cur.Samples[$i] - $prev[$i]) }
      $diff = $diff / $cur.Samples.Count
      if ($diff -lt 2.0) { $script:StaticCount[$pid2] = 1 + [int]$script:StaticCount[$pid2] }
      else { $script:StaticCount[$pid2] = 0 }
    }
    $script:PrevSample[$pid2] = $cur.Samples
    $reason = $null
    if ([int]$script:BlackCount[$pid2] -ge 4) { $reason = "窗口长时间黑屏 (约80秒以上), 疑似掉线/加载卡住" }
    elseif ([int]$script:StaticCount[$pid2] -ge 6) { $reason = "窗口画面约2分钟没变化, 疑似断线弹窗/停在登录界面/卡住" }
    if ($reason) {
      $last = $script:ShotAlertAt[$pid2]
      if ($null -eq $last -or ((Get-Date) - $last).TotalSeconds -ge $AlertCooldownSeconds) {
        Send-Alert "AION2 疑似掉线: PID $pid2 $reason。电脑: $env:COMPUTERNAME, 时间: $(Get-Date -Format 'HH:mm:ss')" "AION2 疑似掉线(截图)"
        $script:ShotAlertAt[$pid2] = Get-Date
      }
      # 告警后重置计数, 避免每轮重复判断
      $script:BlackCount[$pid2] = 0; $script:StaticCount[$pid2] = 0
    }
  }
}

Write-Log "AION2 监控 v$ScriptVersion 启动, 先检查更新..."
Invoke-AutoUpdate
$initial = @(Get-Aion2)
if ($ExpectedCount -le 0) { $ExpectedCount = $initial.Count }
if ($ExpectedCount -le 0) {
  Write-Log "启动时没找到 AION2 进程。请先打开游戏窗口, 再重新启动监控。"
  Read-Host "按回车退出"; exit 1
}
$knownPids = @($initial | ForEach-Object { $_.Id })
Write-Log "监控开始: 期望 $ExpectedCount 个, 当前 $($initial.Count) 个, PID: $($knownPids -join ',')"
Write-Log "关闭这个窗口即停止监控。日志: $LogFile"
Send-WeChat "AION2 监控已启动" "监控 v$ScriptVersion, 当前 $($initial.Count) 个窗口在运行。掉线时会在这里提醒你。电脑: $env:COMPUTERNAME"
$lastAlert = [DateTime]::MinValue
while ($true) {
  Start-Sleep -Seconds $IntervalSeconds
  $now = @(Get-Aion2)
  $nowPids = @($now | ForEach-Object { $_.Id })
  foreach ($p in $nowPids) { if ($knownPids -notcontains $p) { $knownPids += $p; Write-Log "发现新 AION2 进程 PID $p, 当前 $($now.Count) 个" } }
  if ($now.Count -gt $ExpectedCount) { $ExpectedCount = $now.Count }
  $missing = @($knownPids | Where-Object { $nowPids -notcontains $_ })
  $notResponding = @($now | Where-Object { $_.MainWindowHandle -ne 0 -and -not $_.Responding })
  Test-Screenshots $now
  if (((Get-Date) - $script:LastUpdateCheck).TotalSeconds -ge $UpdateCheckSeconds) { Invoke-AutoUpdate }
  if ($now.Count -lt $ExpectedCount -or $missing.Count -gt 0) {
    if (((Get-Date) - $lastAlert).TotalSeconds -ge $AlertCooldownSeconds) {
      Send-Alert "AION2 可能掉线: 期望 $ExpectedCount 个, 现在只剩 $($now.Count) 个。消失的 PID: $($missing -join ',')。电脑: $env:COMPUTERNAME, 时间: $(Get-Date -Format 'HH:mm:ss')"
      $lastAlert = Get-Date
    } else {
      Write-Log "仍异常: 期望 $ExpectedCount, 当前 $($now.Count), 消失 PID: $($missing -join ',')"
    }
  } elseif ($notResponding.Count -gt 0) {
    Write-Log "有窗口无响应 (可能卡住): PID $($notResponding.Id -join ',')"
  } else {
    Write-Log "正常: $($now.Count) 个 AION2 在运行"
  }
}
