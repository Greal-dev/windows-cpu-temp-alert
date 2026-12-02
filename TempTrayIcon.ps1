#requires -Version 5.1
# TempTrayIcon : moniteur de température du processeur, en bloc texte sur la barre des tâches
# ou en icône de la zone de notification (WinForms NotifyIcon, icône dessinée en GDI+).
# Charge TempAlert.ps1 : fenêtre d'alerte de surchauffe et mode d'alimentation par paliers.

[CmdletBinding()]
param(
  [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
  [string]$LogPath    = (Join-Path $PSScriptRoot 'TempTrayIcon.log'),
  [string]$MutexName  = 'Local\TempTrayIcon',
  [string]$TestTempFile = ''   # test : fichier contenant une température simulée (°C)
)

$ErrorActionPreference = 'Stop'

function Write-Log {
  param([string]$Msg)
  $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
  Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

trap {
  Write-Log "TRAP: $($_.Exception.GetType().FullName) : $($_.Exception.Message)"
  Write-Log "  $($_.ScriptStackTrace)"
  exit 1
}

# Instance unique : un second lancement sort immédiatement.
$createdNew = $false
$script:Mutex = New-Object System.Threading.Mutex($true, $MutexName, [ref]$createdNew)
if (-not $createdNew) { Write-Log "Instance déjà active, sortie (PID $PID)."; exit 0 }

$cfg = Get-Content -Raw -Path $ConfigPath | ConvertFrom-Json
Write-Log "TrayIcon démarre. critical=$($cfg.critical_celsius) kill_at=$($cfg.critical_celsius - $cfg.kill_offset_below_critical) dry_run=$($cfg.kill_dry_run) apartment=$([System.Threading.Thread]::CurrentThread.GetApartmentState())"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# DestroyIcon natif pour éviter les fuites GDI à chaque mise à jour
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class TrayIconNative {
  [DllImport("user32.dll", SetLastError = true)]
  public static extern bool DestroyIcon(IntPtr handle);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern IntPtr FindWindow(string cls, string name);
  [DllImport("user32.dll")] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string name);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int idx);
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int idx, int val);
  [DllImport("user32.dll")] public static extern bool ReleaseCapture();
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
  public struct RECT { public int Left, Top, Right, Bottom; }
}
"@ -ErrorAction SilentlyContinue

# Mode texte : bloc de 2 lignes posé sur la barre des tâches (temp + CPU/GPU/RAM), aucune icône.
$textMode = $cfg.taskbar_text -ne $false
if ($textMode) {
  [void][TrayIconNative]::SetProcessDPIAware()   # texte net a 150 % (avant toute fenetre)
  Add-Type -Path (Join-Path $PSScriptRoot 'SysLoad.cs')
  [SysLoad]::Init()
}

# --- Résolution du compteur de zone thermique ACPI ---
$set = Get-Counter -ListSet * -ErrorAction SilentlyContinue |
  Where-Object { $_.CounterSetName -match 'thermal|thermique' } |
  Select-Object -First 1
if (-not $set) { throw "Aucun jeu de compteurs thermiques trouvé." }
$tempCounter = $set.Counter | Where-Object { $_ -match 'Temp.rature$' } | Select-Object -First 1
if (-not $tempCounter) { throw "Compteur Température introuvable." }
$zoneSubstr = $cfg.thermal_zone_fallback_substring
Write-Log "Compteur: $tempCounter (filtre InstanceName ~ '$zoneSubstr')"

function Get-CpuTemp {
  if ($TestTempFile -and (Test-Path $TestTempFile)) { return [double]((Get-Content -Raw $TestTempFile).Trim()) }
  try {
    $s = Get-Counter -Counter $tempCounter -ErrorAction Stop -SampleInterval 1 -MaxSamples 1
    $samples = $s.CounterSamples | Where-Object { $_.InstanceName -match $zoneSubstr }
    if (-not $samples) { return $null }
    $kelvin = ($samples | Measure-Object CookedValue -Maximum).Maximum
    return [math]::Round($kelvin - 273.15, 1)
  } catch {
    Write-Log "Lecture ERR: $($_.Exception.Message)"
    return $null
  }
}

