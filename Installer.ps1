#requires -Version 5.1
# Installe le moniteur : raccourci dans le dossier Démarrage (lancement à chaque ouverture de session),
# puis démarrage immédiat. Aucun droit administrateur requis.
[CmdletBinding()]
param(
  [string]$StartupDir = [Environment]::GetFolderPath('Startup'),
  [switch]$NoStart
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$vbs = Join-Path $root 'Start-TempMonitor.vbs'
foreach ($f in 'TempTrayIcon.ps1', 'TempAlert.ps1', 'SysLoad.cs', 'config.json', 'Start-TempMonitor.vbs') {
  if (-not (Test-Path (Join-Path $root $f))) { throw "Fichier manquant : $f. Lancez l'installateur depuis le dossier du dépôt." }
}

# Fichiers téléchargés en zip : retire la marque « provenant d'Internet » qui bloquerait les scripts.
Get-ChildItem $root -File | Unblock-File

# Contrôle préalable : la température doit être lisible sur ce PC.
$set = Get-Counter -ListSet * -ErrorAction SilentlyContinue | Where-Object { $_.CounterSetName -match 'thermal|thermique' } | Select-Object -First 1
if (-not $set) { Write-Warning "Aucune zone thermique ACPI exposée par ce PC : le moniteur affichera « ? ». Voir la section Limites du README." }

$lnkPath = Join-Path $StartupDir 'Alerte température CPU.lnk'
$sh = New-Object -ComObject WScript.Shell
$lnk = $sh.CreateShortcut($lnkPath)
$lnk.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
$lnk.Arguments = '"' + $vbs + '"'
$lnk.WorkingDirectory = $root
$lnk.Description = 'Moniteur de température du processeur : alerte et mode d''alimentation'
$lnk.Save()
Write-Host "Raccourci de démarrage créé : $lnkPath"

if (-not $NoStart) {
  Start-Process -FilePath (Join-Path $env:WINDIR 'System32\wscript.exe') -ArgumentList ('"' + $vbs + '"')
  Write-Host 'Moniteur lancé : le bloc de température apparaît sur la barre des tâches dans quelques secondes.'
}
