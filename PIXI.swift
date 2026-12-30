import SwiftUI
import AVFoundation
import Photos
import PhotosUI
import MetalKit
import ImageIO
import UniformTypeIdentifiers

@main
struct PixiApp: App {
    var body: some Scene { WindowGroup { RootView().preferredColorScheme(.dark) } }
}

let gpu = CIContext()
let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
let lutFolder = docs.appendingPathComponent("luts")

func tempURL(_ ext: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
}

// MARK: - Model

struct Clip: Identifiable {
    var id = UUID()
    var url: URL
    var isVideo: Bool
    var assetID: String?
    var duration: Double   // durasi sumber
    var start: Double = 0
    var end: Double
    var size: CGSize
    var thumb: UIImage?
    var length: Double { max(0.1, end - start) }
}

struct FX {
    var lut: String? = nil
    var lutAmount: Double = 100
    var rays: Double = 0
    var rayLength: Double = 60
    var rayThreshold: Double = 65
    var lightX: Double = 0.5
    var lightY: Double = 0.3
    var bloom: Double = 0
    var halation: Double = 0
    var haze: Double = 0
    var leak: Double = 0
    var vignette: Double = 0
    var grain: Double = 0
    var letterbox = false

    var isEmpty: Bool {
        lut == nil && rays == 0 && bloom == 0 && halation == 0 && haze == 0 &&
        leak == 0 && vignette == 0 && grain == 0 && !letterbox
    }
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

func godRays(_ img: CIImage, _ fx: FX) -> CIImage {
    let s = 540 / img.extent.width
    let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
    let rect = small.extent
    let c = CGPoint(x: rect.width * CGFloat(fx.lightX), y: rect.height * CGFloat(1 - fx.lightY))
    let mask = radial(c, 0, max(rect.width, rect.height) * 0.7, .white, .black, rect)
    var rays = highlights(small, CGFloat(fx.rayThreshold / 100))
        .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        .cropped(to: rect)
    var step = CGFloat(0.004 + fx.rayLength / 100 * 0.014)
    for _ in 0..<6 {
        let k = 1 + step
        let t = CGAffineTransform(translationX: c.x, y: c.y).scaledBy(x: k, y: k).translatedBy(x: -c.x, y: -c.y)
        rays = mix(rays, rays.transformed(by: t).cropped(to: rect), 0.5).insertingIntermediate()
        step *= 2
    }
    let gain = CGFloat(fx.rays / 100 * 3.5)
    rays = colorMatrix(rays, scale: (gain, gain * 0.86, gain * 0.56)).applyingFilter("CIColorClamp")
    let big = rays.transformed(by: CGAffineTransform(scaleX: 1 / s, y: 1 / s))
    return screen(big, over: img)
}

func applyFX(_ input: CIImage, _ fx: FX, _ cube: Cube?) -> CIImage {
    var img = input
    let rect = input.extent
    let w = rect.width
    if let cube = cube {
        let out = img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": cube.size, "inputCubeData": cube.data,
            "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!
        ]).cropped(to: rect)
        img = mix(img, out, fx.lutAmount / 100)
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
    if fx.rays > 0 { img = godRays(img, fx) }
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
    if fx.letterbox {
        let bar = max(0, (rect.height - w / 2.39) / 2)
        if bar > 0 {
            let black = CIImage(color: .black)
            img = black.cropped(to: CGRect(x: rect.minX, y: rect.minY, width: w, height: bar)).composited(over: img)
            img = black.cropped(to: CGRect(x: rect.minX, y: rect.maxY - bar, width: w, height: bar)).composited(over: img)
        }
    }
    return img.cropped(to: rect)
}

func normalize(_ img: CIImage) -> CIImage {
    img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
}

