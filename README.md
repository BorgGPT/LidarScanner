# LiDAR Scan

App iOS che scansiona oggetti e ambienti con il LiDAR dell'iPhone (ARKit, ricostruzione della scena) ed esporta la mesh in **OBJ** o **PLY** per Blender.

## Come si usa
1. Apri l'app: la scansione parte subito. La mesh appare sovrapposta alla camera.
2. Giraci intorno lentamente, a 0,5–3 m di distanza.
3. **Pausa** congela la scansione, **Reset** riparte da zero.
4. Scegli OBJ o PLY e premi **Esporta** → foglio di condivisione (AirDrop, File, ecc.).
   I file restano anche in File → Sul mio iPhone → LiDAR Scan.

## In Blender
- **OBJ**: File → Import → Wavefront (.obj), impostazioni di default (Y su → convertito da Blender).
- **PLY**: File → Import → Stanford PLY, impostazioni di default (già Z su).
- Unità: metri. Mesh senza colori (versione 0.1).

## Build (senza Mac)
Ogni push su `main` avvia GitHub Actions:
- genera il progetto Xcode con XcodeGen da `project.yml`
- compila senza firma su un runner macOS
- pubblica `LidarScanner.ipa` nella release **latest** e come artifact.

Link diretto: `https://github.com/<utente>/<repo>/releases/download/latest/LidarScanner.ipa`

## Installazione
- **PC Windows**: Sideloadly → trascina l'IPA, Apple ID, iPhone via USB.
- **Solo iPhone**: SideStore (setup iniziale una volta dal PC) o AltStore Classic con sideloading on-device.
- Sull'iPhone: Impostazioni → Privacy e sicurezza → Modalità sviluppatore attiva.
- Con Apple ID gratuito la firma scade dopo 7 giorni: va rinnovata.

## Struttura
```
project.yml                     definizione progetto (XcodeGen)
LidarScanner/LidarScannerApp.swift
LidarScanner/ContentView.swift  UI SwiftUI
LidarScanner/ScanController.swift  sessione ARKit + raccolta mesh
LidarScanner/MeshExporter.swift    export OBJ/PLY
.github/workflows/build.yml     build IPA
```

## Prossimi passi
- Texture/colori dai frame della camera
- Export USDZ
- Filtro per limitare l'area di scansione (bounding box)
