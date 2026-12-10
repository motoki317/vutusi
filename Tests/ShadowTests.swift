import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal
import os
import RealityKit
import Testing
import VRMRealityKit

enum ShadowTestCaster: CaseIterable { case cutout, blend, unlit, singleSided }

@MainActor @Test(arguments: ShadowTestCaster.allCases) func shadowFramesFollowMaterialStateAndReturnToStock(caster: ShadowTestCaster) async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let queue = try #require(device.makeCommandQueue())
    let renderer = try RealityRenderer()
    renderer.cameraSettings.isToneMappingEnabled = false
    renderer.cameraSettings.colorBackground = .color(CGColor(gray: 0, alpha: 1))
    let model = try await shadowModel(caster)
    model.isAutomaticUpdateEnabled = false
    model.update(deltaTime: 0)
    renderer.entities.append(model)
    let bounds = model.visualBounds(relativeTo: nil)
    let camera = Entity()
    camera.components.set(PerspectiveCameraComponent(near: 0.01, far: 10, fieldOfViewInDegrees: 60))
    camera.look(at: bounds.center, from: bounds.center + [0, 0, 2], relativeTo: nil)
    renderer.entities.append(camera)
    renderer.activeCamera = camera
    let descriptor = CameraFrameFormat.descriptor(width: 64, height: 64)
    descriptor.storageMode = .shared
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: texture))
    func pixels() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            do { try renderer.updateAndRender(deltaTime: 0, cameraOutput: output, onComplete: { _ in cont.resume() }) }
            catch { cont.resume(throwing: error) }
        }
        var bytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
        texture.getBytes(&bytes, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
        return bytes
    }
    let pass = AvatarShadowPass()
    var light = Light(shadows: 0)
    func library() throws -> MTLLibrary {
        #expect(light.shadows > 0)
        return try shadowLibrary(device)
    }
    func shade() {
        model.setMToonLighting(direction: light.direction(front: model.frontDirection), color: light.directColor, ambient: light.ambientColor)
        model.waitForMaterialStateWrites()
    }
    func prepare() async throws {
        shade()
        try await pass.draw(model: model, renderer: renderer, light: light, queue: queue, library: library())
    }
    if caster == .singleSided {
        // Oblique light projects the smaller sheet onto its neighbour if the sun renders camera-facing sides.
        // Grazing light also exposes unstable receiver slopes, even when the depth map is empty.
        for yaw in [light.azimuth, 89.99] {
            light.azimuth = yaw
            light.shadows = 0
            try await prepare()
            let reference = try await pixels()
            #expect(stride(from: 0, to: reference.count, by: 4).contains { reference[$0] > 100 })
            light.shadows = 0.5
            try await prepare()
            try #require(pass.headerHeight == 3)
            let lit = try await pixels()
            let changed = zip(lit, reference).filter { $0 != $1 }.count
            #expect(changed == 0, "sun yaw: \(yaw)")
        }
        return
    }
    shade()
    let reference = try await pixels()
    func materialSlot(_ entity: Entity) -> (Entity, Int, CustomMaterial)? {
        if let materials = entity.components[ModelComponent.self]?.materials {
            for (i, material) in materials.enumerated() {
                if let stock = material as? CustomMaterial, stock.program.surfaceShader.name == "mtoonSurface" { return (entity, i, stock) }
            }
        }
        for child in entity.children { if let slot = materialSlot(child) { return slot } }
        return nil
    }
    let (receiver, index, stock) = try #require(materialSlot(model))
    func installed() throws -> CustomMaterial {
        try #require(receiver.components[ModelComponent.self]?.materials[index] as? CustomMaterial)
    }
    try await prepare()
    #expect(pass.headerHeight == nil)
    #expect(try await pixels() == reference)
    #expect(stride(from: 0, to: reference.count, by: 4).contains { reference[$0] > 100 })
    light.shadows = 0.5
    try await prepare()
    #expect(pass.headerHeight == (caster == .unlit ? 2 : 3))
    let lit = try await pixels()
    #expect(zip(lit, reference).contains { Int($0) + 30 < Int($1) })
    #expect(try installed().program.surfaceShader.name == "shadowSurface")
    var displaced = try installed()
    let atlas = try #require(displaced.custom.texture?.resource)
    displaced.custom.texture = stock.custom.texture
    receiver.components[ModelComponent.self]?.materials[index] = displaced
    try await prepare()
    try #require(try installed().custom.texture?.resource === atlas)
    #expect(try await pixels() == lit)
    light.color = [0, 1, 0]
    try await prepare()
    let green = try await pixels()
    try #require(try installed().custom.texture?.resource === atlas)
    #expect(stride(from: 0, to: green.count, by: 4).contains { green[$0] < 5 && green[$0 + 1] > 100 && green[$0 + 2] < 5 })
    light.color = [1, 1, 1]

    displaced.custom.texture = .init(try await TextureResource(from: LowLevelTexture(descriptor: .init(
        pixelFormat: .rgba32Float, width: 1, height: 2, textureUsage: [.shaderRead]))))
    receiver.components[ModelComponent.self]?.materials[index] = displaced
    await #expect(throws: CocoaError.self) { try await prepare() }
    #expect(try installed().program.surfaceShader.name == stock.program.surfaceShader.name)
    #expect(try installed().custom.texture?.resource === stock.custom.texture?.resource)
    try await prepare()
    #expect(pass.headerHeight == nil)
    light.shadows = 0.6
    try await prepare()
    #expect(pass.headerHeight != nil)
    light.shadows = 0.5
    var replaced = false
    func validate() throws {
        if replaced { throw CancellationError() }
        replaced = true
        pass.reset()
        throw CancellationError()
    }
    await #expect(throws: CancellationError.self) {
        try await pass.draw(model: model, renderer: renderer, light: light, queue: queue, library: library(), validate: validate)
    }
    #expect(renderer.activeCamera === camera)
    #expect(try installed().program.surfaceShader.name == stock.program.surfaceShader.name)
    try await prepare()
    #expect(pass.headerHeight != nil)
    if caster != .unlit {
        model.setMaterialColor([1, 1, 1, 0], for: .color, ofMaterial: 1)
        try await prepare()
        let cutout = try await pixels()
        light.shadows = 0
        try await prepare()
        #expect(try await pixels() == cutout)
        model.setMaterialColor([1, 1, 1, 1], for: .color, ofMaterial: 1)
        light.shadows = 0.5
        try await prepare()
    }
    light.intensity = 0
    try await prepare()
    #expect(pass.headerHeight == nil)
    let dark = try await pixels()
    #expect(dark != lit)
    #expect(stride(from: 0, to: dark.count, by: 4).contains { lit[$0] > 100 && dark[$0] < 5 })
    light.intensity = 1
    model.setMaterialColor([1, 0, 0, 1], for: .color, ofMaterial: 0)
    try await prepare()
    let red = try await pixels()
    #expect(stride(from: 0, to: red.count, by: 4).contains { red[$0] < 5 && red[$0 + 2] > 100 })
    model.setMaterialColor([1, 1, 1, 1], for: .color, ofMaterial: 0)
    light = Light(shadows: 0)
    try await prepare()
    #expect(pass.headerHeight == nil)
    #expect(try await pixels() == reference)
}

