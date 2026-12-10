import CoreGraphics
import Foundation
import Metal
import RealityKit
import VRMRealityKit

@MainActor
final class AvatarShadowPass {
    private enum State { case idle, active(AvatarShadows), unavailable(Float) }
    private var state = State.idle
    private var library: MTLLibrary?

    init(library: MTLLibrary? = nil) { self.library = library }

    var headerHeight: Int? {
        guard case .active(let pass) = state else { return nil }
        return pass.headerHeight
    }

    func reset() {
        if case .active(let pass) = state { pass.restore() }
        state = .idle
    }

    func draw(model: GLTFEntity, renderer: RealityRenderer, light: Light, queue: MTLCommandQueue,
              library loadLibrary: @autoclosure () throws -> MTLLibrary, validate: @MainActor () throws -> Void = {}) async throws {
        guard light.castsShadows else { reset(); return }
        do {
            switch state {
            case .unavailable(let strength) where strength == light.shadows: return
            case .idle, .unavailable:
                let library = try self.library ?? loadLibrary()
                self.library = library
                state = try AvatarShadows(model: model, queue: queue, library: library).map(State.active) ?? .unavailable(light.shadows)
            case .active: break
            }
            if case .active(let pass) = state { try await pass.render(model: model, renderer: renderer, light: light, validate: validate) }
        } catch {
            try validate() // A replaced model owns the current state.
            reset()
            state = .unavailable(light.shadows)
            throw error
        }
    }
}

/// Owns the alternate material bindings for one loaded model. The writer and skeleton stay on the same entity.
@MainActor
final class AvatarShadows {
    private struct Binding {
        let entity: Entity
        let slot: Int
        let stock: CustomMaterial
        var shadow: CustomMaterial
        var caster: CustomMaterial?
        var source: TextureResource
        let staging: MTLTexture

        @MainActor mutating func captureDisplacement() throws -> Bool {
            let current = entity.components[ModelComponent.self]?.materials[slot] as? CustomMaterial
            let resource = current?.custom.texture?.resource
            guard resource !== shadow.custom.texture?.resource else { return false }
            if let resource {
                guard resource.width == staging.width, resource.height == 1 else { throw CocoaError(.fileReadCorruptFile) }
                source = resource
            }
            return true
        }
    }

    private var bindings: [Binding] = []
    private let standardSlots: [(Entity, Int)]
    private let standardCaster: CustomMaterial?
    private let queue: MTLCommandQueue
    private let pack: MTLComputePipelineState
    private let projection: MTLTexture
    private let header: MTLTexture
    private let atlas: LowLevelTexture
    private let depth: MTLTexture
    private let sun = Entity()
    private let done: MTLEvent
    private var sequence: UInt64 = 0
    private let center: SIMD3<Float>
    private let radius: Float
    private var strength: Float?
    var headerHeight: Int { header.height }

