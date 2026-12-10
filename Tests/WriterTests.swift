import Foundation
import Testing
import VRMRealityKit
import simd

func modelData(v1: Bool) throws -> Data {
    let names =
        ["hips", "spine", "head"]
        + ["left", "right"].flatMap { side in
            ["UpperArm", "LowerArm", "Hand", "UpperLeg", "LowerLeg", "Foot"].map { side + $0 }
        }
        + ["leftIndexIntermediate"]
    var nodes: [[String: Any]] = names.map { ["name": $0] }
    nodes[0]["translation"] = [0.3, 0, 0.2]
    nodes[0]["children"] = [1, 6, 12]
    nodes[1] = ["children": [2, 3, 9], "rotation": simd_quatf(angle: 0.4, axis: [0, 1, 0]).components]
    nodes[2] = ["translation": [0, 1, 0], "rotation": simd_quatf(angle: 0.3, axis: [1, 0, 0]).components, "mesh": 0]
    for start in [3, 6, 9, 12] {
        nodes[start]["children"] = [start + 1]
        nodes[start + 1]["children"] = [start + 2]
    }
    nodes[5]["children"] = [15]
    let positions: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
    let buffer = positions.withUnsafeBytes { Data($0).base64EncodedString() }
    var json: [String: Any] = [
        "asset": ["version": "2.0"], "scene": 0, "scenes": [["nodes": [0]]], "nodes": nodes,
        "buffers": [["byteLength": 36, "uri": "data:application/octet-stream;base64," + buffer] as [String: Any]],
        "bufferViews": [["buffer": 0, "byteLength": 36]],
        "accessors": [
            [
                "bufferView": 0, "componentType": 5126, "count": 3,
                "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0],
            ] as [String: Any]
        ],
        "meshes": [["primitives": [["attributes": ["POSITION": 0], "targets": [["POSITION": 0], ["POSITION": 0]]]]]],
    ]
    if v1 {
        let bones = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, ["node": $0]) })
        let expr = { (index: Int) in ["morphTargetBinds": [["node": 2, "index": index, "weight": 1]]] }
        json["extensions"] = [
            "VRMC_vrm": [
                "specVersion": "1.0",
                "meta": ["name": "Test", "authors": ["Test"], "licenseUrl": "https://vrm.dev/licenses/1.0/"],
                "humanoid": ["humanBones": bones], "lookAt": ["type": "expression"],
                "expressions": ["preset": ["aa": expr(0)], "custom": ["JawOpen": [:], "BrowInnerUp": expr(1)]],
            ] as [String: Any]
        ]
    } else {
        let bones = names.enumerated().map { ["node": $0, "bone": $1] as [String: Any] }
        func group(_ name: String, _ preset: String, _ i: Int?) -> [String: Any] {
            ["name": name, "presetName": preset, "binds": i.map { [["mesh": 0, "index": $0, "weight": 100]] } ?? []]
        }
        func materialBlink(_ preset: String) -> [String: Any] {
            var blink = group(preset, preset, nil)
            blink["materialValues"] = [["materialName": "eyes", "propertyName": "_MainTex_ST", "targetValue": [1,1,0,0]] as [String: Any]]
            return blink
        }
        json["extensions"] = [
            "VRM": [
                "humanoid": ["humanBones": bones], "firstPerson": ["lookAtTypeName": "Bone"],
                "blendShapeMaster": [
                    "blendShapeGroups": [
                        group("A", "a", 0), group("JawOpen", "unknown", nil), group("BrowInnerUp", "unknown", 1),
                        group("Blink", "blink", 0), materialBlink("blink_l"), materialBlink("blink_r"),
                    ]
                ],
            ] as [String: Any]
        ]
    }
    return try JSONSerialization.data(withJSONObject: json)
}