// muat ke kanvas, sisa jadi hitam
func fit(_ img: CIImage, _ canvas: CGSize) -> CIImage {
    let n = normalize(img)
    let s = min(canvas.width / n.extent.width, canvas.height / n.extent.height)
    var out = n.transformed(by: CGAffineTransform(scaleX: s, y: s))
    out = out.transformed(by: CGAffineTransform(translationX: (canvas.width - out.extent.width) / 2,
                                                y: (canvas.height - out.extent.height) / 2))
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
        let out = fit(img, drawableSize)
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

final class Editor: NSObject, ObservableObject {
    @Published var clips: [Clip] = [] { didSet { dirty = true } }
    @Published var fx = FX() { didSet { if fx.lut != oldValue.lut { loadCube() }; dirty = true } }
    @Published var luts: [String] = []
    @Published var selected: UUID?
    @Published var playhead: Double = 0
    @Published var playing = false
    @Published var musicURL: URL?
    @Published var musicName = ""
    @Published var musicStart: Double = 0
    @Published var musicVolume: Double = 1
    @Published var videoVolume: Double = 1
    @Published var message = ""
    @Published var progress: Double?

    var cube: Cube?
    let preview = PreviewMetal()
    private let player = AVPlayer()
    private let music = AVPlayer()
    private var output: AVPlayerItemVideoOutput?
    private var loaded: UUID?
    private var frame: CIImage?
    private var dirty = true
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0

    override init() {
        super.init()
        try? FileManager.default.createDirectory(at: lutFolder, withIntermediateDirectories: true)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        refreshLUTs()
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
    }

    var total: Double { clips.reduce(0) { $0 + $1.length } }

    var canvas: CGSize {
        guard let c = clips.first, c.size.width > 0 else { return CGSize(width: 1080, height: 1920) }
        return c.size
    }

    func say(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.message == text { self.message = "" } }
        }
    }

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
        fx.lut = url.lastPathComponent
    }

    func setMusic(_ url: URL, scoped: Bool) {
        let ok = scoped && url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let dest = tempURL(url.pathExtension)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { say("Gagal mengambil lagu"); return }
        if AVURLAsset(url: dest).tracks(withMediaType: .audio).isEmpty { say("File ini tidak ada suaranya"); return }
        musicURL = dest
        musicName = url.lastPathComponent
        musicStart = 0
        music.replaceCurrentItem(with: AVPlayerItem(url: dest))
    }

    func removeMusic() {
        musicURL = nil
        music.replaceCurrentItem(with: nil)
    }

    func add(_ url: URL, isVideo: Bool, assetID: String?) {
        var clip: Clip
        if isVideo {
            let asset = AVURLAsset(url: url)
            let d = asset.duration.seconds
            guard d > 0, !asset.tracks(withMediaType: .video).isEmpty else { say("Video tidak bisa dibuka"); return }
            clip = Clip(url: url, isVideo: true, assetID: assetID, duration: d, end: d,
                        size: sdrComposition(asset).renderSize)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 200, height: 200)
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) { clip.thumb = UIImage(cgImage: cg) }
        } else {
            guard let img = loadImage(url) else { say("Foto tidak bisa dibuka"); return }
            clip = Clip(url: url, isVideo: false, assetID: assetID, duration: 15, end: 3, size: img.extent.size)
            let s = 200 / img.extent.width
            let small = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
            if let cg = gpu.createCGImage(small, from: small.extent) { clip.thumb = UIImage(cgImage: cg) }
        }
        clips.append(clip)
        if selected == nil { selected = clip.id }
        loaded = nil
    }

    // posisi global -> (indeks klip, waktu lokal)
    func locate(_ t: Double) -> (Int, Double)? {
        var offset = 0.0
        for (i, c) in clips.enumerated() {
            if t < offset + c.length || i == clips.count - 1 { return (i, min(max(t - offset, 0), c.length)) }
            offset += c.length
        }
        return nil
    }

    private func offset(of index: Int) -> Double { clips.prefix(index).reduce(0) { $0 + $1.length } }

    private func load(_ clip: Clip, at local: Double) {
        if loaded != clip.id {
            loaded = clip.id
            frame = nil
            if clip.isVideo {
                let asset = AVURLAsset(url: clip.url)
                let item = AVPlayerItem(asset: asset)
                item.videoComposition = sdrComposition(asset)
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
        if clip.isVideo {
            player.seek(to: CMTime(seconds: clip.start + local, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
            player.volume = Float(videoVolume)
            if playing { player.play() }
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
        loaded = nil
        seek(playhead)
        if musicURL != nil {
            music.seek(to: CMTime(seconds: musicStart + playhead, preferredTimescale: 600))
            music.volume = Float(musicVolume)
            music.play()
        }
    }

    func pause() {
        playing = false
        player.pause()
        music.pause()
    }

    @objc private func tick(_ l: CADisplayLink) {
        let dt = last == 0 ? 0 : l.timestamp - last
        last = l.timestamp
        if clips.isEmpty { if preview.image != nil { preview.image = nil; preview.draw() }; return }
        if playing, let pos = locate(playhead) {
            let (i, local) = pos
            let c = clips[i]
            var now = local + dt
            if c.isVideo && loaded == c.id { now = player.currentTime().seconds - c.start }
            if now >= c.length - 0.03 {
                let next = offset(of: i + 1)
                if i + 1 >= clips.count { playhead = total; pause() } else { seek(next + 0.001) }
            } else {
                playhead = offset(of: i) + max(0, now)
            }
        } else if loaded == nil {
            seek(playhead)
        }
        if let out = output {
            let t = player.currentTime()
            if out.hasNewPixelBuffer(forItemTime: t), let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                frame = CIImage(cvPixelBuffer: pb)
                dirty = true
            }
        }
        if let f = frame, dirty || (playing && fx.grain > 0) {
            dirty = false
            let c = canvas
            let s = min(1, 1080 / min(c.width, c.height))
            let size = CGSize(width: c.width * s, height: c.height * s)
            preview.image = applyFX(fit(f, size), fx, cube)
            preview.draw()
        }
    }

    // MARK: edit klip

    var selectedIndex: Int? { clips.firstIndex { $0.id == selected } }

    func split() {
        pause()
        guard let pos = locate(playhead), pos.1 > 0.2, pos.1 < clips[pos.0].length - 0.2 else {
            say("Geser garis waktu ke tengah klip dulu"); return
        }
        let (i, local) = pos
        var a = clips[i], b = clips[i]
        a.end = a.start + local
        b.id = UUID()
        b.start = a.end
        clips.replaceSubrange(i...i, with: [a, b])
        selected = b.id
        loaded = nil
    }

    func delete() {
        pause()
        guard let i = selectedIndex else { return }
        clips.remove(at: i)
        selected = clips.indices.contains(i) ? clips[i].id : clips.last?.id
        loaded = nil
        if clips.isEmpty { frame = nil; output = nil; player.replaceCurrentItem(with: nil) }
        playhead = min(playhead, total)
    }

    func move(_ step: Int) {
        pause()
        guard let i = selectedIndex, clips.indices.contains(i + step) else { return }
        clips.swapAt(i, i + step)
        loaded = nil
    }

    func trimmed() { pause(); loaded = nil; playhead = min(playhead, total) }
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

    init(_ clip: Clip) throws {
        if !clip.isVideo { still = loadImage(clip.url); return }
        let asset = AVURLAsset(url: clip.url)
        let r = try AVAssetReader(asset: asset)
        r.timeRange = CMTimeRange(start: CMTime(seconds: clip.start, preferredTimescale: 600),
                                  duration: CMTime(seconds: clip.length, preferredTimescale: 600))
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

    func frame(at time: Double) -> CIImage? {
        if let s = still { return s }
        while let n = next, CMSampleBufferGetPresentationTimeStamp(n).seconds <= time + 0.001 {
            current = n
            next = out?.copyNextSampleBuffer()
        }
        guard let sb = current ?? next, let pb = CMSampleBufferGetImageBuffer(sb) else { return nil }
        return CIImage(cvPixelBuffer: pb)
    }
}

struct Job {
    var clips: [Clip]
    var fx: FX
    var cube: Cube?
    var musicURL: URL?
    var musicStart: Double
    var musicVolume: Double
    var videoVolume: Double
}

func audioMix(_ job: Job, limit: Double) -> (AVMutableComposition, AVMutableAudioMix)? {
    let comp = AVMutableComposition()
    let mix = AVMutableAudioMix()
    var params: [AVMutableAudioMixInputParameters] = []
    func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 44100) }

    var offset = 0.0
    var clipTrack: AVMutableCompositionTrack?
    for c in job.clips {
        if c.isVideo && offset < limit, let src = AVURLAsset(url: c.url).tracks(withMediaType: .audio).first {
            if clipTrack == nil {
                clipTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            }
            let len = min(c.length, limit - offset)
            try? clipTrack?.insertTimeRange(CMTimeRange(start: time(c.start), duration: time(len)), of: src, at: time(offset))
        }
        offset += c.length
    }
    if let t = clipTrack {
        let p = AVMutableAudioMixInputParameters(track: t)
        p.setVolume(Float(job.videoVolume), at: .zero)
        params.append(p)
    }
    if let url = job.musicURL {
        let asset = AVURLAsset(url: url)
        if let src = asset.tracks(withMediaType: .audio).first,
           let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let len = min(limit, asset.duration.seconds - job.musicStart)
            if len > 0 {
                try? t.insertTimeRange(CMTimeRange(start: time(job.musicStart), duration: time(len)), of: src, at: .zero)
                let p = AVMutableAudioMixInputParameters(track: t)
                p.setVolume(Float(job.musicVolume), at: .zero)
                params.append(p)
            } else {
                comp.removeTrack(t)
            }
        }
    }
    if params.isEmpty { return nil }
    mix.inputParameters = params
    return (comp, mix)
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
                    }
                    let clip = job.clips[clipIndex]
                    do { if source == nil { source = try FrameSource(clip) } }
                    catch { failure = error; finished = true; return }
                    var buffer: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
                    guard let buf = buffer, let raw = source?.frame(at: clip.start + t - clipOffset) else {
                        failure = PixiError("Gagal merender frame"); finished = true; return
                    }
                    let img = applyFX(fit(raw, size), job.fx, job.cube)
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
        let job = Job(clips: clips, fx: fx, cube: cube, musicURL: musicURL, musicStart: musicStart,
                      musicVolume: musicVolume, videoVolume: videoVolume)
        let size = exportSize(canvas, options.resolution)
        let time = playhead
        let at = locate(time)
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
                        guard let raw = try FrameSource(clip).frame(at: clip.start + local) else { throw PixiError("Frame kosong") }
                        img = fit(raw, size)
                    } else {
                        guard let full = loadImage(clip.url) else { throw PixiError("Foto tidak bisa dibuka") }
                        img = full // foto selalu resolusi penuh
                        if options.resolution > 0 { img = fit(full, exportSize(full.extent.size, options.resolution)) }
                    }
                    img = applyFX(img, job.fx, job.cube)
                    let source = clip.isVideo ? first.url : clip.url
                    if options.kind == .photo {
                        let p: URL
                        // tanpa editan: file asli disalin apa adanya
                        if !clip.isVideo && job.fx.isEmpty && options.resolution == 0 { p = clip.url }
                        else { p = try writePhoto(img, source: source, liveID: nil) }
                        try saveToLibrary(photo: p, video: nil, live: false, assetID: clip.isVideo ? nil : clip.assetID)
                    } else {
                        let id = UUID().uuidString
                        let p = try writePhoto(img, source: source, liveID: id)
                        var motion = job
                        var part = clip
                        if clip.isVideo {
                            part.start = clip.start + max(0, min(local - 1.5, clip.length - 3))
                            part.end = min(clip.end, part.start + 3)
                        } else {
                            part.start = 0
                            part.end = 3
                        }
                        motion.clips = [part]
                        var liveSize = exportSize(img.extent.size, 0)
                        if min(liveSize.width, liveSize.height) > 1080 { liveSize = exportSize(liveSize, 3) }
                        let v = try writeVideo(motion, size: liveSize, fps: 30, bitrate: 12, limit: 3,
                                               liveID: id, progress: report)
                        try saveToLibrary(photo: p, video: v, live: true, assetID: clip.isVideo ? nil : clip.assetID)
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

// MARK: - UI

struct MediaPicker: UIViewControllerRepresentable {
    var videosOnly = false
    var limit = 0
    let done: ([(URL, Bool, String?)]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var c = PHPickerConfiguration(photoLibrary: .shared())
        c.selectionLimit = limit
        c.selection = .ordered
        c.preferredAssetRepresentationMode = .current
        c.filter = videosOnly ? .videos : .any(of: [.images, .videos])
        let vc = PHPickerViewController(configuration: c)
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: ([(URL, Bool, String?)]) -> Void
        init(_ done: @escaping ([(URL, Bool, String?)]) -> Void) { self.done = done }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            var out = [(URL, Bool, String?)?](repeating: nil, count: results.count)
            let group = DispatchGroup()
            let lock = NSLock()
            for (i, r) in results.enumerated() {
                let isVideo = r.itemProvider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                let type = isVideo ? UTType.movie.identifier : UTType.image.identifier
                group.enter()
                r.itemProvider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    if let url = url {
                        let dest = tempURL(url.pathExtension)
                        if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                            lock.lock(); out[i] = (dest, isVideo, r.assetIdentifier); lock.unlock()
                        }
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) { self.done(out.compactMap { $0 }) }
        }
    }
}

