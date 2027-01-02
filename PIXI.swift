import SwiftUI
import AVFoundation
import Photos
import PhotosUI
import MetalKit
import ImageIO
import UniformTypeIdentifiers
import Vision

@main
struct PixiApp: App {
    var body: some Scene { WindowGroup { AppRoot().preferredColorScheme(.dark) } }
}

let gpu = CIContext()
let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
let lutFolder = docs.appendingPathComponent("luts")

func tempURL(_ ext: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
}
// MARK: - Model

struct Clip: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: URL
    var isVideo: Bool
    var motion: URL? = nil        // video gerak milik Foto Live
    var motionLength: Double = 0
    var assetID: String? = nil
    var duration: Double = 60     // durasi sumber video
    var start: Double = 0
    var end: Double = 3
    var speed: Double = 1
    var zoom: Double = 1
    var dx: Double = 0
    var dy: Double = 0
    var size: CGSize
    var thumb: UIImage? = nil
    var transition = 0
    var transitionTime = 0.6
    var geometry: ClipGeometry? = nil
    var speedCurve: [Double]? = nil

    enum CodingKeys: String, CodingKey {
        case id, url, isVideo, motion, motionLength, assetID, duration, start, end, speed, zoom, dx, dy, size, transition, transitionTime, geometry, speedCurve
    }

    var length: Double { max(0.1, usesCurve ? curveLength : (end - start) / (isVideo ? speed : 1)) }
    // Foto Live tetap live selama tidak dipanjangkan melebihi video geraknya
    var isLive: Bool { motion != nil && end <= motionLength + 0.05 }
    var mediaURL: URL? { isVideo ? url : (isLive ? motion : nil) }
    func sourceTime(_ local: Double) -> Double { usesCurve ? curveSource(local) : start + local * (isVideo ? speed : 1) }
}

struct MusicSeg: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: URL
    var name: String
    var duration: Double
    var at: Double = 0      // posisi di garis waktu
    var start: Double = 0
    var end: Double
    var volume: Double = 1
    var fadeIn = 0.0
    var fadeOut = 0.0
    var peaks: [Float] = []

    func gain(_ t: Double) -> Double {   // t dihitung dari awal potongan
        var g = volume
        if fadeIn > 0 { g *= min(max(t / fadeIn, 0), 1) }
        if fadeOut > 0 { g *= min(max((length - t) / fadeOut, 0), 1) }
        return g
    }
    var length: Double { max(0.1, end - start) }
}

struct HSL: Codable, Equatable { var h = 0.0, s = 0.0, l = 0.0 }

struct Adjust: Codable, Equatable {
    var curve = straightCurve
    var exposure = 0.0, contrast = 0.0, highlights = 0.0, shadows = 0.0
    var temp = 0.0, tint = 0.0, vibrance = 0.0, saturation = 0.0
    var mix = Array(repeating: HSL(), count: 8)
}

struct Stroke: Codable, Equatable { var points: [CGPoint]; var width: Double }

enum MaskKind: String, Codable, CaseIterable { case radial = "Radial", linear = "Linear", brush = "Kuas", color = "Warna", luma = "Terang", person = "Orang", sky = "Langit" }

struct Mask: Identifiable, Codable, Equatable {
    var keys: [Key] = []
    var shift = CGPoint.zero
    var id = UUID()
    var kind: MaskKind
    var center = CGPoint(x: 0.5, y: 0.5)
    var radius = 0.35
    var feather = 0.6
    var p0 = CGPoint(x: 0.5, y: 0.2)
    var p1 = CGPoint(x: 0.5, y: 0.7)
    var strokes: [Stroke] = []
    var red = 0.5, green = 0.5, blue = 0.5
    var tolerance = 0.3
    var low = 0.6, high = 1.0
    var invert = false
    var adjust = Adjust()
}

struct Ray: Identifiable, Codable, Equatable {
    var lockFile: String? = nil   // nama file video tempat sinar dikunci
    var lockTime: Double? = nil
    var keys: [Key] = []
    var shift = CGPoint.zero
    var id = UUID()
    var x = 0.5, y = 0.3
    var strength = 60.0, length = 60.0, threshold = 65.0
    var angle = 90.0     // 0 kanan, 90 bawah, 180 kiri, 270 atas
    var spread = 360.0   // 360 = ke semua arah
    var warmth = 60.0
    var fill = 0.0       // cahaya buatan, untuk bagian yang tidak terang
    var area: [Stroke] = []
}

struct FX: Codable, Equatable {
    var particle = 0
    var particleAmount = 50.0
    var flare = 0.0, flareX = 0.25, flareY = 0.2
    var vhsAmount = 0.0
    var lut: String? = nil
    var lutAmount = 100.0
    var adjust = Adjust()
    var masks: [Mask] = []
    var rays: [Ray] = []
    var bloom = 0.0, halation = 0.0, haze = 0.0, leak = 0.0, vignette = 0.0, grain = 0.0
    var shutter = 0.0, trail = 0.0, stutter = 0.0
    var grade: Grade? = nil
    var lamps: [Lamp]? = nil
    var ambient: Double? = nil
}

let ratios: [(String, CGFloat)] = [("Asli", 0), ("9:16", 9.0 / 16), ("16:9", 16.0 / 9), ("1:1", 1),
                                   ("4:5", 0.8), ("3:4", 0.75), ("4:3", 4.0 / 3), ("2.39:1", 2.39)]

func canvasSize(_ base: CGSize, _ ratio: Int) -> CGSize {
    let r = ratios[ratio].1
    if r == 0 { return base }
    let long = max(base.width, base.height)
    return r >= 1 ? CGSize(width: long, height: long / r) : CGSize(width: long * r, height: long)
}
// MARK: - LUT .cube

struct Cube {
    let size: Int
    let data: Data

    static func load(_ url: URL) -> Cube? {
        guard let text = (try? String(contentsOf: url, encoding: .utf8)) ??
                (try? String(contentsOf: url, encoding: .isoLatin1)) else { return nil }
        var n = 0
        var values: [Float] = []
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            if first == "LUT_3D_SIZE", parts.count > 1 { n = Int(parts[1]) ?? 0; continue }
            if parts.count >= 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                values += [r, g, b, 1]
            }
        }
        guard n > 1, values.count == n * n * n * 4 else { return nil }
        if n > 64 { // Core Image maksimal 64, perkecil
            var small: [Float] = []
            for b in 0..<64 {
                for g in 0..<64 {
                    for r in 0..<64 {
                        let sr = r * (n - 1) / 63, sg = g * (n - 1) / 63, sb = b * (n - 1) / 63
                        let i = (sb * n * n + sg * n + sr) * 4
                        small += values[i..<(i + 4)]
                    }
                }
            }
            values = small
            n = 64
        }
        return Cube(size: n, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

// MARK: - Efek

func colorMatrix(_ img: CIImage, scale: (CGFloat, CGFloat, CGFloat), bias: CGFloat = 0) -> CIImage {
    img.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: scale.0, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: scale.1, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: scale.2, w: 0),
        "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
    ])
}

func highlights(_ img: CIImage, _ threshold: CGFloat) -> CIImage {
    let k = 1 / max(0.05, 1 - threshold)
    return colorMatrix(img, scale: (k, k, k), bias: -threshold * k).applyingFilter("CIColorClamp")
}

func screen(_ top: CIImage, over bottom: CIImage) -> CIImage {
    top.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: bottom])
        .cropped(to: bottom.extent)
}

func mix(_ a: CIImage, _ b: CIImage, _ t: Double) -> CIImage {
    a.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": b, "inputTime": t])
        .cropped(to: a.extent)
}

func radial(_ center: CGPoint, _ r0: CGFloat, _ r1: CGFloat, _ c0: CIColor, _ c1: CIColor, _ rect: CGRect) -> CIImage {
    CIFilter(name: "CIRadialGradient", parameters: [
        "inputCenter": CIVector(cgPoint: center), "inputRadius0": r0, "inputRadius1": r1,
        "inputColor0": c0, "inputColor1": c1
    ])!.outputImage!.cropped(to: rect)
}
// MARK: - Warna

func cube32(_ fn: (Float, Float, Float) -> (Float, Float, Float)) -> Cube {
    let n = 32
    var d = [Float](repeating: 1, count: n * n * n * 4)
    var i = 0
    for b in 0..<n {
        for g in 0..<n {
            for r in 0..<n {
                let o = fn(Float(r) / 31, Float(g) / 31, Float(b) / 31)
                d[i] = min(max(o.0, 0), 1)
                d[i + 1] = min(max(o.1, 0), 1)
                d[i + 2] = min(max(o.2, 0), 1)
                i += 4
            }
        }
    }
    return Cube(size: n, data: d.withUnsafeBufferPointer { Data(buffer: $0) })
}

func adjustCube(_ a: Adjust) -> Cube? {
    if a == Adjust() { return nil }
    let centers: [Float] = [0, 30, 60, 120, 180, 230, 280, 320, 360]
    let gain = powf(2, Float(a.exposure / 100) * 1.5)
    let con = 1 + Float(a.contrast / 100) * 0.8
    let temp = Float(a.temp / 100), tint = Float(a.tint / 100)
    let high = Float(a.highlights / 100), shad = Float(a.shadows / 100)
    let vib = Float(a.vibrance / 100), sat = Float(a.saturation / 100)
    let hs = a.mix.map { Float($0.h / 100) }
    let ss = a.mix.map { Float($0.s / 100) }
    let ls = a.mix.map { Float($0.l / 100) }

    let curve = a.curve

    return cube32 { r1, g1, b1 in
        let r0 = curveValue(curve, r1), g0 = curveValue(curve, g1), b0 = curveValue(curve, b1)
        var r = r0 * gain + temp * 0.12
        var g = g0 * gain - tint * 0.1
        var b = b0 * gain - temp * 0.12
        r = (r - 0.5) * con + 0.5
        g = (g - 0.5) * con + 0.5
        b = (b - 0.5) * con + 0.5
        let l = min(max(0.2126 * r + 0.7152 * g + 0.0722 * b, 0), 1)
        let dark = 1 - l
        let lift = shad * 0.3 * dark * dark * dark + high * 0.3 * l * l * l
        r = min(max(r + lift, 0), 1)
        g = min(max(g + lift, 0), 1)
        b = min(max(b + lift, 0), 1)

        var v = max(r, g, b)
        let d = v - min(r, g, b)
        var s: Float = v > 0 ? d / v : 0
        var h: Float = 0
        if d > 0 {
            if v == r { h = 60 * (g - b) / d }
            else if v == g { h = 60 * ((b - r) / d + 2) }
            else { h = 60 * ((r - g) / d + 4) }
            if h < 0 { h += 360 }
        }
        var k = 0
        while k < 7 && h >= centers[k + 1] { k += 1 }
        let t = (h - centers[k]) / (centers[k + 1] - centers[k])
        let next = (k + 1) % 8
        let dh = hs[k] * (1 - t) + hs[next] * t
        let ds = ss[k] * (1 - t) + ss[next] * t
        let dl = ls[k] * (1 - t) + ls[next] * t
        h = (h + dh * 30 + 360).truncatingRemainder(dividingBy: 360)
        v *= 1 + dl * 0.5 * s
        s *= (1 + ds) * (1 + sat) * (1 + vib * (1 - s))
        s = min(max(s, 0), 1)
        v = min(max(v, 0), 1)

        let c = v * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = v - c
        var o: (Float, Float, Float)
        switch Int(h / 60) {
        case 0: o = (c, x, 0)
        case 1: o = (x, c, 0)
        case 2: o = (0, c, x)
        case 3: o = (0, x, c)
        case 4: o = (x, 0, c)
        default: o = (c, 0, x)
        }
        return (o.0 + m, o.1 + m, o.2 + m)
    }
}

func maskCube(_ m: Mask) -> Cube? {
    if m.kind == .color {
        let cr = Float(m.red), cg = Float(m.green), cb = Float(m.blue)
        let tol = Float(max(0.03, m.tolerance))
        return cube32 { r, g, b in
            let dr = r - cr, dg = g - cg, db = b - cb
            let dist = (dr * dr + dg * dg + db * db).squareRoot()
            let v = min(max((tol - dist) / (tol * 0.4) , 0), 1)
            return (v, v, v)
        }
    }
    if m.kind == .luma {
        let lo = Float(m.low), hi = Float(m.high)
        return cube32 { r, g, b in
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let a = min(max((l - lo + 0.1) / 0.1, 0), 1)
            let z = min(max((hi + 0.1 - l) / 0.1, 0), 1)
            let v = a * z
            return (v, v, v)
        }
    }
    return nil
}

func applyCube(_ cube: Cube, _ img: CIImage) -> CIImage {
    img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
        "inputCubeDimension": cube.size, "inputCubeData": cube.data,
        "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!
    ]).cropped(to: img.extent)
}

// MARK: - Gambar mask

// gambar hitam putih dalam koordinat layar (0...1, kiri atas)
func drawMask(aspect: CGFloat, _ draw: (CGContext, CGSize) -> Void) -> CIImage? {
    let size = CGSize(width: 512, height: max(64, 512 / max(aspect, 0.1)))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let img = UIGraphicsImageRenderer(size: size, format: format).image { c in
        UIColor.black.setFill()
        c.fill(CGRect(origin: .zero, size: size))
        draw(c.cgContext, size)
    }
    return img.cgImage.map { CIImage(cgImage: $0) }
}

func strokeMask(_ strokes: [Stroke], aspect: CGFloat) -> CIImage? {
    if strokes.isEmpty { return nil }
    let img = drawMask(aspect: aspect) { c, size in
        c.setStrokeColor(UIColor.white.cgColor)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        for s in strokes {
            guard let first = s.points.first else { continue }
            c.setLineWidth(CGFloat(s.width) * size.width)
            c.move(to: CGPoint(x: first.x * size.width, y: first.y * size.height))
            for p in s.points { c.addLine(to: CGPoint(x: p.x * size.width, y: p.y * size.height)) }
            c.strokePath()
        }
    }
    guard let m = img else { return nil }
    return m.clampedToExtent().applyingGaussianBlur(sigma: 6).cropped(to: m.extent)
}

func coneMask(_ r: Ray, aspect: CGFloat) -> CIImage? {
    if r.spread >= 355 { return nil }
    let img = drawMask(aspect: aspect) { c, size in
        let center = CGPoint(x: CGFloat(r.x) * size.width, y: CGFloat(r.y) * size.height)
        let a = CGFloat(r.angle) * .pi / 180
        let half = CGFloat(r.spread) * .pi / 360
        let path = UIBezierPath()
        path.move(to: center)
        path.addArc(withCenter: center, radius: (size.width + size.height) * 2,
                    startAngle: a - half, endAngle: a + half, clockwise: true)
        path.close()
        c.setFillColor(UIColor.white.cgColor)
        c.addPath(path.cgPath)
        c.fillPath()
    }
    guard let m = img else { return nil }
    return m.clampedToExtent().applyingGaussianBlur(sigma: 18).cropped(to: m.extent)
}

func stretch(_ m: CIImage, to rect: CGRect) -> CIImage {
    m.transformed(by: CGAffineTransform(scaleX: rect.width / m.extent.width, y: rect.height / m.extent.height))
        .cropped(to: rect)
}

// hasil hitungan yang cukup dibuat sekali setiap pengaturan berubah
struct Prepared {
    var lut: Cube?
    var adjust: Cube?
    var maskShape: [UUID: CIImage] = [:]
    var maskRange: [UUID: Cube] = [:]
    var maskAdjust: [UUID: Cube] = [:]
    var rayArea: [UUID: CIImage] = [:]
    var rayCone: [UUID: CIImage] = [:]
    var grade: Cube?
    var gradeSubject: Cube?
    var auto: [String: CIImage] = [:]

    init() {}
    init(_ fx: FX, lut: Cube?, aspect: CGFloat) {
        self.lut = lut
        adjust = adjustCube(fx.adjust)
        if let g = fx.grade {
            grade = gradeCube(g, subject: false)
            if g.separate { gradeSubject = gradeCube(g, subject: true) }
        }
        for m in fx.masks {
            if m.kind == .brush { maskShape[m.id] = strokeMask(m.strokes, aspect: aspect) }
            maskRange[m.id] = maskCube(m)
            maskAdjust[m.id] = adjustCube(m.adjust)
        }
        for r in fx.rays {
            rayArea[r.id] = strokeMask(r.area, aspect: aspect)
            rayCone[r.id] = coneMask(r, aspect: aspect)
        }
    }
}

func maskImage(_ m: Mask, _ img: CIImage, _ p: Prepared) -> CIImage? {
    let rect = img.extent
    func point(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x * rect.width, y: (1 - q.y) * rect.height) }
    var out: CIImage?
    switch m.kind {
    case .radial:
        let r = CGFloat(m.radius) * rect.width
        out = radial(point(m.center), r * CGFloat(1 - m.feather), r, .white, .black, rect)
    case .linear:
        out = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(cgPoint: point(m.p0)), "inputPoint1": CIVector(cgPoint: point(m.p1)),
            "inputColor0": CIColor.white, "inputColor1": CIColor.black
        ])?.outputImage?.cropped(to: rect)
    case .brush:
        out = p.maskShape[m.id].map { stretch($0, to: rect) }
    case .color, .luma:
        out = p.maskRange[m.id].map { applyCube($0, img) }
    case .person:
        out = p.auto["orang"].map { stretch($0, to: rect) }
    case .sky:
        out = p.auto["langit"].map { stretch($0, to: rect) }
    }
    guard var result = out else { return nil }
    if m.kind == .radial || m.kind == .linear || m.kind == .brush { result = shifted(result, m.shift, rect) }
    return m.invert ? result.applyingFilter("CIColorInvert").cropped(to: rect) : result
}

// MARK: - God rays

func rayLayer(_ img: CIImage, _ ray: Ray, _ p: Prepared) -> CIImage {
    let s = 540 / img.extent.width
    let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    let rect = small.extent
    let c = CGPoint(x: rect.width * (CGFloat(ray.x) + ray.shift.x), y: rect.height * (1 - CGFloat(ray.y) - ray.shift.y))
    let reach = max(rect.width, rect.height) * CGFloat(0.4 + ray.length / 100 * 0.5)
    let falloff = radial(c, 0, reach, .white, .black, rect)
    var emit = highlights(small, CGFloat(ray.threshold / 100))
        .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: falloff])
        .cropped(to: rect)
    let area = p.rayArea[ray.id].map { shifted(stretch($0, to: rect), ray.shift, rect) }
    if let a = area {
        emit = emit.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: a]).cropped(to: rect)
    }
    if ray.fill > 0 {
        let v = CGFloat(ray.fill / 100)
        let shape = area ?? radial(c, rect.width * 0.01, rect.width * 0.1, .white, .black, rect)
        emit = screen(colorMatrix(shape, scale: (v, v, v)), over: emit)
    }
    var step = CGFloat(0.004 + ray.length / 100 * 0.014)
    for _ in 0..<6 {
        let k = 1 + step
        let t = CGAffineTransform(translationX: c.x, y: c.y).scaledBy(x: k, y: k).translatedBy(x: -c.x, y: -c.y)
        emit = mix(emit, emit.transformed(by: t).cropped(to: rect), 0.5).insertingIntermediate()
        step *= 2
    }
    let gain = CGFloat(ray.strength / 100 * 3.5)
    let w = CGFloat(ray.warmth / 100)
    var out = colorMatrix(emit, scale: (gain, gain * (1 - 0.2333 * w), gain * (1 - 0.7333 * w)))
        .applyingFilter("CIColorClamp")
    if let cone = p.rayCone[ray.id] {
        out = out.applyingFilter("CIMultiplyCompositing",
                                 parameters: [kCIInputBackgroundImageKey: shifted(stretch(cone, to: rect), ray.shift, rect)]).cropped(to: rect)
    }
    return out.transformed(by: CGAffineTransform(scaleX: 1 / s, y: 1 / s))
}

func applyFX(_ input: CIImage, _ settings: FX, _ p: Prepared, time: Double) -> CIImage {
    let fx = settings.at(time)
    var img = input
    let rect = input.extent
    let w = rect.width
    if let g = p.grade {
        var graded = applyCube(g, img)
        if let sg = p.gradeSubject, let person = p.auto["orang"] {
            graded = applyCube(sg, img).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: graded, kCIInputMaskImageKey: stretch(person, to: rect)
            ]).cropped(to: rect)
        }
        img = graded
    }
    if let lut = p.lut { img = mix(img, applyCube(lut, img), fx.lutAmount / 100) }
    if let a = p.adjust { img = applyCube(a, img) }
    for m in fx.masks {
        guard let cube = p.maskAdjust[m.id], let mask = maskImage(m, img, p) else { continue }
        img = applyCube(cube, img).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: mask
        ]).cropped(to: rect)
    }
    if fx.bloom > 0 {
        img = img.clampedToExtent().applyingFilter("CIBloom", parameters: [
            "inputRadius": w / 60, "inputIntensity": fx.bloom / 100
        ]).cropped(to: rect)
    }
    if fx.halation > 0 {
        let glow = highlights(img, 0.7).clampedToExtent().applyingGaussianBlur(sigma: Double(w) / 120).cropped(to: rect)
        let a = CGFloat(fx.halation / 100)
        img = screen(colorMatrix(glow, scale: (a, a * 0.25, a * 0.1)), over: img)
    }
    img = applyLamps(img, fx.lamps ?? [], ambient: fx.ambient ?? 100, person: p.auto["orang"])
    let base = img
    for ray in fx.rays { img = screen(rayLayer(base, ray, p), over: img) }
    if fx.haze > 0 {
        let a = CGFloat(fx.haze / 100)
        let fog = CIImage(color: CIColor(red: 0.28 * a, green: 0.25 * a, blue: 0.17 * a)).cropped(to: rect)
        img = screen(fog, over: img)
    }
    if fx.leak > 0 {
        let a = CGFloat(fx.leak / 100)
        let leak = radial(CGPoint(x: rect.minX, y: rect.maxY), 0, w * 1.1,
                          CIColor(red: a, green: 0.45 * a, blue: 0.1 * a), .black, rect)
        img = screen(leak, over: img)
    }
    if fx.flare > 0 { img = lensFlare(img, amount: fx.flare, x: fx.flareX, y: fx.flareY) }
    if fx.particle > 0, let layer = particles(rect, kind: fx.particle, amount: fx.particleAmount, time: time) {
        img = screen(layer, over: img)
    }
    if fx.vhsAmount > 0 { img = vhs(img, amount: fx.vhsAmount) }
    if fx.vignette > 0 {
        let v = CGFloat(1 - fx.vignette / 100 * 0.85)
        let r = hypot(rect.width, rect.height) / 2
        let shade = radial(CGPoint(x: rect.midX, y: rect.midY), r * 0.45, r, .white,
                           CIColor(red: v, green: v, blue: v), rect)
        img = shade.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: rect)
    }
    if fx.grain > 0, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
        let cell = max(1, w / 1400)
        let move = CGAffineTransform(translationX: CGFloat.random(in: -600...0), y: CGFloat.random(in: -600...0))
        let a = CGFloat(fx.grain / 100 * 0.4)
        let mono = noise.transformed(by: move).transformed(by: CGAffineTransform(scaleX: cell, y: cell))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: a)
            ]).cropped(to: rect)
        img = mono.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: rect)
    }
    return img.cropped(to: rect)
}

// MARK: - Shutter lambat (menumpuk frame sebelumnya)

final class Shutter {
    private var previous: CVPixelBuffer?
    private var heldTime = -10.0

    func reset() { previous = nil; heldTime = -10 }

    func apply(_ img: CIImage, _ fx: FX, time: Double, dt: Double) -> CIImage {
        if fx.shutter == 0 && fx.trail == 0 && fx.stutter == 0 { reset(); return img }
        let old = previous.map { CIImage(cvPixelBuffer: $0) }
        let same = old?.extent.size == img.extent.size
        if fx.stutter > 0, same, let o = old {
            let rate = 24 - fx.stutter / 100 * 18
            if time - heldTime >= 0 && time - heldTime < 1 / rate - 0.001 { return o }
        }
        var out = img
        if same, let o = old {
            if fx.shutter > 0 {
                let k = pow(fx.shutter / 100 * 0.92, max(dt, 1.0 / 120) * 30)
                out = mix(out, o, k)
            }
            if fx.trail > 0 {
                let decay = CGFloat(0.7 + fx.trail / 100 * 0.29)
                out = colorMatrix(o, scale: (decay, decay, decay))
                    .applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: out])
                    .cropped(to: img.extent)
            }
        }
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, Int(img.extent.width), Int(img.extent.height), kCVPixelFormatType_32BGRA, attrs, &buffer)
        guard let b = buffer else { return out }
        gpu.render(out, to: b, bounds: img.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        previous = b
        heldTime = time
        return CIImage(cvPixelBuffer: b)
    }
}

