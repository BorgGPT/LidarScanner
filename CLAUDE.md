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
- `ContentView`: UI, foglio di condivisione per il file esportato.

## Stato
v0.1 scritta senza compilazione locale: la prima build CI potrebbe richiedere piccole correzioni.
