#requires -Version 5.1
# Désinstalle le moniteur : retire le raccourci de démarrage, puis arrête le moniteur en cours.
# Le mode d'alimentation en place est conservé ; le changer dans Paramètres > Système > Alimentation si besoin.
[CmdletBinding()]
param([string]$StartupDir = [Environment]::GetFolderPath('Startup'))
$lnkPath = Join-Path $StartupDir 'Alerte température CPU.lnk'
if (Test-Path $lnkPath) { Remove-Item $lnkPath; Write-Host "Raccourci retiré : $lnkPath" } else { Write-Host 'Aucun raccourci de démarrage trouvé.' }
$script = [regex]::Escape((Join-Path $PSScriptRoot 'TempTrayIcon.ps1'))
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match $script } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force; Write-Host "Moniteur arrêté (PID $($_.ProcessId))." }