// MARK: - Tata letak

func normalize(_ img: CIImage) -> CIImage {
    img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
}

// potong tengah supaya rasionya sama (video gerak Foto Live ke rasio fotonya)
func cropToAspect(_ img: CIImage, _ size: CGSize) -> CIImage {
    let e = img.extent
    let r = size.width / size.height
    var w = e.width, h = e.width / r
    if h > e.height { h = e.height; w = h * r }
    return normalize(img.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h)))
}

// muat ke kanvas, lalu ikuti geser dan zoom klip
func compose(_ img: CIImage, _ canvas: CGSize, zoom: Double = 1, dx: Double = 0, dy: Double = 0) -> CIImage {
    let n = normalize(img)
    let s = min(canvas.width / n.extent.width, canvas.height / n.extent.height) * CGFloat(zoom)
    var out = n.transformed(by: CGAffineTransform(scaleX: s, y: s))
    out = out.transformed(by: CGAffineTransform(
        translationX: (canvas.width - out.extent.width) / 2 + CGFloat(dx) * canvas.width,
        y: (canvas.height - out.extent.height) / 2 - CGFloat(dy) * canvas.height))
    let rect = CGRect(origin: .zero, size: canvas)
    return out.composited(over: CIImage(color: .black).cropped(to: rect)).cropped(to: rect)
}

func loadImage(_ url: URL) -> CIImage? {
    CIImage(contentsOf: url, options: [.applyOrientationProperty: true]).map(normalize)
}

// komposisi video: otomatis tegak dan HDR diubah ke SDR
func sdrComposition(_ asset: AVAsset) -> AVMutableVideoComposition {
    let c = AVMutableVideoComposition(propertiesOf: asset)
    c.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    c.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    c.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    return c
}
// MARK: - Editor + preview

final class PreviewMetal: MTKView, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private let ci: CIContext
    var image: CIImage?

    init() {
        let dev = MTLCreateSystemDefaultDevice()!
        queue = dev.makeCommandQueue()!
        ci = CIContext(mtlDevice: dev)
        super.init(frame: .zero, device: dev)
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = false
        delegate = self
    }
    required init(coder: NSCoder) { fatalError() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let img = image, let drawable = currentDrawable, let cmd = queue.makeCommandBuffer() else { return }
        let out = compose(img, drawableSize)
        ci.render(out, to: drawable.texture, commandBuffer: cmd, bounds: out.extent,
                  colorSpace: CGColorSpaceCreateDeviceRGB())
        cmd.present(drawable)
        cmd.commit()
    }
}

struct PreviewHost: UIViewRepresentable {
    let view: PreviewMetal
    func makeUIView(context: Context) -> PreviewMetal { view }
    func updateUIView(_ uiView: PreviewMetal, context: Context) { uiView.draw() }
}

struct Picked {
    var url: URL
    var isVideo: Bool
    var motion: URL?
    var assetID: String?
}

final class Editor: NSObject, ObservableObject {
    @Published var clips: [Clip] = [] { didSet { dirty = true } }
    @Published var music: [MusicSeg] = []
    @Published var layers: [PixLayer] = [] { didSet { dirty = true } }
    @Published var stage = ""
    let segmenter = Segmenter()
    let layerRenderer = LayerRenderer()
    @Published var fx = FX() {
        didSet {
            autoHideMask(oldValue)
            if fx.lut != oldValue.lut { loadCube() }
            needsPrepare = true
            dirty = true
        }
    }
    @Published var ratio = 0 { didSet { needsPrepare = true; dirty = true } }
    @Published var videoVolume: Double = 1
    @Published var texts: [TextItem] = [] { didSet { dirty = true } }
    @Published var selText: UUID?
    @Published var tracks: [String: [Key]] = [:] { didSet { dirty = true } }
    @Published var presets: [String] = []
    @Published var showOriginal = false { didSet { dirty = true } }
    @Published var undoStack: [Project] = []
    @Published var redoStack: [Project] = []
    var committed = Project()
    var pending: Project?
    var pendingSince: CFTimeInterval = 0
    private var previousImage: CIImage?
    private var lastImage: CIImage?
    private var lastClip: UUID?
    private let textCache = TextCache()
    @Published var luts: [String] = []
    @Published var lutThumbs: [String: UIImage] = [:]
    @Published var selected: UUID?
    @Published var selRay: UUID?
    @Published var selMask: UUID?
    @Published var selLamp: UUID?
    var projectID: String?
    @Published var painting = false
    @Published var brush = 0.08
    @Published var showMask = false { didSet { dirty = true } }
    @Published var playhead: Double = 0
    @Published var playing = false
    @Published var message = ""
    @Published var progress: Double?

    var cube: Cube?
    let preview = PreviewMetal()
    private let player = AVPlayer()
    private let musicPlayer = AVPlayer()
    private var musicLoaded: UUID?
    private var output: AVPlayerItemVideoOutput?
    private var loadedKey: String?
    var frame: CIImage? { didSet { frameID += 1 } }
    var frameID = 0
    private var base: CIImage?      // frame sebelum efek, untuk ambil warna
    private var prepared = Prepared()
    var needsPrepare = true
    var dirty = true
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private let shutter = Shutter()

    override init() {
        super.init()
        try? FileManager.default.createDirectory(at: lutFolder, withIntermediateDirectories: true)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        refreshLUTs()
        refreshPresets()
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
    }

    func refresh() {
        loadedKey = nil
        needsPrepare = true
        dirty = true
        playhead = min(playhead, total)
        if clips.isEmpty { frame = nil; output = nil; player.replaceCurrentItem(with: nil) }
    }

    var total: Double { clips.reduce(0) { $0 + $1.length } }

    // merah hanya saat mengatur area, hilang saat mengatur warnanya
    func autoHideMask(_ old: FX) {
        guard let id = selMask, let a = old.masks.first(where: { $0.id == id }),
              let b = fx.masks.first(where: { $0.id == id }) else { return }
        if a.adjust != b.adjust { showMask = false }
        else if a != b { showMask = true }
    }

    var canvas: CGSize {
        guard let c = clips.first, c.size.width > 0 else { return CGSize(width: 1080, height: 1920) }
        return canvasSize(geoSize(c), ratio)
    }

    func say(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.message == text { self.message = "" } }
        }
    }

    // MARK: LUT

    func refreshLUTs() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: lutFolder.path)) ?? []
        luts = files.filter { $0.lowercased().hasSuffix(".cube") }.sorted()
    }

    private func loadCube() {
        cube = fx.lut.flatMap { Cube.load(lutFolder.appendingPathComponent($0)) }
        if fx.lut != nil && cube == nil { say("File .cube tidak bisa dibaca (harus LUT 3D)") }
    }

    func importLUT(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "cube" else { say("Pilih file .cube"); return }
        let dest = lutFolder.appendingPathComponent(url.lastPathComponent)
        if dest.path != url.path {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: url, to: dest)
        }
        refreshLUTs()
        makeThumbs()
        fx.lut = url.lastPathComponent
    }

    // contoh kecil tiap LUT dari gambar yang sedang tampil
    func makeThumbs() {
        guard let source = base else { return }
        let s = 96 / source.extent.width
        let small = source.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = gpu.createCGImage(small, from: small.extent) else { return }
        let names = luts
        DispatchQueue.global(qos: .userInitiated).async {
            let img = CIImage(cgImage: cg)
            var result: [String: UIImage] = ["": UIImage(cgImage: cg)]
            for n in names {
                if let c = Cube.load(lutFolder.appendingPathComponent(n)),
                   let out = gpu.createCGImage(applyCube(c, img), from: img.extent) {
                    result[n] = UIImage(cgImage: out)
                }
            }
            DispatchQueue.main.async { self.lutThumbs = result }
        }
    }

    // MARK: media

    func add(_ item: Picked) {
        var clip: Clip
        if item.isVideo {
            let asset = AVURLAsset(url: item.url)
            let d = asset.duration.seconds
            guard d > 0, !asset.tracks(withMediaType: .video).isEmpty else { say("Video tidak bisa dibuka"); return }
            clip = Clip(url: item.url, isVideo: true, assetID: item.assetID, duration: d, end: d,
                        size: sdrComposition(asset).renderSize)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 200, height: 200)
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) { clip.thumb = UIImage(cgImage: cg) }
        } else {
            guard let img = loadImage(item.url) else { say("Foto tidak bisa dibuka"); return }
            clip = Clip(url: item.url, isVideo: false, assetID: item.assetID, size: img.extent.size)
            if let m = item.motion {
                let d = AVURLAsset(url: m).duration.seconds
                if d > 0.2 {
                    clip.motion = m
                    clip.motionLength = d
                    clip.end = d
                }
            }
            let s = 200 / img.extent.width
            let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
            if let cg = gpu.createCGImage(small, from: small.extent) { clip.thumb = UIImage(cgImage: cg) }
        }
        clips.append(clip)
        if selected == nil { selected = clip.id }
        needsPrepare = true
        loadedKey = nil
    }

    func addMusic(_ url: URL, scoped: Bool) {
        let ok = scoped && url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let dest = mediaURL(url.pathExtension)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { say("Gagal mengambil lagu"); return }
        let asset = AVURLAsset(url: dest)
        if asset.tracks(withMediaType: .audio).isEmpty { say("File ini tidak ada suaranya"); return }
        let d = asset.duration.seconds
        let at = music.map { $0.at + $0.length }.max() ?? 0
        let seg = MusicSeg(url: dest, name: url.lastPathComponent, duration: d,
                           at: at < total ? at : 0, end: min(d, max(total, 3)), peaks: waveform(dest))
        music.append(seg)
        selected = seg.id
    }

    // MARK: preview

    // posisi global -> (indeks klip, waktu lokal)
    func locate(_ t: Double) -> (Int, Double)? {
        var offset = 0.0
        for (i, c) in clips.enumerated() {
            if t < offset + c.length || i == clips.count - 1 { return (i, min(max(t - offset, 0), c.length)) }
            offset += c.length
        }
        return nil
    }

    var currentClip: Int? { locate(playhead)?.0 }

    func offset(of index: Int) -> Double { clips.prefix(index).reduce(0) { $0 + $1.length } }

    private func load(_ clip: Clip, at local: Double) {
        let media: URL? = clip.isVideo ? clip.url : (playing && clip.isLive ? clip.motion : nil)
        let key = clip.id.uuidString + (media == nil ? "-foto" : "-video")
        if loadedKey != key {
            loadedKey = key
            frame = nil
            shutter.reset()
            if let url = media {
                let asset = AVURLAsset(url: url)
                let item = AVPlayerItem(asset: asset)
                item.videoComposition = sdrComposition(asset)
                item.audioTimePitchAlgorithm = .spectral
                let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ])
                item.add(out)
                output = out
                player.replaceCurrentItem(with: item)
            } else {
                output = nil
                player.replaceCurrentItem(with: nil)
                if let img = loadImage(clip.url) {
                    let s = min(1, 1440 / max(img.extent.width, img.extent.height))
                    frame = img.transformed(by: CGAffineTransform(scaleX: s, y: s)).insertingIntermediate()
                }
            }
        }
        if media != nil {
            player.seek(to: CMTime(seconds: clip.sourceTime(local), preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
            player.volume = Float(videoVolume)
            if playing {
                player.play()
                player.rate = Float(clip.speedNow(local))
            }
        }
        dirty = true
    }

    func seek(_ t: Double) {
        playhead = min(max(t, 0), total)
        guard let pos = locate(playhead) else { return }
        load(clips[pos.0], at: pos.1)
    }

    func togglePlay() {
        if playing { pause(); return }
        if clips.isEmpty { return }
        if playhead >= total - 0.05 { playhead = 0 }
        playing = true
        musicLoaded = nil
        loadedKey = nil
        seek(playhead)
    }

    func pause() {
        if playing { loadedKey = nil }
        playing = false
        player.pause()
        musicPlayer.pause()
        musicLoaded = nil
        shutter.reset()
    }

    private func syncMusic() {
        guard let s = music.first(where: { playhead >= $0.at && playhead < $0.at + $0.length }) else {
            musicPlayer.pause()
            musicLoaded = nil
            return
        }
        musicPlayer.volume = Float(s.gain(playhead - s.at))
        if musicLoaded == s.id { return }
        musicLoaded = s.id
        musicPlayer.replaceCurrentItem(with: AVPlayerItem(url: s.url))
        musicPlayer.seek(to: CMTime(seconds: s.start + playhead - s.at, preferredTimescale: 600))
                musicPlayer.play()
    }

    @objc private func tick(_ l: CADisplayLink) {
        let dt = last == 0 ? 0 : l.timestamp - last
        last = l.timestamp
        track(l.timestamp)
        if clips.isEmpty { if preview.image != nil { preview.image = nil; preview.draw() }; return }
        if playing, let pos = locate(playhead) {
            let (i, local) = pos
            let c = clips[i]
            var now = local + dt
            if output != nil { now = c.localTime(player.currentTime().seconds) }
            if output != nil && c.usesCurve {
                let rate = Float(c.speedNow(local))
                if abs(player.rate - rate) > 0.03 { player.rate = rate }
            }
            if now.isNaN { now = local }
            if now >= c.length - 0.04 {
                if i + 1 >= clips.count { playhead = total; pause() } else { seek(offset(of: i + 1) + 0.001) }
            } else {
                playhead = offset(of: i) + max(0, now)
            }
            if playing { syncMusic() }
        } else if loadedKey == nil {
            seek(playhead)
        }
        if let out = output {
            let t = player.currentTime()
            if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                var img = CIImage(cvPixelBuffer: pb)
                if let i = currentClip, !clips[i].isVideo { img = cropToAspect(img, clips[i].size) }
                frame = img
                dirty = true
            }
        }
        guard let f = frame, let i = currentClip, dirty || playing else { return }
        dirty = false
        let c = canvas
        if needsPrepare {
            needsPrepare = false
            prepared = Prepared(fx, lut: cube, aspect: c.width / c.height)
        }
        let s = min(1, 720 / min(c.width, c.height))
        let size = CGSize(width: floor(c.width * s), height: floor(c.height * s))
        let clip = clips[i]
        var img = compose(applyGeometry(f, clip.geometry), size, zoom: clip.zoom, dx: clip.dx, dy: clip.dy)
        base = img
        if playing { img = shutter.apply(img, fx, time: playhead, dt: dt) }
        if lastClip != clip.id { previousImage = lastImage; lastClip = clip.id }
        let placed = fx.locked(clip, clip.sourceTime(playhead - offset(of: i)), size, tracks)
        let place = "\(clip.zoom)|\(clip.dx)|\(clip.dy)|\(size.width)x\(size.height)"
        let shape = String(describing: clip.geometry)
        let key = "\(clip.id)|\(frameID)|" + place + shape
        let ready = autoMasks(prepared, fx, img, segmenter, key: key, accurate: false)
        var out = showOriginal ? img : applyFX(img, placed, ready, time: playhead)
        lastImage = out
        if playing && !showOriginal {
            out = transitionFX(out, clip: clip, next: clips.indices.contains(i + 1) ? clips[i + 1] : nil,
                               local: playhead - offset(of: i), previous: previousImage)
        }
        if !showOriginal { out = layerRenderer.draw(layers, on: out, time: playhead) }
        out = textCache.draw(texts, on: out, time: playhead)
        if showMask, let m = fx.at(playhead).masks.first(where: { $0.id == selMask }), let mask = maskImage(m, out, ready) {
            let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0.3)).cropped(to: out.extent)
            let tinted = mix(out, red, 0.65)
            out = tinted.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: mask
            ]).cropped(to: out.extent)
        }
        preview.image = out
        preview.draw()
    }

    // MARK: sentuhan di preview

    func pickColor(_ p: CGPoint) {
        guard let img = base, let i = fx.masks.firstIndex(where: { $0.id == selMask }) else { return }
        var source = img
        if let g = prepared.grade { source = applyCube(g, source) }
        if let lut = prepared.lut { source = mix(source, applyCube(lut, source), fx.lutAmount / 100) }
        if let a = prepared.adjust { source = applyCube(a, source) }
        let x = min(max(p.x * source.extent.width, 0), source.extent.width - 1)
        let y = min(max((1 - p.y) * source.extent.height, 0), source.extent.height - 1)
        var px = [UInt8](repeating: 0, count: 4)
        gpu.render(source, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        fx.masks[i].red = Double(px[0]) / 255
        fx.masks[i].green = Double(px[1]) / 255
        fx.masks[i].blue = Double(px[2]) / 255
    }

    // MARK: edit

    var selectedIndex: Int? { clips.firstIndex { $0.id == selected } }
    var selectedMusic: Int? { music.firstIndex { $0.id == selected } }

    func changed() { pause(); loadedKey = nil; playhead = min(playhead, total) }

    func split() {
        pause()
        if let n = selectedLayer {
            let l = layers[n]
            let cut = playhead - l.at
            guard cut > 0.2, cut < l.length - 0.2 else { say("Taruh garis waktu di tengah layer"); return }
            var a = l, b = l
            a.length = cut
            b.id = UUID()
            b.at = playhead
            b.length = l.length - cut
            if l.isVideo { b.start = l.start + cut }
            layers.replaceSubrange(n...n, with: [a, b])
            selected = b.id
            return
        }
        if let m = selectedMusic {
            let s = music[m]
            let cut = playhead - s.at
            guard cut > 0.2, cut < s.length - 0.2 else { say("Taruh garis waktu di tengah lagu"); return }
            var a = s, b = s
            a.end = s.start + cut
            b.id = UUID()
            b.start = a.end
            b.at = playhead
            music.replaceSubrange(m...m, with: [a, b])
            selected = b.id
            return
        }
        guard let pos = locate(playhead), pos.1 > 0.2, pos.1 < clips[pos.0].length - 0.2 else {
            say("Taruh garis waktu di tengah klip"); return
        }
        let (i, local) = pos
        var a = clips[i], b = clips[i]
        b.id = UUID()
        let cutAt = a.sourceTime(local)
        if a.usesCurve {
            let frac = (cutAt - a.start) / max(a.end - a.start, 0.001)
            a.speedCurve = clips[i].curvePart(0, frac)
            b.speedCurve = clips[i].curvePart(frac, 1)
        }
        a.end = cutAt
        b.start = cutAt
        // foto diam yang dipotong tetap foto diam
        if !a.isVideo && !clips[i].isLive { a.motion = nil; b.motion = nil }
        clips.replaceSubrange(i...i, with: [a, b])
        selected = b.id
        changed()
    }

    func delete() {
        pause()
        if let n = selectedLayer { layers.remove(at: n); selected = nil; return }
        if let m = selectedMusic { music.remove(at: m); selected = nil; return }
        guard let i = selectedIndex else { return }
        clips.remove(at: i)
        selected = clips.indices.contains(i) ? clips[i].id : clips.last?.id
        if clips.isEmpty { frame = nil; output = nil; player.replaceCurrentItem(with: nil) }
        changed()
    }

    func move(_ step: Int) {
        guard let i = selectedIndex, clips.indices.contains(i + step) else { return }
        clips.swapAt(i, i + step)
        changed()
    }

    func trim(_ original: Clip, seconds d: Double, left: Bool) {
        guard let i = clips.firstIndex(where: { $0.id == original.id }) else { return }
        var c = original
        if c.isVideo {
            let pace = original.usesCurve ? (original.end - original.start) / original.length : original.speed
            let delta = d * pace
            let minimum = 0.1 * pace
            if left { c.start = min(max(0, original.start + delta), original.end - minimum) }
            else { c.end = max(min(c.duration, original.end + delta), original.start + minimum) }
        } else if left {
            if original.isLive {
                let s = original.start + d
                if s >= 0 { c.start = min(s, original.end - 0.5) }
                else { c.start = 0; c.end = min(60, original.end - s) }
            } else {
                c.end = original.start + min(max(original.end - original.start - d, 0.5), 60)
            }
        } else {
            c.end = original.start + min(max(original.end - original.start + d, 0.5), 60)
        }
        clips[i] = c
        changed()
    }

    func trimMusic(_ original: MusicSeg, seconds d: Double, left: Bool) {
        guard let i = music.firstIndex(where: { $0.id == original.id }) else { return }
        var s = original
        if left {
            let dd = min(max(d, -min(original.start, original.at)), original.length - 0.2)
            s.start += dd
            s.at += dd
        } else {
            s.end = max(min(s.duration, original.end + d), original.start + 0.2)
        }
        music[i] = s
        pause()
    }
}
// MARK: - Ekspor

enum ExportKind: String, CaseIterable { case video = "Video", photo = "Foto", live = "Foto Live" }

struct ExportOptions {
    var kind = ExportKind.video
    var resolution = 0   // indeks resNames, 0 = asli
    var fps = 30
    var bitrate = 12.0   // Mbps
}

let resNames = ["Asli", "480p", "720p", "1080p", "2K", "4K"]
let resShort: [CGFloat] = [0, 480, 720, 1080, 1440, 2160]

func exportSize(_ canvas: CGSize, _ index: Int) -> CGSize {
    var s: CGFloat = 1
    if index > 0 { s = resShort[index] / min(canvas.width, canvas.height) }
    else { s = min(1, 4096 / max(canvas.width, canvas.height)) }
    return CGSize(width: floor(canvas.width * s / 2) * 2, height: floor(canvas.height * s / 2) * 2)
}

struct PixiError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

final class FrameSource {
    private var still: CIImage?
    private var reader: AVAssetReader?
    private var out: AVAssetReaderVideoCompositionOutput?
    private var current: CMSampleBuffer?
    private var next: CMSampleBuffer?
    private var liveSize: CGSize?

