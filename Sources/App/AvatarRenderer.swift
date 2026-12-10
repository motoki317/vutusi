import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import RealityKit
import VRMRealityKit
import os

private let logger = Logger(subsystem: logSubsystem, category: "AvatarRenderer")

/// Draws the avatar offscreen into IOSurface-backed BGRA pixel buffers, the format the
/// Camera Extension streams, at a fixed rate while running.
@MainActor
final class AvatarRenderer {
    private let device: MTLDevice
    private let renderer: RealityRenderer
    private let camera = Entity()
    private let pool: CVPixelBufferPool
    private var model: VRMEntity?
    var onCameraMetrics: ((AvatarCameraSpace) -> Void)?
    var onEngineState: ((_ error: String?, _ capabilities: String?) -> Void)?
    private var writer: AvatarWriter?
    var onTrackingDraw: ((PackedEngine?, Double) -> Void)?
    var settings = TrackingSettings() { didSet { settingsDirty = true } }
    private var settingsDirty = true
    private var captureClock = CaptureClock()
    private var drawClock = DrawClock()
    var detectedHead: simd_quatf? { writer?.detectedHead }
    var trackingDelegate = "unknown"
    private var stats = TrackingStats()
    /// The newest tracking result not yet rendered: when it arrived, and the page's latency.
    private var unrenderedResult: (arrived: ContinuousClock.Instant, pageMs: Double)?
    private var timer: Timer?
    private(set) var frameInFlight = false
    private let onFrame: @Sendable (CVPixelBuffer) -> Void
    private let commandQueue: MTLCommandQueue
    /// The background image scaled to the frame, copied into each frame before the model.
    private var backgroundTexture: MTLTexture?

    private let frameGeneration = OSAllocatedUnfairLock(initialState: 0)
    private(set) var occlusion: AvatarOcclusion?
    private var shaderLibrary: MTLLibrary?
    private let shadows = AvatarShadowPass()
    private var failedOcclusion: Float?

    private var appliedLight: Light?
    var light = Light() {
        didSet {
            if oldValue.occlusion != light.occlusion { failedOcclusion = nil }
            if light.occlusion == 0 { occlusion = nil }
            if oldValue.castsShadows && !light.castsShadows { resetShadows() }
        }
    }

    private func resetShadows() {
        frameGeneration.withLock { $0 += 1 }
        shadows.reset()
    }

    private let width = Int(CameraIdentifiers.width)
    private let height = Int(CameraIdentifiers.height)

    init(shadowLibrary: MTLLibrary? = nil, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void) throws {
        let attributes: NSDictionary = [
            kCVPixelBufferWidthKey: Int(CameraIdentifiers.width),
            kCVPixelBufferHeightKey: Int(CameraIdentifiers.height),
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes, &pool)
        guard let device = MTLCreateSystemDefaultDevice(), let commandQueue = device.makeCommandQueue(), let pool else {
            throw CocoaError(.featureUnsupported)
        }
        shaderLibrary = shadowLibrary
        self.onFrame = onFrame
        self.device = device
        self.commandQueue = commandQueue
        self.pool = pool
        renderer = try RealityRenderer()
        // Colors as they are: MToon is drawn for the camera image, not a photographic scene.
        renderer.cameraSettings.isToneMappingEnabled = false

        var cameraComponent = PerspectiveCameraComponent(
            near: 0.01, far: 100, fieldOfViewInDegrees: CameraFraming.fieldOfViewDegrees)
        cameraComponent.fieldOfViewOrientation = .vertical
        camera.components.set(cameraComponent)
        camera.position = [0, 1.4, 2]
        renderer.entities.append(camera)
        renderer.activeCamera = camera
    }

    /// Bumped by every load and unload, so a load that finishes after a later one began
    /// is dropped instead of replacing the newer model.
    private var loadGeneration = 0

    func load(_ url: URL) async throws {
        frameGeneration.withLock { $0 += 1 }
        loadGeneration += 1
        let generation = loadGeneration
        // Off the main actor: reading and rewriting a large model would stall the frames.
        let data = try await Task.detached { try bakeEmissiveStrength(Data(contentsOf: url)) }.value
        let model = try await VRMEntityLoader(
            withData: data, rootDirectory: url.deletingLastPathComponent(),
            outputColorSpace: .sRGB, compensatesToneMapping: false
        ).loadEntity()
        guard generation == loadGeneration else { return }
        install(model)
        logger.info("loaded \(url.lastPathComponent, privacy: .public)")
    }

    func install(_ model: VRMEntity) {
        model.isAutomaticUpdateEnabled = false
        shade(model)
        model.update(deltaTime: 0)

        occlusion = nil
        failedOcclusion = nil
        resetShadows()
        if let old = self.model { renderer.entities.remove(old) }
        renderer.entities.append(model)
        self.model = model
        writer = nil
        do {
            let writer = try AvatarWriter(model: model, script: Bundle.main.resourceURL!.appendingPathComponent("web/engine.js"),
                onMetrics: onCameraMetrics)
            self.writer = writer
            settingsDirty = true
            onEngineState?(nil, writer.capabilitySummary)
        } catch { stopTracking(error) }
    }

