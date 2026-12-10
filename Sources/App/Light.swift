import Foundation
import simd

// animovi's settings-store.ts uses the controls in src/lib/lighting.ts, outside the synced engine.
struct Light: Equatable {
    static let yawRange: ClosedRange<Float> = -180...180
    static let pitchRange: ClosedRange<Float> = -30...90
    static let intensityRange: ClosedRange<Float> = 0...2
    static let ambientRange: ClosedRange<Float> = 0...1
    static let occlusionRange: ClosedRange<Float> = 0...1
    static let shadowRange: ClosedRange<Float> = 0...1

    var azimuth: Float = -55
    var elevation: Float = 40
    var color: [Float] = [1, 1, 1]
    var intensity: Float = 1
    var ambient: Float = 0
    var shadows: Float = 0.5

    var occlusion: Float = 0

    var castsShadows: Bool { shadows > 0 && intensity > 0 }

    func direction(front: SIMD3<Float>) -> SIMD3<Float> {
        let up = SIMD3<Float>(0, 1, 0)
        let right = cross(up, front)
        let yaw = azimuth * .pi / 180, pitch = elevation * .pi / 180
        return normalize((front * cos(yaw) + right * sin(yaw)) * cos(pitch) + up * sin(pitch))
    }

    var directColor: SIMD3<Float> { SIMD3(color[0], color[1], color[2]) * intensity }
    var ambientColor: SIMD3<Float> { SIMD3(repeating: ambient) }

    static func load(_ defaults: UserDefaults) -> Self {
        var light = Light()
        if let v = defaults.object(forKey: "lightAzimuth") as? Float { light.azimuth = v }
        if let v = defaults.object(forKey: "lightElevation") as? Float { light.elevation = v }
        if let v = defaults.array(forKey: "lightColor") as? [Float], v.count == 3 { light.color = v }
        if let v = defaults.object(forKey: "lightIntensity") as? Float { light.intensity = v }
        if let v = defaults.object(forKey: "lightAmbient") as? Float { light.ambient = v }
        if let v = defaults.object(forKey: "lightShadows") as? Float, shadowRange.contains(v) { light.shadows = v }
        if let v = defaults.object(forKey: "ambientOcclusion") as? Float, occlusionRange.contains(v) { light.occlusion = v }
        return light
    }

    func save(_ defaults: UserDefaults) {
        defaults.set(azimuth, forKey: "lightAzimuth")
        defaults.set(elevation, forKey: "lightElevation")
        defaults.set(color, forKey: "lightColor")
        defaults.set(intensity, forKey: "lightIntensity")
        defaults.set(occlusion, forKey: "ambientOcclusion")
        defaults.set(shadows, forKey: "lightShadows")
        defaults.set(ambient, forKey: "lightAmbient")
    }
}