    init(_ clip: Clip) throws {
        guard let url = clip.mediaURL else {
            still = loadImage(clip.url)
            return
        }
        if !clip.isVideo { liveSize = clip.size }
        let asset = AVURLAsset(url: url)
        let r = try AVAssetReader(asset: asset)
        r.timeRange = CMTimeRange(start: CMTime(seconds: clip.start, preferredTimescale: 600),
                                  duration: CMTime(seconds: clip.end - clip.start, preferredTimescale: 600))
        let o = AVAssetReaderVideoCompositionOutput(
            videoTracks: asset.tracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        o.videoComposition = sdrComposition(asset)
        r.add(o)
        guard r.startReading() else { throw PixiError("Video tidak bisa dibaca") }
        reader = r
        out = o
        next = o.copyNextSampleBuffer()
    }

    private func image(_ sb: CMSampleBuffer) -> CIImage? {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        if let s = liveSize { return cropToAspect(img, s) }
        return img
    }

    // blend = true: campur dua frame berdekatan supaya slow motion lebih mulus
    func frame(at time: Double, blend: Bool) -> CIImage? {
        if let s = still { return s }
        while let n = next, CMSampleBufferGetPresentationTimeStamp(n).seconds <= time + 0.001 {
            current = n
            next = out?.copyNextSampleBuffer()
        }
        guard let sb = current ?? next, let img = image(sb) else { return nil }
        if blend, let cur = current, let n = next, let other = image(n) {
            let a = CMSampleBufferGetPresentationTimeStamp(cur).seconds
            let b = CMSampleBufferGetPresentationTimeStamp(n).seconds
            if b > a {
                let t = min(max((time - a) / (b - a), 0), 1)
                return mix(img, other, t * t * (3 - 2 * t))
            }
        }
        return img
    }
}

struct Job {
    var clips: [Clip]
    var music: [MusicSeg]
    var fx: FX
    var cube: Cube?
    var videoVolume: Double
    var texts: [TextItem] = []
    var timeOffset = 0.0
    var tracks: [String: [Key]] = [:]
    var layers: [PixLayer] = []
}

func audioMix(_ job: Job, limit: Double) -> (AVMutableComposition, AVMutableAudioMix)? {
    let comp = AVMutableComposition()
    let mixer = AVMutableAudioMix()
    var params: [AVMutableAudioMixInputParameters] = []
    func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 44100) }
    func newTrack() -> AVMutableCompositionTrack? {
        comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
    }

    var offset = 0.0
    var clipTrack: AVMutableCompositionTrack?
    for c in job.clips {
        if offset < limit, let url = c.mediaURL, let src = AVURLAsset(url: url).tracks(withMediaType: .audio).first {
            if clipTrack == nil { clipTrack = newTrack() }
            let len = min(c.length, limit - offset)
            let pieces = c.usesCurve ? 24 : 1
            for k in 0..<pieces {
                let from = len * Double(k) / Double(pieces)
                let to = len * Double(k + 1) / Double(pieces)
                let first = c.sourceTime(from)
                let sourceLength = c.isVideo ? c.sourceTime(to) - first : to - from
                let begin = c.isVideo ? first : c.start + from
                try? clipTrack?.insertTimeRange(CMTimeRange(start: time(begin), duration: time(sourceLength)),
                                                of: src, at: time(offset + from))
                if c.isVideo && abs(sourceLength - (to - from)) > 0.001 {
                    clipTrack?.scaleTimeRange(CMTimeRange(start: time(offset + from), duration: time(sourceLength)),
                                              toDuration: time(to - from))
                }
            }
        }
        offset += c.length
    }
    if let t = clipTrack {
        let p = AVMutableAudioMixInputParameters(track: t)
        p.setVolume(Float(job.videoVolume), at: .zero)
        params.append(p)
    }
    for s in job.music where s.at < limit {
        guard let src = AVURLAsset(url: s.url).tracks(withMediaType: .audio).first, let t = newTrack() else { continue }
        let len = min(s.length, limit - s.at)
        try? t.insertTimeRange(CMTimeRange(start: time(s.start), duration: time(len)), of: src, at: time(s.at))
        let p = AVMutableAudioMixInputParameters(track: t)
        let volume = Float(s.volume)
        let fadeIn = min(s.fadeIn, len)
        if fadeIn <= 0 { p.setVolume(volume, at: .zero) }
        if fadeIn > 0 {
            p.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                            timeRange: CMTimeRange(start: time(s.at), duration: time(fadeIn)))
        }
        let fadeOut = min(s.fadeOut, len - fadeIn)
        if fadeOut > 0 {
            p.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                            timeRange: CMTimeRange(start: time(s.at + len - fadeOut), duration: time(fadeOut)))
        }
        params.append(p)
    }
    if params.isEmpty { return nil }
    mixer.inputParameters = params
    return (comp, mixer)
}
func liveItem(_ key: String, _ value: NSCopying & NSObjectProtocol, _ type: String) -> AVMutableMetadataItem {
    let item = AVMutableMetadataItem()
    item.keySpace = .quickTimeMetadata
    item.key = key as NSString
    item.value = value
    item.dataType = type
    return item
}

func writeVideo(_ job: Job, size: CGSize, fps: Int, bitrate: Double, limit: Double, liveID: String?,
                progress: @escaping (Double) -> Void) throws -> URL {
    let url = tempURL("mov")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let hevc = max(size.width, size.height) > 1920
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width),
        AVVideoHeightKey: Int(size.height),
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Int(bitrate * 1_000_000)],
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]
    ])
    video.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(size.width),
        kCVPixelBufferHeightKey as String: Int(size.height)
    ])
    writer.add(video)

    let duration = min(limit, job.clips.reduce(0) { $0 + $1.length })

    var audioReader: AVAssetReader?
    var audioOut: AVAssetReaderAudioMixOutput?
    var audio: AVAssetWriterInput?
    if let built = audioMix(job, limit: duration) {
        let (comp, mix) = built
        let r = try AVAssetReader(asset: comp)
        r.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 44100))
        let o = AVAssetReaderAudioMixOutput(audioTracks: comp.tracks(withMediaType: .audio), audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        o.audioMix = mix
        o.audioTimePitchAlgorithm = .spectral
        r.add(o)
        let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192000
        ])
        a.expectsMediaDataInRealTime = false
        writer.add(a)
        audioReader = r
        audioOut = o
        audio = a
    }

    var meta: AVAssetWriterInputMetadataAdaptor?
    if let id = liveID {
        writer.metadata = [liveItem("com.apple.quicktime.content.identifier", id as NSString,
                                    "com.apple.metadata.datatype.UTF-8")]
        let spec: NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString:
                "com.apple.metadata.datatype.int8"
        ]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc)
        writer.add(input)
        meta = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
    }

    guard writer.startWriting() else { throw writer.error ?? PixiError("Tidak bisa menulis video") }
    writer.startSession(atSourceTime: .zero)
    if let m = meta {
        let item = liveItem("com.apple.quicktime.still-image-time", NSNumber(value: 0),
                            "com.apple.metadata.datatype.int8")
        let range = CMTimeRange(start: CMTime(seconds: duration / 2, preferredTimescale: 600),
                                duration: CMTime(value: 1, timescale: 100))
        m.append(AVTimedMetadataGroup(items: [item], timeRange: range))
        m.assetWriterInput.markAsFinished()
    }

    let group = DispatchGroup()
    let frames = max(1, Int(duration * Double(fps)))
    var index = 0
    var clipIndex = 0
    var clipOffset = 0.0
    var source: FrameSource?
    var failure: Error?

    let shutter = Shutter()
    let textCache = TextCache()
    let segmenter = Segmenter()
    let layerRenderer = LayerRenderer()
    var previousImage: CIImage?
    var lastImage: CIImage?
    let prepared = Prepared(job.fx, lut: job.cube, aspect: size.width / size.height)

    group.enter()
    var videoDone = false
    video.requestMediaDataWhenReady(on: DispatchQueue(label: "pixi.video")) {
        while !videoDone && video.isReadyForMoreMediaData {
            var finished = index >= frames || writer.status != .writing
            if !finished {
                autoreleasepool {
                    let t = Double(index) / Double(fps)
                    while clipIndex < job.clips.count - 1 && t >= clipOffset + job.clips[clipIndex].length {
                        clipOffset += job.clips[clipIndex].length
                        clipIndex += 1
                        source = nil
                        shutter.reset()
                        previousImage = lastImage
                    }
                    let clip = job.clips[clipIndex]
                    do { if source == nil { source = try FrameSource(clip) } }
                    catch { failure = error; finished = true; return }
                    var buffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
                    let blend = clip.isVideo && clip.speedNow(t - clipOffset) < 1
                    guard let buf = buffer,
                          let raw = source?.frame(at: clip.sourceTime(t - clipOffset), blend: blend) else {
                        failure = PixiError("Gagal merender frame"); finished = true; return
                    }
                    var img = compose(applyGeometry(raw, clip.geometry), size, zoom: clip.zoom, dx: clip.dx, dy: clip.dy)
                    img = shutter.apply(img, job.fx, time: t, dt: 1 / Double(fps))
                    let placed = job.fx.locked(clip, clip.sourceTime(t - clipOffset), size, job.tracks)
                    let ready = autoMasks(prepared, job.fx, img, segmenter, key: "\(index)", accurate: true)
                    img = applyFX(img, placed, ready, time: t + job.timeOffset)
                    if job.clips.contains(where: { $0.transition == 2 }),
                       t + 2 / Double(fps) >= clipOffset + clip.length {
                        // simpan frame terakhir klip untuk dissolve berikutnya
                        lastImage = gpu.createCGImage(img, from: img.extent).map { CIImage(cgImage: $0) }
                    }
                    let next = job.clips.indices.contains(clipIndex + 1) ? job.clips[clipIndex + 1] : nil
                    img = transitionFX(img, clip: clip, next: next, local: t - clipOffset, previous: previousImage)
                    img = layerRenderer.draw(job.layers, on: img, time: t + job.timeOffset)
                    img = textCache.draw(job.texts, on: img, time: t + job.timeOffset)
                    gpu.render(img, to: buf, bounds: CGRect(origin: .zero, size: size),
                               colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                    if !adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) {
                        failure = writer.error; finished = true
                    }
                    index += 1
                    if index % 5 == 0 { progress(Double(index) / Double(frames)) }
                }
            }
            if finished {
                videoDone = true
                video.markAsFinished()
                group.leave()
            }
        }
    }

    if let a = audio, let o = audioOut, let r = audioReader {
        r.startReading()
        group.enter()
        var audioDone = false
        a.requestMediaDataWhenReady(on: DispatchQueue(label: "pixi.audio")) {
            while !audioDone && a.isReadyForMoreMediaData {
                if let sb = o.copyNextSampleBuffer(), a.append(sb) { continue }
                audioDone = true
                a.markAsFinished()
                group.leave()
            }
        }
    }

    group.wait()
    if let e = failure { writer.cancelWriting(); throw e }
    let wait = DispatchSemaphore(value: 0)
    writer.finishWriting { wait.signal() }
    wait.wait()
    if writer.status != .completed { throw writer.error ?? PixiError("Ekspor gagal") }
    return url
}

// metadata asli (EXIF, GPS, kamera) ikut disalin
func writePhoto(_ img: CIImage, source: URL, liveID: String?) throws -> URL {
    let src = CGImageSourceCreateWithURL(source as CFURL, nil)
    var props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
    // piksel sudah tegak, jadi tag orientasi dibuat normal
    props[kCGImagePropertyOrientation as String] = 1
    if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        props[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    var type = src.flatMap { CGImageSourceGetType($0) }.map { $0 as String } ?? UTType.jpeg.identifier
    if let id = liveID {
        type = UTType.jpeg.identifier
        var apple = props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
        apple["17"] = id
        props[kCGImagePropertyMakerAppleDictionary as String] = apple
    }
    props[kCGImageDestinationLossyCompressionQuality as String] = 0.95

    let space = img.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
    guard let cg = gpu.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: space) else {
        throw PixiError("Gagal merender foto")
    }
    var url = tempURL(UTType(type)?.preferredFilenameExtension ?? "jpg")
    var dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)
    if dest == nil { // format asli tidak bisa ditulis (misalnya RAW)
        url = tempURL("jpg")
        dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    }
    guard let d = dest else { throw PixiError("Gagal membuat file foto") }
    CGImageDestinationAddImage(d, cg, props as CFDictionary)
    if !CGImageDestinationFinalize(d) { throw PixiError("Gagal menyimpan foto") }
    return url
}
func saveToLibrary(photo: URL?, video: URL?, live: Bool, assetID: String?) throws {
    let original = assetID.flatMap { PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject }
    try PHPhotoLibrary.shared().performChangesAndWait {
        let req = PHAssetCreationRequest.forAsset()
        if let p = photo {
            req.addResource(with: .photo, fileURL: p, options: nil)
            if let v = video, live { req.addResource(with: .pairedVideo, fileURL: v, options: nil) }
        } else if let v = video {
            req.addResource(with: .video, fileURL: v, options: nil)
        }
        if photo != nil, let o = original {
            req.creationDate = o.creationDate
            req.location = o.location
        }
    }
}

extension Editor {
    func export(_ options: ExportOptions) {
        pause()
        guard let first = clips.first, progress == nil else { return }
        commit()
        let job = Job(clips: clips, music: music, fx: fx, cube: cube, videoVolume: videoVolume, texts: texts, tracks: tracks, layers: layers)
        let now = playhead
        let clipStart = offset(of: currentClip ?? 0)
        let size = exportSize(canvas, options.resolution)
        let ratio = self.ratio
        let at = locate(playhead)
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.global(qos: .userInitiated).async {
            let report: (Double) -> Void = { p in DispatchQueue.main.async { if self.progress != nil { self.progress = p } } }
            do {
                switch options.kind {
                case .video:
                    let v = try writeVideo(job, size: size, fps: options.fps, bitrate: options.bitrate,
                                           limit: .infinity, liveID: nil, progress: report)
                    try saveToLibrary(photo: nil, video: v, live: false, assetID: nil)
                case .photo, .live:
                    let (i, local) = at ?? (0, 0)
                    let clip = job.clips[i]
                    var img: CIImage
                    if clip.isVideo {
                        let source = try FrameSource(clip)
                        guard let raw = source.frame(at: clip.sourceTime(local), blend: false) else { throw PixiError("Frame kosong") }
                        img = compose(applyGeometry(raw, clip.geometry), size, zoom: clip.zoom, dx: clip.dx, dy: clip.dy)
                    } else {
                        guard let full = loadImage(clip.url) else { throw PixiError("Foto tidak bisa dibuka") }
                        let shaped = applyGeometry(full, clip.geometry)
                        var target = canvasSize(shaped.extent.size, ratio) // foto selalu resolusi penuh
                        if options.resolution > 0 { target = exportSize(target, options.resolution) }
                        img = compose(shaped, target, zoom: clip.zoom, dx: clip.dx, dy: clip.dy)
                    }
                    let prepared = Prepared(job.fx, lut: job.cube, aspect: img.extent.width / img.extent.height)
                    let placed = job.fx.locked(clip, clip.sourceTime(local), img.extent.size, job.tracks)
                    let ready = autoMasks(prepared, job.fx, img, Segmenter(), key: "foto", accurate: true)
                    img = applyFX(img, placed, ready, time: now)
                    img = LayerRenderer().draw(job.layers, on: img, time: now)
                    img = TextCache().draw(job.texts, on: img, time: now)
                    let source = clip.isVideo ? first.url : clip.url
                    let asset = clip.isVideo ? nil : clip.assetID
                    let untouched = !clip.isVideo && job.fx == FX() && job.texts.isEmpty && job.layers.isEmpty && clip.geometry == nil && ratio == 0 && options.resolution == 0
                        && clip.zoom == 1 && clip.dx == 0 && clip.dy == 0

                    if options.kind == .photo {
                        // tanpa editan: file asli disalin apa adanya
                        let p = try untouched ? clip.url : writePhoto(img, source: source, liveID: nil)
                        try saveToLibrary(photo: p, video: nil, live: false, assetID: asset)
                    } else {
                        let id = UUID().uuidString
                        let p = try writePhoto(img, source: source, liveID: id)
                        var motion = job
                        var part = clip
                        motion.music = []
                        motion.timeOffset = clipStart
                        part.transition = 0
                        if clip.isVideo {
                            // ambil 3 detik di sekitar garis waktu
                            let pace = clip.speedNow(local)
                            part.speed = pace
                            part.speedCurve = nil
                            let span = 3 * pace
                            part.start = max(clip.start, min(clip.sourceTime(local) - span / 2, clip.end - span))
                            part.end = min(clip.end, part.start + span)
                        } else if !clip.isLive {
                            part.motion = nil
                            part.start = 0
                            part.end = 3
                        }
                        motion.clips = [part]
                        var liveSize = exportSize(img.extent.size, 0)
                        if min(liveSize.width, liveSize.height) > 1080 { liveSize = exportSize(liveSize, 3) }
                        let v = try writeVideo(motion, size: liveSize, fps: 30, bitrate: 14, limit: 3.2,
                                               liveID: id, progress: report)
                        try saveToLibrary(photo: p, video: v, live: true, assetID: asset)
                    }
                }
                self.say("Tersimpan di Foto")
            } catch {
                self.say("Gagal: \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                self.progress = nil
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }
}
// MARK: - Impor

struct MediaPicker: UIViewControllerRepresentable {
    var videosOnly = false
    var imagesOnly = false
    var limit = 0
    let done: ([Picked]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var c = PHPickerConfiguration(photoLibrary: .shared())
        c.selectionLimit = limit
        c.selection = .ordered
        c.preferredAssetRepresentationMode = .current
        c.filter = videosOnly ? .videos : .any(of: [.images, .videos])
        if imagesOnly { c.filter = .images }
        let vc = PHPickerViewController(configuration: c)
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: ([Picked]) -> Void
        init(_ done: @escaping ([Picked]) -> Void) { self.done = done }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            var out = [Picked?](repeating: nil, count: results.count)
            let group = DispatchGroup()
            let lock = NSLock()
            func set(_ i: Int, _ item: Picked) { lock.lock(); out[i] = item; lock.unlock() }

            for (i, r) in results.enumerated() {
                let provider = r.itemProvider
                let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                group.enter()
                if !isVideo && provider.canLoadObject(ofClass: PHLivePhoto.self) {
                    provider.loadObject(ofClass: PHLivePhoto.self) { object, _ in
                        guard let live = object as? PHLivePhoto else { group.leave(); return }
                        self.extract(live) { photo, video in
                            if let p = photo { set(i, Picked(url: p, isVideo: false, motion: video, assetID: r.assetIdentifier)) }
                            group.leave()
                        }
                    }
                } else {
                    let type = isVideo ? UTType.movie.identifier : UTType.image.identifier
                    provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                        if let url = url {
                            let dest = mediaURL(url.pathExtension)
                            if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                                set(i, Picked(url: dest, isVideo: isVideo, motion: nil, assetID: r.assetIdentifier))
                            }
                        }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) { self.done(out.compactMap { $0 }) }
        }

        // ambil foto asli dan video geraknya dari Foto Live
        private func extract(_ live: PHLivePhoto, _ done: @escaping (URL?, URL?) -> Void) {
            let all = PHAssetResource.assetResources(for: live)
            var photo: URL?
            var video: URL?
            let group = DispatchGroup()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            for res in all where res.type == .photo || res.type == .pairedVideo {
                let dest = mediaURL((res.originalFilename as NSString).pathExtension)
                group.enter()
                PHAssetResourceManager.default().writeData(for: res, toFile: dest, options: options) { error in
                    if error == nil {
                        if res.type == .photo { photo = dest } else { video = dest }
                    }
                    group.leave()
                }
            }
            group.notify(queue: .global()) { done(photo, video) }
        }
    }
}

// MARK: - Layar utama

enum SheetKind: Int, Identifiable { case media, musicVideo, export, layer; var id: Int { rawValue } }
enum Tool: String, CaseIterable {
    case edit = "Edit", size = "Ukuran", crop = "Crop", layer = "Layer", grade = "Tiru Warna", light = "Lampu", color = "Warna", lut = "LUT", mask = "Mask", rays = "God Rays", effect = "Efek", text = "Teks", preset = "Preset", audio = "Audio"
}

struct RootView: View {
    @ObservedObject var ed: Editor
    let back: () -> Void
    @State private var tool = Tool.edit
    @State private var sheet: SheetKind?
    @State private var importing = false
    @State private var importingLUT = false
    @State private var touching = false
    @State private var dragStart = CGPoint.zero
    @State private var zoomStart: Double?

    var body: some View {
        VStack(spacing: 6) {
            header
            viewer
            transport
            Timeline(ed: ed) { sheet = .media }
            panel
            tabs
        }
        .sheet(item: $sheet) { kind in
            switch kind {
            case .media:
                MediaPicker { items in for item in items { ed.add(item) } }
            case .musicVideo:
                MediaPicker(videosOnly: true, limit: 1) { items in
                    if let v = items.first { ed.addMusic(v.url, scoped: false) }
                }
            case .export:
                ExportView(ed: ed)
            case .layer:
                MediaPicker { items in for item in items { ed.addLayer(item) } }
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: importingLUT ? [.data] : [.audio, .movie]) { result in
            guard case .success(let url) = result else { return }
            if importingLUT { ed.importLUT(url) } else { ed.addMusic(url, scoped: true) }
        }
        .overlay { if let p = ed.progress { busy(p) } }
        .onChange(of: tool) { t in
            ed.painting = false
            ed.showMask = false
            if t == .lut { ed.makeThumbs() }
        }
    }

    var header: some View {
        HStack {
            Button(action: back) { Image(systemName: "chevron.left") }
            Text("PIXI").font(.system(size: 22, weight: .heavy, design: .rounded))
            Spacer()
            Button { ed.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(ed.undoStack.isEmpty)
            Button { ed.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(ed.redoStack.isEmpty)
            Image(systemName: "circle.lefthalf.filled")
                .foregroundColor(ed.showOriginal ? .cyan : .white)
                .frame(width: 30, height: 30).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !ed.showOriginal { ed.showOriginal = true } }
                    .onEnded { _ in ed.showOriginal = false })
            Button("Ekspor") { ed.pause(); sheet = .export }
                .font(.subheadline.bold()).foregroundColor(.black)
                .padding(.horizontal, 16).padding(.vertical, 7)
                .background(Color.cyan).cornerRadius(8)
                .disabled(ed.clips.isEmpty)
        }.padding(.horizontal)
    }

    var viewer: some View {
        ZStack {
            if ed.clips.isEmpty {
                Button { sheet = .media } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "plus.circle.fill").font(.system(size: 50))
                        Text("Tambah foto / video")
                    }
                }
            } else {
                GeometryReader { g in
                    PreviewHost(view: ed.preview)
                        .overlay(markers(g.size).allowsHitTesting(false))
                        .contentShape(Rectangle())
                        .gesture(drag(g.size))
                        .simultaneousGesture(pinch)
                }
                .aspectRatio(ed.canvas.width / ed.canvas.height, contentMode: .fit)
                .clipped()
            }
            if !ed.message.isEmpty {
                VStack {
                    Text(ed.message).font(.footnote).padding(8).background(.ultraThinMaterial).cornerRadius(8)
                    Spacer()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder func markers(_ size: CGSize) -> some View {
        if tool == .rays, let r = ed.fx.rays.first(where: { $0.id == ed.selRay }), let t = ed.trackShift(r) {
            Image(systemName: r.lockFile == nil ? "sun.max.fill" : "sun.max.circle.fill")
                .foregroundColor(.yellow).shadow(radius: 3)
                .position(x: (CGFloat(r.x) + offsetAt(r.keys, ed.playhead).x + t.x) * size.width,
                          y: (CGFloat(r.y) + offsetAt(r.keys, ed.playhead).y + t.y) * size.height)
        }
        if tool == .light {
            ForEach(ed.fx.lamps ?? []) { l in
                ZStack {
                    Circle().fill(Color(red: l.red, green: l.green, blue: l.blue).opacity(0.35))
                        .frame(width: 44, height: 44)
                    Circle().stroke(Color.white, lineWidth: ed.selLamp == l.id ? 3 : 1).frame(width: 24, height: 24)
                }
                .position(x: CGFloat(l.x) * size.width, y: CGFloat(l.y) * size.height)
            }
        }
        if tool == .mask, let m = ed.fx.masks.first(where: { $0.id == ed.selMask }) {
            if m.kind == .radial {
                Circle().stroke(Color.white, lineWidth: 1)
                    .frame(width: CGFloat(m.radius) * size.width * 2, height: CGFloat(m.radius) * size.width * 2)
                    .position(x: (m.center.x + offsetAt(m.keys, ed.playhead).x) * size.width,
                              y: (m.center.y + offsetAt(m.keys, ed.playhead).y) * size.height)
            }
            if m.kind == .linear {
                Path { p in
                    p.move(to: CGPoint(x: m.p0.x * size.width, y: m.p0.y * size.height))
                    p.addLine(to: CGPoint(x: m.p1.x * size.width, y: m.p1.y * size.height))
                }.stroke(Color.white, lineWidth: 2)
            }
        }
    }

    var pinch: some Gesture {
        MagnificationGesture()
            .onChanged { v in
                if tool == .layer, let n = ed.selectedLayer {
                    if zoomStart == nil { zoomStart = ed.layers[n].scale }
                    ed.layers[n].scale = min(max((zoomStart ?? 0.5) * Double(v), 0.05), 3)
                    return
                }
                guard tool == .edit || tool == .size, let i = ed.currentClip else { return }
                if zoomStart == nil { zoomStart = ed.clips[i].zoom }
                ed.clips[i].zoom = min(max((zoomStart ?? 1) * Double(v), 0.2), 6)
            }
            .onEnded { _ in zoomStart = nil }
    }

    func drag(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let p = CGPoint(x: min(max(v.location.x / size.width, 0), 1), y: min(max(v.location.y / size.height, 0), 1))
                let first = !touching
                if first {
                    touching = true
                    if let i = ed.currentClip { dragStart = CGPoint(x: ed.clips[i].dx, y: ed.clips[i].dy) }
                    if tool == .layer, let n = ed.selectedLayer { dragStart = CGPoint(x: ed.layers[n].x, y: ed.layers[n].y) }
                }
                switch tool {
                case .edit, .size:
                    guard zoomStart == nil, let i = ed.currentClip else { return }
                    ed.clips[i].dx = Double(dragStart.x + v.translation.width / size.width)
                    ed.clips[i].dy = Double(dragStart.y + v.translation.height / size.height)
                case .layer:
                    guard zoomStart == nil, let n = ed.selectedLayer else { return }
                    ed.layers[n].x = Double(dragStart.x + v.translation.width / size.width)
                    ed.layers[n].y = Double(dragStart.y + v.translation.height / size.height)
                case .light:
                    // sentuhan pertama memilih lampu terdekat
                    if first, let near = (ed.fx.lamps ?? []).min(by: {
                        hypot($0.x - Double(p.x), $0.y - Double(p.y)) < hypot($1.x - Double(p.x), $1.y - Double(p.y))
                    }), hypot(near.x - Double(p.x), near.y - Double(p.y)) < 0.12 {
                        ed.selLamp = near.id
                    }
                    guard let i = ed.fx.lamps?.firstIndex(where: { $0.id == ed.selLamp }) else { return }
                    ed.fx.lamps?[i].x = Double(p.x)
                    ed.fx.lamps?[i].y = Double(p.y)
                case .rays:
                    guard let i = ed.fx.rays.firstIndex(where: { $0.id == ed.selRay }) else { return }
                    if ed.painting {
                        paint(&ed.fx.rays[i].area, p, first)
                    } else if ed.fx.rays[i].keys.isEmpty {
                        let t = ed.trackShift(ed.fx.rays[i]) ?? .zero
                        ed.fx.rays[i].x = Double(p.x - t.x)
                        ed.fx.rays[i].y = Double(p.y - t.y)
                    } else {
                        let t = ed.trackShift(ed.fx.rays[i]) ?? .zero
                        let d = CGPoint(x: p.x - t.x - CGFloat(ed.fx.rays[i].x), y: p.y - t.y - CGFloat(ed.fx.rays[i].y))
                        setKey(&ed.fx.rays[i].keys, ed.playhead, d)
                    }
                case .mask:
                    guard let i = ed.fx.masks.firstIndex(where: { $0.id == ed.selMask }) else { return }
                    switch ed.fx.masks[i].kind {
                    case .radial:
                        if ed.fx.masks[i].keys.isEmpty { ed.fx.masks[i].center = p }
                        else {
                            let c = ed.fx.masks[i].center
                            setKey(&ed.fx.masks[i].keys, ed.playhead, CGPoint(x: p.x - c.x, y: p.y - c.y))
                        }
                    case .linear:
                        if first { ed.fx.masks[i].p0 = p }
                        ed.fx.masks[i].p1 = p
                    case .brush: paint(&ed.fx.masks[i].strokes, p, first)
                    case .color: ed.pickColor(p)
                    case .luma, .person, .sky: break
                    }
                default: break
                }
            }
            .onEnded { _ in touching = false }
    }

    func paint(_ strokes: inout [Stroke], _ p: CGPoint, _ first: Bool) {
        if first || strokes.isEmpty { strokes.append(Stroke(points: [p], width: ed.brush)) }
        else { strokes[strokes.count - 1].points.append(p) }
    }

    var transport: some View {
        HStack {
            Button { ed.togglePlay() } label: { Image(systemName: ed.playing ? "pause.fill" : "play.fill").frame(width: 30) }
            Slider(value: Binding(get: { ed.playhead }, set: { ed.pause(); ed.seek($0) }),
                   in: 0...max(ed.total, 0.1))
            Text(String(format: "%.1f / %.1f", ed.playhead, ed.total)).font(.caption).monospacedDigit()
        }.padding(.horizontal)
    }

    var panel: some View {
        ScrollView {
            VStack(spacing: 8) {
                switch tool {
                case .edit: EditPanel(ed: ed)
                case .size: SizePanel(ed: ed)
                case .crop: CropPanel(ed: ed)
                case .layer: LayerPanel(ed: ed) { sheet = .layer }
                case .grade: GradePanel(ed: ed)
                case .light: LampPanel(ed: ed)
                case .color: AdjustPanel(adjust: $ed.fx.adjust)
                case .lut: lutPanel
                case .mask: MaskPanel(ed: ed)
                case .rays: RayPanel(ed: ed)
                case .effect: effectPanel
                case .text: TextPanel(ed: ed)
                case .preset: PresetPanel(ed: ed)
                case .audio: audioPanel
                }
            }.padding(.horizontal).font(.footnote)
        }.frame(height: 210)
    }

    @ViewBuilder var lutPanel: some View {
        ParamSlider(title: "Kekuatan", value: $ed.fx.lutAmount, range: 1...100)
        HStack {
            Button("Import .cube") { importingLUT = true; importing = true }
            Spacer()
            Button("Muat ulang") { ed.refreshLUTs(); ed.makeThumbs() }
        }
        LazyVStack(spacing: 4) {
            lutRow("", "Tanpa LUT")
            ForEach(ed.luts, id: \.self) { name in
                lutRow(name, (name as NSString).deletingPathExtension)
            }
        }
    }

    func lutRow(_ name: String, _ title: String) -> some View {
        let on = (ed.fx.lut ?? "") == name
        return Button { ed.fx.lut = name.isEmpty ? nil : name } label: {
            HStack(spacing: 10) {
                ZStack {
                    Color.white.opacity(0.1)
                    if let t = ed.lutThumbs[name] { Image(uiImage: t).resizable().scaledToFill() }
                }.frame(width: 46, height: 46).clipped().cornerRadius(6)
                Text(title).foregroundColor(on ? .cyan : .white).lineLimit(1)
                Spacer()
                if on { Image(systemName: "checkmark").foregroundColor(.cyan) }
            }
        }
    }

    @ViewBuilder var effectPanel: some View {
        Text("Shutter lambat (terlihat saat diputar, hanya untuk yang bergerak)").foregroundColor(.gray)
        ParamSlider(title: "Buram gerak", value: $ed.fx.shutter, range: 0...100)
        ParamSlider(title: "Jejak cahaya", value: $ed.fx.trail, range: 0...100)
        ParamSlider(title: "Patah-patah", value: $ed.fx.stutter, range: 0...100)
        Divider()
        ParamSlider(title: "Bloom", value: $ed.fx.bloom, range: 0...100)
        ParamSlider(title: "Halation", value: $ed.fx.halation, range: 0...100)
        ParamSlider(title: "Kabut", value: $ed.fx.haze, range: 0...100)
        ParamSlider(title: "Light leak", value: $ed.fx.leak, range: 0...100)
        ParamSlider(title: "Vignette", value: $ed.fx.vignette, range: 0...100)
        ParamSlider(title: "Grain", value: $ed.fx.grain, range: 0...100)
        Divider()
        HStack {
            ForEach(particleNames.indices, id: \.self) { i in
                Chip(title: particleNames[i], on: ed.fx.particle == i) { ed.fx.particle = i }
            }
        }.font(.caption2)
        if ed.fx.particle > 0 {
            ParamSlider(title: "Jumlah", value: $ed.fx.particleAmount, range: 5...100)
        }
        ParamSlider(title: "Lens flare", value: $ed.fx.flare, range: 0...100)
        if ed.fx.flare > 0 {
            ParamSlider(title: "Flare X", value: $ed.fx.flareX, range: 0...1)
            ParamSlider(title: "Flare Y", value: $ed.fx.flareY, range: 0...1)
        }
        ParamSlider(title: "VHS", value: $ed.fx.vhsAmount, range: 0...100)
    }

    @ViewBuilder var audioPanel: some View {
        HStack {
            Button("Dari file (MP3)") { importingLUT = false; importing = true }
            Spacer()
            Button("Dari video galeri") { sheet = .musicVideo }
        }
        if let i = ed.selectedMusic {
            Text(ed.music[i].name).lineLimit(1)
            ParamSlider(title: "Vol. lagu", value: musicValue(ed.music[i].id, \.volume), range: 0...1)
            ParamSlider(title: "Fade in (dtk)", value: musicValue(ed.music[i].id, \.fadeIn), range: 0...10)
            ParamSlider(title: "Fade out (dtk)", value: musicValue(ed.music[i].id, \.fadeOut), range: 0...10)
            HStack(spacing: 24) {
                Button("Potong di garis") { ed.split() }
                Button("Hapus") { ed.delete() }
            }
        } else {
            Text("Ketuk lagu di garis waktu untuk mengaturnya").foregroundColor(.gray)
        }
        ParamSlider(title: "Vol. video", value: $ed.videoVolume, range: 0...1)
    }

    func musicValue(_ id: UUID, _ key: WritableKeyPath<MusicSeg, Double>) -> Binding<Double> {
        Binding(
            get: { ed.music.first { $0.id == id }?[keyPath: key] ?? 0 },
            set: { v in if let i = ed.music.firstIndex(where: { $0.id == id }) { ed.music[i][keyPath: key] = v } })
    }

    var tabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) {
                ForEach(Tool.allCases, id: \.self) { t in
                    Button(t.rawValue) { tool = t }.foregroundColor(tool == t ? .cyan : .white)
                }
            }.padding(.horizontal)
        }.padding(.vertical, 6)
    }

