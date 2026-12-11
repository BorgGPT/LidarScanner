# CLAUDE.md — Borg does 3D (progetto LidarScanner)

App iOS (SwiftUI + RealityKit Object Capture) per modelli 3D con texture fotografiche, export USDZ e OBJ.

## Vincoli
- Nessun Mac disponibile: il progetto Xcode NON è nel repo, viene generato in CI da `project.yml` con XcodeGen.
  Ogni modifica a target, Info.plist o impostazioni va fatta in `project.yml`.
- La compilazione avviene solo su GitHub Actions (`.github/workflows/build.yml`). `gh` non è installato
  sul PC e i log delle build richiedono login: il workflow scrive gli errori del compilatore come
  annotazioni `::error::`, leggibili senza login (API `commits/<sha>/check-runs` → `check-runs/<id>/annotations`).
- IPA non firmata: la firma la fa Sideloadly sul PC dell'utente.
- Swift 5 language mode, iOS 18+ (area mode di Object Capture), iPhone con LiDAR (l'utente ha un 18 Pro Max).
- Interfaccia e messaggi in italiano.

## Scelte dell'utente (27/11/2026)
- Tolte le modalità solo-LiDAR (mesh ARKit e fusione TSDF su GPU, v0.1–v0.3): geometria e colori troppo
  grossolani, "tanto vale non farla". Non riproporle; il codice è nella storia git (commit 7dc18a8).
- Menu iniziale obbligatorio: la camera non deve partire finché l'utente non sceglie.
- Per avere file dall'utente: allegati in chat, non Telegram.

## Architettura
- `ContentView`: menu (Oggetto, Ambiente, Archivio). Le catture si aprono a tutto schermo (`fullScreenCover`).
- `ObjectCaptureController(kind:)`: ObjectCaptureSession letta a intervalli (poll 200 ms). Oggetto:
  `startDetecting` → riquadro → `startCapturing`. Ambiente: `startCapturing` direttamente (area mode),
  `hideObjectReticle`, e in ricostruzione `isObjectMaskingEnabled = false`. A `.completed` la sessione va
  rilasciata e parte PhotogrammetrySession → USDZ in Documents/Oggetti o Documents/Ambienti.
  Foto e checkpoint in una cartella temporanea, cancellata alla fine.
- Flash: `Torch` (AVCaptureDevice della camera grandangolare posteriore, torchMode); il controller lo
  riaccende a ogni poll se la sessione lo spegne. Da verificare sul dispositivo che conviva con Object Capture.
- Scatto manuale: `requestImageCapture()` quando `canRequestImageCapture`. Avvisi: `session.feedback` (Set di
  `ObjectCaptureSession.Feedback`) tradotti in `messages(for:)`. `isOverCaptureEnabled` NON usato: per la doc Apple
  le foto oltre `maximumNumberOfInputImages` vengono scartate nella ricostruzione sul telefono (serve solo per Mac).
- `ScanStore`/`ScanFiles`: elenco dei file, migrazione dei vecchi `Documents/Oggetto_*.usdz` in `Oggetti`,
  rinomina, eliminazione. I file sciolti in Documents (OBJ/PLY delle versioni LiDAR) = "Vecchie scansioni".
- `MeshRepair`: USDZ → STL chiuso (voxel 256 sul lato lungo, guscio, chiusura fondo, dilata 2, riempie
  l'esterno, erode 2, componente più grande, sfocatura 3x3x3, tetraedri marcianti, pezzo più grande, Taubin 6).
  Prototipo identico e prove in `_strumenti/remesh` (repair.py): watertight sui due campioni e su una semisfera aperta.
  STL in mm, Z in alto. Tempo su iPhone non misurato.
- `TextureEnhancer`: Real-ESRGAN x4plus Core ML (VincentGOURBIN/RealESRGAN-CoreML, BSD-3, 33 MB, input/output
  `input`/`output` Float16 [1,3,256,256]→[1,3,1024,1024]), tasselli 256 con margine 16, uscita max 4096 px.
  Usato solo dall'export "OBJ + texture più nitida". Tempo su iPhone non misurato.
- `ExportOptions`: voci del menu Esporta comuni ad Archivio e fine cattura (closeBottom solo per gli Oggetti).
- `ModelConverter`: USDZ → OBJ/MTL/PNG con ModelIO (`loadTextures`, baseColor → `MDLTexture.write`),
  zip con `NSFileCoordinator(.forUploading)`. Verificato il 28/11 in Blender
  con un Ambiente: texture dritta, UV giuste senza capovolgere v.

## Stato
- v0.1–v0.3: vedi storia git. Oggetto provato il 27/11: "funziona abbastanza bene".
- v0.4 (menu, Ambiente = area mode, flash, archivio, OBJ): il 28/11 l'utente ha provato Ambiente ed esportato
  l'OBJ: texture dritta, ma giudica il risultato scarso (dettaglio ridotto di iOS, <50k triangoli, non superabile).
  Fotogrammetria su PC o server: l'utente non la vuole ("se dovevo usare il pc non facevamo sta fatica").
- v0.5: pulsante Scatta e avvisi della sessione. Scatti automatici più fitti: rifiutati dall'utente.
- v0.7 (11/12): guida ai giri (conteggio in completedPasses/flipped del controller, piano in CaptureScreen).
  L'utente ha scartato la vista 3D dei punti (ObjectCapturePointCloudView): "ci giro intorno all'oggetto".
  Oggetto di prova del 11/12 (mouse bianco 5,5x10,6x3,3 cm): solo 2.610 triangoli, dettaglio nella normal map
  v0.7.1: normal map inclusa nell'OBJ (`map_Bump -bm 1`, da `.tangentSpaceNormal`); verificato in Blender 5.2
  che diventa un nodo Normal Map tangente, ma l'immagine resta sRGB (va messa Non-Color a mano).
- Piatto rotante: non supportato da ObjectCaptureSession su iOS 17+ (forum Apple); deciso con l'utente sotto.
- v0.6 (11/12): nome "Borg does 3D", STL chiuso per stampa, STL originale, OBJ con texture più nitida.
  Scritto da 2 agenti Sonnet su specifiche + revisione; non provato sul telefono.