enum SheetKind: Int, Identifiable { case media, musicVideo, export; var id: Int { rawValue } }
enum Tool: String, CaseIterable { case edit = "Edit", lut = "LUT", effect = "Efek", audio = "Audio" }

struct RootView: View {
    @StateObject private var ed = Editor()
    @State private var tool = Tool.edit
    @State private var sheet: SheetKind?
    @State private var importing = false
    @State private var importingLUT = false

    var body: some View {
        VStack(spacing: 8) {
            header
            viewer
            transport
            timeline
            panel
            tabs
        }
        .sheet(item: $sheet) { kind in
            switch kind {
            case .media:
                MediaPicker { items in
                    for item in items { ed.add(item.0, isVideo: item.1, assetID: item.2) }
                }
            case .musicVideo:
                MediaPicker(videosOnly: true, limit: 1) { items in
                    if let v = items.first { ed.setMusic(v.0, scoped: false) }
                }
            case .export:
                ExportView(ed: ed)
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: importingLUT ? [.data] : [.audio, .movie]) { result in
            guard case .success(let url) = result else { return }
            if importingLUT { ed.importLUT(url) } else { ed.setMusic(url, scoped: true) }
        }
        .overlay { if let p = ed.progress { busy(p) } }
    }

    var header: some View {
        HStack {
            Text("PIXI").font(.system(size: 22, weight: .heavy, design: .rounded))
            Spacer()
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
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                            guard tool == .effect, ed.fx.rays > 0 else { return }
                            ed.fx.lightX = Double(min(max(v.location.x / g.size.width, 0), 1))
                            ed.fx.lightY = Double(min(max(v.location.y / g.size.height, 0), 1))
                        })
                }
                .aspectRatio(ed.canvas.width / ed.canvas.height, contentMode: .fit)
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