    func busy(_ p: Double) -> some View {
        ZStack {
            Color.black.opacity(0.85).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: min(max(p, 0), 1)).tint(.cyan).frame(width: 220)
                Text("Memproses \(Int(p * 100))%. Jangan tutup aplikasi.").font(.footnote)
                if !ed.stage.isEmpty { Text(ed.stage).font(.caption).foregroundColor(.gray) }
            }
        }
    }
}

// MARK: - Garis waktu

struct Timeline: View {
    @ObservedObject var ed: Editor
    let add: () -> Void
    @State var pps: CGFloat = 40      // lebar satu detik, diubah dengan cubit
    @State var pinchStart: CGFloat?
    @State var lastDrag: CGFloat?
    @State var baseClip: Clip?
    @State var baseMusic: MusicSeg?
    @State var baseLayer: PixLayer?

    var body: some View {
        HStack(spacing: 4) {
            GeometryReader { g in
                ZStack(alignment: .topLeading) {
                    Color.white.opacity(0.001)
                    VStack(alignment: .leading, spacing: 4) {
                        ruler
                        clipRow
                        if !ed.layers.isEmpty { layerRow }
                        musicRow
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: g.size.width / 2 - CGFloat(ed.playhead) * pps)
                    Rectangle().fill(Color.white).frame(width: 2, height: g.size.height)
                        .offset(x: g.size.width / 2 - 1).allowsHitTesting(false)
                }
                .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .gesture(scrub)
                .simultaneousGesture(zoom)
            }
            Button(action: add) {
                Image(systemName: "plus").foregroundColor(.black).frame(width: 36, height: 50)
                    .background(Color.white).cornerRadius(6)
            }.padding(.trailing, 6)
        }.frame(height: ed.layers.isEmpty ? 110 : 160)
    }

    // geser satu jari untuk pindah waktu
    var scrub: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { v in
                if pinchStart != nil { lastDrag = nil; return }
                if ed.playing { ed.pause() }
                if let last = lastDrag { ed.seek(ed.playhead - Double((v.translation.width - last) / pps)) }
                lastDrag = v.translation.width
            }
            .onEnded { _ in lastDrag = nil }
    }

    // dua jari untuk melebarkan atau merapatkan
    var zoom: some Gesture {
        MagnificationGesture()
            .onChanged { v in
                if pinchStart == nil { pinchStart = pps }
                pps = min(max((pinchStart ?? 40) * v, 6), 300)
            }
            .onEnded { _ in pinchStart = nil }
    }

    var step: Double {
        let options: [Double] = [0.2, 0.5, 1, 2, 5, 10, 30]
        return options.first { CGFloat($0) * pps >= 48 } ?? 60
    }

    var ruler: some View {
        let width = max(CGFloat(ed.total) * pps, 1)
        let count = Int(ed.total / step) + 1
        return ZStack(alignment: .topLeading) {
            Color.clear.frame(width: width, height: 14)
            ForEach(0..<count, id: \.self) { i in
                Text(label(Double(i) * step)).font(.system(size: 9)).foregroundColor(.gray)
                    .offset(x: CGFloat(Double(i) * step) * pps)
            }
        }
    }

    func label(_ t: Double) -> String {
        step < 1 ? String(format: "%.1f", t) : String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
    }

    var clipRow: some View {
        HStack(spacing: 0) {
            ForEach(ed.clips) { clip in block(clip) }
        }.frame(height: 50)
    }

    func block(_ clip: Clip) -> some View {
        let on = ed.selected == clip.id
        let width = max(CGFloat(clip.length) * pps, 8)
        return ZStack(alignment: .bottomLeading) {
            if let t = clip.thumb {
                Rectangle().fill(ImagePaint(image: Image(uiImage: t), scale: 50 / max(t.size.height, 1)))
            } else {
                Color.gray.opacity(0.4)
            }
            HStack(spacing: 3) {
                if clip.isLive { Image(systemName: "livephoto") }
                Text(String(format: "%.1fs", clip.length))
            }.font(.system(size: 9)).padding(2).background(Color.black.opacity(0.6))
        }
        .frame(width: width, height: 50)
        .clipped()
        .overlay(Rectangle().stroke(on ? Color.cyan : Color.black, lineWidth: on ? 2 : 1))
        .contentShape(Rectangle())
        .onTapGesture {
            ed.pause()
            ed.selected = clip.id
            if let i = ed.selectedIndex { ed.seek(ed.offset(of: i) + 0.001) }
        }
        .overlay(alignment: .leading) { if on { clipHandle(clip, left: true) } }
        .overlay(alignment: .trailing) { if on { clipHandle(clip, left: false) } }
    }

    var layerRow: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: max(CGFloat(ed.total) * pps, 1), height: 46)
            ForEach(Array(ed.layers.enumerated()), id: \.element.id) { item in
                layerBlock(item.element)
                    .offset(x: CGFloat(item.element.at) * pps, y: CGFloat(item.offset % 2) * 23)
            }
        }
    }

    func layerBlock(_ layer: PixLayer) -> some View {
        let on = ed.selected == layer.id
        return Text(layer.isVideo ? "Layer video" : "Layer foto").font(.system(size: 10)).padding(.horizontal, 18)
            .frame(width: max(CGFloat(layer.length) * pps, 36), height: 22, alignment: .leading)
            .background(Color.purple.opacity(0.7))
            .clipped()
            .overlay(Rectangle().stroke(on ? Color.cyan : Color.clear, lineWidth: 2))
            .contentShape(Rectangle())
            .onTapGesture { ed.selected = layer.id }
            .overlay(alignment: .leading) { if on { layerHandle(layer, left: true) } }
            .overlay(alignment: .trailing) { if on { layerHandle(layer, left: false) } }
    }

    func layerHandle(_ layer: PixLayer, left: Bool) -> some View {
        handleShape.highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                if baseLayer == nil { baseLayer = layer }
                if let b = baseLayer { ed.trimLayer(b, seconds: Double(v.translation.width / pps), left: left) }
            }
            .onEnded { _ in baseLayer = nil })
    }

    var handleShape: some View {
        RoundedRectangle(cornerRadius: 3).fill(Color.cyan).frame(width: 16)
            .overlay(Rectangle().fill(Color.black).frame(width: 2, height: 18))
    }

    func clipHandle(_ clip: Clip, left: Bool) -> some View {
        handleShape.highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                if baseClip == nil { baseClip = clip }
                if let b = baseClip { ed.trim(b, seconds: Double(v.translation.width / pps), left: left) }
            }
            .onEnded { _ in baseClip = nil })
    }

    var musicRow: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: max(CGFloat(ed.total) * pps, 100), height: 34)
            ForEach(ed.music) { seg in
                musicBlock(seg).offset(x: CGFloat(seg.at) * pps)
            }
        }
    }

    func musicBlock(_ seg: MusicSeg) -> some View {
        let on = ed.selected == seg.id
        return Text(seg.name).font(.system(size: 10)).lineLimit(1).padding(.horizontal, 18)
            .frame(width: max(CGFloat(seg.length) * pps, 36), height: 34, alignment: .leading)
            .background(wave(seg))
            .background(Color.teal.opacity(0.5))
            .clipped()
            .overlay(Rectangle().stroke(on ? Color.cyan : Color.clear, lineWidth: 2))
            .contentShape(Rectangle())
            .onTapGesture { ed.selected = seg.id }
            .overlay(alignment: .leading) { if on { musicHandle(seg, left: true) } }
            .overlay(alignment: .trailing) { if on { musicHandle(seg, left: false) } }
    }

    func wave(_ seg: MusicSeg) -> some View {
        Path { p in
            let first = Int(seg.start * 10)
            let last = min(Int(seg.end * 10), seg.peaks.count)
            guard first < last else { return }
            for i in first..<last {
                let x = (CGFloat(i) / 10 - CGFloat(seg.start)) * pps
                let h = max(1, CGFloat(seg.peaks[i]) * 30)
                p.move(to: CGPoint(x: x, y: 17 - h / 2))
                p.addLine(to: CGPoint(x: x, y: 17 + h / 2))
            }
        }.stroke(Color.cyan.opacity(0.8), lineWidth: 1)
    }

    func musicHandle(_ seg: MusicSeg, left: Bool) -> some View {
        handleShape.highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                if baseMusic == nil { baseMusic = seg }
                if let b = baseMusic { ed.trimMusic(b, seconds: Double(v.translation.width / pps), left: left) }
            }
            .onEnded { _ in baseMusic = nil })
    }
}

// MARK: - Panel

struct ParamSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        HStack {
            Text(title).frame(width: 82, alignment: .leading)
            Slider(value: $value, in: range).tint(.cyan)
            Text(range.upperBound <= 1 ? "\(Int(value * 100))" : "\(Int(value))")
                .monospacedDigit().frame(width: 34)
        }
    }
}

struct Chip: View {
    let title: String
    let on: Bool
    let run: () -> Void

    var body: some View {
        Button(title, action: run)
            .foregroundColor(on ? .black : .white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(on ? Color.cyan : Color.white.opacity(0.15)))
    }
}

struct EditPanel: View {
    @ObservedObject var ed: Editor

    var body: some View {
        HStack(spacing: 24) {
            action("scissors", "Potong") { ed.split() }
            action("arrow.left", "Ke kiri") { ed.move(-1) }
            action("arrow.right", "Ke kanan") { ed.move(1) }
            action("trash", "Hapus") { ed.delete() }
        }
        if let i = ed.selectedIndex {
            if ed.clips[i].isVideo {
                if ed.clips[i].speedCurve == nil { speedControl(i) }
                SpeedCurvePanel(ed: ed, id: ed.clips[i].id)
            }
            HStack {
                ForEach(transitionNames.indices, id: \.self) { t in
                    Chip(title: transitionNames[t], on: ed.clips[i].transition == t) {
                        if let j = ed.selectedIndex { ed.clips[j].transition = t }
                    }
                }
            }.font(.caption2)
            if ed.clips[i].transition > 0 {
                ParamSlider(title: "Lama transisi", value: transitionTime(ed.clips[i].id), range: 0.2...2)
            }
            Text("Tarik pegangan biru di garis waktu untuk memanjangkan atau memendekkan").foregroundColor(.gray)
        }
    }

    func transitionTime(_ id: UUID) -> Binding<Double> {
        Binding(
            get: { ed.clips.first { $0.id == id }?.transitionTime ?? 0.6 },
            set: { v in if let i = ed.clips.firstIndex(where: { $0.id == id }) { ed.clips[i].transitionTime = v } })
    }

    // 0,1x sampai 10x, skala logaritma
    func speedControl(_ i: Int) -> some View {
        let value = Binding<Double>(
            get: { log10(ed.clips.indices.contains(i) ? ed.clips[i].speed : 1) },
            set: { v in
                guard ed.clips.indices.contains(i) else { return }
                ed.clips[i].speed = (pow(10, v) * 100).rounded() / 100
                ed.changed()
            })
        return HStack {
            Text("Kecepatan").frame(width: 82, alignment: .leading)
            Slider(value: value, in: -1...1).tint(.cyan)
            Text(String(format: "%.2fx", ed.clips[i].speed)).monospacedDigit().frame(width: 48)
        }
    }

    func action(_ icon: String, _ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 4) { Image(systemName: icon); Text(title).font(.caption2) }.foregroundColor(.white)
        }
    }
}

struct SizePanel: View {
    @ObservedObject var ed: Editor

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(ratios.indices, id: \.self) { i in
                    Chip(title: ratios[i].0, on: ed.ratio == i) { ed.ratio = i }
                }
            }
        }
        if let i = ed.currentClip {
            HStack(spacing: 24) {
                Button("Muat penuh") { reset(i, 1) }
                Button("Penuhi layar") { reset(i, cover(i)) }
            }
            ParamSlider(title: "Zoom", value: $ed.clips[i].zoom, range: 0.2...6)
        }
        Text("Geser gambar di preview untuk mengatur posisi, cubit untuk zoom").foregroundColor(.gray)
    }

    func cover(_ i: Int) -> Double {
        let c = ed.canvas, s = geoSize(ed.clips[i])
        let fit = min(c.width / s.width, c.height / s.height)
        let fill = max(c.width / s.width, c.height / s.height)
        return Double(fill / fit)
    }

    func reset(_ i: Int, _ zoom: Double) {
        ed.clips[i].zoom = zoom
        ed.clips[i].dx = 0
        ed.clips[i].dy = 0
    }
}

struct AdjustPanel: View {
    @Binding var adjust: Adjust
    @State var tab = 0
    @State var band = 0
    let colors: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink]

    var body: some View {
        Picker("", selection: $tab) {
            Text("Cahaya").tag(0)
            Text("Warna").tag(1)
            Text("Color Mix").tag(2)
            Text("Kurva").tag(3)
        }.pickerStyle(.segmented)
        if tab == 0 {
            ParamSlider(title: "Exposure", value: $adjust.exposure, range: -100...100)
            ParamSlider(title: "Kontras", value: $adjust.contrast, range: -100...100)
            ParamSlider(title: "Highlight", value: $adjust.highlights, range: -100...100)
            ParamSlider(title: "Shadow", value: $adjust.shadows, range: -100...100)
        } else if tab == 1 {
            ParamSlider(title: "Suhu", value: $adjust.temp, range: -100...100)
            ParamSlider(title: "Tint", value: $adjust.tint, range: -100...100)
            ParamSlider(title: "Vibrance", value: $adjust.vibrance, range: -100...100)
            ParamSlider(title: "Saturasi", value: $adjust.saturation, range: -100...100)
        } else if tab == 3 {
            CurveEditor(points: $adjust.curve)
            Text("Geser titik: hitam, shadow, tengah, highlight, putih").foregroundColor(.gray)
        } else {
            HStack(spacing: 14) {
                ForEach(0..<8, id: \.self) { i in
                    Circle().fill(colors[i]).frame(width: 24, height: 24)
                        .overlay(Circle().stroke(Color.white, lineWidth: band == i ? 3 : 0))
                        .onTapGesture { band = i }
                }
            }
            ParamSlider(title: "Hue", value: $adjust.mix[band].h, range: -100...100)
            ParamSlider(title: "Saturasi", value: $adjust.mix[band].s, range: -100...100)
            ParamSlider(title: "Luminance", value: $adjust.mix[band].l, range: -100...100)
        }
        Button("Reset warna") { adjust = Adjust() }
    }
}

