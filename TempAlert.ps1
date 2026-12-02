#requires -Version 5.1
# TempAlert : alerte de surchauffe, chargée par TempTrayIcon.ps1 (dot-source, même fil STA).
#  - fenêtre d'alerte au premier plan, fermable, dès que la température atteint le seuil ;
#  - seuil réglable dans la fenêtre (enregistré dans config.json) ou directement dans config.json ;
#  - mode d'alimentation adapté par paliers : « Meilleures performances » sous 85 °C, « Équilibré »
#    dès 90 °C, « Meilleure efficacité énergétique » dès 95 °C (seuils réglables) ; montée immédiate,
#    redescente après 60 s continues pour ne pas osciller sur un pic.
# Nécessite dans la portée appelante : $ConfigPath, Write-Log, WinForms chargé.

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class PowerMode {
  [DllImport("powrprof.dll")] public static extern uint PowerGetEffectiveOverlayScheme(out Guid g);
  [DllImport("powrprof.dll")] public static extern uint PowerSetActiveOverlayScheme(Guid g);
}
"@ -ErrorAction SilentlyContinue

$script:ModeEfficiency = [guid]'961cc777-2547-4f9d-8174-7d86181b8a7a'
$script:ModeNames = @{
  '961cc777-2547-4f9d-8174-7d86181b8a7a' = 'Meilleure efficacité énergétique'
  '00000000-0000-0000-0000-000000000000' = 'Équilibré'
  '3af9b8d9-7c97-431d-ad78-34a8bfea439f' = 'Meilleures performances (équilibré+)'
  'ded574b5-45a0-4f42-8737-46345c09c238' = 'Meilleures performances'
}

function Get-PowerModeGuid {
  $g = [guid]::Empty
  if ([PowerMode]::PowerGetEffectiveOverlayScheme([ref]$g) -ne 0) { return $null }
  return $g
}
function Get-PowerModeName {
  param($Guid)
  if ($null -eq $Guid) { return 'inconnu' }
  $n = $script:ModeNames[$Guid.ToString()]
  if ($n) { return $n } else { return "mode $Guid" }
}
function Set-PowerMode {
  param([guid]$Guid)
  $rc = [PowerMode]::PowerSetActiveOverlayScheme($Guid)
  if ($rc -ne 0) { Write-Log "Bascule du mode d'alimentation refusée (code $rc)."; return $false }
  return $true
}