# --- Arrêt de processus cibles (optionnel, vide par défaut) ---
$script:LastKillUtc = [datetime]::MinValue
function Invoke-KillTargets {
  param([double]$Temp)
  if (([datetime]::UtcNow - $script:LastKillUtc).TotalSeconds -lt 10) { return }
  $targets = New-Object System.Collections.Generic.List[object]
  foreach ($name in $cfg.kill_target_process_names) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object { [void]$targets.Add($_) }
  }
  if ($cfg.kill_target_window_title_contains) {
    Get-Process -ErrorAction SilentlyContinue |
      Where-Object { $_.MainWindowTitle -and ($_.MainWindowTitle -like "*$($cfg.kill_target_window_title_contains)*") } |
      ForEach-Object { [void]$targets.Add($_) }
  }
  $unique = $targets | Sort-Object Id -Unique
  if (-not $unique) { return }
  $names = ($unique | ForEach-Object { "$($_.ProcessName)(PID $($_.Id))" }) -join ', '
  if ($cfg.kill_dry_run) { Write-Log "DRY-RUN @ $Temp °C : $names"; return }
  foreach ($p in $unique) {
    try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Write-Log "KILL @ $Temp °C : $($p.ProcessName)(PID $($p.Id))" }
    catch { Write-Log "Stop FAIL $($p.ProcessName) : $($_.Exception.Message)" }
  }
  $script:LastKillUtc = [datetime]::UtcNow
}

# --- Génération dynamique de l'icône ---
$IconSize = 32  # Windows downscale a 16/20/24 selon le DPI

function New-TempIcon {
  param([object]$Temp, [System.Drawing.Color]$Color)

  $bmp = New-Object System.Drawing.Bitmap $IconSize, $IconSize
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
  $g.Clear([System.Drawing.Color]::Transparent)

  # Disque coloré plein (pill) -> texte blanc dessus. Nécessaire car le texte
  # transparent en couleur est illisible après réduction de 32 à 16 px par Windows.
  $bgBrush = New-Object System.Drawing.SolidBrush $Color
  $g.FillEllipse($bgBrush, 0, 0, $IconSize - 1, $IconSize - 1)
  $bgBrush.Dispose()

  if ($null -eq $Temp) { $text = '??' } else { $text = [string][int][math]::Round([double]$Temp, 0) }

  # Police dimensionnée pour que 2 chiffres soient très lisibles, 3 chiffres rentrent.
  $fontPx = if ($text.Length -le 2) { 19 } else { 13 }
  $font = New-Object System.Drawing.Font 'Segoe UI', $fontPx, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)

  $sf = New-Object System.Drawing.StringFormat
  $sf.Alignment = [System.Drawing.StringAlignment]::Center
  $sf.LineAlignment = [System.Drawing.StringAlignment]::Center

  $textBrush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
  $rect = New-Object System.Drawing.RectangleF 0, 0, $IconSize, $IconSize
  $g.DrawString($text, $font, $textBrush, $rect, $sf)

  $textBrush.Dispose()
  $font.Dispose()
  $g.Dispose()

  $hicon = $bmp.GetHicon()
  $icon = [System.Drawing.Icon]::FromHandle($hicon)
  $bmp.Dispose()
  return @{ Icon = $icon; Hicon = $hicon }
}

# --- NotifyIcon + menu ---
$ni = New-Object System.Windows.Forms.NotifyIcon
$ni.Text = 'CPU Temp (init...)'

$initIcon = New-TempIcon -Temp $null -Color ([System.Drawing.Color]::Gray)
$ni.Icon = $initIcon.Icon
$script:lastHicon = $initIcon.Hicon
$ni.Visible = -not $textMode

$ctx = New-Object System.Windows.Forms.ContextMenuStrip
$miLog = $ctx.Items.Add('Ouvrir le log')
$miLog.Add_Click({ Start-Process notepad.exe $LogPath })
$miCfg = $ctx.Items.Add('Ouvrir la config')
$miCfg.Add_Click({ Start-Process notepad.exe $ConfigPath })
# Alerte de surchauffe : fenêtre fermable, seuil réglable, économie d'énergie automatique
. (Join-Path $PSScriptRoot 'TempAlert.ps1')
$miAlert = $ctx.Items.Add('Alerte de température…')
$miAlert.Add_Click({ Show-AlertForm -IsAlert $false })
$miQuit = $ctx.Items.Add('Quitter')
$miQuit.Add_Click({
  Write-Log "Quitter via menu."
  if ($script:Form) { $script:Form.Close() }
  $ni.Visible = $false
  $ni.Dispose()
  [System.Windows.Forms.Application]::Exit()
})
$ni.ContextMenuStrip = $ctx