struct MaskPanel: View {
    @ObservedObject var ed: Editor

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Text("Baru:")
                ForEach(MaskKind.allCases, id: \.self) { k in
                    Chip(title: k.rawValue, on: false) {
                        let m = Mask(kind: k)
                        ed.fx.masks.append(m)
                        ed.selMask = m.id
                        ed.showMask = true
                    }
                }
            }
        }
        if !ed.fx.masks.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(ed.fx.masks) { m in
                        Chip(title: m.kind.rawValue, on: ed.selMask == m.id) { ed.selMask = m.id; ed.showMask = true }
                    }
                }
            }
        }
        if let i = ed.fx.masks.firstIndex(where: { $0.id == ed.selMask }) {
            settings(i)
        }
    }

    // binding aman walau mask baru saja dihapus
    var current: Binding<Mask> {
        let id = ed.selMask
        return Binding(
            get: { ed.fx.masks.first { $0.id == id } ?? Mask(kind: .radial) },
            set: { v in if let i = ed.fx.masks.firstIndex(where: { $0.id == id }) { ed.fx.masks[i] = v } })
    }

    @ViewBuilder func settings(_ i: Int) -> some View {
        let m = current
        HStack {
            Toggle("Lihat area", isOn: $ed.showMask)
            Toggle("Balik", isOn: m.invert)
            Button("Hapus") {
                ed.fx.masks.removeAll { $0.id == ed.selMask }
                ed.selMask = ed.fx.masks.last?.id
            }
        }
        switch m.wrappedValue.kind {
        case .radial:
            Text("Geser di preview untuk memindahkan").foregroundColor(.cyan)
            ParamSlider(title: "Ukuran", value: m.radius, range: 0.05...1)
            ParamSlider(title: "Halus", value: m.feather, range: 0.05...1)
        case .linear:
            Text("Tarik garis di preview").foregroundColor(.cyan)
        case .brush:
            Text("Kuas di preview dengan jari").foregroundColor(.cyan)
            ParamSlider(title: "Ukuran kuas", value: $ed.brush, range: 0.02...0.3)
            Button("Hapus kuasan terakhir") { if !m.wrappedValue.strokes.isEmpty { m.wrappedValue.strokes.removeLast() } }
        case .color:
            Text("Ketuk warna di preview").foregroundColor(.cyan)
            ParamSlider(title: "Toleransi", value: m.tolerance, range: 0.05...1)
        case .luma:
            ParamSlider(title: "Terang min", value: m.low, range: 0...1)
            ParamSlider(title: "Terang maks", value: m.high, range: 0...1)
        case .person:
            Text("Orang dideteksi otomatis. Ketuk Balik untuk memilih latarnya.").foregroundColor(.cyan)
        case .sky:
            Text("Langit dideteksi otomatis (perkiraan). Atur Toleransi kalau kurang pas.").foregroundColor(.cyan)
            ParamSlider(title: "Toleransi", value: m.tolerance, range: 0.05...1)
        }
        HStack {
            Button("+ Keyframe (\(m.wrappedValue.keys.count))") { ed.toggleKeyMask(remove: false) }
            Spacer()
            Button("Hapus keyframe") { ed.toggleKeyMask(remove: true) }
        }
        Divider()
        Text("Atur warna area ini")
        AdjustPanel(adjust: m.adjust)
    }
}

struct RayPanel: View {
    @ObservedObject var ed: Editor

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Chip(title: "+ Penuh", on: false) { add(Ray()) }
                Chip(title: "+ Dari samping", on: false) { add(Ray(x: 0.95, y: 0.2, angle: 150, spread: 80)) }
                Chip(title: "+ Matahari terbit", on: false) { add(Ray(x: 0.5, y: 0.65, angle: 270, spread: 150, warmth: 90)) }
                Chip(title: "+ Dari atas", on: false) { add(Ray(x: 0.5, y: 0.02, angle: 90, spread: 120)) }
            }
        }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(Array(ed.fx.rays.enumerated()), id: \.element.id) { item in
                    Chip(title: "Sinar \(item.offset + 1)", on: item.element.id == ed.selRay) { ed.selRay = item.element.id }
                }
            }
        }
        if ed.fx.rays.contains(where: { $0.id == ed.selRay }) {
            settings
        } else {
            Text("Tambah sinar dulu. Bisa lebih dari satu, misalnya dari bukit dan dari awan.").foregroundColor(.gray)
        }
    }

    func add(_ r: Ray) {
        ed.fx.rays.append(r)
        ed.selRay = r.id
        ed.painting = false
    }

    var current: Binding<Ray> {
        let id = ed.selRay
        return Binding(
            get: { ed.fx.rays.first { $0.id == id } ?? Ray() },
            set: { v in if let i = ed.fx.rays.firstIndex(where: { $0.id == id }) { ed.fx.rays[i] = v } })
    }

    @ViewBuilder var settings: some View {
        let r = current
        HStack {
            Chip(title: "Pindah titik", on: !ed.painting) { ed.painting = false }
            Chip(title: "Kuas area", on: ed.painting) { ed.painting = true }
            Spacer()
            Button("Hapus") {
                ed.fx.rays.removeAll { $0.id == ed.selRay }
                ed.selRay = ed.fx.rays.last?.id
            }
        }
        if r.wrappedValue.lockFile == nil {
            Button { ed.lockRay() } label: { Label("Kunci ke video (ikut pemandangan)", systemImage: "lock") }
            Text("Taruh matahari di tempatnya dulu, baru kunci").foregroundColor(.gray)
        } else {
            Button { ed.unlockRay() } label: { Label("Terkunci ke pemandangan, ketuk untuk lepas", systemImage: "lock.fill") }
        }
        HStack {
            Button("+ Keyframe (\(r.wrappedValue.keys.count))") { ed.toggleKeyRay(remove: false) }
            Spacer()
            Button("Hapus keyframe") { ed.toggleKeyRay(remove: true) }
        }
        Text("Keyframe: taruh garis waktu, ketuk + Keyframe, pindah ke detik lain, lalu geser titiknya").foregroundColor(.gray)
        if ed.painting {
            Text("Warnai bagian yang boleh memancarkan sinar (pohon, garis bukit, awan)").foregroundColor(.cyan)
            ParamSlider(title: "Ukuran kuas", value: $ed.brush, range: 0.02...0.3)
            Button("Hapus area") { r.wrappedValue.area = [] }
        }
        ParamSlider(title: "Kekuatan", value: r.strength, range: 0...100)
        ParamSlider(title: "Panjang", value: r.length, range: 0...100)
        ParamSlider(title: "Ambang", value: r.threshold, range: 0...95)
        ParamSlider(title: "Arah", value: r.angle, range: 0...360)
        ParamSlider(title: "Lebar sebar", value: r.spread, range: 15...360)
        ParamSlider(title: "Hangat", value: r.warmth, range: 0...100)
        ParamSlider(title: "Cahaya tambah", value: r.fill, range: 0...100)
    }
}

struct ExportView: View {
    @ObservedObject var ed: Editor
    @Environment(\.dismiss) private var dismiss
    @State private var o = ExportOptions()
    private let rates = [24, 25, 30, 50, 60]

    var body: some View {
        Form {
            Picker("Jenis", selection: $o.kind) {
                ForEach(ExportKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)

            Section("Resolusi") {
                Picker("Resolusi", selection: $o.resolution) {
                    ForEach(resNames.indices, id: \.self) { Text(resNames[$0]).tag($0) }
                }.pickerStyle(.segmented)
                let s = exportSize(ed.canvas, o.resolution)
                Text("\(Int(s.width)) × \(Int(s.height))").font(.caption)
            }
            if o.kind == .video {
                Section("Tingkat bingkai") {
                    Picker("FPS", selection: $o.fps) {
                        ForEach(rates, id: \.self) { Text("\($0)").tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section("Bitrate (Mbps)") {
                    Slider(value: $o.bitrate, in: 5...100, step: 1)
                    Text("\(Int(o.bitrate)) Mbps, perkiraan \(Int(o.bitrate * ed.total / 8)) MB").font(.caption)
                }
            } else {
                Text("Diambil dari posisi garis waktu saat ini.").font(.caption)
            }
            Button("Ekspor") {
                dismiss()
                ed.export(o)
            }.frame(maxWidth: .infinity)
        }
        .onAppear {
            if ed.clips.count == 1 && !ed.clips[0].isVideo { o.kind = ed.clips[0].isLive ? .live : .photo }
        }
    }
}

// MARK: - Proyek, keyframe, teks

let mediaFolder = docs.appendingPathComponent("media")
let presetFolder = docs.appendingPathComponent("presets")

// file impor disimpan permanen supaya proyek bisa dibuka lagi
func mediaURL(_ ext: String) -> URL {
    try? FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
    return mediaFolder.appendingPathComponent(UUID().uuidString + "." + ext)
}

func rebase(_ url: URL) -> URL { mediaFolder.appendingPathComponent(url.lastPathComponent) }

struct Project: Codable, Equatable {
    var clips: [Clip] = []
    var music: [MusicSeg] = []
    var texts: [TextItem] = []
    var fx = FX()
    var ratio = 0
    var videoVolume = 1.0
    var tracks: [String: [Key]]? = nil
    var layers: [PixLayer]? = nil
}

struct TextItem: Identifiable, Codable, Equatable {
    var id = UUID()
    var line1 = "Teks"
    var line2 = ""
    var at = 0.0
    var length = 3.0
    var y = 0.82
    var size = 0.055
    var serif = true
}

struct Key: Codable, Equatable { var t: Double; var dx: Double; var dy: Double }

func offsetAt(_ keys: [Key], _ t: Double) -> CGPoint {
    guard let first = keys.first, let last = keys.last else { return .zero }
    if t <= first.t { return CGPoint(x: first.dx, y: first.dy) }
    for (a, b) in zip(keys, keys.dropFirst()) where t <= b.t {
        let u = (t - a.t) / max(b.t - a.t, 0.001)
        return CGPoint(x: a.dx + (b.dx - a.dx) * u, y: a.dy + (b.dy - a.dy) * u)
    }
    return CGPoint(x: last.dx, y: last.dy)
}

func setKey(_ keys: inout [Key], _ t: Double, _ d: CGPoint) {
    keys.removeAll { abs($0.t - t) < 0.15 }
    keys.append(Key(t: t, dx: Double(d.x), dy: Double(d.y)))
    keys.sort { $0.t < $1.t }
}

extension FX {
    // isi posisi mask dan sinar sesuai waktu
    func at(_ t: Double) -> FX {
        var f = self
        for i in f.rays.indices {
            let k = offsetAt(f.rays[i].keys, t)
            f.rays[i].shift.x += k.x
            f.rays[i].shift.y += k.y
        }
        for i in f.masks.indices { f.masks[i].shift = offsetAt(f.masks[i].keys, t) }
        return f
    }
}

func shifted(_ img: CIImage, _ d: CGPoint, _ rect: CGRect) -> CIImage {
    if d == .zero { return img }
    return img.clampedToExtent()
        .transformed(by: CGAffineTransform(translationX: d.x * rect.width, y: -d.y * rect.height))
        .cropped(to: rect)
}

func textImage(_ item: TextItem, _ size: CGSize) -> CIImage? {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = false
    let img = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = size.width * 0.008
        var y = size.height * CGFloat(item.y)
        for (text, scale) in [(item.line1, CGFloat(1)), (item.line2, CGFloat(0.72))] where !text.isEmpty {
            let points = size.width * CGFloat(item.size) * scale
            var font = UIFont.systemFont(ofSize: points, weight: .medium)
            if item.serif, let d = font.fontDescriptor.withDesign(.serif) { font = UIFont(descriptor: d, size: points) }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: UIColor.white, .paragraphStyle: style, .shadow: shadow
            ]
            let box = CGRect(x: size.width * 0.05, y: y, width: size.width * 0.9, height: size.height)
            let used = (text as NSString).boundingRect(with: box.size, options: .usesLineFragmentOrigin,
                                                       attributes: attrs, context: nil)
            (text as NSString).draw(in: box, withAttributes: attrs)
            y += used.height + points * 0.15
        }
    }
    return img.cgImage.map { CIImage(cgImage: $0) }
}

final class TextCache {
    private var store: [String: CIImage] = [:]
    func draw(_ texts: [TextItem], on img: CIImage, time: Double) -> CIImage {
        var out = img
        let rect = img.extent
        for t in texts where time >= t.at && time < t.at + t.length {
            let key = "\(t.line1)|\(t.line2)|\(t.y)|\(t.size)|\(t.serif)|\(Int(rect.width))x\(Int(rect.height))"
            if store[key] == nil {
                if store.count > 30 { store.removeAll() }
                store[key] = textImage(t, rect.size)
            }
            if let layer = store[key] { out = layer.composited(over: out).cropped(to: rect) }
        }
        return out
    }
}

// MARK: - Transisi

let transitionNames = ["Tidak ada", "Fade", "Dissolve", "Flash"]

func transitionFX(_ img: CIImage, clip: Clip, next: Clip?, local: Double, previous: CIImage?) -> CIImage {
    var out = img
    let d = max(0.1, clip.transitionTime)
    if local < d {
        let p = max(0, local / d)
        if clip.transition == 1 {
            let k = CGFloat(p)
            out = colorMatrix(out, scale: (k, k, k))
        } else if clip.transition == 2, let old = previous, old.extent.size == out.extent.size {
            out = mix(old, out, p)
        } else if clip.transition == 3 {
            out = mix(out, CIImage(color: .white).cropped(to: out.extent), 1 - p)
        }
    }
    if let n = next, n.transition == 1 {
        let nd = max(0.1, n.transitionTime)
        let left = clip.length - local
        if left < nd {
            let k = CGFloat(max(0, left / nd))
            out = colorMatrix(out, scale: (k, k, k))
        }
    }
    return out
}

// MARK: - Partikel, flare, VHS

let particleNames = ["Tidak ada", "Salju", "Hujan", "Debu cahaya"]

func particles(_ rect: CGRect, kind: Int, amount: Double, time: Double) -> CIImage? {
    let aspect = rect.width / rect.height
    let layer = drawMask(aspect: aspect) { c, size in
        func rnd(_ i: Int, _ k: Int) -> CGFloat {
            let v = sin(Double(i) * 12.9898 + Double(k) * 78.233) * 43758.5453
            return CGFloat(v - v.rounded(.down))
        }
        func wrap(_ v: CGFloat) -> CGFloat { v - v.rounded(.down) }
        let t = CGFloat(time)
        let count = Int(amount * (kind == 3 ? 1.2 : 3))
        for i in 0..<max(count, 1) {
            let depth = 0.3 + rnd(i, 3) * 0.7
            var x = rnd(i, 1), y = rnd(i, 2)
            if kind == 1 {
                y = wrap(y + t * 0.12 * depth)
                x = wrap(x + sin(t * depth * 1.5 + rnd(i, 4) * 6) * 0.015)
                let r = depth * depth * 3.2
                c.setFillColor(UIColor(white: 1, alpha: depth).cgColor)
                c.fillEllipse(in: CGRect(x: x * size.width - r, y: y * size.height - r, width: r * 2, height: r * 2))
            } else if kind == 2 {
                y = wrap(y + t * 1.3 * depth)
                c.setStrokeColor(UIColor(white: 1, alpha: depth * 0.55).cgColor)
                c.setLineWidth(depth * 1.2)
                c.move(to: CGPoint(x: x * size.width, y: y * size.height))
                c.addLine(to: CGPoint(x: x * size.width - 2 * depth, y: y * size.height + 18 * depth))
                c.strokePath()
            } else {
                x = wrap(x + t * 0.012 * depth + sin(t * 0.4 + rnd(i, 4) * 6) * 0.02)
                y = wrap(y - t * 0.008 * depth)
                let r = depth * 4
                let glow = 0.25 + 0.5 * abs(sin(t * depth + rnd(i, 5) * 6))
                c.setFillColor(UIColor(red: glow, green: glow * 0.85, blue: glow * 0.55, alpha: 1).cgColor)
                c.fillEllipse(in: CGRect(x: x * size.width - r, y: y * size.height - r, width: r * 2, height: r * 2))
            }
        }
    }
    return layer.map { stretch($0.clampedToExtent().applyingGaussianBlur(sigma: 0.8).cropped(to: $0.extent), to: rect) }
}

func lensFlare(_ img: CIImage, amount: Double, x: Double, y: Double) -> CIImage {
    let rect = img.extent
    let a = CGFloat(amount / 100)
    let source = CGPoint(x: rect.width * CGFloat(x), y: rect.height * CGFloat(1 - y))
    let mid = CGPoint(x: rect.midX, y: rect.midY)
    var out = img
    let spots: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (0, 0.22, 1, 0.85, 0.6), (0.55, 0.05, 0.5, 0.8, 1), (1.3, 0.09, 1, 0.5, 0.7), (1.8, 0.14, 0.4, 0.9, 0.7)
    ]
    for s in spots {
        let c = CGPoint(x: source.x + (mid.x - source.x) * s.0, y: source.y + (mid.y - source.y) * s.0)
        let r = rect.width * s.1
        let k = a * (s.0 == 0 ? 0.9 : 0.35)
        let spot = radial(c, r * 0.1, r, CIColor(red: s.2 * k, green: s.3 * k, blue: s.4 * k), .black, rect)
        out = screen(spot, over: out)
    }
    let streak = radial(.zero, 0, rect.width * 0.6, CIColor(red: 0.5 * a, green: 0.6 * a, blue: a), .black,
                        CGRect(x: -rect.width, y: -rect.width, width: rect.width * 2, height: rect.width * 2))
        .transformed(by: CGAffineTransform(scaleX: 1, y: 0.012))
        .transformed(by: CGAffineTransform(translationX: source.x, y: source.y))
        .cropped(to: rect)
    return screen(streak, over: out)
}

func vhs(_ img: CIImage, amount: Double) -> CIImage {
    let rect = img.extent
    let a = CGFloat(amount / 100)
    let soft = img.clampedToExtent().applyingGaussianBlur(sigma: Double(rect.width * a) / 900)
    let d = rect.width * a * 0.007
    let red = colorMatrix(soft.transformed(by: CGAffineTransform(translationX: d, y: 0)), scale: (1, 0, 0))
    let green = colorMatrix(soft, scale: (0, 1, 0))
    let blue = colorMatrix(soft.transformed(by: CGAffineTransform(translationX: -d, y: 0)), scale: (0, 0, 1))
    var out = red.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: green])
    out = out.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: blue]).cropped(to: rect)
    if let lines = CIFilter(name: "CIStripesGenerator", parameters: [
        "inputColor0": CIColor.white,
        "inputColor1": CIColor(red: 1 - 0.3 * a, green: 1 - 0.3 * a, blue: 1 - 0.3 * a),
        "inputWidth": max(1, rect.height / 480), "inputSharpness": 1
    ])?.outputImage {
        out = lines.transformed(by: CGAffineTransform(rotationAngle: .pi / 2))
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: out]).cropped(to: rect)
    }
    return out
}

// MARK: - Kurva

func curveValue(_ points: [Double], _ x: Float) -> Float {
    let p = points.map { Float($0) }
    let pos = min(max(x, 0), 1) * 4
    let i = min(Int(pos), 3)
    let t = pos - Float(i)
    let p0 = p[max(i - 1, 0)], p1 = p[i], p2 = p[i + 1], p3 = p[min(i + 2, 4)]
    let m1 = (p2 - p0) / 2, m2 = (p3 - p1) / 2
    let t2 = t * t, t3 = t2 * t
    let a = (2 * t3 - 3 * t2 + 1) * p1
    let b = (t3 - 2 * t2 + t) * m1
    let c = (-2 * t3 + 3 * t2) * p2
    let d = (t3 - t2) * m2
    return min(max(a + b + c + d, 0), 1)
}

let straightCurve = [0.0, 0.25, 0.5, 0.75, 1.0]

struct CurveEditor: View {
    @Binding var points: [Double]

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                Color.white.opacity(0.08)
                Path { p in
                    for i in 0...60 {
                        let x = Float(i) / 60
                        let pt = CGPoint(x: CGFloat(x) * w, y: h - CGFloat(curveValue(points, x)) * h)
                        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                }.stroke(Color.cyan, lineWidth: 2)
                ForEach(0..<5, id: \.self) { i in
                    Circle().fill(Color.white).frame(width: 18, height: 18)
                        .position(x: CGFloat(i) / 4 * w, y: h - CGFloat(points[i]) * h)
                }
            }
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { v in
                let i = min(max(Int((v.location.x / w * 4).rounded()), 0), 4)
                points[i] = Double(min(max(1 - v.location.y / h, 0), 1))
            })
        }
        .frame(height: 140)
        .padding(.horizontal, 10)
    }
}

// MARK: - Gelombang suara

func waveform(_ url: URL) -> [Float] {
    let asset = AVURLAsset(url: url)
    guard let track = asset.tracks(withMediaType: .audio).first, let reader = try? AVAssetReader(asset: asset) else { return [] }
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1
    ])
    reader.add(out)
    guard reader.startReading() else { return [] }
    var peaks: [Float] = []
    var peak: Float = 0
    var count = 0
    while let sb = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sb) {
        let length = CMBlockBufferGetDataLength(block)
        var data = [Int16](repeating: 0, count: length / 2)
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: data.count * 2, destination: &data)
        for v in data {
            peak = max(peak, abs(Float(v)) / 32768)
            count += 1
            if count == 800 { peaks.append(peak); peak = 0; count = 0 } // 10 titik per detik
        }
    }
    return peaks
}

// MARK: - Undo, simpan otomatis, preset

extension Editor {
    var project: Project {
        Project(clips: clips, music: music, texts: texts, fx: fx, ratio: ratio, videoVolume: videoVolume,
                tracks: tracks.isEmpty ? nil : tracks,
                layers: layers.isEmpty ? nil : layers)
    }

    func apply(_ p: Project) {
        pause()
        clips = p.clips
        music = p.music
        texts = p.texts
        fx = p.fx
        ratio = p.ratio
        videoVolume = p.videoVolume
        tracks = p.tracks ?? [:]
        layers = p.layers ?? []
        refresh()
    }

    func saveNow() {
        guard let id = projectID else { return }
        if committed.clips.isEmpty { try? FileManager.default.removeItem(at: projectURL(id)); return }
        try? FileManager.default.createDirectory(at: projectFolder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(committed) { try? data.write(to: projectURL(id), options: .atomic) }
    }

    // perubahan dicatat setelah diam setengah detik
    func track(_ time: CFTimeInterval) {
        let now = project
        if now == committed { pending = nil; return }
        if now != pending { pending = now; pendingSince = time; return }
        if time - pendingSince > 0.5 { commit() }
    }

    func commit() {
        let now = project
        pending = nil
        if now == committed { return }
        undoStack.append(committed)
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack = []
        committed = now
        saveNow()
    }

    func undo() {
        commit()
        guard let old = undoStack.popLast() else { return }
        redoStack.append(committed)
        committed = old
        apply(old)
        saveNow()
    }

    func redo() {
        commit()
        guard let next = redoStack.popLast() else { return }
        undoStack.append(committed)
        committed = next
        apply(next)
        saveNow()
    }

    func restore(_ id: String) {
        guard let data = try? Data(contentsOf: projectURL(id)),
              var p = try? JSONDecoder().decode(Project.self, from: data) else { return }
        p.clips = p.clips.compactMap { (old: Clip) -> Clip? in
            var c = old
            c.url = rebase(c.url)
            c.motion = c.motion.map(rebase)
            if !FileManager.default.fileExists(atPath: c.url.path) { return nil }
            c.thumb = thumbnail(c.url, isVideo: c.isVideo)
            return c
        }
        p.music = p.music.compactMap { (old: MusicSeg) -> MusicSeg? in
            var s = old
            s.url = rebase(s.url)
            return FileManager.default.fileExists(atPath: s.url.path) ? s : nil
        }
        p.layers = p.layers?.compactMap { (old: PixLayer) -> PixLayer? in
            var l = old
            l.url = rebase(l.url)
            return FileManager.default.fileExists(atPath: l.url.path) ? l : nil
        }
        committed = p
        apply(p)
    }

    func refreshPresets() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: presetFolder.path)) ?? []
        presets = files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    func savePreset(_ name: String) {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        if clean.isEmpty { say("Isi nama preset dulu"); return }
        try? FileManager.default.createDirectory(at: presetFolder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(fx) {
            try? data.write(to: presetFolder.appendingPathComponent(clean + ".json"))
        }
        refreshPresets()
    }

    func loadPreset(_ name: String) {
        if let data = try? Data(contentsOf: presetFolder.appendingPathComponent(name + ".json")),
           let f = try? JSONDecoder().decode(FX.self, from: data) {
            fx = f
            selRay = f.rays.first?.id
            selMask = f.masks.first?.id
        }
    }

    func deletePreset(_ name: String) {
        try? FileManager.default.removeItem(at: presetFolder.appendingPathComponent(name + ".json"))
        refreshPresets()
    }

    func addText() {
        let t = TextItem(at: playhead)
        texts.append(t)
        selText = t.id
    }

    func toggleKeyRay(remove: Bool) {
        guard let i = fx.rays.firstIndex(where: { $0.id == selRay }) else { return }
        if remove { fx.rays[i].keys = [] }
        else { setKey(&fx.rays[i].keys, playhead, offsetAt(fx.rays[i].keys, playhead)) }
    }

    func toggleKeyMask(remove: Bool) {
        guard let i = fx.masks.firstIndex(where: { $0.id == selMask }) else { return }
        if remove { fx.masks[i].keys = [] }
        else { setKey(&fx.masks[i].keys, playhead, offsetAt(fx.masks[i].keys, playhead)) }
    }
}

