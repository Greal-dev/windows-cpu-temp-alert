' Lanceur silencieux du moniteur de température (aucune fenêtre de console).
' L'installateur en place un raccourci dans le dossier Démarrage de Windows.
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = dir & "\TempTrayIcon.ps1"
cmd = "powershell.exe -Sta -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command ""& '" & ps1 & "'"""
CreateObject("WScript.Shell").Run cmd, 0, False