@MainActor @Test(arguments: [false, true]) func rawBonesAndExpressionsAfterUpdate(v1: Bool) async throws {
    let model = try await VRMEntityLoader(withData: modelData(v1: v1)).loadEntity()
    model.isAutomaticUpdateEnabled = false
    model.update(deltaTime: 0)
    let head = try #require(model.humanoid.node(for: .head))
    let knuckle = try #require(model.humanoid.node(for: .leftIndexIntermediate))
    let knuckleParentRest = try #require(knuckle.parent).orientation(relativeTo: nil)
    let rest = head.orientation(relativeTo: nil)
    let writer = try AvatarWriter(model: model, script: engineScript)
    let rotation = simd_quatf(angle: 0.6, axis: normalize(SIMD3<Float>(1, 2, -3)))
    let face: [String: Any] = [
        "rotation": rotation.components, "gaze": ["x": 0.5, "y": -0.25],
        "blendshapes": ["jawOpen": 0.8, "browInnerUp": 0.6],
    ]
    let engine = writer.engine
    #expect(engine.layout.offsets.bones["leftIndexProximal"] == nil)
    let hand = ["fingers": ["index": ["curl": 0.5, "spread": 0]]]
    try engine.observe(epoch: 0, seq: 1, frame: PackedEngine.json(["face": face, "leftHand": hand]), timestamp: 20)
    var settings = TrackingSettings()
    settings.smoothing = 0
    try engine.draw(now: 20, dt: 1 / 30, settings: settings.json())
    writer.apply()
    model.update(deltaTime: 1 / 30)
    let scores = engine.filteredBlendshapes
    #expect(Set(scores.keys) == ["jawOpen", "browInnerUp"])
    #expect(abs((scores["jawOpen"] ?? 0) - 0.72) < 1e-5)
    let basis = simd_quatf(angle: v1 ? .pi : 0, axis: [0, 1, 0])
    let curl = basis * simd_quatf(angle: .pi / 4, axis: [0, 0, 1]) * basis.inverse
    let knuckleLocal = knuckleParentRest.inverse * curl * knuckleParentRest
    #expect(abs(simd_dot(knuckle.orientation.vector, knuckleLocal.vector)) > 0.999999)
    let expected = basis * rotation * basis.inverse * rest
    #expect(abs(simd_dot(head.orientation(relativeTo: nil).vector, expected.vector)) > 0.999999)
    #expect(abs(model.expression(for: .preset(.aa)) - 0.72) < 1e-5)
    #expect(abs(model.expression(for: .custom("BrowInnerUp")) - 0.54) < 1e-5)
    guard case .angles(let yaw, let pitch) = model.lookAtTarget else { Issue.record("Missing gaze"); return }
    #expect(abs(yaw - 13.5) < 1e-4 && abs(pitch + 6.75) < 1e-4)
    try engine.draw(now: 1021, dt: 0.1)
    writer.apply()
    model.update(deltaTime: 0.1)
    #expect(abs(simd_dot(head.orientation(relativeTo: nil).vector, rest.vector)) > 0.999999)
    #expect(model.expression(for: .preset(.aa)) == 0)
    #expect(model.expression(for: .custom("BrowInnerUp")) == 0)
    #expect(model.lookAtTarget == .angles(yaw: 0, pitch: 0))
    model.setExpression(value: 0.4, for: .preset(.aa))
    try engine.draw(now: 1054, dt: 0.033)
    writer.apply()
    model.update(deltaTime: 0.033)
    #expect(engine.filteredBlendshapes.isEmpty)
    #expect(abs(model.expression(for: .preset(.aa)) - 0.4) < 1e-5)
}

@MainActor @Test(arguments: [false, true]) func modelCapabilitySummary(v1: Bool) async throws {
    let model = try await VRMEntityLoader(withData: modelData(v1: v1)).loadEntity()
    let writer = try AvatarWriter(model: model, script: engineScript)
    #expect(writer.capabilitySummary == (v1
        ? "Perfect Sync 1 · preset mouth · expression gaze"
        : "Perfect Sync 1 · preset blink · preset mouth · bone gaze"))
}

@Test func capabilitySummaryWithoutGaze() {
    let caps = PackedEngine.Layout.Capabilities(perfectSync: 26, presetBlink: false, presetMouth: false, smilingBlink: true)
    #expect(caps.summary(gaze: nil) == "Perfect Sync 26 · smiling blink · no gaze")
}

@MainActor @Test func materialOnlyBlinkFallsBackToMorphBlink() async throws {
    let model = try await VRMEntityLoader(withData: modelData(v1: false)).loadEntity()
    let writer = try AvatarWriter(model: model, script: engineScript)
    let presets = writer.engine.layout.targets.filter { $0.type == "preset" }.map(\.name)
    #expect(presets.contains("blink"))
    #expect(!presets.contains("blinkLeft") && !presets.contains("blinkRight"))
}