func thumbnail(_ url: URL, isVideo: Bool) -> UIImage? {
    if isVideo {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 200, height: 200)
        return (try? gen.copyCGImage(at: .zero, actualTime: nil)).map { UIImage(cgImage: $0) }
    }
    guard let img = loadImage(url) else { return nil }
    let s = 200 / img.extent.width
    let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    return gpu.createCGImage(small, from: small.extent).map { UIImage(cgImage: $0) }
}

// MARK: - Panel teks dan preset

struct TextPanel: View {
    @ObservedObject var ed: Editor

    var current: Binding<TextItem> {
        let id = ed.selText
        return Binding(
            get: { ed.texts.first { $0.id == id } ?? TextItem() },
            set: { v in if let i = ed.texts.firstIndex(where: { $0.id == id }) { ed.texts[i] = v } })
    }

    var body: some View {
        Button("+ Teks di garis waktu") { ed.addText() }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(ed.texts) { t in
                    Chip(title: t.line1.isEmpty ? "Teks" : t.line1, on: ed.selText == t.id) { ed.selText = t.id }
                }
            }
        }
        if ed.texts.contains(where: { $0.id == ed.selText }) {
            settings
        }
    }

    @ViewBuilder var settings: some View {
        let t = current
        TextField("Baris 1 (misalnya Jepang)", text: t.line1).textFieldStyle(.roundedBorder)
        TextField("Baris 2 (terjemahan)", text: t.line2).textFieldStyle(.roundedBorder)
        ParamSlider(title: "Mulai (dtk)", value: t.at, range: 0...max(ed.total, 1.1))
        ParamSlider(title: "Lama (dtk)", value: t.length, range: 0.5...30)
        ParamSlider(title: "Posisi", value: t.y, range: 0...0.93)
        ParamSlider(title: "Ukuran", value: t.size, range: 0.025...0.15)
        Toggle("Huruf serif", isOn: t.serif)
        Button("Hapus teks") {
            ed.texts.removeAll { $0.id == ed.selText }
            ed.selText = nil
        }
    }
}

struct PresetPanel: View {
    @ObservedObject var ed: Editor
    @State var name = ""

    var body: some View {
        HStack {
            TextField("Nama preset", text: $name).textFieldStyle(.roundedBorder)
            Button("Simpan") { ed.savePreset(name); name = "" }
        }
        Text("Menyimpan LUT, warna, mask, God Rays, dan efek").foregroundColor(.gray)
        ForEach(ed.presets, id: \.self) { p in
            HStack {
                Button(p) { ed.loadPreset(p) }
                Spacer()
                Button { ed.deletePreset(p) } label: { Image(systemName: "trash") }
            }
        }
    }
}

// MARK: - Lacak gerakan kamera

// seberapa jauh pemandangan bergeser (kiri atas, 0...1) sejak sinar dikunci
func trackedOffset(_ path: [Key], from: Double, to: Double) -> CGPoint {
    let a = offsetAt(path, from), b = offsetAt(path, to)
    return CGPoint(x: b.x - a.x, y: b.y - a.y)
}

// ubah pergeseran di video sumber menjadi pergeseran di kanvas
func canvasShift(_ d: CGPoint, _ clip: Clip, _ canvas: CGSize) -> CGPoint {
    var x = d.x * clip.size.width, y = d.y * clip.size.height
    if let g = clip.geometry {
        if g.flipH { x = -x }
        if g.flipV { y = -y }
        for _ in 0..<(g.turns % 4) { (x, y) = (-y, x) }
        let a = CGFloat(g.angle) * .pi / 180
        (x, y) = (x * cos(a) - y * sin(a), x * sin(a) + y * cos(a))
    }
    let shaped = geoSize(clip)
    let s = min(canvas.width / shaped.width, canvas.height / shaped.height) * CGFloat(clip.zoom)
    return CGPoint(x: x * s / canvas.width, y: y * s / canvas.height)
}

extension FX {
    func locked(_ clip: Clip, _ time: Double, _ canvas: CGSize, _ tracks: [String: [Key]]) -> FX {
        var f = self
        f.rays = rays.compactMap { (ray: Ray) -> Ray? in
            guard let file = ray.lockFile else { return ray }
            guard clip.mediaURL?.lastPathComponent == file, let path = tracks[file] else { return nil }
            var out = ray
            out.shift = canvasShift(trackedOffset(path, from: ray.lockTime ?? 0, to: time), clip, canvas)
            return out
        }
        return f
    }
}

func register(_ current: CGImage, _ previous: CGImage) -> CGPoint? {
    let request = VNTranslationalImageRegistrationRequest(targetedCGImage: previous, options: [:])
    try? VNImageRequestHandler(cgImage: current, options: [:]).perform([request])
    guard let result = request.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
    return CGPoint(x: result.alignmentTransform.tx, y: result.alignmentTransform.ty)
}

func cameraPath(_ clip: Clip, progress: (Double) -> Void) throws -> [Key] {
    var whole = clip
    whole.start = 0
    whole.end = clip.isVideo ? clip.duration : clip.motionLength
    let source = try FrameSource(whole)
    let count = max(2, Int(whole.end * 15))
    var path: [Key] = []
    var previous: CGImage?
    var x = 0.0, y = 0.0
    var signX: CGFloat = 1, signY: CGFloat = 1

    for i in 0..<count {
        autoreleasepool {
            let t = Double(i) / 15
            guard let frame = source.frame(at: t, blend: false) else { return }
            let k = 360 / frame.extent.width
            let small = normalize(frame.transformed(by: CGAffineTransform(scaleX: k, y: k)))
            let rect = small.extent.integral
            guard let cg = gpu.createCGImage(small, from: rect) else { return }
            if let old = previous {
                if let d = register(cg, old) {
                    x += Double(signX * d.x / rect.width)
                    y -= Double(signY * d.y / rect.height)
                }
            } else {
                // kalibrasi arah dengan geseran yang sudah diketahui
                let moved = small.clampedToExtent()
                    .transformed(by: CGAffineTransform(translationX: 16, y: 10)).cropped(to: small.extent)
                if let test = gpu.createCGImage(moved, from: rect), let d = register(test, cg) {
                    if d.x < 0 { signX = -1 }
                    if d.y < 0 { signY = -1 }
                }
            }
            previous = cg
            path.append(Key(t: t, dx: x, dy: y))
        }
        if i % 5 == 0 { progress(Double(i) / Double(count)) }
    }
    return path
}

extension Editor {
    // nil berarti sinar ini tidak tampil di klip sekarang
    func trackShift(_ ray: Ray) -> CGPoint? {
        guard let file = ray.lockFile else { return .zero }
        guard let i = currentClip, clips[i].mediaURL?.lastPathComponent == file, let path = tracks[file] else { return nil }
        let time = clips[i].sourceTime(playhead - offset(of: i))
        return canvasShift(trackedOffset(path, from: ray.lockTime ?? 0, to: time), clips[i], canvas)
    }

    func lockRay() {
        pause()
        guard progress == nil, let id = selRay, let i = currentClip, let url = clips[i].mediaURL else {
            say("Taruh garis waktu di video atau Foto Live"); return
        }
        let clip = clips[i]
        let file = url.lastPathComponent
        let time = clip.sourceTime(playhead - offset(of: i))
        func finish() {
            guard let j = fx.rays.firstIndex(where: { $0.id == id }) else { return }
            fx.rays[j].keys = []
            fx.rays[j].lockFile = file
            fx.rays[j].lockTime = time
            say("Terkunci. Putar videonya")
        }
        if tracks[file] != nil { finish(); return }
        progress = 0
        DispatchQueue.global(qos: .userInitiated).async {
            let path = try? cameraPath(clip) { p in
                DispatchQueue.main.async { if self.progress != nil { self.progress = p } }
            }
            DispatchQueue.main.async {
                self.progress = nil
                guard let found = path, !found.isEmpty else { self.say("Gagal membaca gerakan video"); return }
                self.tracks[file] = found
                finish()
            }
        }
    }

    // saat dilepas, matahari tetap di posisi yang sedang terlihat
    func unlockRay() {
        guard let j = fx.rays.firstIndex(where: { $0.id == selRay }) else { return }
        let t = trackShift(fx.rays[j]) ?? .zero
        fx.rays[j].x += Double(t.x)
        fx.rays[j].y += Double(t.y)
        fx.rays[j].lockFile = nil
        fx.rays[j].lockTime = nil
    }
}

// MARK: - Crop, putar, cermin

struct ClipGeometry: Codable, Equatable {
    var turns = 0            // putaran 90 derajat searah jarum jam
    var angle = 0.0          // luruskan
    var flipH = false, flipV = false
    var left = 0.0, right = 0.0, top = 0.0, bottom = 0.0

    func fit(_ size: CGSize) -> CGFloat {
        if angle == 0 { return 1 }
        let a = abs(CGFloat(angle) * .pi / 180)
        let r = max(size.width / size.height, size.height / size.width)
        return 1 / (cos(a) + sin(a) * r)
    }
}

func applyGeometry(_ img: CIImage, _ geometry: ClipGeometry?) -> CIImage {
    guard let g = geometry else { return img }
    var out = normalize(img)
    if g.flipH { out = normalize(out.transformed(by: CGAffineTransform(scaleX: -1, y: 1))) }
    if g.flipV { out = normalize(out.transformed(by: CGAffineTransform(scaleX: 1, y: -1))) }
    if g.turns % 4 != 0 {
        out = normalize(out.transformed(by: CGAffineTransform(rotationAngle: -CGFloat.pi / 2 * CGFloat(g.turns % 4))))
    }
    if g.angle != 0 {
        let e = out.extent
        let k = g.fit(e.size)
        let move = CGAffineTransform(translationX: -e.midX, y: -e.midY)
        let turn = CGAffineTransform(rotationAngle: -CGFloat(g.angle) * .pi / 180)
        let box = CGRect(x: -e.width * k / 2, y: -e.height * k / 2, width: e.width * k, height: e.height * k)
        out = normalize(out.transformed(by: move.concatenating(turn)).cropped(to: box))
    }
    let e = out.extent
    let box = CGRect(x: e.minX + e.width * CGFloat(g.left), y: e.minY + e.height * CGFloat(g.bottom),
                     width: e.width * CGFloat(1 - g.left - g.right), height: e.height * CGFloat(1 - g.top - g.bottom))
    return normalize(out.cropped(to: box))
}

func geoSize(_ clip: Clip) -> CGSize {
    guard let g = clip.geometry else { return clip.size }
    var s = clip.size
    if g.turns % 2 != 0 { s = CGSize(width: s.height, height: s.width) }
    let k = g.fit(s)
    return CGSize(width: s.width * k * CGFloat(1 - g.left - g.right),
                  height: s.height * k * CGFloat(1 - g.top - g.bottom))
}

struct CropPanel: View {
    @ObservedObject var ed: Editor

    var body: some View {
        if let i = ed.currentClip {
            let g = binding(ed.clips[i].id)
            HStack(spacing: 18) {
                Button { g.wrappedValue.turns = (g.wrappedValue.turns + 1) % 4 } label: { Label("Putar", systemImage: "rotate.right") }
                Button { g.wrappedValue.flipH.toggle() } label: { Label("Cermin", systemImage: "arrow.left.and.right") }
                Button { g.wrappedValue.flipV.toggle() } label: { Label("Balik", systemImage: "arrow.up.and.down") }
            }
            ParamSlider(title: "Luruskan", value: g.angle, range: -45...45)
            percent("Potong kiri", g.left)
            percent("Potong kanan", g.right)
            percent("Potong atas", g.top)
            percent("Potong bawah", g.bottom)
            Button("Reset crop") { ed.setGeometry(nil, i) }
        } else {
            Text("Tambah foto atau video dulu").foregroundColor(.gray)
        }
    }

    func percent(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).frame(width: 82, alignment: .leading)
            Slider(value: value, in: 0...0.45).tint(.cyan)
            Text("\(Int(value.wrappedValue * 100))%").monospacedDigit().frame(width: 34)
        }
    }

    func binding(_ id: UUID) -> Binding<ClipGeometry> {
        Binding(
            get: { ed.clips.first { $0.id == id }?.geometry ?? ClipGeometry() },
            set: { v in
                if let i = ed.clips.firstIndex(where: { $0.id == id }) { ed.setGeometry(v, i) }
            })
    }
}

extension Editor {
    func setGeometry(_ g: ClipGeometry?, _ i: Int) {
        guard clips.indices.contains(i) else { return }
        clips[i].geometry = (g == ClipGeometry()) ? nil : g
        needsPrepare = true
        dirty = true
    }
}

// MARK: - Kurva kecepatan (0,1x sampai 10x)

extension Clip {
    var usesCurve: Bool { isVideo && speedCurve != nil }

    // posisi 0...1 di video sumber -> kecepatan
    func curveSpeed(_ u: Double) -> Double {
        guard let c = speedCurve else { return speed }
        return pow(10, 2 * Double(curveValue(c, Float(u))) - 1)
    }

    var curveLength: Double {
        let piece = (end - start) / 60
        var total = 0.0
        for i in 0..<60 { total += piece / curveSpeed((Double(i) + 0.5) / 60) }
        return total
    }

    func curveSource(_ local: Double) -> Double {
        let piece = (end - start) / 60
        var passed = 0.0
        for i in 0..<60 {
            let s = curveSpeed((Double(i) + 0.5) / 60)
            let out = piece / s
            if passed + out >= local { return start + Double(i) * piece + max(0, local - passed) * s }
            passed += out
        }
        return end
    }

    func localTime(_ source: Double) -> Double {
        if !usesCurve { return (source - start) / (isVideo ? speed : 1) }
        let piece = (end - start) / 60
        var passed = 0.0
        for i in 0..<60 {
            let s = curveSpeed((Double(i) + 0.5) / 60)
            let from = start + Double(i) * piece
            if source <= from + piece { return passed + max(0, source - from) / s }
            passed += piece / s
        }
        return passed
    }

    func speedNow(_ local: Double) -> Double {
        if !isVideo { return 1 }
        if !usesCurve { return speed }
        return curveSpeed((sourceTime(local) - start) / max(end - start, 0.001))
    }

    func curvePart(_ from: Double, _ to: Double) -> [Double]? {
        guard let c = speedCurve else { return nil }
        return (0..<5).map { (i: Int) -> Double in
            Double(curveValue(c, Float(from + (to - from) * Double(i) / 4)))
        }
    }
}

let speedPresets: [(String, [Double])] = [
    ("Montase", [0.5, 0.85, 0.15, 0.85, 0.5]),
    ("Pahlawan", [0.8, 0.8, 0.2, 0.8, 0.8]),
    ("Peluru", [0.85, 0.5, 0.05, 0.5, 0.85]),
    ("Makin cepat", [0.3, 0.38, 0.5, 0.66, 0.85]),
    ("Makin lambat", [0.85, 0.66, 0.5, 0.38, 0.2])
]

struct SpeedCurvePanel: View {
    @ObservedObject var ed: Editor
    let id: UUID

    var body: some View {
        let on = ed.clips.first { $0.id == id }?.speedCurve != nil
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Chip(title: "Kecepatan tetap", on: !on) { setCurve(nil) }
                Chip(title: "Kurva", on: on) { if !on { setCurve([0.5, 0.5, 0.5, 0.5, 0.5]) } }
                ForEach(speedPresets.indices, id: \.self) { i in
                    Chip(title: speedPresets[i].0, on: false) { setCurve(speedPresets[i].1) }
                }
            }
        }.font(.caption2)
        if on {
            CurveEditor(points: Binding(
                get: { ed.clips.first { $0.id == id }?.speedCurve ?? [0.5, 0.5, 0.5, 0.5, 0.5] },
                set: { setCurve($0) }))
            Text("Atas 10x, tengah 1x, bawah 0,1x. Geser titiknya.").foregroundColor(.gray)
        }
    }

    func setCurve(_ curve: [Double]?) {
        guard let i = ed.clips.firstIndex(where: { $0.id == id }) else { return }
        ed.clips[i].speedCurve = curve
        ed.changed()
    }
}

// MARK: - Mask otomatis: orang dan langit

final class Segmenter {
    private var store: [String: CIImage] = [:]

    func masks(_ img: CIImage, key: String, person: Bool, sky: Double?, accurate: Bool) -> [String: CIImage] {
        var result: [String: CIImage] = [:]
        if person {
            let k = "orang|" + key
            if store[k] == nil { remember(k, personMask(img, accurate: accurate)) }
            if let m = store[k] { result["orang"] = m }
        }
        if let tolerance = sky {
            let k = "langit|\(tolerance)|" + key
            if store[k] == nil { remember(k, skyMask(img, tolerance: tolerance)) }
            if let m = store[k] { result["langit"] = m }
        }
        return result
    }

    private func remember(_ key: String, _ value: CIImage?) {
        if store.count > 6 { store.removeAll() }
        if let v = value { store[key] = v }
    }

    private func personMask(_ img: CIImage, accurate: Bool) -> CIImage? {
        let s = min(1, 1024 / max(img.extent.width, img.extent.height))
        let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = gpu.createCGImage(small, from: small.extent.integral) else { return nil }
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = accurate ? .accurate : .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }
        let red = CIVector(x: 1, y: 0, z: 0, w: 0)
        return CIImage(cvPixelBuffer: buffer).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": red, "inputGVector": red, "inputBVector": red,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
    }

    // perkiraan: daerah halus dan cukup terang yang tersambung dari tepi atas
    private func skyMask(_ img: CIImage, tolerance: Double) -> CIImage? {
        let w = 192
        let h = max(2, Int(192 * img.extent.height / img.extent.width))
        let small = normalize(img).transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / img.extent.width, y: CGFloat(h) / img.extent.height))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        gpu.render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        func lum(_ i: Int) -> Int { (Int(px[i * 4]) * 54 + Int(px[i * 4 + 1]) * 183 + Int(px[i * 4 + 2]) * 19) / 256 }
        func candidate(_ i: Int) -> Bool {
            let r = Int(px[i * 4]), g = Int(px[i * 4 + 1]), b = Int(px[i * 4 + 2])
            let green = g * 100 > r * 106 && g * 100 > b * 106
            return lum(i) > 55 && !green && i / w < h * 85 / 100
        }
        func difference(_ i: Int, _ j: Int) -> Int {
            var d = 0
            for c in 0..<3 { d += abs(Int(px[i * 4 + c]) - Int(px[j * 4 + c])) }
            return d
        }
        func neighbors(_ i: Int) -> [Int] {
            var out: [Int] = []
            if i % w > 0 { out.append(i - 1) }
            if i % w < w - 1 { out.append(i + 1) }
            if i >= w { out.append(i - w) }
            if i < w * (h - 1) { out.append(i + w) }
            return out
        }

        let limit = 10 + Int(tolerance * 70)
        var sky = [Bool](repeating: false, count: w * h)
        var queue: [Int] = []
        for x in 0..<w where candidate(x) { sky[x] = true; queue.append(x) }
        while let i = queue.popLast() {
            for j in neighbors(i) where !sky[j] && candidate(j) && difference(i, j) < limit {
                sky[j] = true
                queue.append(j)
            }
        }
        // awan terang yang terkurung di tengah langit ikut dihitung
        var ground = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            let i = w * (h - 1) + x
            if !sky[i] { ground[i] = true; queue.append(i) }
        }
        while let i = queue.popLast() {
            for j in neighbors(i) where !sky[j] && !ground[j] {
                ground[j] = true
                queue.append(j)
            }
        }
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            let on = sky[i] || (!ground[i] && lum(i) > 90)
            let v: UInt8 = on ? 255 : 0
            bytes[i * 4] = v
            bytes[i * 4 + 1] = v
            bytes[i * 4 + 2] = v
        }
        let mask = CIImage(bitmapData: Data(bytes), bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return mask.clampedToExtent().applyingGaussianBlur(sigma: 1).cropped(to: mask.extent)
    }
}

// isi mask otomatis yang dibutuhkan frame ini
func autoMasks(_ p: Prepared, _ fx: FX, _ img: CIImage, _ seg: Segmenter, key: String, accurate: Bool) -> Prepared {
    var out = p
    let person = fx.masks.contains { $0.kind == .person } || (fx.grade?.separate == true) || !(fx.lamps ?? []).isEmpty
    let sky = fx.masks.first { $0.kind == .sky }?.tolerance
    if !person && sky == nil { return out }
    out.auto = seg.masks(img, key: key, person: person, sky: sky, accurate: accurate)
    return out
}

// MARK: - Layer foto/video dan chroma key

struct PixLayer: Identifiable, Codable, Equatable {
    var id = UUID()
    var url: URL
    var isVideo: Bool
    var duration: Double
    var size: CGSize
    var at = 0.0
    var start = 0.0
    var length = 3.0
    var x = 0.5, y = 0.5
    var scale = 0.5
    var rotation = 0.0
    var opacity = 1.0
    var chroma = false
    var keyR = 0.0, keyG = 1.0, keyB = 0.0
    var tolerance = 0.3
}

func chromaCube(_ l: PixLayer) -> Cube {
    let n = 32
    let kr = Float(l.keyR), kg = Float(l.keyG), kb = Float(l.keyB)
    let kcb = -0.1687 * kr - 0.3313 * kg + 0.5 * kb
    let kcr = 0.5 * kr - 0.4187 * kg - 0.0813 * kb
    let tol = Float(0.05 + l.tolerance * 0.5)
    var d = [Float](repeating: 0, count: n * n * n * 4)
    var i = 0
    for bi in 0..<n {
        for gi in 0..<n {
            for ri in 0..<n {
                var r = Float(ri) / 31, g = Float(gi) / 31, b = Float(bi) / 31
                let cb = -0.1687 * r - 0.3313 * g + 0.5 * b
                let cr = 0.5 * r - 0.4187 * g - 0.0813 * b
                let dist = ((cb - kcb) * (cb - kcb) + (cr - kcr) * (cr - kcr)).squareRoot()
                let a = min(max((dist - tol) / 0.1, 0), 1)
                // buang pantulan warna di tepi
                if dist < tol + 0.25 {
                    if kg > kr && kg > kb { g = min(g, max(r, b)) }
                    else if kb > kr && kb > kg { b = min(b, max(r, g)) }
                    else { r = min(r, max(g, b)) }
                }
                d[i] = r * a
                d[i + 1] = g * a
                d[i + 2] = b * a
                d[i + 3] = a
                i += 4
            }
        }
    }
    return Cube(size: n, data: d.withUnsafeBufferPointer { Data(buffer: $0) })
}

final class LayerRenderer {
    private var readers: [UUID: (source: FrameSource, time: Double)] = [:]
    private var stills: [UUID: CIImage] = [:]
    private var cubes: [String: Cube] = [:]

    private func frame(_ l: PixLayer, _ time: Double) -> CIImage? {
        if !l.isVideo {
            if stills[l.id] == nil, let img = loadImage(l.url) {
                let s = min(1, 2048 / max(img.extent.width, img.extent.height))
                stills[l.id] = img.transformed(by: CGAffineTransform(scaleX: s, y: s)).insertingIntermediate()
            }
            return stills[l.id]
        }
        if let r = readers[l.id], time >= r.time - 0.001, time < r.time + 0.5 {
            readers[l.id] = (r.source, time)
            return r.source.frame(at: time, blend: false)
        }
        let clip = Clip(url: l.url, isVideo: true, duration: l.duration,
                        start: max(0, min(time, l.duration - 0.1)), end: l.duration, size: l.size)
        guard let source = try? FrameSource(clip) else { return nil }
        readers[l.id] = (source, time)
        return source.frame(at: time, blend: false)
    }