# --- Bloc texte sur la barre des tâches ---
$script:Form = $null
if ($textMode) {
  $tbRect = New-Object TrayIconNative+RECT
  [void][TrayIconNative]::GetWindowRect([TrayIconNative]::FindWindow('Shell_TrayWnd', $null), [ref]$tbRect)

  $form = New-Object System.Windows.Forms.Form
  $form.FormBorderStyle = 'None'
  $form.ShowInTaskbar = $false
  $form.TopMost = $true
  $form.StartPosition = 'Manual'
  $form.AutoScaleMode = 'None'
  $form.AutoSize = $true
  $form.AutoSizeMode = 'GrowAndShrink'

  $lbl = New-Object System.Windows.Forms.Label
  $lbl.AutoSize = $true
  $lbl.Font = New-Object System.Drawing.Font 'Consolas', ([single]$cfg.taskbar_text_font_pt), ([System.Drawing.FontStyle]::Bold)
  $lbl.Text = "T°C =   ?  | RAM =   ?%`nCPU =   ?% | GPU =   ?%"
  $lbl.Padding = New-Object System.Windows.Forms.Padding 2
  $form.Controls.Add($lbl)

  # Position : config si renseignée, sinon ancre 'left' (bord gauche de la barre) ou 'tray'
  # (collée à gauche de la flèche ^, recalculée en continu car cette zone change de largeur).
  $pos = $cfg.taskbar_text_position
  $script:Pinned = ($null -ne $pos.left) -and ($null -ne $pos.top)
  $script:TbRect = $tbRect
  function Get-AutoLocation {
    $sz = $script:Form.PreferredSize
    $y = $script:TbRect.Top + [int](($script:TbRect.Bottom - $script:TbRect.Top - $sz.Height) / 2)
    if ($cfg.taskbar_text_anchor -ne 'tray') { return New-Object System.Drawing.Point ($script:TbRect.Left + 4), $y }
    $tray = [TrayIconNative]::FindWindowEx([TrayIconNative]::FindWindow('Shell_TrayWnd', $null), [IntPtr]::Zero, 'TrayNotifyWnd', $null)
    $nr = New-Object TrayIconNative+RECT
    $right = if ($tray -ne [IntPtr]::Zero -and [TrayIconNative]::GetWindowRect($tray, [ref]$nr)) { $nr.Left - 4 } else { $script:TbRect.Right - 360 }
    New-Object System.Drawing.Point ($right - $sz.Width), $y
  }
  $script:Form = $form
  $form.Location = if ($script:Pinned) { New-Object System.Drawing.Point ([int]$pos.left), ([int]$pos.top) } else { Get-AutoLocation }

  # Fond transparent (clé proche de la couleur de la barre pour des bords de texte propres) ;
  # texte noir en thème clair, blanc en thème sombre. Pas de capture d'écran : échoue session verrouillée.
  $light = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue).SystemUsesLightTheme -ne 0
  $bg = if ($light) { [System.Drawing.Color]::FromArgb(238, 238, 238) } else { [System.Drawing.Color]::FromArgb(32, 32, 32) }
  $form.BackColor = $bg
  $form.TransparencyKey = $bg
  $script:TextColor = if ($light) { [System.Drawing.Color]::Black } else { [System.Drawing.Color]::White }
  $lbl.ForeColor = $script:TextColor

  $form.ContextMenuStrip = $ctx
  $lbl.ContextMenuStrip = $ctx

  # Glisser à la souris ; la position est mémorisée dans config.json au relâchement
  $lbl.Add_MouseDown({
    param($s, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    [void][TrayIconNative]::ReleaseCapture()
    [void][TrayIconNative]::SendMessage($script:Form.Handle, 0xA1, [IntPtr]2, [IntPtr]::Zero)  # WM_NCLBUTTONDOWN, HTCAPTION
    $l = $script:Form.Location
    $script:Pinned = $true
    $raw = [System.IO.File]::ReadAllText($ConfigPath)
    $raw = [regex]::Replace($raw, '"taskbar_text_position":\s*\{[^}]*\}', ('"taskbar_text_position": {{ "left": {0}, "top": {1} }}' -f $l.X, $l.Y))
    [System.IO.File]::WriteAllText($ConfigPath, $raw)
    Write-Log "Bloc texte déplacé en $($l.X),$($l.Y)."
  })

  $form.Show()
  # Hors Alt+Tab et sans prise de focus
  $ex = [TrayIconNative]::GetWindowLong($form.Handle, -20)
  [void][TrayIconNative]::SetWindowLong($form.Handle, -20, ($ex -bor 0x80 -bor 0x08000000))
  $script:Form = $form
  $script:Label = $lbl

  # La barre des tâches repasse devant au moindre clic : on remet le bloc au premier plan
  $topTimer = New-Object System.Windows.Forms.Timer
  $topTimer.Interval = 500
  $topTimer.Add_Tick({
    if (-not $script:Pinned) { $p = Get-AutoLocation; if ($p -ne $script:Form.Location) { $script:Form.Location = $p } }
    [void][TrayIconNative]::SetWindowPos($script:Form.Handle, [IntPtr](-1), 0, 0, 0, 0, 0x13)
  })
  $topTimer.Start()
}