@MainActor private func shadowModel(_ caster: ShadowTestCaster, gap: Double = 0.08) async throws -> VRMEntity {
    var json = try #require(JSONSerialization.jsonObject(with: modelData(v1: true)) as? [String: Any])
    var nodes = try #require(json["nodes"] as? [[String: Any]])
    nodes[2].removeValue(forKey: "mesh")
    let base = nodes.count
    nodes += [["mesh": 0], ["mesh": 1, "scale": [0.3, 0.3, 1], "translation": [0.2, 0.2, gap]]]
    json["nodes"] = nodes
    json["scenes"] = [["nodes": [0, base, base + 1]]]
    var materials: [[String: Any]] = (0..<2).map { _ in ["doubleSided": caster != .singleSided, "extensions": ["VRMC_materials_mtoon": ["specVersion": "1.0", "shadeColorFactor": [0, 0, 0]]]] }
    materials[1]["alphaMode"] = caster == .blend ? "BLEND" : "MASK"
    if caster == .unlit { materials[1] = ["doubleSided": true, "extensions": ["KHR_materials_unlit": [:]]] }
    json["materials"] = materials
    json["meshes"] = (0..<2).map { ["primitives": [["attributes": ["POSITION": 0], "material": $0]]] }
    return try await VRMEntityLoader(withData: JSONSerialization.data(withJSONObject: json), outputColorSpace: .sRGB,
                                          compensatesToneMapping: false).loadEntity()
}

@MainActor private func shadowLibrary(_ device: MTLDevice) throws -> MTLLibrary {
    #if SWIFT_PACKAGE
    let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
    let process = Process(), pipe = Pipe()
    process.executableURL = root.appendingPathComponent("scripts/shadow-test-source.py")
    process.standardOutput = pipe
    try process.run()
    let source = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return try device.makeLibrary(source: String(decoding: source, as: UTF8.self), options: nil)
    #else
    return try device.makeDefaultLibrary(bundle: Bundle(for: AvatarShadows.self))
    #endif
}