    func draw(_ layers: [PixLayer], on img: CIImage, time: Double) -> CIImage {
        var out = img
        let rect = img.extent
        for l in layers where time >= l.at && time < l.at + l.length {
            guard var top = frame(l, l.start + time - l.at) else { continue }
            top = normalize(top)
            if l.chroma {
                let key = "\(l.keyR)|\(l.keyG)|\(l.keyB)|\(l.tolerance)"
                if cubes[key] == nil {
                    if cubes.count > 12 { cubes.removeAll() }
                    cubes[key] = chromaCube(l)
                }
                if let c = cubes[key] {
                    top = top.applyingFilter("CIColorCube", parameters: [
                        "inputCubeDimension": c.size, "inputCubeData": c.data])
                }
            }
            let k = rect.width * CGFloat(l.scale) / top.extent.width
            let place = CGAffineTransform(translationX: -top.extent.midX, y: -top.extent.midY)
                .concatenating(CGAffineTransform(scaleX: k, y: k))
                .concatenating(CGAffineTransform(rotationAngle: -CGFloat(l.rotation) * .pi / 180))
                .concatenating(CGAffineTransform(translationX: rect.width * CGFloat(l.x),
                                                 y: rect.height * CGFloat(1 - l.y)))
            top = top.transformed(by: place)
            if l.opacity < 1 {
                top = top.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(l.opacity))])
            }
            out = top.composited(over: out).cropped(to: rect)
        }
        return out
    }
}

extension Editor {
    var selectedLayer: Int? { layers.firstIndex { $0.id == selected } }

    func addLayer(_ item: Picked) {
        var size = CGSize.zero
        var duration = 60.0
        if item.isVideo {
            let asset = AVURLAsset(url: item.url)
            if asset.tracks(withMediaType: .video).isEmpty { say("Video tidak bisa dibuka"); return }
            duration = asset.duration.seconds
            size = sdrComposition(asset).renderSize
        } else {
            guard let img = loadImage(item.url) else { say("Foto tidak bisa dibuka"); return }
            size = img.extent.size
        }
        let at = min(playhead, max(0, total - 0.5))
        let layer = PixLayer(url: item.url, isVideo: item.isVideo, duration: duration, size: size,
                             at: at, length: min(duration, item.isVideo ? duration : 3))
        layers.append(layer)
        selected = layer.id
    }

    func trimLayer(_ original: PixLayer, seconds d: Double, left: Bool) {
        guard let i = layers.firstIndex(where: { $0.id == original.id }) else { return }
        var l = original
        if left {
            var lowest = -original.at
            if l.isVideo { lowest = max(lowest, -original.start) }
            let dd = min(max(d, lowest), original.length - 0.2)
            l.at += dd
            l.length -= dd
            if l.isVideo { l.start += dd }
        } else {
            let highest = l.isVideo ? l.duration - l.start : 60
            l.length = max(0.2, min(highest, original.length + d))
        }
        layers[i] = l
        pause()
    }

    // warna pojok kiri atas layer dianggap warna latar
    func pickKeyFromCorner(_ i: Int) {
        guard layers.indices.contains(i) else { return }
        let l = layers[i]
        var img: CIImage?
        if l.isVideo {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: l.url))
            gen.appliesPreferredTrackTransform = true
            let time = CMTime(seconds: l.start, preferredTimescale: 600)
            img = (try? gen.copyCGImage(at: time, actualTime: nil)).map { CIImage(cgImage: $0) }
        } else {
            img = loadImage(l.url)
        }
        guard let source = img else { return }
        let e = source.extent
        var px = [UInt8](repeating: 0, count: 4)
        gpu.render(source, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: e.minX + e.width * 0.03, y: e.maxY - e.height * 0.03, width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        layers[i].keyR = Double(px[0]) / 255
        layers[i].keyG = Double(px[1]) / 255
        layers[i].keyB = Double(px[2]) / 255
        layers[i].chroma = true
    }
}

struct LayerPanel: View {
    @ObservedObject var ed: Editor
    let add: () -> Void

    var current: Binding<PixLayer>? {
        guard let i = ed.selectedLayer else { return nil }
        let original = ed.layers[i]
        return Binding(
            get: { ed.layers.first { $0.id == original.id } ?? original },
            set: { v in if let j = ed.layers.firstIndex(where: { $0.id == original.id }) { ed.layers[j] = v } })
    }

    var body: some View {
        Button("+ Layer foto / video", action: add).disabled(ed.clips.isEmpty)
        if let l = current {
            settings(l)
        } else {
            Text("Ketuk layer di garis waktu untuk mengaturnya").foregroundColor(.gray)
        }
    }

    @ViewBuilder func settings(_ l: Binding<PixLayer>) -> some View {
        Text("Geser di preview untuk memindahkan, cubit untuk membesarkan").foregroundColor(.gray)
        ParamSlider(title: "Ukuran", value: l.scale, range: 0.05...3)
        ParamSlider(title: "Putar", value: l.rotation, range: -180...180)
        ParamSlider(title: "Opasitas", value: l.opacity, range: 0...1)
        Toggle("Chroma key (hapus green screen)", isOn: l.chroma)
        if l.wrappedValue.chroma {
            HStack {
                Button("Hijau") { l.wrappedValue.keyR = 0; l.wrappedValue.keyG = 1; l.wrappedValue.keyB = 0 }
                Button("Biru") { l.wrappedValue.keyR = 0; l.wrappedValue.keyG = 0; l.wrappedValue.keyB = 1 }
                Spacer()
                Button("Ambil warna pojok") { if let i = ed.selectedLayer { ed.pickKeyFromCorner(i) } }
            }
            ParamSlider(title: "Toleransi", value: l.tolerance, range: 0...1)
        }
        HStack(spacing: 24) {
            Button("Potong di garis") { ed.split() }
            Button("Hapus") { ed.delete() }
        }
    }
}

// MARK: - Tiru warna dari foto referensi

struct Band: Codable, Equatable { var a = 0.0, b = 0.0, sa = 0.02, sb = 0.02 }

struct ColorStats: Codable, Equatable {
    var quantiles: [Double]
    var bands: [Band]      // shadow, midtone, highlight
}

struct Grade: Codable, Equatable {
    var profile = 0
    var strength = 90.0
    var separate = true
    var protect = true
    var tone = 100.0, color = 100.0, saturation = 100.0, skin = 0.0
    var source: ColorStats
    var reference: ColorStats
    var sourceSubject: ColorStats? = nil
    var referenceSubject: ColorStats? = nil
}

let profileNames = ["Standar (HP)", "Apple Log", "Sony S-Log3", "Panasonic V-Log"]

func logToLinear(_ v: Float, _ profile: Int) -> Float {
    if profile == 1 {
        let r0: Float = -0.05641088, rt: Float = 0.01, c: Float = 47.28711236
        let beta: Float = 0.00964052, gamma: Float = 0.08550479, delta: Float = 0.69336945
        let pt = c * (rt - r0) * (rt - r0)
        if v >= pt { return powf(2, (v - delta) / gamma) - beta }
        return (max(v, 0) / c).squareRoot() + r0
    }
    if profile == 2 {
        let cut: Float = 171.2102946929
        if v * 1023 >= cut { return powf(10, (v * 1023 - 420) / 261.5) * 0.19 - 0.01 }
        return (v * 1023 - 95) * 0.01125 / (cut - 95)
    }
    if v < 0.181 { return (v - 0.125) / 5.6 }
    return powf(10, (v - 0.598206) / 0.241514) - 0.00873
}

// ubah gambar log menjadi tampilan biasa (kurva saja, gamut tidak dikonversi)
func cameraTransform(_ v: Float, _ profile: Int) -> Float {
    if profile == 0 { return v }
    let l = max(0, logToLinear(v, profile))
    let t = min(1, l * (1 + l / 36) / (1 + l))
    return powf(t, 1 / 2.2)
}

func srgbLinear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
func linearSrgb(_ v: Float) -> Float {
    let x = max(v, 0)
    return x <= 0.0031308 ? x * 12.92 : 1.055 * powf(x, 1 / 2.4) - 0.055
}

func oklab(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
    let lr = srgbLinear(r), lg = srgbLinear(g), lb = srgbLinear(b)
    let l = cbrtf(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
    let m = cbrtf(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
    let s = cbrtf(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
    let light: Float = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
    let green: Float = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
    let blue: Float = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    return (light, green, blue)
}

func fromOklab(_ light: Float, _ a: Float, _ b: Float) -> (Float, Float, Float) {
    let l0: Float = light + 0.3963377774 * a + 0.2158037573 * b
    let m0: Float = light - 0.1055613458 * a - 0.0638541728 * b
    let s0: Float = light - 0.0894841775 * a - 1.2914855480 * b
    let l = l0 * l0 * l0, m = m0 * m0 * m0, s = s0 * s0 * s0
    let r: Float = 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
    let g: Float = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
    let blue: Float = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
    return (linearSrgb(r), linearSrgb(g), linearSrgb(blue))
}

// seberapa mirip warna kulit, 0...1
func skinWeight(_ r: Float, _ g: Float, _ b: Float) -> Float {
    let y = 0.299 * r + 0.587 * g + 0.114 * b
    let cb = 128 + 255 * (-0.1687 * r - 0.3313 * g + 0.5 * b)
    let cr = 128 + 255 * (0.5 * r - 0.4187 * g - 0.0813 * b)
    let x = (cb - 105) / 22, z = (cr - 152) / 18
    let d = x * x + z * z
    return y < 0.15 ? 0 : min(max(1.6 - d, 0), 1)
}

func bandWeights(_ l: Float) -> [Float] {
    let low = min(max((0.6 - l) / 0.25, 0), 1)
    let high = min(max((l - 0.6) / 0.25, 0), 1)
    return [low, 1 - low - high, high]
}

func colorStats(_ pixels: [(Float, Float, Float)]) -> ColorStats? {
    if pixels.count < 200 { return nil }
    let lab = pixels.map { oklab($0.0, $0.1, $0.2) }
    let light = lab.map { $0.0 }.sorted()
    let quantiles = (0...32).map { (i: Int) -> Double in Double(light[(light.count - 1) * i / 32]) }
    var bands: [Band] = []
    for k in 0..<3 {
        var n: Float = 0, sa: Float = 0, sb: Float = 0, qa: Float = 0, qb: Float = 0
        for p in lab {
            let w = bandWeights(p.0)[k]
            n += w
            sa += w * p.1
            sb += w * p.2
            qa += w * p.1 * p.1
            qb += w * p.2 * p.2
        }
        if n < 20 {
            bands.append(Band())
        } else {
            let ma = sa / n, mb = sb / n
            bands.append(Band(a: Double(ma), b: Double(mb),
                              sa: Double(max(qa / n - ma * ma, 0).squareRoot()),
                              sb: Double(max(qb / n - mb * mb, 0).squareRoot())))
        }
    }
    return ColorStats(quantiles: quantiles, bands: bands)
}

// piksel kecil dari gambar, dipisah orang dan latar kalau ada mask
func samplePixels(_ img: CIImage, mask: CIImage?, profile: Int) -> (all: [(Float, Float, Float)], subject: [(Float, Float, Float)], back: [(Float, Float, Float)]) {
    let w = 160
    let h = max(2, Int(160 * img.extent.height / img.extent.width))
    let box = CGRect(x: 0, y: 0, width: w, height: h)
    let space = CGColorSpace(name: CGColorSpace.sRGB)
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let small = normalize(img).transformed(by: CGAffineTransform(
        scaleX: CGFloat(w) / img.extent.width, y: CGFloat(h) / img.extent.height))
    gpu.render(small, toBitmap: &px, rowBytes: w * 4, bounds: box, format: .RGBA8, colorSpace: space)
    var m = [UInt8](repeating: 0, count: w * h * 4)
    if let mk = mask {
        gpu.render(stretch(mk, to: box), toBitmap: &m, rowBytes: w * 4, bounds: box, format: .RGBA8, colorSpace: space)
    }
    var all: [(Float, Float, Float)] = []
    var subject: [(Float, Float, Float)] = []
    var back: [(Float, Float, Float)] = []
    for i in 0..<(w * h) {
        let r = cameraTransform(Float(px[i * 4]) / 255, profile)
        let g = cameraTransform(Float(px[i * 4 + 1]) / 255, profile)
        let b = cameraTransform(Float(px[i * 4 + 2]) / 255, profile)
        all.append((r, g, b))
        if m[i * 4] > 127 { subject.append((r, g, b)) } else { back.append((r, g, b)) }
    }
    return (all, subject, back)
}

// kurva terang: samakan sebaran terang sumber dengan referensi
func toneTable(_ source: [Double], _ reference: [Double]) -> [Float] {
    var table = (0...32).map { (i: Int) -> Float in
        let x = Double(i) / 32
        if x <= source[0] { return Float(reference[0] * x / max(source[0], 0.001)) }
        if x >= source[32] {
            let u = (x - source[32]) / max(1 - source[32], 0.001)
            return Float(reference[32] + (1 - reference[32]) * u)
        }
        var k = 0
        while k < 31 && source[k + 1] < x { k += 1 }
        let u = (x - source[k]) / max(source[k + 1] - source[k], 0.0001)
        return Float(reference[k] + (reference[k + 1] - reference[k]) * min(max(u, 0), 1))
    }
    for _ in 0..<3 {
        let old = table
        for i in 1..<32 { table[i] = (old[i - 1] + 2 * old[i] + old[i + 1]) / 4 }
    }
    for i in 1...32 { table[i] = min(max(table[i], table[i - 1]), table[i - 1] + 3.0 / 32) }
    return table
}

func gradeCube(_ g: Grade, subject: Bool) -> Cube {
    let src = (subject ? g.sourceSubject : nil) ?? g.source
    let ref = (subject ? g.referenceSubject : nil) ?? g.reference
    let table = toneTable(src.quantiles, ref.quantiles)
    let amount = Float(g.strength / 100)
    let tone = amount * Float(g.tone / 100)
    let color = amount * Float(g.color / 100)
    let sat = Float(g.saturation / 100)
    let shift = Float(g.skin / 100)
    let protect = g.protect
    let profile = g.profile

    return cube32 { r0, g0, b0 in
        let r = cameraTransform(r0, profile), gg = cameraTransform(g0, profile), b = cameraTransform(b0, profile)
        let lab = oklab(r, gg, b)
        let pos = min(max(lab.0, 0), 1) * 32
        let i = min(Int(pos), 31)
        let mapped = table[i] + (table[i + 1] - table[i]) * (pos - Float(i))
        let light = lab.0 + (mapped - lab.0) * tone
        let weights = bandWeights(lab.0)
        var na: Float = 0, nb: Float = 0
        for k in 0..<3 {
            let s = src.bands[k], t = ref.bands[k]
            let ra = min(max(Float(t.sa / max(s.sa, 0.008)), 0.5), 1.8)
            let rb = min(max(Float(t.sb / max(s.sb, 0.008)), 0.5), 1.8)
            na += weights[k] * (Float(t.a) + (lab.1 - Float(s.a)) * ra)
            nb += weights[k] * (Float(t.b) + (lab.2 - Float(s.b)) * rb)
        }
        var a = lab.1 + (na - lab.1) * color
        var bb = lab.2 + (nb - lab.2) * color
        a *= sat
        bb *= sat
        let skin = skinWeight(r, gg, b)
        if protect {
            let keep = skin * 0.6
            a += (lab.1 - a) * keep
            bb += (lab.2 - bb) * keep
        }
        a += skin * shift * 0.03
        bb += skin * shift * 0.02
        return fromOklab(light, a, bb)
    }
}

extension Editor {
    func makeGrade(_ url: URL, profile: Int, strength: Double, separate: Bool, protect: Bool) {
        pause()
        guard progress == nil, let i = currentClip, let raw = frame else { say("Tambah foto atau video dulu"); return }
        let source = applyGeometry(raw, clips[i].geometry)
        progress = 0
        stage = "Membaca referensi"
        DispatchQueue.global(qos: .userInitiated).async {
            func step(_ p: Double, _ text: String) {
                DispatchQueue.main.async { self.progress = p; self.stage = text }
            }
            func fail(_ text: String) {
                DispatchQueue.main.async { self.progress = nil; self.stage = ""; self.say(text) }
            }
            guard let reference = loadImage(url) else { fail("Foto referensi tidak bisa dibuka"); return }
            let seg = Segmenter()
            var sourceMask: CIImage?
            var referenceMask: CIImage?
            if separate {
                step(0.2, "Memisahkan orang dan latar")
                sourceMask = seg.masks(source, key: "sumber", person: true, sky: nil, accurate: true)["orang"]
                referenceMask = seg.masks(reference, key: "referensi", person: true, sky: nil, accurate: true)["orang"]
            }
            step(0.5, "Menganalisis warna")
            let s = samplePixels(source, mask: sourceMask, profile: profile)
            let r = samplePixels(reference, mask: referenceMask, profile: 0)
            // pisah hanya kalau orangnya cukup jelas di kedua gambar
            let total = s.all.count / 20
            let split = separate && s.subject.count > total && r.subject.count > r.all.count / 20
            guard let sourceStats = colorStats(split ? s.back : s.all) ?? colorStats(s.all),
                  let referenceStats = colorStats(split ? r.back : r.all) ?? colorStats(r.all) else {
                fail("Gambar terlalu kecil untuk dianalisis"); return
            }
            step(0.8, "Menyusun grade")
            var grade = Grade(profile: profile, strength: strength, separate: split, protect: protect,
                              source: sourceStats, reference: referenceStats)
            if split {
                grade.sourceSubject = colorStats(s.subject)
                grade.referenceSubject = colorStats(r.subject)
            }
            DispatchQueue.main.async {
                self.progress = nil
                self.stage = ""
                self.fx.grade = grade
                self.say(separate && !split ? "Jadi. Orang tidak terdeteksi, dipakai satu grade" : "Grade jadi")
            }
        }
    }
}

struct GradePanel: View {
    @ObservedObject var ed: Editor
    @State private var picking = false
    @State private var reference: URL?
    @State private var thumb: UIImage?
    @State private var profile = 0
    @State private var strength = 90.0
    @State private var separate = true
    @State private var protect = true

    var body: some View {
        HStack {
            Button("1. Pilih foto referensi") { picking = true }
            Spacer()
            if let t = thumb { Image(uiImage: t).resizable().scaledToFill().frame(width: 44, height: 44).clipped().cornerRadius(6) }
        }
        .sheet(isPresented: $picking) {
            MediaPicker(imagesOnly: true, limit: 1) { items in
                if let item = items.first, !item.isVideo {
                    reference = item.url
                    thumb = thumbnail(item.url, isVideo: false)
                }
            }
        }
        HStack {
            Text("2. Profil kamera")
            Spacer()
            Picker("Profil", selection: $profile) {
                ForEach(profileNames.indices, id: \.self) { Text(profileNames[$0]).tag($0) }
            }.pickerStyle(.menu)
        }
        ParamSlider(title: "3. Kemiripan", value: $strength, range: 0...100)
        Toggle("Pisahkan orang dan latar", isOn: $separate)
        Toggle("Lindungi warna kulit", isOn: $protect)
        Button {
            if let url = reference {
                ed.makeGrade(url, profile: profile, strength: strength, separate: separate, protect: protect)
            } else {
                ed.say("Pilih foto referensi dulu")
            }
        } label: {
            Text("4. Buat grade").bold().frame(maxWidth: .infinity).padding(8)
                .background(Color.cyan).foregroundColor(.black).cornerRadius(8)
        }
        if ed.fx.grade != nil { result }
    }

    var grade: Binding<Grade>? {
        guard let original = ed.fx.grade else { return nil }
        return Binding(get: { ed.fx.grade ?? original }, set: { ed.fx.grade = $0 })
    }

    @ViewBuilder var result: some View {
        if let g = grade {
            Divider()
            Text("Alur grade (atas ke bawah)").bold()
            Text("01 Transform kamera: \(profileNames[g.wrappedValue.profile])").foregroundColor(.gray)
            ParamSlider(title: "02 Tone", value: g.tone, range: 0...150)
            ParamSlider(title: "03 Warna", value: g.color, range: 0...150)
            ParamSlider(title: "04 Saturasi", value: g.saturation, range: 0...200)
            ParamSlider(title: "05 Kulit", value: g.skin, range: -100...100)
            ParamSlider(title: "06 Halation", value: $ed.fx.halation, range: 0...100)
            ParamSlider(title: "07 Bloom", value: $ed.fx.bloom, range: 0...100)
            ParamSlider(title: "08 Grain", value: $ed.fx.grain, range: 0...100)
            ParamSlider(title: "Vignette", value: $ed.fx.vignette, range: 0...100)
            ParamSlider(title: "Kemiripan", value: g.strength, range: 0...100)
            Button("Hapus grade (kembali asli)") { ed.fx.grade = nil }
            Divider()
            Text("09 Sesuaikan lagi").bold()
            AdjustPanel(adjust: $ed.fx.adjust)
        }
    }
}

// MARK: - Lampu (relighting)

struct Lamp: Identifiable, Codable, Equatable {
    var id = UUID()
    var x = 0.2, y = 0.45
    var power = 80.0
    var distance = 20.0   // 0 = di belakang orang, 100 = di depan
    var radius = 45.0
    var red = 0.25, green = 0.5, blue = 1.0
}

func applyLamps(_ img: CIImage, _ lamps: [Lamp], ambient: Double, person: CIImage?) -> CIImage {
    if lamps.isEmpty && ambient == 100 { return img }
    let rect = img.extent
    let w = rect.width
    let amb = CGFloat(ambient / 100)
    var out = colorMatrix(img, scale: (amb, amb, amb))
    let subject = person.map { stretch($0, to: rect) }
    let soft = subject.map { $0.clampedToExtent().applyingGaussianBlur(sigma: Double(w) / 60).cropped(to: rect) }
    let background = subject.map { $0.applyingFilter("CIColorInvert").cropped(to: rect) }

    func times(_ a: CIImage, _ b: CIImage) -> CIImage {
        a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: b]).cropped(to: rect)
    }
    func plus(_ a: CIImage, _ b: CIImage) -> CIImage {
        a.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: b]).cropped(to: rect)
    }

    for l in lamps {
        let c = CGPoint(x: w * CGFloat(l.x), y: rect.height * CGFloat(1 - l.y))
        let reach = w * CGFloat(0.15 + l.radius / 100 * 1.4)
        let fall = radial(c, reach * 0.05, reach, .white, .black, rect)
        var shape = fall
        if let s = subject, let blurred = soft, let back = background {
            // tepi orang yang menghadap lampu ikut terang
            var dx = c.x - w / 2, dy = c.y - rect.height / 2
            let length = max(hypot(dx, dy), 1)
            dx = dx / length * w * 0.05
            dy = dy / length * w * 0.05
            let shiftedMask = blurred.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: -dx, y: -dy)).cropped(to: rect)
            let rim = times(s, shiftedMask.applyingFilter("CIColorInvert").cropped(to: rect))
            let front = CGFloat(l.distance / 100)
            let face = plus(colorMatrix(s, scale: (front, front, front)), colorMatrix(rim, scale: (0.8, 0.8, 0.8)))
                .applyingFilter("CIColorClamp").cropped(to: rect)
            let around = colorMatrix(back, scale: (1 - front * 0.5, 1 - front * 0.5, 1 - front * 0.5))
            shape = times(fall, plus(face, around).applyingFilter("CIColorClamp").cropped(to: rect))
        }
        let k = CGFloat(l.power / 100)
        let light = colorMatrix(shape, scale: (CGFloat(l.red) * k, CGFloat(l.green) * k, CGFloat(l.blue) * k))
        // cahaya menerangi warna asli, ditambah sedikit pendar
        out = plus(times(img, colorMatrix(light, scale: (1.6, 1.6, 1.6))), out)
        out = screen(colorMatrix(light, scale: (0.22, 0.22, 0.22)), over: out)
    }
    return out.applyingFilter("CIColorClamp").cropped(to: rect)
}

let lampColors: [(Double, Double, Double)] = [
    (1, 1, 1), (1, 0.78, 0.5), (1, 0.45, 0.2), (1, 0.2, 0.25), (1, 0.3, 0.75),
    (0.6, 0.3, 1), (0.25, 0.5, 1), (0.2, 0.9, 1), (0.3, 1, 0.5)
]