    init?(model: GLTFEntity, queue: MTLCommandQueue, library: MTLLibrary) throws {
        let size = 2048
        self.queue = queue
        let device = queue.device
        guard let done = device.makeEvent(), let kernel = library.makeFunction(name: "packRow") else { throw CocoaError(.featureUnsupported) }
        self.done = done
        pack = try device.makeComputePipelineState(function: kernel)
        let bounds = model.visualBounds(relativeTo: nil)
        center = bounds.center
        radius = max(length(bounds.extents) * 0.55, 0.01)
        var camera = OrthographicCameraComponent()
        camera.scale = radius
        camera.scaleDirection = .vertical
        camera.near = 0.001
        camera.far = radius * 4
        sun.components.set(camera)

        func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat, _ usage: MTLTextureUsage) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            desc.usage = usage
            guard let texture = device.makeTexture(descriptor: desc) else { throw CocoaError(.featureUnsupported) }
            return texture
        }
        var entries: [Binding] = []
        var others: [(Entity, Int)] = []
        func collect(_ entity: Entity) throws {
            if entity.components[GLTFMaterialPassComponent.self] != nil { return }
            for (i, material) in (entity.components[ModelComponent.self]?.materials ?? []).enumerated() {
                guard let stock = material as? CustomMaterial, let source = stock.custom.texture?.resource else {
                    others.append((entity, i))
                    continue
                }
                let name: String
                switch stock.program.surfaceShader.name {
                case "mtoonSurface": name = if case .transparent = stock.blending { "shadowBlendSurface" } else { "shadowSurface" }
                case "mtoonCutoutSurface": name = "shadowCutoutSurface"
                default: continue
                }
                let shadow = try GLTFCustomMaterials.material(copying: stock, surfaceShader: .init(named: name, in: library))
                entries.append(Binding(entity: entity, slot: i, stock: stock, shadow: shadow, source: source,
                    staging: try texture(source.width, 1, .rgba32Float, [.shaderRead, .shaderWrite, .renderTarget])))
            }
            for child in entity.children { try collect(child) }
        }
        try collect(model)
        guard !entries.isEmpty else { return nil }
        let columns = max(3, entries.map(\.source.width).max() ?? 0)
        guard columns <= size else { throw CocoaError(.featureUnsupported) }
        atlas = try LowLevelTexture(descriptor: .init(pixelFormat: .rgba16Float, width: size,
            height: size + entries.count + 1, textureUsage: [.shaderRead]))
        projection = try texture(3, 1, .rgba32Float, .shaderRead)
        header = try texture(columns, atlas.descriptor.height - size, .rgba16Float, [.shaderRead, .shaderWrite])
        depth = try texture(size, size, .rgba16Float, [.renderTarget, .shaderRead, .shaderWrite])
        let resource = try TextureResource(from: atlas)
        for i in entries.indices {
            entries[i].shadow.custom.texture = .init(resource)
            entries[i].shadow.custom.value.y = Float(i + 1)
            // Only the camera shader reads shadow strength; the sun material can keep this atlas row for its lifetime.
            if entries[i].shadow.faceCulling != .none {
                var caster = entries[i].shadow
                caster.faceCulling = Self.casterCulling(caster.faceCulling)
                entries[i].caster = caster
            }
        }
        standardSlots = others
        if others.isEmpty {
            standardCaster = nil
        } else {
            var caster = try GLTFCustomMaterials.material(surfaceShader: .init(named: "standardCaster", in: library), lightingModel: .unlit)
            caster.custom.texture = .init(resource)
            standardCaster = caster
        }
        bindings = entries
    }

    func restore() {
        for i in bindings.indices {
            // A late VRMKit flush can also land immediately before the slider is turned off.
            _ = try? bindings[i].captureDisplacement()
            let b = bindings[i]
            var stock = b.stock
            stock.custom.texture = .init(b.source)
            b.entity.components[ModelComponent.self]?.materials[b.slot] = stock
        }
    }

    private func packRows(into cmd: MTLCommandBuffer) throws {
        guard let encoder = cmd.makeComputeCommandEncoder() else { throw CocoaError(.featureUnsupported) }
        encoder.setComputePipelineState(pack)
        encoder.setTexture(header, index: 1)
        func encode(_ source: MTLTexture, at index: Int) {
            var row = UInt32(index)
            encoder.setTexture(source, index: 0)
            encoder.setBytes(&row, length: 4, index: 0)
            encoder.dispatchThreads(.init(width: source.width, height: 1, depth: 1),
                threadsPerThreadgroup: .init(width: min(pack.threadExecutionWidth, source.width), height: 1, depth: 1))
        }
        encode(projection, at: 0)
        for (i, b) in bindings.enumerated() { encode(b.staging, at: i + 1) }
        encoder.endEncoding()
    }

    private func publish(map: Bool) async throws {
        guard let cmd = queue.makeCommandBuffer() else { throw CocoaError(.featureUnsupported) }
        if map { cmd.encodeWaitForEvent(done, value: sequence) }
        else { try packRows(into: cmd) }
        let target = atlas.replace(using: cmd)
        guard let blit = cmd.makeBlitCommandEncoder() else { throw CocoaError(.featureUnsupported) }
        func copy(_ src: MTLTexture, y: Int) {
            blit.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                sourceSize: .init(width: src.width, height: src.height, depth: 1), to: target,
                destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init(x: 0, y: y, z: 0))
        }
        copy(header, y: 0)
        if map { copy(depth, y: header.height) }
        blit.endEncoding()
        try await cmd.complete()
    }

    func render(model: GLTFEntity, renderer: RealityRenderer, light: Light, validate: @MainActor () throws -> Void) async throws {
        for i in bindings.indices {
            let displaced = try bindings[i].captureDisplacement()
            guard displaced || strength != light.shadows else { continue }
            bindings[i].shadow.custom.value.z = light.shadows
            let b = bindings[i]
            b.entity.components[ModelComponent.self]?.materials[b.slot] = b.shadow
        }
        strength = light.shadows
        let direction = light.direction(front: model.frontDirection)
        sun.look(at: center, from: center + direction * radius * 2, relativeTo: nil)
        let axes = [sun.orientation.act([1, 0, 0]), sun.orientation.act([0, -1, 0]), -direction]
        let coeff = axes.map { axis in
            let a = axis / (2 * radius)
            return SIMD4(a, 0.5 - dot(a, center))
        }
        projection.replace(region: MTLRegionMake2D(0, 0, 3, 1), mipmapLevel: 0, withBytes: coeff, bytesPerRow: coeff.count * MemoryLayout<SIMD4<Float>>.stride)
        // VRMKit publishes its one-row textures on a private queue. An async copy started before that publish reads the old row.
        model.waitForMaterialStateWrites()
        for b in bindings { try await b.source.copy(to: b.staging) }
        try validate()
        try await publish(map: false)
        try validate()
        try drawSun(model: model, renderer: renderer)
        try await publish(map: true)
    }

    // Like three's PCF depth pass, use the far surface of a closed mesh so its lit side cannot shadow itself.
    fileprivate static func casterCulling(_ camera: MaterialParameterTypes.FaceCulling) -> MaterialParameterTypes.FaceCulling {
        switch camera {
        case .back: .front
        case .front: .back
        default: camera
        }
    }

    private func drawSun(model: GLTFEntity, renderer: RealityRenderer) throws {
        var originals: [(Entity, Int, any Material)] = []
        for b in bindings {
            guard let caster = b.caster else { continue }
            originals.append((b.entity, b.slot, b.shadow))
            b.entity.components[ModelComponent.self]?.materials[b.slot] = caster
        }
        if let standardCaster {
            for (entity, i) in standardSlots {
                guard let material = entity.components[ModelComponent.self]?.materials[i] else { continue }
                guard let caster = standardDepthMaterial(material, template: standardCaster, shadow: true) else { continue }
                originals.append((entity, i, material))
                entity.components[ModelComponent.self]?.materials[i] = caster
            }
        }
        let background = renderer.cameraSettings.colorBackground
        let camera = renderer.activeCamera
        renderer.entities.append(sun)
        renderer.activeCamera = sun
        renderer.cameraSettings.colorBackground = .color(CGColor(gray: 1, alpha: 1))
        model.setPassEnabled(false, named: MToonShader.outlinePassName)
        defer {
            for (entity, i, material) in originals { entity.components[ModelComponent.self]?.materials[i] = material }
            renderer.activeCamera = camera
            renderer.entities.remove(sun)
            renderer.cameraSettings.colorBackground = background
            model.resetPassEnabled(named: MToonShader.outlinePassName)
        }
        sequence += 1
        try renderer.updateAndRender(deltaTime: 0, cameraOutput: .init(.singleProjection(colorTexture: depth)),
            actionsAfterRender: [.signal(done, value: sequence)])
    }
}

