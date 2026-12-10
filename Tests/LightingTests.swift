import Foundation
import Metal
import Testing

@Test func frameEncodesLinearLightAsSRGB() {
    let texture = CameraFrameFormat.descriptor(width: 1280, height: 720)
    #expect(texture.pixelFormat == .bgra8Unorm_srgb)
    let background = CameraFrameFormat.background(red: 0.25, green: 0.5, blue: 0.75)
    #expect(background.components == [0.25, 0.5, 0.75, 1])
}

@Test func lightingPreservesExistingPreferences() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(Light.load(defaults) == Light(azimuth: -55, elevation: 40, color: [1, 1, 1], intensity: 1, ambient: 0))
    defaults.set(15, forKey: "lightAzimuth")
    defaults.set(25, forKey: "lightElevation")
    defaults.set([0.5, 1, 0.25], forKey: "lightColor")
    defaults.set(0.75, forKey: "lightIntensity")
    var stored = Light(azimuth: 15, elevation: 25, color: [0.5, 1, 0.25], intensity: 0.75)
    #expect(Light.load(defaults) == stored)
    #expect(stored.shadows == 0.5)
    defaults.set(10, forKey: "lightShadows")
    #expect(Light.load(defaults).shadows == 0.5)
    #expect(stored.occlusion == 0)
    defaults.set(-1, forKey: "ambientOcclusion")
    #expect(Light.load(defaults).occlusion == 0)
    stored.occlusion = 0.65
    stored.shadows = 0
    stored.ambient = 0.5
    stored.save(defaults)
    #expect(Light.load(defaults) == stored)
    Light().save(defaults)
    #expect(Light.load(defaults).occlusion == 0)
}

@Test func sunTintDoesNotTintAmbient() {
    var light = Light(color: [1, 0.5, 0.25], intensity: 2, ambient: 0.5)
    #expect(light.directColor == [2, 1, 0.5])
    #expect(light.ambientColor == [0.5, 0.5, 0.5])
    light.intensity = 0
    #expect(light.directColor == .zero)
    #expect(light.ambientColor == [0.5, 0.5, 0.5])
}
