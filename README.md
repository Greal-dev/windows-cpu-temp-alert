# Alerte de surchauffe du processeur pour Windows

Petit moniteur PowerShell pour ordinateur portable Windows qui chauffe. Il affiche la température du processeur sur la barre des tâches. Au-delà d'un seuil, il ouvre une fenêtre d'alerte. Il adapte aussi le mode d'alimentation de Windows à la température.

Aucun droit administrateur, aucune installation de logiciel : PowerShell 5.1 et .NET, déjà présents dans Windows.

## Ce qu'il fait

| Température | Effet (seuils par défaut, tous réglables) |
|---|---|
| 95 °C et plus | Fenêtre d'alerte au premier plan ; mode « Meilleure efficacité énergétique » |
| de 90 à 95 °C | Mode « Équilibré » |
| de 85 à 90 °C | Aucun changement : le mode en place est conservé |
| sous 85 °C | Mode « Meilleures performances » |

- **Alerte** : fenêtre fermable (bouton, croix ou Échap). Elle se réarme quand la température repasse 3 °C sous le seuil. Fermée alors que la machine reste chaude, elle se réaffiche au bout de 10 min.
- **Mode d'alimentation** : la montée vers l'économie est immédiate. La redescente vers un mode plus performant attend 60 s continues au niveau requis, pour ne pas osciller sur un pic de quelques secondes. Le moniteur n'agit qu'au changement de palier : un mode choisi à la main reste en place jusqu'au palier suivant.
- **Bloc de la barre des tâches** : deux lignes, `T°C | RAM` puis `CPU | GPU`, déplaçables à la souris. Le clic droit ouvre le menu : réglages de l'alerte, journal, configuration, quitter.
- **Démarrage** : lancement automatique à chaque ouverture de session, par un raccourci du dossier Démarrage. Une seule instance tourne à la fois.

## Installation

1. Télécharger le dépôt (bouton **Code**, puis **Download ZIP**) et l'extraire dans un dossier durable, par exemple `C:\Outils\alerte-temperature`. Le raccourci de démarrage pointe vers ce dossier : ne pas le déplacer ensuite.
2. Ouvrir PowerShell dans ce dossier, puis lancer :

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Installer.ps1
   ```

   L'installateur crée le raccourci `Alerte température CPU` dans le dossier Démarrage, puis lance le moniteur.

Pour vérifier le démarrage automatique : `Win + R`, saisir `shell:startup`, puis contrôler la présence du raccourci. Après un redémarrage, le bloc de température réapparaît sur la barre des tâches, et `TempTrayIcon.log` note l'heure du lancement.

## Réglages

Clic droit sur le bloc de température, puis **Alerte de température…** : seuil d'alerte, trois seuils de mode, activation de l'adaptation automatique. Les seuils doivent respecter l'ordre performances <= équilibré <= efficacité.

Tous les réglages figurent aussi dans `config.json`, chacun suivi d'une clé `_doc_…` qui l'explique. Les seuils d'alerte et de mode sont relus toutes les 10 s environ ; les autres réglages s'appliquent au redémarrage du moniteur.

## Désinstallation

```powershell
powershell -ExecutionPolicy Bypass -File .\Desinstaller.ps1
```

Le script retire le raccourci de démarrage, puis arrête le moniteur. Le mode d'alimentation en place est conservé.

## Limites

- **Source de la température** : la zone thermique ACPI exposée par le firmware (compteur `Thermal Zone Information`), lisible sans droits administrateur. C'est une valeur proche de celle du processeur, moins fine qu'un capteur par cœur. Beaucoup de PC fixes n'exposent aucune zone : le bloc affiche alors `?`. Vérification :

  ```powershell
  Get-Counter -ListSet * | Where-Object CounterSetName -match 'thermal|thermique'
  ```

- **Langue de Windows** : la recherche du compteur couvre les noms anglais et français.
- **Mode d'alimentation** : il s'agit du réglage « Mode d'alimentation » de Windows 11 (API `PowerSetActiveOverlayScheme`). Sur certains PC gérés par une entreprise, ce réglage est imposé par stratégie ; la bascule échoue alors sans conséquence, et le journal la signale.
- **Session ouverte** : le moniteur démarre à l'ouverture de session, pas au démarrage de la machine, car il affiche des fenêtres.

## Fichiers

| Fichier | Rôle |
|---|---|
| `TempTrayIcon.ps1` | Moniteur : mesure, bloc de la barre des tâches, menu |
| `TempAlert.ps1` | Fenêtre d'alerte, réglages, paliers de mode d'alimentation |
| `SysLoad.cs` | Lecture des charges CPU, GPU et RAM (compilé à la volée) |
| `config.json` | Réglages commentés |
| `Start-TempMonitor.vbs` | Lanceur sans fenêtre de console |
| `Installer.ps1`, `Desinstaller.ps1` | Raccourci de démarrage |

## Licence

MIT.
