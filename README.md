# LiDAR Scan

App iOS con due modalità, scelte dal selettore in alto:
- **Ambiente**: mesh della stanza dal LiDAR (ARKit, ricostruzione della scena) con i colori presi dalla camera, export **OBJ** o **PLY** per Blender.
- **Oggetto**: cattura guidata di un singolo oggetto con Object Capture di Apple, ricostruito sul telefono in un modello dettagliato **con texture** (USDZ).

## Ambiente
1. La scansione parte subito, la mesh appare sovrapposta alla camera.
2. Giraci intorno lentamente, a 0,5–3 m di distanza. Più punti di vista = colori migliori.
3. **Pausa** congela la scansione, **Reset** riparte da zero.
4. Scegli OBJ o PLY e premi **Esporta** → foglio di condivisione (AirDrop, File, ecc.).

## Oggetto
1. Metti l'oggetto su un piano libero, con luce uniforme, e inquadralo al centro.
2. **Rileva oggetto**, sistema il riquadro intorno all'oggetto, poi **Avvia cattura**.
3. Giraci intorno lentamente: le foto si scattano da sole.
4. A fine giro: **Capovolgi e continua** (per fotografare anche sotto), **Altro giro** oppure **Fine**.
5. La ricostruzione dura qualche minuto: tieni l'app aperta. Poi **Anteprima** o **Esporta**.

Tutti i file restano anche in File → Sul mio iPhone → LiDAR Scan.

## In Blender
- **OBJ** (ambiente): File → Import → Wavefront (.obj), impostazioni di default (Y su → convertito da Blender).
  I colori sono nel formato esteso `v x y z r g b`.
- **PLY** (ambiente): File → Import → Stanford PLY, impostazioni di default (già Z su). Colori per vertice.
- **USDZ** (oggetto): File → Import → Universal Scene Description, con texture.
- Per vedere i colori per vertice: Viewport in Solid → Color: Attribute.
- Unità: metri.

## Build (senza Mac)
Ogni push su `main` avvia GitHub Actions:
- genera il progetto Xcode con XcodeGen da `project.yml`
- compila senza firma su un runner macOS
- pubblica `LidarScanner.ipa` nella release **latest** e come artifact.

Link diretto: `https://github.com/BorgGPT/LidarScanner/releases/download/latest/LidarScanner.ipa`

## Installazione
- **PC Windows**: Sideloadly → trascina l'IPA, Apple ID, iPhone via USB.
- **Solo iPhone**: SideStore (setup iniziale una volta dal PC) o AltStore Classic con sideloading on-device.
- Sull'iPhone: Impostazioni → Generali → VPN e gestione dispositivi → autorizza il proprio Apple ID;
  Impostazioni → Privacy e sicurezza → Modalità sviluppatore (compare dopo la prima installazione).
- Con Apple ID gratuito la firma scade dopo 7 giorni: va rinnovata.

## Struttura
```
project.yml                                   definizione progetto (XcodeGen)
LidarScanner/LidarScannerApp.swift
LidarScanner/ContentView.swift                selettore modalità + UI ambiente
LidarScanner/ScanController.swift             sessione ARKit, mesh, fotogrammi per i colori
LidarScanner/ColorSampler.swift               fotogrammi ridotti e colore dei vertici
LidarScanner/MeshExporter.swift               export OBJ/PLY con colori
LidarScanner/ObjectCaptureController.swift    Object Capture + ricostruzione
LidarScanner/ObjectCaptureScreen.swift        UI modalità oggetto
.github/workflows/build.yml                   build IPA
```

## Prossimi passi
- Oggetto: export anche in OBJ (con texture)
- Flash dell'iPhone (torcia) accendibile durante la scansione, in entrambe le modalità
- Ambiente: scansione più veloce/dettagliata
- Ambiente: texture vere (UV) invece dei colori per vertice
- Ambiente: filtro per limitare l'area di scansione (bounding box)