@MainActor @Test func editingLightAndBackgroundDeliversEveryStartedFrame() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let swatch = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
    let png = try #require(CIContext().pngRepresentation(of: swatch, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
    let image = try #require(URL(string: "data:image/png;base64," + png.base64EncodedString()))
    let delivered = OSAllocatedUnfairLock(initialState: [UInt8]())
    let renderer = try AvatarRenderer(shadowLibrary: shadowLibrary(device)) { frame in
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let green = CVPixelBufferGetBaseAddress(frame)!.assumingMemoryBound(to: UInt8.self)[1]
        delivered.withLock { $0.append(green) }
    }
    renderer.install(try await shadowModel(.cutout))
    for tick in 1...6 {
        renderer.renderFrame(deltaTime: 1.0 / 30)
        try #require(renderer.frameInFlight)
        renderer.light.occlusion = tick.isMultiple(of: 2) ? 0 : 0.5
        renderer.light.azimuth += 1
        if tick.isMultiple(of: 2) { try renderer.setBackgroundImage(image) }
        else { renderer.setBackground(red: Float(tick) / 6, green: 0, blue: 0) }
        let deadline = ContinuousClock.now + .seconds(5)
        while renderer.frameInFlight && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(!renderer.frameInFlight)
        let corners = delivered.withLock { $0 }
        try #require(corners.count == tick)
        #expect(tick.isMultiple(of: 2) ? corners[tick - 1] > 240 : corners[tick - 1] < 15)
    }
}

@MainActor @Test(arguments: [Float(0), 0.5]) func occlusionUsesOnlyTheCurrentModelAndReleasesItsTargets(shadows: Float) async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = OSAllocatedUnfairLock(initialState: [Data]())
    let renderer = try AvatarRenderer(shadowLibrary: shadowLibrary(device)) { frame in
        #expect(!Thread.isMainThread)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let bytes = Data(bytes: CVPixelBufferGetBaseAddress(frame)!, count: CVPixelBufferGetBytesPerRow(frame) * CVPixelBufferGetHeight(frame))
        frames.withLock { $0.append(bytes) }
    }
    renderer.setBackground(red: 0, green: 0, blue: 0)
    renderer.light.shadows = shadows
    let model = try await shadowModel(.cutout, gap: 0.012)
    renderer.install(model)
    func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while renderer.frameInFlight && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(!renderer.frameInFlight)
    }
    func draw() async throws -> Data {
        frames.withLock { $0.removeAll() }
        renderer.renderFrame(deltaTime: 1 / 30)
        try await settle()
        return try #require(frames.withLock { $0.last })
    }
    let stock = try await draw()
    #expect(renderer.occlusion == nil)
    renderer.light.occlusion = 1
    let shaded = try await draw()
    #expect(renderer.occlusion != nil)
    #expect(stride(from: 3, to: stock.count, by: 4).allSatisfy { stock[$0] == shaded[$0] })
    #expect(zip(stock, shaded).contains { Int($0) - Int($1) > 10 })
    renderer.light.occlusion = 0
    #expect(try await draw() == stock)
    #expect(renderer.occlusion == nil)
    // A fully discarded card must be indistinguishable from removing its geometry, even in camera depth.
    model.setMaterialColor([1, 1, 1, 0], for: .color, ofMaterial: 1)
    renderer.light.occlusion = 0.5
    let masked = try await draw()
    func meshes(_ e: Entity) -> [Entity] {
        (e.components[ModelComponent.self] == nil ? [] : [e]) + e.children.flatMap(meshes)
    }
    let card = try #require(meshes(model).first { e in
        e.components[ModelComponent.self]?.materials.contains {
            guard let material = $0 as? CustomMaterial else { return false }
            return ["mtoonCutoutSurface", "shadowCutoutSurface"].contains(material.program.surfaceShader.name)
        } == true
    })
    card.isEnabled = false
    #expect(try await draw() == masked)
    renderer.light.occlusion = 0

    for unload in [false, true] {
        frames.withLock { $0.removeAll() }
        renderer.light.occlusion = 0.5
        renderer.renderFrame(deltaTime: 1 / 30)
        let deadline = ContinuousClock.now + .seconds(5)
        while renderer.occlusion == nil && renderer.frameInFlight && ContinuousClock.now < deadline { await Task.yield() }
        try #require(renderer.frameInFlight && renderer.occlusion != nil)
        if unload { renderer.unload() }
        else { await #expect(throws: (any Error).self) { try await renderer.load(URL(fileURLWithPath: "/no-such-model")) } }
        try await settle()
        #expect(frames.withLock { $0.isEmpty })
        renderer.light.occlusion = 0
    }
    #expect(renderer.occlusion == nil)
}
