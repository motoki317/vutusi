import CoreGraphics
import Metal
import RealityKit
import VRMRealityKit

@MainActor
final class AvatarOcclusion {
    private let queue: MTLCommandQueue
    private let depth, horizons: MTLTexture
    private let gtao: MTLComputePipelineState
    private let composite: MTLRenderPipelineState
    private struct Slot {
        let entity: Entity, index: Int, caster: CustomMaterial
    }
    private var slots: [Slot] = []

    init(model: GLTFEntity, queue: MTLCommandQueue, library: MTLLibrary, width: Int, height: Int) throws {
        self.queue = queue
        func texture(_ usage: MTLTextureUsage) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            d.storageMode = .private
            d.usage = usage
            guard let t = queue.device.makeTexture(descriptor: d) else { throw CocoaError(.featureUnsupported) }
            return t
        }
        depth = try texture([.shaderRead, .shaderWrite, .renderTarget])
        horizons = try texture([.shaderRead, .shaderWrite])
        guard let kernel = library.makeFunction(name: "gtao") else { throw CocoaError(.featureUnsupported) }
        gtao = try queue.device.makeComputePipelineState(function: kernel)
        let blend = MTLRenderPipelineDescriptor()
        blend.vertexFunction = library.makeFunction(name: "occlusionTriangle")
        blend.fragmentFunction = library.makeFunction(name: "denoiseComposite")
        let attachment = blend.colorAttachments[0]!
        attachment.pixelFormat = CameraFrameFormat.descriptor(width: width, height: height).pixelFormat
        // Fixed-function blending multiplies linear RGB without shader read-write access to the sRGB target.
        attachment.isBlendingEnabled = true
        attachment.sourceRGBBlendFactor = .zero
        attachment.destinationRGBBlendFactor = .sourceColor
        attachment.writeMask = [.red, .green, .blue]
        composite = try queue.device.makeRenderPipelineState(descriptor: blend)
        func collect(_ entity: Entity) throws {
            for (index, material) in (entity.components[ModelComponent.self]?.materials ?? []).enumerated() {
                let caster: CustomMaterial
                if let source = material as? CustomMaterial {
                    let name: String
                    switch (source.writesDepth, source.program.surfaceShader.name) {
                    case (false, _): name = "omitDepth"
                    case (_, "mtoonCutoutSurface"), (_, "shadowCutoutSurface"), (_, "mtoonCutoutOutlineSurface"):
                        name = "cameraCutoutDepth"
                    default: name = "cameraDepth"
                    }
                    caster = try GLTFCustomMaterials.material(
                        copying: source, surfaceShader: .init(named: name, in: library),
                        geometryModifier: source.program.geometryModifier)
                } else {
                    let blending =
                        (material as? UnlitMaterial)?.blending ?? (material as? PhysicallyBasedMaterial)?.blending
                    let name = if case .transparent = blending { "omitDepth" } else { "cameraStandardDepth" }
                    let template = try GLTFCustomMaterials.material(
                        surfaceShader: .init(named: name, in: library), lightingModel: .unlit)
                    guard let m = standardDepthMaterial(material, template: template, shadow: false) else { continue }
                    caster = m
                }
                slots.append(Slot(entity: entity, index: index, caster: caster))
            }
            for child in entity.children { try collect(child) }
        }
        // The three-vrm outline is a back-face copy with the surface depth-write flag. Keep its extrusion.
        try collect(model)
    }

    func drawDepth(_ renderer: RealityRenderer) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var originals: [any Material] = []
            let bg = renderer.cameraSettings.colorBackground
            defer {
                renderer.cameraSettings.colorBackground = bg
                for (s, m) in zip(slots, originals) { s.entity.components[ModelComponent.self]?.materials[s.index] = m }
            }
            for s in slots {
                guard let m = s.entity.components[ModelComponent.self]?.materials[s.index] else {
                    c.resume(throwing: CocoaError(.fileReadCorruptFile))
                    return
                }
                originals.append(m)
                var caster = s.caster
                if let m = m as? CustomMaterial { caster.custom = m.custom }
                s.entity.components[ModelComponent.self]?.materials[s.index] = caster
            }
            renderer.cameraSettings.colorBackground = .color(CGColor(gray: 1, alpha: 1))
            do {
                try renderer.updateAndRender(
                    deltaTime: 0, cameraOutput: .init(.singleProjection(colorTexture: depth)),
                    onComplete: { _ in c.resume() })
            } catch { c.resume(throwing: error) }
        }
    }

    func commands(for color: MTLTexture, strength: Float) throws -> MTLCommandBuffer {
        guard let cmd = queue.makeCommandBuffer(), let compute = cmd.makeComputeCommandEncoder() else {
            throw CocoaError(.featureUnsupported)
        }
        var focal = Float(depth.height) / (2 * tan(CameraFraming.fieldOfViewDegrees * .pi / 360))
        var value = strength
        compute.setComputePipelineState(gtao)
        compute.setTexture(depth, index: 0)
        compute.setTexture(horizons, index: 1)
        compute.setBytes(&focal, length: 4, index: 0)
        compute.dispatchThreads(.init(width: depth.width, height: depth.height, depth: 1),
                                threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        compute.endEncoding()
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        guard let blend = cmd.makeRenderCommandEncoder(descriptor: pass) else { throw CocoaError(.featureUnsupported) }
        blend.setRenderPipelineState(composite)
        blend.setFragmentTexture(depth, index: 0)
        blend.setFragmentTexture(horizons, index: 1)
        blend.setFragmentBytes(&focal, length: 4, index: 0)
        blend.setFragmentBytes(&value, length: 4, index: 1)
        blend.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        blend.endEncoding()
        return cmd
    }
}
