# CLAUDE.md — LiDAR Scan

App iOS (SwiftUI + ARKit/RealityKit) per scansione 3D con LiDAR ed export OBJ/PLY per Blender.

## Vincoli
- Nessun Mac disponibile: il progetto Xcode NON è nel repo, viene generato in CI da `project.yml` con XcodeGen.
  Ogni modifica a target, Info.plist o impostazioni va fatta in `project.yml`.
- La compilazione avviene solo su GitHub Actions (`.github/workflows/build.yml`). Per verificare una modifica:
  push su `main`, poi `gh run watch` / `gh run view --log-failed` per leggere gli errori del compilatore.
- IPA non firmata: la firma la fa Sideloadly/SideStore/AltStore sul dispositivo dell'utente.
- Swift 5 language mode, iOS 17+, solo iPhone con LiDAR.
- Interfaccia e messaggi in italiano.

## Architettura
- `ScanController` (@MainActor): possiede l'ARView, è ARSessionDelegate (delegate su main queue,
  i metodi sono `nonisolated` + `MainActor.assumeIsolated`), tiene un dizionario di ARMeshAnchor.
- `MeshExporter`: legge i buffer Metal delle ARMeshAnchor, porta i vertici in coordinate mondo,
  scrive OBJ (Y su) o PLY binario (convertito Z su).
  Con `.sceneDepth` attivo tiene fino a 200 fotogrammi ridotti (`ColorKeyframe`, 256x192 RGB + profondità)
  per colorare la mesh all'export.
- `ColorSampler`: crea i fotogrammi (YCbCr → RGB) e proietta ogni vertice nei fotogrammi più recenti,
  scartando quelli in cui la profondità dice che è coperto.
- `MeshExporter`: legge i buffer Metal delle ARMeshAnchor, porta i vertici in coordinate mondo,
  scrive OBJ (Y su, colori `v x y z r g b`) o PLY binario (convertito Z su, colori uchar).
- `FusionController` + `Fusion.metal`: modalità HD. Griglia TSDF a blocchi 8³ (voxel 1,5 cm), indice denso
  dei blocchi (134x67x134, -1 libero) + serbatoio di 40.000 blocchi. Per ogni fotogramma: allocateBlocks
  (per pixel di profondità) → prepareArgs (argomenti indiretti) → integrate (8x8 thread per blocco visibile).
  Ogni 0,4 s extractMesh (tetraedri marcianti, niente tabelle) in uno dei due vertex buffer, poi scambio.
  Vertici 28 byte (pos, normale, RGBA), triangoli separati: `MeshExporter.weld` li unisce all'export.
  Disegno: MTKView trasparente sopra l'ARView, matrici dalla camera ARKit (orientamento portrait).
  Le strutture uniform sono fatte solo di vettori da 16 byte, uguali in Swift e in MSL.
- Errori del compilatore in CI: il workflow li scrive come annotazioni `::error::` (i log richiedono login,
  le annotazioni no): API `commits/<sha>/check-runs` → `check-runs/<id>/annotations`.
- `ObjectCaptureController`: modalità Oggetto. ObjectCaptureSession letta a intervalli (poll 200 ms),
  a `.completed` la sessione va rilasciata e parte PhotogrammetrySession → USDZ in Documents.
  Foto e checkpoint stanno in una cartella temporanea, cancellata alla fine.
- `ContentView`: selettore Ambiente/Oggetto (bloccato durante cattura e ricostruzione); passando a Oggetto
  la sessione AR dell'ambiente viene messa in pausa prima, perché la camera è una sola.

## Stato
- v0.1 (ambiente, senza colori) compilata in CI e provata dall'utente su iPhone 18 Pro Max: funziona.
- v0.2 (modalità Oggetto + colori ambiente) compilata in CI; il 27/11 l'utente ha provato la modalità Oggetto:
  "funziona abbastanza bene". Colori dell'ambiente non ancora provati.
- v0.3 (modalità HD, fusione sulla GPU) scritta senza compilazione locale né prova su dispositivo.