    func unload() {
        loadGeneration += 1
        occlusion = nil
        failedOcclusion = nil
        resetShadows()
        if let model { renderer.entities.remove(model) }
        model = nil
        writer = nil
        onEngineState?(nil, nil)
    }

    private func stopTracking(_ error: Error) {
        writer?.clearExpressions()
        writer = nil
        if let model {
            let target = model.humanoid.node(for: .head)?.position(relativeTo: nil) ?? [0, 1.4, 0]
            camera.look(at: target, from: target + model.frontDirection * 2, relativeTo: nil)
        }
        let message = "Tracking engine disabled: \(error.localizedDescription)"
        logger.error("\(message, privacy: .public)")
        onEngineState?(message, nil)
    }

    func recenter() {
        do { try writer?.engine.recenter() } catch { stopTracking(error) }
    }

    func observe(_ envelope: TrackingEnvelope, received: Double) {
        let latency = envelope.latency
        do { try writer?.engine.observe(epoch: envelope.epoch, seq: envelope.seq, frame: envelope.frame, timestamp: captureClock.hostTime(envelope, received: received)) }
        catch { stopTracking(error) }
        unrenderedResult = (.now, latency)
        stats.record(envelope, settings: settingsSummary)
    }

    /// The settings that change how tracking moves the avatar, for the log.
    private var settingsSummary: String {
        return "delegate \(trackingDelegate) " + String(format: "smoothing %.2f", settings.smoothing)
            + " follow \(settings.trackedParts.map(\.rawValue).sorted().joined(separator: ","))"
            + " cameraFollow \(settings.follow.cameraFollow.rawValue)"
            + String(format: " positionSmoothing %.2f s angleSmoothing %.2f s", settings.follow.positionSmoothing, settings.follow.angleSmoothing)
            + " front \(settings.headFront.frontDescription)"
    }