@MainActor
func standardDepthMaterial(_ material: any Material, template: CustomMaterial, shadow: Bool) -> CustomMaterial? {
    let color: PhysicallyBasedMaterial.BaseColor
    let blending: PhysicallyBasedMaterial.Blending
    var caster = template
    if let m = material as? UnlitMaterial {
        color = m.color; blending = m.blending
        caster.opacityThreshold = m.opacityThreshold
        caster.faceCulling = m.faceCulling
        caster.textureCoordinateTransform = m.textureCoordinateTransform
    } else if let m = material as? PhysicallyBasedMaterial {
        color = m.baseColor; blending = m.blending
        caster.opacityThreshold = m.opacityThreshold
        caster.faceCulling = m.faceCulling
        caster.textureCoordinateTransform = m.textureCoordinateTransform
    } else { return nil }
    if shadow { caster.faceCulling = AvatarShadows.casterCulling(caster.faceCulling) }
    var threshold = caster.opacityThreshold ?? 0
    if shadow, case .transparent = blending, threshold == 0 { threshold = 0.5 }
    caster.custom.value = [threshold, Float(color.tint.alphaComponent), 0, 0]
    caster.baseColor = .init(color)
    return caster
}

extension MTLCommandBuffer {
    @MainActor func complete() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            addCompletedHandler { finished in
                if let error = finished.error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
            commit()
        }
    }
}
