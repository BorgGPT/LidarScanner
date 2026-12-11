import CoreGraphics
import CoreML
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Rende più nitida una texture con Real-ESRGAN x4plus (Core ML, sul telefono).
///
/// Modello: `Modelli/RealESRGAN_x4plus.mlpackage` (Xcode lo compila in `RealESRGAN_x4plus.mlmodelc`).
/// Ingresso `input`: MultiArray Float16 [1, 3, 256, 256], RGB 0...1.
/// Uscita `output`: MultiArray Float16 [1, 3, 1024, 1024], RGB 0...1 (fattore 4).
///
/// L'immagine è elaborata a tasselli da 256 px: di ogni tassello si tengono solo i pixel centrali e si scartano
/// `overlap` px per lato, così non servono sfumature e non restano cuciture. Il risultato è ingrandito 4 volte;
/// se il lato maggiore supera `maxOutputSide` l'ingresso viene ridotto prima (per non esaurire la memoria)
/// e, per sicurezza, l'uscita è ridimensionata con Core Graphics.
enum TextureEnhancer {
    enum EnhanceError: LocalizedError {
        case modelNotFound
        case modelLoadFailed(String)
        case invalidImage
        case contextFailed
        case predictionFailed(String)
        case unexpectedOutput
        case readFailed
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .modelNotFound: return "Il modello di super-risoluzione non è incluso nell'app."
            case .modelLoadFailed(let d): return "Impossibile caricare il modello di super-risoluzione: \(d)"
            case .invalidImage: return "L'immagine della texture non è valida."
            case .contextFailed: return "Memoria insufficiente per migliorare la texture."
            case .predictionFailed(let d): return "Errore durante il miglioramento della texture: \(d)"
            case .unexpectedOutput: return "Il modello ha restituito un risultato inatteso."
            case .readFailed: return "Impossibile leggere la texture PNG."
            case .writeFailed: return "Impossibile scrivere la texture migliorata."
            }
        }
    }

    // MARK: - Parametri

    private static let modelName = "RealESRGAN_x4plus"
    private static let inputName = "input"
    private static let outputName = "output"
    private static let tile = 256
    private static let overlap = 16
    private static let scale = 4
    /// Lato massimo dell'uscita in pixel.
    /// 4096: texture nitida ma file ancora gestibile (a 8192 il PNG arriva a decine di MB).
    static let maxOutputSide = 4096

    private static var cachedModel: MLModel?
    private static let lock = NSLock()

    // MARK: - API

    /// Migliora l'immagine (x4, poi al massimo 8192 px di lato). Bloccante: chiamarla fuori dal thread principale.
    /// `progress` riceve valori da 0 a 1.
    static func enhance(_ image: CGImage, progress: ((Double) -> Void)? = nil) throws -> CGImage {
        let model = try loadModel()

        // Se l'uscita x4 supererebbe il limite, si riduce l'ingresso (meno memoria, stesso risultato finale).
        let maxInput = maxOutputSide / scale
        var source = image
        if max(image.width, image.height) > maxInput {
            let f = Double(maxInput) / Double(max(image.width, image.height))
            source = try resized(image, width: max(1, Int((Double(image.width) * f).rounded())),
                                 height: max(1, Int((Double(image.height) * f).rounded())))
        }
        let w = source.width, h = source.height
        guard w > 0, h > 0 else { throw EnhanceError.invalidImage }

        // Pixel di ingresso come RGBA 8 bit (sRGB).
        let inBytesPerRow = w * 4
        var input = [UInt8](repeating: 0, count: inBytesPerRow * h)
        let drewInput: Bool = input.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: inBytesPerRow, space: srgb,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drewInput else { throw EnhanceError.contextFailed }

        // Buffer di uscita (RGBX 8 bit), senza copie finali: il CGImage lo usa direttamente.
        let outW = w * scale, outH = h * scale
        let outBytesPerRow = outW * 4
        let outSize = outBytesPerRow * outH
        guard let outPtr = calloc(outSize, 1) else { throw EnhanceError.contextFailed }
        var handedOver = false
        defer { if !handedOver { free(outPtr) } }
        let out = outPtr.assumingMemoryBound(to: UInt8.self)

        let array: MLMultiArray
        do {
            array = try MLMultiArray(shape: [1, 3, NSNumber(value: tile), NSNumber(value: tile)], dataType: .float16)
        } catch {
            throw EnhanceError.predictionFailed(error.localizedDescription)
        }

        let core = tile - 2 * overlap
        let cols = (w + core - 1) / core
        let rows = (h + core - 1) / core
        let total = cols * rows
        var done = 0

        for ty in 0..<rows {
            for tx in 0..<cols {
                let cx = tx * core, cy = ty * core               // angolo del nucleo nell'immagine
                let cw = min(core, w - cx), ch = min(core, h - cy) // dimensione del nucleo
                try autoreleasepool {
                    fillInput(array, from: input, width: w, height: h, originX: cx - overlap, originY: cy - overlap)
                    let result: MLFeatureProvider
                    do {
                        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: array)])
                        result = try model.prediction(from: provider)
                    } catch {
                        throw EnhanceError.predictionFailed(error.localizedDescription)
                    }
                    guard let tensor = result.featureValue(for: outputName)?.multiArrayValue,
                          tensor.shape.count == 4,
                          tensor.shape[1].intValue == 3,
                          tensor.shape[2].intValue == tile * scale,
                          tensor.shape[3].intValue == tile * scale
                    else { throw EnhanceError.unexpectedOutput }
                    try writeCore(tensor, into: out, outBytesPerRow: outBytesPerRow,
                                  dstX: cx * scale, dstY: cy * scale,
                                  srcX: overlap * scale, srcY: overlap * scale,
                                  width: cw * scale, height: ch * scale)
                }
                done += 1
                progress?(Double(done) / Double(total))
            }
        }

        // Il CGImage prende possesso del buffer.
        guard let provider = CGDataProvider(dataInfo: outPtr, data: outPtr, size: outSize,
                                            releaseData: { info, _, _ in free(info) })
        else { throw EnhanceError.contextFailed }
        handedOver = true
        guard let enhanced = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
                                     bytesPerRow: outBytesPerRow, space: srgb,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true,
                                     intent: .defaultIntent)
        else { throw EnhanceError.contextFailed }

        if max(outW, outH) > maxOutputSide {
            let f = Double(maxOutputSide) / Double(max(outW, outH))
            return try resized(enhanced, width: max(1, Int((Double(outW) * f).rounded())),
                               height: max(1, Int((Double(outH) * f).rounded())))
        }
        return enhanced
    }

    /// Legge un PNG da `source`, lo migliora e lo riscrive come PNG in `destination`.
    static func enhancePNG(at source: URL, to destination: URL, progress: ((Double) -> Void)? = nil) throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { throw EnhanceError.readFailed }
        let enhanced = try enhance(image, progress: progress)
        guard let dest = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw EnhanceError.writeFailed }
        CGImageDestinationAddImage(dest, enhanced, nil)
        guard CGImageDestinationFinalize(dest) else { throw EnhanceError.writeFailed }
    }

    // MARK: - Modello

    private static func loadModel() throws -> MLModel {
        lock.lock()
        defer { lock.unlock() }
        if let cachedModel { return cachedModel }
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc") else {
            throw EnhanceError.modelNotFound
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        do {
            let model = try MLModel(contentsOf: url, configuration: config)
            cachedModel = model
            return model
        } catch {
            throw EnhanceError.modelLoadFailed(error.localizedDescription)
        }
    }

    // MARK: - Aiuti

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Riempie il tensore [1,3,256,256] con la finestra che parte da (originX, originY); fuori dall'immagine
    /// si replica il bordo.
    private static func fillInput(_ array: MLMultiArray, from pixels: [UInt8], width: Int, height: Int,
                                  originX: Int, originY: Int) {
        let p = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
        let sC = array.strides[1].intValue, sY = array.strides[2].intValue, sX = array.strides[3].intValue
        pixels.withUnsafeBufferPointer { px in
            for y in 0..<tile {
                let yy = min(max(originY + y, 0), height - 1)
                for x in 0..<tile {
                    let xx = min(max(originX + x, 0), width - 1)
                    let i = (yy * width + xx) * 4
                    let o = y * sY + x * sX
                    p[o] = Float16(Float(px[i]) / 255)
                    p[o + sC] = Float16(Float(px[i + 1]) / 255)
                    p[o + 2 * sC] = Float16(Float(px[i + 2]) / 255)
                }
            }
        }
    }

    /// Copia nel buffer finale la parte centrale del tensore di uscita.
    private static func writeCore(_ tensor: MLMultiArray, into out: UnsafeMutablePointer<UInt8>, outBytesPerRow: Int,
                                  dstX: Int, dstY: Int, srcX: Int, srcY: Int, width: Int, height: Int) throws {
        let sC = tensor.strides[1].intValue, sY = tensor.strides[2].intValue, sX = tensor.strides[3].intValue
        let count = tensor.count

        func byte(_ v: Float) -> UInt8 {
            if !v.isFinite { return 0 }
            return UInt8(max(0, min(255, (v * 255).rounded())))
        }

        switch tensor.dataType {
        case .float16:
            let p = tensor.dataPointer.bindMemory(to: Float16.self, capacity: count)
            for y in 0..<height {
                let row = out + (dstY + y) * outBytesPerRow + dstX * 4
                for x in 0..<width {
                    let o = (srcY + y) * sY + (srcX + x) * sX
                    row[x * 4] = byte(Float(p[o]))
                    row[x * 4 + 1] = byte(Float(p[o + sC]))
                    row[x * 4 + 2] = byte(Float(p[o + 2 * sC]))
                    row[x * 4 + 3] = 255
                }
            }
        case .float32:
            let p = tensor.dataPointer.bindMemory(to: Float.self, capacity: count)
            for y in 0..<height {
                let row = out + (dstY + y) * outBytesPerRow + dstX * 4
                for x in 0..<width {
                    let o = (srcY + y) * sY + (srcX + x) * sX
                    row[x * 4] = byte(p[o])
                    row[x * 4 + 1] = byte(p[o + sC])
                    row[x * 4 + 2] = byte(p[o + 2 * sC])
                    row[x * 4 + 3] = 255
                }
            }
        default:
            throw EnhanceError.unexpectedOutput
        }
    }

    private static func resized(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw EnhanceError.contextFailed }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = ctx.makeImage() else { throw EnhanceError.contextFailed }
        return result
    }
}