@MainActor @Test func engineFailureLeavesLastPoseAndClearsExpressions() async throws {
    let model = try await VRMEntityLoader(withData: modelData(v1: true)).loadEntity()
    model.isAutomaticUpdateEnabled = false
    let writer = try AvatarWriter(model: model, script: engineScript)
    let head = try #require(model.humanoid.node(for: .head))
    let rotation = simd_quatf(angle: 0.7, axis: [0, 1, 0])
    let face: [String: Any] = ["rotation": rotation.components, "gaze": ["x": 0, "y": 0], "blendshapes": ["jawOpen": 1]]
    try writer.engine.observe(epoch: 1, seq: 1, frame: PackedEngine.json(["face": face]), timestamp: 10)
    try writer.engine.draw(now: 10, dt: 1 / 30)
    writer.apply()
    model.update(deltaTime: 1 / 30)
    let last = head.orientation
    #expect(model.expression(for: .preset(.aa)) > 0)
    writer.clearExpressions()
    model.update(deltaTime: 1 / 30)
    #expect(abs(simd_dot(last.vector, head.orientation.vector)) > 0.999999)
    #expect(model.expression(for: .preset(.aa)) == 0)
}

@MainActor @Test(arguments: [false, true]) func cameraFacesModelAndPreservesLegacyFraming(v1: Bool) async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = try await VRMEntityLoader(withData: modelData(v1: v1)).loadEntity()
    model.isAutomaticUpdateEnabled = false
    model.update(deltaTime: 0)
    var metrics: AvatarCameraSpace?
    let writer = try AvatarWriter(model: model, script: engineScript) { metrics = $0 }
    let space = try #require(metrics)
    let head = try #require(model.humanoid.node(for: .head)).position(relativeTo: nil)
    let hips = try #require(model.humanoid.node(for: .hips)).position(relativeTo: nil)
    let top = max(model.visualBounds(relativeTo: nil).max.y, head.y)

    var oblique = CameraFraming(azimuth: 0.7, polar: 1.2)
    oblique.offset.y = -0.2
    try writer.engine.draw(now: 0, dt: 1 / 30, settings: TrackingSettings(framing: oblique).json())
    let obliquePose = writer.cameraTransform
    let target = head + SIMD3<Float>(0, Float(oblique.offset.y) * simd_distance(head, hips), 0)
    #expect(simd_distance(obliquePose.rotation.act([0, 0, -1]), normalize(target - obliquePose.translation)) < 1e-5)

    for (zoom, offset): (Float, Float) in [(1, 0), (2, 0.25)] {
        defaults.removePersistentDomain(forName: suite)
        #expect(CameraFraming.load(defaults) == CameraFraming())
        #expect(CameraFraming.migrate(defaults, convert: space.legacyFraming) == nil)
        defaults.set(zoom, forKey: "framingZoom")
        defaults.set(offset, forKey: "framingOffset")
        let framing = try #require(CameraFraming.migrate(defaults, convert: space.legacyFraming))
        #expect(defaults.object(forKey: "framingZoom") == nil && defaults.object(forKey: "framingOffset") == nil)
        #expect(CameraFraming.load(defaults) == framing)
        #expect(CameraFraming.migrate(defaults, convert: space.legacyFraming) == nil)
        try writer.engine.draw(now: 0, dt: 1 / 30, settings: TrackingSettings(framing: framing).json())
        let pose = writer.cameraTransform
        #expect(dot(pose.translation - head, model.frontDirection) > 0)
        #expect(simd_distance(pose.rotation.act([0, 0, -1]), -model.frontDirection) < 1e-5)
        if zoom == 1 {
            #expect(framing == CameraFraming())
            #expect(abs(pose.translation.x - head.x) < 1e-5)
        } else {
            let visible = max(top - hips.y, 0.1) * 1.2 / zoom
            let target = SIMD3<Float>(head.x, top - visible * (0.45 + offset), head.z)
            let expected = target + model.frontDirection * (visible / (2 * tan(Float.pi / 12)))
            #expect(simd_distance(pose.translation, expected) < 1e-5)
        }
    }
}

@MainActor @Test(arguments: [false, true]) func sunInDefaultCameraSpace(v1: Bool) async throws {
    let model = try await VRMEntityLoader(withData: modelData(v1: v1)).loadEntity()
    let front = model.frontDirection
    let z: Float = v1 ? 1 : -1
    var light = Light(azimuth: 0, elevation: 0)
    #expect(simd_distance(light.direction(front: front), [0, 0, z]) < 1e-5)
    light.azimuth = 90
    #expect(simd_distance(light.direction(front: front), [z, 0, 0]) < 1e-5)
    light.elevation = 90
    #expect(simd_distance(light.direction(front: front), [0, 1, 0]) < 1e-5)
}