    func setRunning(_ running: Bool) {
        guard running != (timer != nil) else { return }
        timer?.invalidate()
        timer = nil
        guard running else { return }
        // Not the idle time since the last run, which would count into the first rate logged.
        stats = TrackingStats()
        let interval = 1.0 / Double(CameraIdentifiers.frameRate)
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderFrame(deltaTime: interval) }
        }
        // Common modes, so frames keep flowing while the menu bar menu is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// A solid background, as sRGB components.
    func setBackground(red: Float, green: Float, blue: Float) {
        backgroundTexture = nil
        renderer.cameraSettings.colorBackground = .color(CameraFrameFormat.background(red: red, green: green, blue: blue))
    }

    /// An image background, scaled to fill the frame and cropped.
    func setBackgroundImage(_ url: URL) throws {
        // Made as a full-size "thumbnail", the one way ImageIO applies the photo's EXIF
        // orientation; the plain image comes out sideways for a phone photo.
        let upright: NSDictionary = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, upright) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2,
            width: size.width, height: size.height))

        let descriptor = CameraFrameFormat.descriptor(width: width, height: height)
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw CocoaError(.featureUnsupported) }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        backgroundTexture = texture
        // Draw over what the target already holds: the image, copied in each frame.
        renderer.cameraSettings.colorBackground = .outputTexture()
    }

    private func shade(_ model: VRMEntity) {
        model.setMToonLightDirection(light.direction(front: model.frontDirection))
        model.setMToonLightColor(light.directColor)
        model.setMToonAmbientColor(light.ambientColor)
        appliedLight = light
    }

    func renderFrame(deltaTime: TimeInterval) {
        guard !frameInFlight else { return }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer,
              let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return }
        let descriptor = CameraFrameFormat.descriptor(width: width, height: height)
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else { return }
        let now = TrackingEnvelope.now
        let dt = drawClock.advance(to: now, initial: deltaTime)
        if let writer {
            do {
                try writer.engine.draw(now: now, dt: dt, settings: settingsDirty ? settings.json() : nil)
                settingsDirty = false
                camera.transform = writer.cameraTransform
                writer.apply()
            } catch { stopTracking(error) }
        }
        onTrackingDraw?(writer?.engine, now)
        // Parameter rows are copied asynchronously. Keep one light for the sun and camera passes of this frame.
        let frameLight = light
        if let model, appliedLight != frameLight { shade(model) }
        model?.update(deltaTime: dt)
        frameInFlight = true
        let result = unrenderedResult
        unrenderedResult = nil
        let epoch = frameGeneration
        let generation = epoch.withLock { $0 }
        nonisolated(unsafe) let frame = pixelBuffer
        @Sendable func finish(_ error: Error?) {
            let current = epoch.withLock { $0 == generation }
            if current, error == nil { onFrame(frame) }
            Task { @MainActor in
                frameInFlight = false
                guard epoch.withLock({ $0 == generation }) else { return }
                if let error {
                    occlusion = nil
                    failedOcclusion = frameLight.occlusion
                    logger.error("occlusion composite failed: \(error.localizedDescription, privacy: .public)")
                } else if let result { stats.recordLatency(pageMs: result.pageMs, app: .now - result.arrived) }
            }
        }
        func drawCamera(_ pass: AvatarOcclusion?) throws {
            nonisolated(unsafe) let composite: MTLCommandBuffer?
            do { composite = try pass?.commands(for: texture, strength: frameLight.occlusion) }
            catch {
                occlusion = nil
                failedOcclusion = frameLight.occlusion
                logger.error("drawing without occlusion: \(error.localizedDescription, privacy: .public)")
                composite = nil
            }
            composite?.addCompletedHandler { finish($0.error) }
            let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
            try renderer.updateAndRender(deltaTime: dt, cameraOutput: output, onComplete: { _ in
                if let composite { composite.commit() }
                else { finish(nil) }
            })
        }
        if backgroundTexture == nil, model == nil || (!frameLight.castsShadows && frameLight.occlusion == 0) {
            do { try drawCamera(nil) } catch { frameInFlight = false; logger.error("render failed: \(error.localizedDescription, privacy: .public)") }
            return
        }
        Task { @MainActor in
            @MainActor func validate() throws {
                guard epoch.withLock({ $0 == generation }) else { throw CancellationError() }
            }
            @MainActor func library() throws -> MTLLibrary {
                if let shaderLibrary { return shaderLibrary }
                let library = try device.makeDefaultLibrary(bundle: Bundle(for: AvatarShadows.self))
                shaderLibrary = library
                return library
            }
            do {
                try validate()
                if let model, frameLight.castsShadows {
                    do { try await shadows.draw(model: model, renderer: renderer, light: frameLight, queue: commandQueue,
                        library: library(), validate: validate) }
                    catch { try validate(); logger.error("drawing without shadows: \(error.localizedDescription, privacy: .public)") }
                    try validate()
                }
                var pass: AvatarOcclusion?
                if let model, frameLight.occlusion > 0, light.occlusion > 0, failedOcclusion != frameLight.occlusion {
                    do {
                        pass = try occlusion ?? AvatarOcclusion(model: model, queue: commandQueue, library: library(), width: width, height: height)
                        occlusion = pass
                        try await pass?.drawDepth(renderer)
                    } catch {
                        try validate()
                        pass = nil
                        occlusion = nil
                        failedOcclusion = frameLight.occlusion
                        logger.error("drawing without occlusion: \(error.localizedDescription, privacy: .public)")
                    }
                    try validate()
                }
                if let backgroundTexture {
                    guard let commands = commandQueue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { throw CocoaError(.featureUnsupported) }
                    blit.copy(from: backgroundTexture, to: texture)
                    blit.endEncoding()
                    try await commands.complete()
                    try validate()
                }
                try drawCamera(pass)
            } catch {
                frameInFlight = false
                if !(error is CancellationError) { logger.error("render failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }
}

/// Tracking rate, detection rates, latency and the tracking settings, logged every few seconds.
/// Latency is measured in two parts on their own clocks and added up: the page's
/// (camera frame to result) and the app's (result received to the frame showing it
/// handed to the sink). Results replaced before a frame showed them are not counted.
private struct TrackingStats {
    private var start = ContinuousClock.now
    private var results = 0
    private var face = 0, pose = 0, leftHand = 0, rightHand = 0, leftArm = 0, rightArm = 0
    private var blendshapes = 0
    private var totalsMs: [Double] = []
    mutating func record(_ frame: TrackingEnvelope, settings: String) {
        results += 1
        if frame.hasBlendshapes { blendshapes += 1 }
        if frame.detected.face { face += 1 }
        if frame.detected.body { pose += 1 }
        if frame.detected.leftHand { leftHand += 1 }
        if frame.detected.rightHand { rightHand += 1 }
        if frame.detected.leftArm { leftArm += 1 }
        if frame.detected.rightArm { rightArm += 1 }
        flushIfDue(settings: settings)
    }

    mutating func recordLatency(pageMs: Double, app: Duration) {
        totalsMs.append(pageMs + Double(app.components.seconds) * 1000 + Double(app.components.attoseconds) / 1e15)
    }

    private mutating func flushIfDue(settings: String) {
        let elapsed = ContinuousClock.now - start
        guard elapsed >= .seconds(5) else { return }
        let rate = String(format: "%.1f", Double(results) / (elapsed / .seconds(1)))
        let detected = [face, pose, leftHand, rightHand, leftArm, rightArm, blendshapes].map { $0 * 100 / results }
        let sorted = totalsMs.sorted()
        let median = sorted.isEmpty ? 0 : Int(sorted[sorted.count / 2])
        let p95 = sorted.isEmpty ? 0 : Int(sorted[sorted.count * 95 / 100])
        logger.info("""
            tracking \(rate, privacy: .public)/s, detected face \(detected[0])% pose \(detected[1])% blendshapes \(detected[6])% \
            hand left \(detected[2])% right \(detected[3])% arm left \(detected[4])% right \(detected[5])%, latency median \(median) ms p95 \(p95) ms; \
            \(settings, privacy: .public)
            """)
        self = TrackingStats()
    }
}