# --- Configuration : relue régulièrement, écrite clé par clé sans toucher au reste ---
$script:AlertDefaults = [ordered]@{
  alert_celsius                  = 95
  alert_rearm_hysteresis         = 3
  alert_repeat_minutes           = 10
  power_modes_auto               = $true
  mode_efficiency_above_celsius  = 95
  mode_balanced_above_celsius    = 90
  mode_performance_below_celsius = 85
  mode_step_down_seconds         = 60
}
function Read-AlertConfig {
  $c = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
  $a = @{}
  foreach ($k in $script:AlertDefaults.Keys) {
    $p = $c.PSObject.Properties[$k]
    $a[$k] = if ($p) { $p.Value } else { $script:AlertDefaults[$k] }
  }
  return $a
}
function Set-ConfigValue {
  param([string]$Key, $Value)
  $json = if ($null -eq $Value) { 'null' }
          elseif ($Value -is [bool]) { $Value.ToString().ToLowerInvariant() }
          elseif ($Value -is [string]) { '"' + $Value + '"' }
          else { [string]([double]$Value).ToString([System.Globalization.CultureInfo]::InvariantCulture) }
  $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
  $rx = '("' + [regex]::Escape($Key) + '":\s*)("[^"]*"|[^,\r\n}]+)'
  if ([regex]::IsMatch($raw, $rx)) {
    $raw = [regex]::Replace($raw, $rx, { param($m) $m.Groups[1].Value + $json })
  } else {
    $i = $raw.LastIndexOf('}')
    $raw = $raw.Substring(0, $i).TrimEnd() + ",`r`n  `"$Key`": $json`r`n}" + $raw.Substring($i + 1)
  }
  [System.IO.File]::WriteAllText($ConfigPath, $raw, (New-Object System.Text.UTF8Encoding($false)))
}

# --- État ---
$script:Alert = Read-AlertConfig
$script:AlertLatched  = $false              # seuil d'alerte franchi, pas encore réarmé
$script:AlertShownUtc = [datetime]::MinValue
$script:AlertTicks    = 0
$script:LastTemp      = $null
# Paliers : 0 = Meilleures performances, 1 = Équilibré, 2 = Meilleure efficacité énergétique
$script:TierGuids = @([guid]'ded574b5-45a0-4f42-8737-46345c09c238', [guid]::Empty, $script:ModeEfficiency)
$script:Tier = $null                        # palier appliqué en dernier par le moniteur
$script:TierSinceTxt = ''
$script:PendingTier = $null                 # palier inférieur en attente (délai de redescente)
$script:PendingSinceUtc = $null
Write-Log ("Alerte : seuil {0} °C. Paliers auto {1} : performances < {2} °C, équilibré >= {3} °C, efficacité >= {4} °C. Mode actuel {5}." -f $script:Alert.alert_celsius, $script:Alert.power_modes_auto, $script:Alert.mode_performance_below_celsius, $script:Alert.mode_balanced_above_celsius, $script:Alert.mode_efficiency_above_celsius, (Get-PowerModeName (Get-PowerModeGuid)))

function Get-TargetTier {
  param([double]$Temp)
  $a = $script:Alert
  if ($Temp -ge [double]$a.mode_efficiency_above_celsius) { return 2 }
  if ($Temp -ge [double]$a.mode_balanced_above_celsius) { return 1 }
  if ($Temp -lt [double]$a.mode_performance_below_celsius) { return 0 }
  return $null                              # zone neutre : on garde le mode en place
}
function Set-Tier {
  param([int]$Tier, [double]$Temp)
  $cur = Get-PowerModeGuid
  $want = $script:TierGuids[$Tier]
  if ($cur -ne $want) {
    if (-not (Set-PowerMode $want)) { return }
    Write-Log ("MODE à {0} °C : {1} -> {2}." -f $Temp, (Get-PowerModeName $cur), (Get-PowerModeName $want))
  }
  $script:Tier = $Tier
  $script:TierSinceTxt = 'depuis ' + (Get-Date -Format 'HH:mm')
  $script:PendingTier = $null
  $script:PendingSinceUtc = $null
}
# Monte immédiatement vers l'économie ; redescend vers la performance après un délai continu,
# pour ne pas osciller sur des pics de quelques secondes. N'agit qu'au changement de palier :
# un mode choisi à la main reste en place jusqu'au palier suivant.
function Update-PowerTier {
  param([double]$Temp)
  if (-not $script:Alert.power_modes_auto) { return }
  $target = Get-TargetTier $Temp
  if ($null -eq $target -or $target -eq $script:Tier) { $script:PendingTier = $null; $script:PendingSinceUtc = $null; return }
  if ($null -eq $script:Tier -or $target -gt $script:Tier) { Set-Tier $target $Temp; return }
  $now = [datetime]::UtcNow
  if ($script:PendingTier -ne $target) { $script:PendingTier = $target; $script:PendingSinceUtc = $now; return }
  if (($now - $script:PendingSinceUtc).TotalSeconds -ge [double]$script:Alert.mode_step_down_seconds) { Set-Tier $target $Temp }
}

# --- Fenêtre d'alerte et de réglage ---
$script:AlertForm = $null
function Show-AlertForm {
  param([bool]$IsAlert)
  if ($script:AlertForm -and -not $script:AlertForm.IsDisposed) {
    $script:AlertFormIsAlert = $IsAlert -or $script:AlertFormIsAlert
    Update-AlertForm
    $script:AlertForm.WindowState = 'Normal'
    $script:AlertForm.Activate()
    return
  }
  $script:AlertFormIsAlert = $IsAlert

  $f = New-Object System.Windows.Forms.Form
  $f.FormBorderStyle = 'FixedDialog'
  $f.MaximizeBox = $false
  $f.MinimizeBox = $false
  $f.TopMost = $true
  $f.ShowInTaskbar = $true
  $f.StartPosition = 'CenterScreen'
  $f.AutoSize = $true
  $f.AutoSizeMode = 'GrowAndShrink'
  $f.AutoScaleMode = 'None'
  $f.Font = New-Object System.Drawing.Font 'Segoe UI', 10
  $f.Padding = New-Object System.Windows.Forms.Padding 12

  $flow = New-Object System.Windows.Forms.FlowLayoutPanel
  $flow.FlowDirection = 'TopDown'
  $flow.AutoSize = $true
  $flow.WrapContents = $false
  $f.Controls.Add($flow)

  $lTemp = New-Object System.Windows.Forms.Label
  $lTemp.AutoSize = $true
  $lTemp.Font = New-Object System.Drawing.Font 'Segoe UI', 18, ([System.Drawing.FontStyle]::Bold)
  $flow.Controls.Add($lTemp)

  $lMsg = New-Object System.Windows.Forms.Label
  $lMsg.AutoSize = $true
  $lMsg.MaximumSize = New-Object System.Drawing.Size 640, 0
  $lMsg.Margin = New-Object System.Windows.Forms.Padding 3, 6, 3, 6
  $flow.Controls.Add($lMsg)

  $lPow = New-Object System.Windows.Forms.Label
  $lPow.AutoSize = $true
  $lPow.MaximumSize = New-Object System.Drawing.Size 640, 0
  $lPow.ForeColor = [System.Drawing.Color]::FromArgb(60, 60, 60)
  $flow.Controls.Add($lPow)

  $grp = New-Object System.Windows.Forms.GroupBox
  $grp.Text = 'Réglages'
  $grp.AutoSize = $true
  $grp.Margin = New-Object System.Windows.Forms.Padding 3, 10, 3, 6
  $gflow = New-Object System.Windows.Forms.FlowLayoutPanel
  $gflow.FlowDirection = 'TopDown'
  $gflow.AutoSize = $true
  $gflow.WrapContents = $false
  $gflow.Dock = 'Fill'
  $grp.Controls.Add($gflow)

  # Quatre seuils alignés sur deux colonnes
  $tbl = New-Object System.Windows.Forms.TableLayoutPanel
  $tbl.ColumnCount = 2
  $tbl.AutoSize = $true
  $gflow.Controls.Add($tbl)
  $script:AlertNums = @{}
  $rows = @(
    @('alert_celsius',                  "Fenêtre d'alerte à partir de (°C) :"),
    @('mode_efficiency_above_celsius',  'Mode « Meilleure efficacité énergétique » à partir de (°C) :'),
    @('mode_balanced_above_celsius',    'Mode « Équilibré » à partir de (°C) :'),
    @('mode_performance_below_celsius', 'Mode « Meilleures performances » en dessous de (°C) :')
  )
  foreach ($r in $rows) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = Format-Fr $r[1]
    $l.AutoSize = $true
    $l.Margin = New-Object System.Windows.Forms.Padding 3, 7, 3, 3
    $n = New-Object System.Windows.Forms.NumericUpDown
    $n.Minimum = 40
    $n.Maximum = 110
    $n.Width = 70
    $n.Value = [decimal][math]::Min(110, [math]::Max(40, [double]$script:Alert[$r[0]]))
    $n.Add_ValueChanged({ $script:AlertCtl.Save.Text = 'Enregistrer' })
    $tbl.Controls.Add($l)
    $tbl.Controls.Add($n)
    $script:AlertNums[$r[0]] = $n
  }

  $chk = New-Object System.Windows.Forms.CheckBox
  $chk.Text = "Adapter automatiquement le mode d'alimentation à la température"
  $chk.AutoSize = $true
  $chk.Checked = [bool]$script:Alert.power_modes_auto
  $chk.Add_CheckedChanged({ $script:AlertCtl.Save.Text = 'Enregistrer' })
  $gflow.Controls.Add($chk)

  $bSave = New-Object System.Windows.Forms.Button
  $bSave.Text = 'Enregistrer'
  $bSave.AutoSize = $true
  $gflow.Controls.Add($bSave)
  $lErr = New-Object System.Windows.Forms.Label
  $lErr.AutoSize = $true
  $lErr.ForeColor = [System.Drawing.Color]::FromArgb(200, 30, 30)
  $gflow.Controls.Add($lErr)
  $flow.Controls.Add($grp)

  $bClose = New-Object System.Windows.Forms.Button
  $bClose.Text = 'Fermer'
  $bClose.AutoSize = $true
  $flow.Controls.Add($bClose)

  $f.AcceptButton = $bClose
  $f.CancelButton = $bClose

  $bClose.Add_Click({ $script:AlertForm.Close() })
  $bSave.Add_Click({
    $c = $script:AlertCtl
    $v = @{}
    foreach ($k in $script:AlertNums.Keys) { $v[$k] = [double]$script:AlertNums[$k].Value }
    if (-not ($v.mode_performance_below_celsius -le $v.mode_balanced_above_celsius -and $v.mode_balanced_above_celsius -le $v.mode_efficiency_above_celsius)) {
      $c.Err.Text = Format-Fr 'Ordre attendu : performances <= équilibré <= efficacité. Rien enregistré.'
      return
    }
    $c.Err.Text = ''
    foreach ($k in $v.Keys) { Set-ConfigValue $k $v[$k] }
    Set-ConfigValue 'power_modes_auto' ([bool]$c.Chk.Checked)
    $script:Alert = Read-AlertConfig
    $a = $script:Alert
    Write-Log ("Réglages enregistrés : alerte {0} °C, paliers auto {1} : performances < {2}, équilibré >= {3}, efficacité >= {4}." -f $a.alert_celsius, $a.power_modes_auto, $a.mode_performance_below_celsius, $a.mode_balanced_above_celsius, $a.mode_efficiency_above_celsius)
    # Un seuil relevé au-dessus de la température courante réarme l'alerte.
    if ($null -ne $script:LastTemp -and $script:LastTemp -lt [double]$a.alert_celsius) { $script:AlertLatched = $false }
    $c.Save.Text = 'Enregistré'
    Update-AlertForm
  })
  $f.Add_FormClosed({
    if ($script:AlertFormIsAlert) { Write-Log 'Alerte fermée par l''utilisateur.' }
    $script:AlertForm = $null
  })

  $script:AlertCtl = @{ Temp = $lTemp; Msg = $lMsg; Pow = $lPow; Chk = $chk; Save = $bSave; Err = $lErr }
  $script:AlertForm = $f
  Update-AlertForm
  $f.Show()
  $f.Activate()
}

# Typographie : espaces insécables dans « » et devant °C, pour éviter les coupures de ligne
$script:Nbsp = [string][char]0x00A0
function Format-Fr {
  param([string]$Text)
  $Text.Replace('« ', '«' + $script:Nbsp).Replace(' »', $script:Nbsp + '»').Replace(' °C', $script:Nbsp + '°C').Replace(' s.', $script:Nbsp + 's.')
}

function Update-AlertForm {
  if (-not $script:AlertForm -or $script:AlertForm.IsDisposed) { return }
  $c = $script:AlertCtl
  $seuil = [double]$script:Alert.alert_celsius
  $t = $script:LastTemp
  $tTxt = if ($null -eq $t) { '?' } else { '{0:N0}' -f $t }
  $hot = ($null -ne $t) -and ($t -ge $seuil)
  if ($script:AlertFormIsAlert) {
    $script:AlertForm.Text = 'Alerte : surchauffe du processeur'
    $c.Temp.Text = "Température du processeur : $tTxt °C"
    $c.Temp.ForeColor = if ($hot) { [System.Drawing.Color]::FromArgb(200, 30, 30) } else { [System.Drawing.Color]::FromArgb(200, 120, 0) }
    $c.Msg.Text = if ($hot) {
      "Le seuil d'alerte de {0:N0} °C est dépassé. Fermez les applications gourmandes (jeu, compilation, visioconférence), posez l'ordinateur sur une surface dure et dégagez ses aérations." -f $seuil
    } else {
      "La température est repassée sous le seuil de {0:N0} °C. Vous pouvez fermer cette fenêtre." -f $seuil
    }
  } else {
    $script:AlertForm.Text = 'Réglages de l''alerte de température'
    $c.Temp.Text = "Température du processeur : $tTxt °C"
    $c.Temp.ForeColor = [System.Drawing.Color]::FromArgb(40, 40, 40)
    $c.Msg.Text = "Une alerte s'affiche dès que la température atteint {0:N0} °C." -f $seuil
  }
  $cur = Get-PowerModeGuid
  $mode = Get-PowerModeName $cur
  $al = $script:Alert
  if ($al.power_modes_auto) {
    $txt = "Mode d'alimentation : « $mode »"
    if ($null -ne $script:Tier -and $cur -eq $script:TierGuids[$script:Tier]) { $txt += ", réglé automatiquement $($script:TierSinceTxt)" }
    $txt += ". Paliers : « Meilleures performances » sous {0:N0} °C, « Équilibré » dès {1:N0} °C, « Meilleure efficacité énergétique » dès {2:N0} °C." -f $al.mode_performance_below_celsius, $al.mode_balanced_above_celsius, $al.mode_efficiency_above_celsius
    if ($null -ne $script:PendingTier) {
      $txt += " Passage à « {0} » si la température reste à ce niveau {1} s." -f (Get-PowerModeName $script:TierGuids[$script:PendingTier]), $al.mode_step_down_seconds
    }
    $c.Pow.Text = $txt
  } else {
    $c.Pow.Text = "Mode d'alimentation : « $mode ». Adaptation automatique désactivée."
  }
  foreach ($l in $c.Temp, $c.Msg, $c.Pow) { $l.Text = Format-Fr $l.Text }
}

# --- Appelée à chaque mesure par TempTrayIcon.ps1 ---
function Update-TempAlert {
  param($Temp)
  $script:AlertTicks++
  if ($script:AlertTicks % 5 -eq 0) {
    try { $script:Alert = Read-AlertConfig } catch { Write-Log "Config illisible, réglages précédents conservés : $($_.Exception.Message)" }
  }
  $script:LastTemp = $Temp
  if ($null -eq $Temp) { Update-AlertForm; return }

  $a = $script:Alert
  $seuil = [double]$a.alert_celsius
  $now = [datetime]::UtcNow

  if ($Temp -ge $seuil) {
    $open = $script:AlertForm -and -not $script:AlertForm.IsDisposed
    if (-not $script:AlertLatched) {
      $script:AlertLatched = $true
      Write-Log ("ALERTE : {0} °C >= seuil {1} °C." -f $Temp, $seuil)
      Show-AlertForm -IsAlert $true
      $script:AlertShownUtc = $now
    } elseif (-not $open -and ($now - $script:AlertShownUtc).TotalMinutes -ge [double]$a.alert_repeat_minutes) {
      Write-Log ("Rappel d'alerte : toujours {0} °C." -f $Temp)
      Show-AlertForm -IsAlert $true
      $script:AlertShownUtc = $now
    }
  } elseif ($script:AlertLatched -and $Temp -lt ($seuil - [double]$a.alert_rearm_hysteresis)) {
    $script:AlertLatched = $false
    Write-Log ("Alerte réarmée : {0} °C." -f $Temp)
  }

  Update-PowerTier -Temp $Temp
  Update-AlertForm
}