let lampPresets: [(String, Double, [Lamp])] = [
    ("Studio biru", 75, [Lamp(x: 0.15, y: 0.45, power: 90, distance: 20)]),
    ("Sunset", 70, [Lamp(x: 0.9, y: 0.35, power: 85, distance: 30, radius: 60, red: 1, green: 0.5, blue: 0.2)]),
    ("Neon", 45, [Lamp(x: 0.1, y: 0.4, power: 90, distance: 15, red: 1, green: 0.2, blue: 0.7),
                  Lamp(x: 0.9, y: 0.55, power: 90, distance: 15, red: 0.2, green: 0.8, blue: 1)]),
    ("Wajah hangat", 85, [Lamp(x: 0.3, y: 0.3, power: 55, distance: 80, radius: 35, red: 1, green: 0.78, blue: 0.55)])
]

struct LampPanel: View {
    @ObservedObject var ed: Editor

    var lamps: [Lamp] { ed.fx.lamps ?? [] }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Chip(title: "+ Lampu", on: false) { ed.addLamp() }
                ForEach(lampPresets.indices, id: \.self) { i in
                    Chip(title: lampPresets[i].0, on: false) {
                        var f = ed.fx
                        f.ambient = lampPresets[i].1
                        f.lamps = lampPresets[i].2
                        ed.fx = f
                        ed.selLamp = lampPresets[i].2.first?.id
                    }
                }
            }
        }
        ParamSlider(title: "Ambient", value: Binding(get: { ed.fx.ambient ?? 100 }, set: { ed.fx.ambient = $0 }),
                    range: 0...130)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(Array(lamps.enumerated()), id: \.element.id) { item in
                    Chip(title: "Lampu \(item.offset + 1)", on: ed.selLamp == item.element.id) { ed.selLamp = item.element.id }
                }
            }
        }
        if let first = lamps.first(where: { $0.id == ed.selLamp }) {
            settings(binding(first))
        } else {
            Text("Tambah lampu, lalu geser titiknya di preview").foregroundColor(.gray)
        }
    }

    func binding(_ original: Lamp) -> Binding<Lamp> {
        Binding(
            get: { lamps.first { $0.id == original.id } ?? original },
            set: { v in
                if let i = ed.fx.lamps?.firstIndex(where: { $0.id == original.id }) { ed.fx.lamps?[i] = v }
            })
    }

    @ViewBuilder func settings(_ l: Binding<Lamp>) -> some View {
        ParamSlider(title: "Power", value: l.power, range: 0...100)
        ParamSlider(title: "Distance", value: l.distance, range: 0...100)
        ParamSlider(title: "Radius", value: l.radius, range: 0...100)
        HStack(spacing: 10) {
            ForEach(lampColors.indices, id: \.self) { i in
                let c = lampColors[i]
                Circle().fill(Color(red: c.0, green: c.1, blue: c.2)).frame(width: 24, height: 24)
                    .onTapGesture {
                        var v = l.wrappedValue
                        v.red = c.0
                        v.green = c.1
                        v.blue = c.2
                        l.wrappedValue = v
                    }
            }
        }
        Button("Hapus lampu") {
            ed.fx.lamps?.removeAll { $0.id == ed.selLamp }
            ed.selLamp = ed.fx.lamps?.last?.id
        }
    }
}

extension Editor {
    func addLamp() {
        var list = fx.lamps ?? []
        let lamp = Lamp(x: list.count % 2 == 0 ? 0.18 : 0.82)
        list.append(lamp)
        fx.lamps = list
        selLamp = lamp.id
    }
}

// MARK: - Daftar proyek

let projectFolder = docs.appendingPathComponent("projects")

func projectURL(_ id: String) -> URL { projectFolder.appendingPathComponent(id + ".json") }

struct ProjectInfo: Identifiable {
    var id: String
    var thumb: UIImage?
    var date: Date
    var count: Int
}

func listProjects() -> [ProjectInfo] {
    let fm = FileManager.default
    try? fm.createDirectory(at: projectFolder, withIntermediateDirectories: true)
    // proyek dari versi lama dipindahkan
    let old = docs.appendingPathComponent("project.json")
    if fm.fileExists(atPath: old.path) { try? fm.moveItem(at: old, to: projectURL(UUID().uuidString)) }
    let files = (try? fm.contentsOfDirectory(atPath: projectFolder.path)) ?? []
    var out: [ProjectInfo] = []
    for f in files where f.hasSuffix(".json") {
        let url = projectFolder.appendingPathComponent(f)
        guard let data = try? Data(contentsOf: url),
              let p = try? JSONDecoder().decode(Project.self, from: data), let first = p.clips.first else { continue }
        let date = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        out.append(ProjectInfo(id: String(f.dropLast(5)), thumb: thumbnail(rebase(first.url), isVideo: first.isVideo),
                               date: date ?? Date.distantPast, count: p.clips.count))
    }
    return out.sorted { $0.date > $1.date }
}

// hapus file media yang tidak dipakai editan mana pun
func cleanMedia() {
    let fm = FileManager.default
    var used = Set<String>()
    for f in (try? fm.contentsOfDirectory(atPath: projectFolder.path)) ?? [] {
        guard let data = try? Data(contentsOf: projectFolder.appendingPathComponent(f)),
              let p = try? JSONDecoder().decode(Project.self, from: data) else { return }
        for c in p.clips {
            used.insert(c.url.lastPathComponent)
            if let m = c.motion { used.insert(m.lastPathComponent) }
        }
        for m in p.music { used.insert(m.url.lastPathComponent) }
        for l in p.layers ?? [] { used.insert(l.url.lastPathComponent) }
    }
    for f in (try? fm.contentsOfDirectory(atPath: mediaFolder.path)) ?? [] where !used.contains(f) {
        try? fm.removeItem(at: mediaFolder.appendingPathComponent(f))
    }
}

// MARK: - Beranda ala Lightroom

final class Gallery: ObservableObject {
    @Published var assets: [PHAsset] = []
    @Published var denied = false

    func load() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                if status != .authorized && status != .limited { self.denied = true; return }
                self.denied = false
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                let result = PHAsset.fetchAssets(with: options)
                var list: [PHAsset] = []
                result.enumerateObjects { a, _, _ in
                    if a.mediaType == .image || a.mediaType == .video { list.append(a) }
                }
                self.assets = list
            }
        }
    }
}

struct AssetCell: View {
    let asset: PHAsset
    let order: Int?
    @State private var image: UIImage?

    var body: some View {
        Color.white.opacity(0.08)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let i = image { Image(uiImage: i).resizable().scaledToFill() }
            }
            .clipped()
            .contentShape(Rectangle())
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(String(format: "%d:%02d", Int(asset.duration) / 60, Int(asset.duration) % 60))
                        .font(.system(size: 10)).padding(3).background(Color.black.opacity(0.6))
                } else if asset.mediaSubtypes.contains(.photoLive) {
                    Image(systemName: "livephoto").font(.system(size: 12)).padding(4)
                }
            }
            .overlay(alignment: .topLeading) {
                if let n = order {
                    Text("\(n)").font(.caption.bold()).foregroundColor(.black)
                        .frame(width: 22, height: 22).background(Circle().fill(Color.cyan)).padding(4)
                }
            }
            .onAppear {
                if image != nil { return }
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 300, height: 300),
                                                      contentMode: .aspectFill, options: options) { img, _ in
                    if let i = img { image = i }
                }
            }
    }
}

// salin file asli dari galeri (RAW dan video gerak Foto Live ikut)
func loadAsset(_ asset: PHAsset, _ done: @escaping (Picked?) -> Void) {
    let all = PHAssetResource.assetResources(for: asset)
    func find(_ types: [PHAssetResourceType]) -> PHAssetResource? {
        for t in types { if let r = all.first(where: { $0.type == t }) { return r } }
        return nil
    }
    let isVideo = asset.mediaType == .video
    let main = find(isVideo ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo])
    let motion = asset.mediaSubtypes.contains(.photoLive) ? find([.fullSizePairedVideo, .pairedVideo]) : nil
    guard let resource = main else { done(nil); return }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = true
    func write(_ r: PHAssetResource, _ finish: @escaping (URL?) -> Void) {
        let dest = mediaURL((r.originalFilename as NSString).pathExtension)
        PHAssetResourceManager.default().writeData(for: r, toFile: dest, options: options) { error in
            finish(error == nil ? dest : nil)
        }
    }
    write(resource) { url in
        guard let u = url else { done(nil); return }
        var picked = Picked(url: u, isVideo: isVideo, motion: nil, assetID: asset.localIdentifier)
        guard let m = motion else { done(picked); return }
        write(m) { video in
            picked.motion = video
            done(picked)
        }
    }
}

enum Screen { case home, editor, camera }

struct AppRoot: View {
    @StateObject private var ed = Editor()
    @State private var screen = Screen.home

    var body: some View {
        switch screen {
        case .home:
            HomeView(ed: ed, openEditor: { screen = .editor }, openCamera: { screen = .camera })
        case .editor:
            RootView(ed: ed) { ed.close(); screen = .home }
        case .camera:
            CameraView { screen = .home }
        }
    }
}

struct HomeView: View {
    @ObservedObject var ed: Editor
    let openEditor: () -> Void
    let openCamera: () -> Void
    @StateObject private var gallery = Gallery()
    @State private var tab = 0
    @State private var picked: [String] = []
    @State private var projects: [ProjectInfo] = []
    @State private var loading = false

    let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(tab == 0 ? "Galeri" : "Editan PIXI").font(.system(size: 24, weight: .bold, design: .rounded))
                Spacer()
                if !picked.isEmpty {
                    Button("Batal") { picked = [] }
                    Button("Edit (\(picked.count))") { start() }
                        .font(.subheadline.bold()).foregroundColor(.black)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Color.cyan).cornerRadius(8)
                }
            }.padding()
            ZStack(alignment: .bottomTrailing) {
                if tab == 0 { galleryGrid } else { projectGrid }
                Button(action: openCamera) {
                    Image(systemName: "camera.fill").font(.title2).foregroundColor(.white)
                        .frame(width: 60, height: 60).background(Circle().fill(Color.blue))
                }.padding(18)
            }
            HStack {
                tabButton(0, "photo.on.rectangle", "Galeri")
                tabButton(1, "slider.horizontal.3", "Editan")
            }.padding(.vertical, 8)
        }
        .overlay {
            if loading {
                ZStack {
                    Color.black.opacity(0.7).ignoresSafeArea()
                    ProgressView("Membuka media")
                }
            }
        }
        .onAppear {
            gallery.load()
            projects = listProjects()
        }
    }

    func tabButton(_ i: Int, _ icon: String, _ title: String) -> some View {
        Button { tab = i; picked = [] } label: {
            VStack(spacing: 3) { Image(systemName: icon); Text(title).font(.caption2) }
                .foregroundColor(tab == i ? .cyan : .gray).frame(maxWidth: .infinity)
        }
    }

    var galleryGrid: some View {
        ScrollView {
            if gallery.denied {
                Text("Izinkan akses Foto di Pengaturan iPhone supaya galeri tampil").padding()
            }
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(gallery.assets, id: \.localIdentifier) { a in
                    AssetCell(asset: a, order: picked.firstIndex(of: a.localIdentifier).map { $0 + 1 })
                        .onTapGesture {
                            if let i = picked.firstIndex(of: a.localIdentifier) { picked.remove(at: i) }
                            else { picked.append(a.localIdentifier) }
                        }
                }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var projectGrid: some View {
        ScrollView {
            if projects.isEmpty {
                Text("Belum ada editan. Pilih media di Galeri.").foregroundColor(.gray).padding()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2), spacing: 6) {
                ForEach(projects) { p in
                    Color.white.opacity(0.08)
                        .aspectRatio(1, contentMode: .fit)
                        .overlay { if let t = p.thumb { Image(uiImage: t).resizable().scaledToFill() } }
                        .clipped()
                        .cornerRadius(8)
                        .overlay(alignment: .bottomLeading) {
                            Text("\(p.count) media").font(.caption2).padding(4).background(Color.black.opacity(0.6))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { ed.open(p.id); openEditor() }
                        .contextMenu {
                            Button("Hapus editan", role: .destructive) {
                                try? FileManager.default.removeItem(at: projectURL(p.id))
                                cleanMedia()
                                projects = listProjects()
                            }
                        }
                }
            }.padding(.horizontal, 6)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // muat media terpilih sesuai urutan, lalu buka editor
    func start() {
        let chosen = picked.compactMap { id in gallery.assets.first { $0.localIdentifier == id } }
        picked = []
        loading = true
        var results: [Picked] = []
        func next(_ i: Int) {
            if i >= chosen.count {
                DispatchQueue.main.async {
                    loading = false
                    if results.isEmpty { return }
                    ed.startProject()
                    for item in results { ed.add(item) }
                    ed.commit()
                    ed.undoStack = []
                    openEditor()
                }
                return
            }
            loadAsset(chosen[i]) { item in
                DispatchQueue.main.async {
                    if let p = item { results.append(p) }
                    next(i + 1)
                }
            }
        }
        next(0)
    }
}

extension Editor {
    func startProject() {
        apply(Project())
        projectID = UUID().uuidString
        resetSelection()
    }

    func open(_ id: String) {
        projectID = id
        resetSelection()
        restore(id)
    }

    func close() {
        pause()
        commit()
        projectID = nil
        apply(Project())
        resetSelection()
    }

    func resetSelection() {
        selected = nil
        selRay = nil
        selMask = nil
        selText = nil
        selLamp = nil
        playhead = 0
        undoStack = []
        redoStack = []
        committed = project
        pending = nil
    }
}

// MARK: - Kamera

enum PhotoFormat: String, CaseIterable { case heic = "HEIC", jpg = "JPG", png = "PNG", raw = "RAW (DNG)" }
enum VideoColor: String, CaseIterable { case rec709 = "Rec.709", hlg = "HDR (HLG)", flat = "Log buatan" }

// kurva datar mirip log, dipakai untuk foto dan video
func flatLogCube() -> Cube {
    cube32 { r, g, b in
        func curve(_ v: Float) -> Float { 0.09 + 0.78 * log2f(1 + 5 * srgbLinear(v)) / log2f(6) }
        let a = curve(r), c = curve(g), d = curve(b)
        let l = 0.2126 * a + 0.7152 * c + 0.0722 * d
        return (l + (a - l) * 0.8, l + (c - l) * 0.8, l + (d - l) * 0.8)
    }
}

final class Camera: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "pixi.camera")
    private var input: AVCaptureDeviceInput?

    @Published var video = false { didSet { configure() } }
    @Published var front = false { didSet { configure() } }
    @Published var photoFormat = PhotoFormat.heic
    @Published var photoLog = false
    @Published var color = VideoColor.rec709 { didSet { configure() } }
    @Published var uhd = false { didSet { configure() } }
    @Published var fps = 30 { didSet { configure() } }
    @Published var exposure: Float = 0 { didSet { setExposure() } }
    @Published var recording = false
    @Published var message = ""

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                if ok { self.configure() } else { self.say("Izinkan akses kamera di Pengaturan") }
            }
        }
    }

    func stop() {
        queue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            self.session.stopRunning()
            try? AVAudioSession.sharedInstance().setCategory(.playback)
        }
    }

    func say(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.message == text { self.message = "" } }
        }
    }

    private func configure() {
        let isVideo = video, isFront = front, color = self.color, uhd = self.uhd, fps = self.fps
        queue.async {
            if self.movieOutput.isRecording { return }
            let s = self.session
            s.beginConfiguration()
            s.inputs.forEach { s.removeInput($0) }
            s.outputs.forEach { s.removeOutput($0) }
            s.automaticallyConfiguresCaptureDeviceForWideColor = true
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: isFront ? .front : .back),
                  let input = try? AVCaptureDeviceInput(device: device), s.canAddInput(input) else {
                s.commitConfiguration()
                self.say("Kamera tidak bisa dibuka")
                return
            }
            s.addInput(input)
            self.input = input
            if isVideo {
                if let mic = AVCaptureDevice.default(for: .audio), let audio = try? AVCaptureDeviceInput(device: mic),
                   s.canAddInput(audio) {
                    s.addInput(audio)
                }
                let wanted: AVCaptureSession.Preset = uhd ? .hd4K3840x2160 : .hd1920x1080
                s.sessionPreset = s.canSetSessionPreset(wanted) ? wanted : .high
                if s.canAddOutput(self.movieOutput) { s.addOutput(self.movieOutput) }
                self.setFormat(device, uhd: uhd, fps: fps, hdr: color == .hlg)
            } else {
                s.sessionPreset = .photo
                if s.canAddOutput(self.photoOutput) { s.addOutput(self.photoOutput) }
                self.photoOutput.maxPhotoQualityPrioritization = .quality
            }
            for output in s.outputs {
                if let c = output.connection(with: .video) {
                    if c.isVideoOrientationSupported { c.videoOrientation = .portrait }
                    if c.isVideoMirroringSupported && isFront { c.isVideoMirrored = true }
                }
            }
            s.commitConfiguration()
            if !s.isRunning { s.startRunning() }
        }
    }

    private func setFormat(_ device: AVCaptureDevice, uhd: Bool, fps: Int, hdr: Bool) {
        let width: Int32 = uhd ? 3840 : 1920
        let matches = device.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let rate = f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) }
            let space = !hdr || f.supportedColorSpaces.contains(.HLG_BT2020)
            return d.width == width && d.height == width * 9 / 16 && rate && space
        }
        guard let format = matches.last, (try? device.lockForConfiguration()) != nil else {
            say("Kombinasi resolusi, fps, dan warna ini tidak tersedia")
            return
        }
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        device.activeFormat = format
        if hdr { device.activeColorSpace = .HLG_BT2020 }
        else if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
    }

    private func setExposure() {
        let value = exposure
        queue.async {
            guard let d = self.input?.device, (try? d.lockForConfiguration()) != nil else { return }
            d.setExposureTargetBias(min(max(value, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
            d.unlockForConfiguration()
        }
    }

    func focus(_ point: CGPoint) {
        queue.async {
            guard let d = self.input?.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = point
                d.focusMode = .continuousAutoFocus
            }
            if d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = point
                d.exposureMode = .continuousAutoExposure
            }
            d.unlockForConfiguration()
        }
    }

    func shutter() {
        if video { toggleRecording(); return }
        let format = photoFormat
        queue.async {
            guard self.photoOutput.connection(with: .video) != nil else { return }
            let settings: AVCapturePhotoSettings
            if format == .raw {
                let types = self.photoOutput.availableRawPhotoPixelFormatTypes
                guard let type = types.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) else {
                    self.say("RAW tidak tersedia di kamera ini (coba kamera belakang)")
                    return
                }
                settings = AVCapturePhotoSettings(rawPixelFormatType: type)
                settings.photoQualityPrioritization = .speed
            } else {
                let heic = format == .heic && self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
                let codec: AVVideoCodecType = heic ? .hevc : .jpeg
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
                settings.photoQualityPrioritization = .quality
            }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, var data = photo.fileDataRepresentation() else { say("Gagal mengambil foto"); return }
        var ext = "dng"
        if !photo.isRawPhoto {
            let format = photoFormat
            ext = format == .heic ? "heic" : "jpg"
            if (photoLog || format == .png), let img = CIImage(data: data, options: [.applyOrientationProperty: true]) {
                let out = photoLog ? applyCube(flatLogCube(), img) : img
                let space = CGColorSpace(name: CGColorSpace.sRGB)!
                var converted: Data?
                if format == .png {
                    converted = gpu.pngRepresentation(of: out, format: .RGBA8, colorSpace: space, options: [:])
                    ext = "png"
                } else if format == .heic {
                    converted = gpu.heifRepresentation(of: out, format: .RGBA8, colorSpace: space, options: [:])
                } else {
                    converted = gpu.jpegRepresentation(of: out, colorSpace: space, options: [:])
                }
                if let c = converted { data = c }
            }
        }
        let url = tempURL(ext)
        do {
            try data.write(to: url)
            try saveToLibrary(photo: url, video: nil, live: false, assetID: nil)
            say("Foto \(ext.uppercased()) tersimpan")
        } catch {
            say("Gagal menyimpan: \(error.localizedDescription)")
        }
    }

    private func toggleRecording() {
        queue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording(); return }
            guard self.movieOutput.connection(with: .video) != nil else { return }
            self.movieOutput.startRecording(to: tempURL("mov"), recordingDelegate: self)
            DispatchQueue.main.async { self.recording = true }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        DispatchQueue.main.async {
            self.recording = false
            if self.color == .flat { self.flatten(url) } else { self.saveVideo(url) }
        }
    }

    private func saveVideo(_ url: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try saveToLibrary(photo: nil, video: url, live: false, assetID: nil)
                self.say("Video tersimpan")
            } catch {
                self.say("Gagal menyimpan: \(error.localizedDescription)")
            }
        }
    }

    // log buatan dipasang setelah selesai merekam
    private func flatten(_ url: URL) {
        say("Memproses log, jangan tutup kamera")
        let asset = AVURLAsset(url: url)
        let cube = flatLogCube()
        let composition = AVMutableVideoComposition(asset: asset) { request in
            request.finish(with: applyCube(cube, request.sourceImage), context: gpu)
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            saveVideo(url)
            return
        }
        let out = tempURL("mov")
        export.outputURL = out
        export.outputFileType = .mov
        export.videoComposition = composition
        export.exportAsynchronously {
            self.saveVideo(export.status == .completed ? out : url)
        }
    }
}

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var onTap: ((CGPoint) -> Void)?

    @objc func tapped(_ g: UITapGestureRecognizer) {
        onTap?(previewLayer.captureDevicePointConverted(fromLayerPoint: g.location(in: self)))
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: Camera
    func makeUIView(context: Context) -> CameraPreviewView {
        let v = CameraPreviewView()
        v.previewLayer.session = camera.session
        v.previewLayer.videoGravity = .resizeAspect
        v.onTap = { camera.focus($0) }
        v.addGestureRecognizer(UITapGestureRecognizer(target: v, action: #selector(CameraPreviewView.tapped(_:))))
        return v
    }
    func updateUIView(_ uiView: CameraPreviewView, context: Context) {}
}

struct CameraView: View {
    let back: () -> Void
    @StateObject private var camera = Camera()

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Button(action: back) { Image(systemName: "chevron.left") }.disabled(camera.recording)
                Spacer()
                options.disabled(camera.recording)
            }.padding(.horizontal).font(.footnote)
            CameraPreview(camera: camera)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if !camera.message.isEmpty {
                        Text(camera.message).font(.footnote).padding(8).background(.ultraThinMaterial).cornerRadius(8)
                    }
                }
            HStack {
                Text("EV")
                Slider(value: $camera.exposure, in: -2...2)
                Text(String(format: "%+.1f", camera.exposure)).monospacedDigit()
            }.padding(.horizontal).font(.caption)
            HStack(spacing: 30) {
                Chip(title: "Foto", on: !camera.video) { camera.video = false }.disabled(camera.recording)
                Button { camera.shutter() } label: {
                    ZStack {
                        Circle().stroke(Color.white, lineWidth: 4).frame(width: 72, height: 72)
                        RoundedRectangle(cornerRadius: camera.recording ? 6 : 30)
                            .fill(camera.video ? Color.red : Color.white)
                            .frame(width: camera.recording ? 30 : 60, height: camera.recording ? 30 : 60)
                    }
                }
                Chip(title: "Video", on: camera.video) { camera.video = true }.disabled(camera.recording)
            }
            Button { camera.front.toggle() } label: { Image(systemName: "arrow.triangle.2.circlepath.camera") }
                .disabled(camera.recording).padding(.bottom, 8)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
        }
    }

    @ViewBuilder var options: some View {
        if camera.video {
            Picker("Warna", selection: $camera.color) {
                ForEach(VideoColor.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Button(camera.uhd ? "4K" : "1080p") { camera.uhd.toggle() }
            Button("\(camera.fps) fps") { camera.fps = camera.fps == 24 ? 30 : (camera.fps == 30 ? 60 : 24) }
        } else {
            Picker("Format", selection: $camera.photoFormat) {
                ForEach(PhotoFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if camera.photoFormat != .raw {
                Chip(title: "Log buatan", on: camera.photoLog) { camera.photoLog.toggle() }
            }
        }
    }
}