    var transport: some View {
        HStack {
            Button { ed.togglePlay() } label: { Image(systemName: ed.playing ? "pause.fill" : "play.fill").frame(width: 30) }
            Slider(value: Binding(get: { ed.playhead }, set: { ed.pause(); ed.seek($0) }),
                   in: 0...max(ed.total, 0.1))
            Text(String(format: "%.1f / %.1f", ed.playhead, ed.total)).font(.caption).monospacedDigit()
        }.padding(.horizontal)
    }

    var timeline: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(ed.clips) { clip in thumb(clip) }
                Button { sheet = .media } label: {
                    Image(systemName: "plus").foregroundColor(.black).frame(width: 46, height: 56)
                        .background(Color.white).cornerRadius(6)
                }
            }.padding(.horizontal)
        }.frame(height: 60)
    }

    func thumb(_ clip: Clip) -> some View {
        ZStack(alignment: .bottomTrailing) {
            if let t = clip.thumb { Image(uiImage: t).resizable().scaledToFill() }
            Text(String(format: "%.1fs", clip.length)).font(.system(size: 10)).padding(2).background(Color.black.opacity(0.6))
        }
        .frame(width: 64, height: 56).clipped().cornerRadius(6)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ed.selected == clip.id ? Color.cyan : .clear, lineWidth: 2))
        .onTapGesture {
            ed.pause()
            ed.selected = clip.id
            var offset = 0.0
            for c in ed.clips { if c.id == clip.id { break }; offset += c.length }
            ed.seek(offset + 0.001)
        }
    }

    var panel: some View {
        ScrollView {
            VStack(spacing: 8) {
                switch tool {
                case .edit: editPanel
                case .lut: lutPanel
                case .effect: effectPanel
                case .audio: audioPanel
                }
            }.padding(.horizontal).font(.footnote)
        }.frame(height: 170)
    }

    @ViewBuilder var editPanel: some View {
        if let i = ed.selectedIndex {
            let clip = ed.clips[i]
            HStack(spacing: 22) {
                action("scissors", "Potong") { ed.split() }
                action("arrow.left", "Geser kiri") { ed.move(-1) }
                action("arrow.right", "Geser kanan") { ed.move(1) }
                action("trash", "Hapus") { ed.delete() }
            }
            if clip.isVideo {
                trimRow("Mulai", value: clip.start, range: 0...max(0.01, clip.duration - 0.1)) { v in
                    ed.clips[i].start = min(v, ed.clips[i].end - 0.1)
                }
                trimRow("Akhir", value: clip.end, range: 0.1...max(0.11, clip.duration)) { v in
                    ed.clips[i].end = max(v, ed.clips[i].start + 0.1)
                }
            } else {
                trimRow("Durasi", value: clip.length, range: 0.5...15) { v in ed.clips[i].end = ed.clips[i].start + v }
            }
        } else {
            Text("Tambah media dulu")
        }
    }

    func action(_ icon: String, _ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 4) { Image(systemName: icon); Text(title).font(.caption2) }.foregroundColor(.white)
        }
    }

    func trimRow(_ title: String, value: Double, range: ClosedRange<Double>, set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(title).frame(width: 50, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { set($0); ed.trimmed() }), in: range)
            Text(String(format: "%.1fs", value)).frame(width: 44)
        }
    }

    @ViewBuilder var lutPanel: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                chip("Tanpa", ed.fx.lut == nil) { ed.fx.lut = nil }
                ForEach(ed.luts, id: \.self) { name in
                    chip((name as NSString).deletingPathExtension, ed.fx.lut == name) { ed.fx.lut = name }
                }
            }
        }
        slider("Kekuatan", $ed.fx.lutAmount, 1...100)
        HStack {
            Button("Import .cube") { importingLUT = true; importing = true }
            Spacer()
            Button("Muat ulang folder") { ed.refreshLUTs() }
        }
        Text("Atau taruh file di Files > Di iPhone Saya > PIXI > luts").font(.caption2).foregroundColor(.gray)
    }

    @ViewBuilder var effectPanel: some View {
        slider("God rays", $ed.fx.rays, 0...100)
        if ed.fx.rays > 0 {
            slider("Panjang", $ed.fx.rayLength, 0...100)
            slider("Ambang", $ed.fx.rayThreshold, 20...95)
            Text("Sentuh preview untuk memindahkan sumber cahaya").font(.caption2).foregroundColor(.cyan)
        }
        slider("Bloom", $ed.fx.bloom, 0...100)
        slider("Halation", $ed.fx.halation, 0...100)
        slider("Kabut", $ed.fx.haze, 0...100)
        slider("Light leak", $ed.fx.leak, 0...100)
        slider("Vignette", $ed.fx.vignette, 0...100)
        slider("Grain", $ed.fx.grain, 0...100)
        Toggle("Bar sinema 2.39:1", isOn: $ed.fx.letterbox)
    }

    @ViewBuilder var audioPanel: some View {
        HStack {
            Button("Dari file (MP3)") { importingLUT = false; importing = true }
            Spacer()
            Button("Dari video galeri") { sheet = .musicVideo }
        }
        if ed.musicURL != nil {
            HStack {
                Text(ed.musicName).lineLimit(1)
                Spacer()
                Button("Hapus lagu") { ed.removeMusic() }
            }
            slider("Mulai (dtk)", $ed.musicStart, 0...180)
            slider("Vol. lagu", $ed.musicVolume, 0...1)
        }
        slider("Vol. video", $ed.videoVolume, 0...1)
    }

    func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 76, alignment: .leading)
            Slider(value: value, in: range).tint(.cyan)
            Text(range.upperBound <= 1 ? "\(Int(value.wrappedValue * 100))" : "\(Int(value.wrappedValue))")
                .monospacedDigit().frame(width: 32)
        }
    }

    func chip(_ title: String, _ on: Bool, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .foregroundColor(on ? .black : .white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(on ? Color.cyan : Color.white.opacity(0.15)))
    }

    var tabs: some View {
        HStack {
            ForEach(Tool.allCases, id: \.self) { t in
                Button(t.rawValue) { tool = t }
                    .foregroundColor(tool == t ? .cyan : .white)
                    .frame(maxWidth: .infinity)
            }
        }.padding(.vertical, 6)
    }

    func busy(_ p: Double) -> some View {
        ZStack {
            Color.black.opacity(0.85).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: p).tint(.cyan).frame(width: 220)
                Text("Mengekspor \(Int(p * 100))%. Jangan tutup aplikasi.").font(.footnote)
            }
        }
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
            if ed.clips.count == 1 && !ed.clips[0].isVideo { o.kind = .photo }
        }
    }
}
