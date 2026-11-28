# LiDAR Scan

App iOS per fare modelli 3D con texture fotografiche, ricostruiti direttamente sull'iPhone
(Object Capture di Apple: fotogrammetria aiutata dal LiDAR). All'avvio c'è un menu: la camera
si accende solo dopo aver scelto.

- **Oggetto**: un oggetto su un piano. Riquadro intorno all'oggetto, ci giri intorno, puoi capovolgerlo;
  l'oggetto viene separato dal tavolo.
- **Ambiente**: una zona o una superficie (scrivania, angolo, parete), senza girarci intorno
  ("area mode" di iOS 18). Si tiene tutto quello che si vede.
- **Archivio**: tutte le catture salvate, con anteprima 3D, esportazione, rinomina ed eliminazione.

## Cattura
1. Dal menu scegli **Oggetto** o **Ambiente**.
2. Oggetto: **Rileva oggetto**, sistema il riquadro, **Avvia cattura**. Ambiente: **Avvia cattura** subito.
3. Muoviti lentamente: le foto si scattano da sole. **Scatta** aggiunge una foto a mano (bordi, dettagli, parte sotto).
   Il pulsante in alto a destra accende il **flash**. Gli avvisi gialli dicono se vai troppo veloce, sei troppo vicino, c'è poca luce.
4. A fine giro: **Altro giro**, **Fine** (e per gli oggetti **Capovolgi e continua**).
5. La ricostruzione dura qualche minuto: tieni l'app aperta. Il modello finisce da solo nell'archivio.

## Archivio
- Tocca una scansione per l'anteprima 3D (si può anche vedere in AR).
- Tieni premuto: **Esporta USDZ**, **Esporta OBJ + texture (zip)**, **Rinomina**, **Elimina**.
- I file stanno anche in File → Sul mio iPhone → LiDAR Scan, nelle cartelle `Oggetti` e `Ambienti`.
  Le scansioni LiDAR delle versioni 0.1–0.3 restano visibili in "Vecchie scansioni LiDAR".

## In Blender
- **USDZ**: File → Import → Universal Scene Description, con texture.
- **OBJ**: estrai lo zip, poi File → Import → Wavefront (.obj); `.mtl` e texture PNG sono accanto all'`.obj`.
  Per vedere la texture: vista Material Preview.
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
- Serve iOS 18 o successivo.

## Struttura
```
project.yml                                   definizione progetto (XcodeGen)
LidarScanner/LidarScannerApp.swift
LidarScanner/ContentView.swift                menu iniziale
LidarScanner/CaptureScreen.swift              schermata di cattura (Oggetto/Ambiente)
LidarScanner/ObjectCaptureController.swift    ObjectCaptureSession + ricostruzione + flash
LidarScanner/ArchiveView.swift                archivio
LidarScanner/ScanStore.swift                  cartelle e file dell'archivio
LidarScanner/ModelConverter.swift             USDZ → OBJ + MTL + texture (zip)
LidarScanner/Shared.swift                     tipi comuni, foglio di condivisione, flash
.github/workflows/build.yml                   build IPA
```