# --- Couleurs (sRGB) ---
$colOk    = [System.Drawing.Color]::FromArgb(125, 211, 161)  # vert
$colWarn  = [System.Drawing.Color]::FromArgb(229, 192, 123)  # jaune
$colHot   = [System.Drawing.Color]::FromArgb(229, 138, 75)   # orange
$colCrit  = [System.Drawing.Color]::FromArgb(224, 108, 108)  # rouge
$colGray  = [System.Drawing.Color]::Gray

$kill_at  = [double]$cfg.critical_celsius - [double]$cfg.kill_offset_below_critical
$warn_at  = $kill_at - [double]$cfg.warn_offset_below_kill
$critical = [double]$cfg.critical_celsius

# --- Tick handler ---
$tickHandler = {
  $t = Get-CpuTemp
  $col = $colOk
  if ($null -eq $t) { $col = $colGray }
  elseif ($t -ge $kill_at) { $col = $colCrit }
  elseif ($t -ge $warn_at) { $col = $colHot }
  elseif ($t -ge ($warn_at - 10)) { $col = $colWarn }

  $res = New-TempIcon -Temp $t -Color $col
  $oldIcon = $ni.Icon
  $oldHicon = $script:lastHicon
  $ni.Icon = $res.Icon
  $script:lastHicon = $res.Hicon
  # Libère l'ancienne icône (sinon fuite de handles GDI accumulée)
  if ($oldIcon) { $oldIcon.Dispose() }
  if ($oldHicon -and $oldHicon -ne [IntPtr]::Zero) {
    [void][TrayIconNative]::DestroyIcon($oldHicon)
  }

  $dry = if ($cfg.kill_dry_run) { ' [dry]' } else { '' }
  if ($null -eq $t) {
    $ni.Text = "CPU : lecture impossible$dry"
  } else {
    # Tooltip 127 caractères au plus
    $ni.Text = ("CPU {0:N1} °C  |  arrêt des cibles {1:N0} °C  |  limite {2:N0} °C{3}" -f $t, $kill_at, $critical, $dry)
  }

  if ($textMode) {
    [SysLoad]::Collect()
    $f = { param($v) if ($null -eq $v -or $v -lt 0) { '  ?' } else { '{0,3:N0}' -f $v } }
    $script:Label.Text = ("T°C = {0}  | RAM = {1}%`nCPU = {2}% | GPU = {3}%" -f (& $f $t), (& $f ([SysLoad]::Ram())), (& $f ([SysLoad]::Cpu())), (& $f ([SysLoad]::Gpu())))
  }

  try { Update-TempAlert -Temp $t } catch { Write-Log "Alerte ERR: $($_.Exception.Message)" }

  if ($null -ne $t -and $t -ge $kill_at) {
    Invoke-KillTargets -Temp $t
  }
}

# Timer WinForms
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = [int]$cfg.poll_seconds * 1000
$timer.Add_Tick($tickHandler)
$timer.Start()

# Premier tick immédiat
& $tickHandler

Write-Log "Boucle de message démarrée."
[System.Windows.Forms.Application]::Run()
Write-Log "Boucle terminée."
