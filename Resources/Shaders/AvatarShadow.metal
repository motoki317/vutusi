#include "MToonRealityKit.h"

template <typename Parameters>
inline half4 atlasParameter(Parameters params, float column) {
    uint row = uint(params.uniforms().custom_parameter().y);
    return params.textures().custom().read(uint2(uint(column), row));
}

inline float shadowVisibility(realitykit::surface_parameters params) {
    auto atlas = params.textures().custom();
    float4 u = float4(atlas.read(uint2(0, 0)));
    float4 v = float4(atlas.read(uint2(1, 0)));
    float4 d = float4(atlas.read(uint2(2, 0)));
    float3 n = normalize(params.geometry().normal());
    float4 receiver(params.geometry().world_position() + 0.002 * n, 1);
    float2 uv(dot(u, receiver), dot(v, receiver));
    float depth = dot(d, receiver) - 0.0001;
    if (any(uv < 0) || any(uv > 1) || depth > 1) return 1;
    int size = atlas.get_width();
    int header = int(atlas.get_height()) - size;
    // Shading normals need not follow the caster plane; extrapolating depth from them diverges at grazing angles.
    float2 pixel = uv * size - 0.5;
    int2 base = int2(floor(pixel));
    float2 f = fract(pixel);
    float covered = 0;
    for (int y = -1; y <= 2; ++y) for (int x = -1; x <= 2; ++x) {
        int2 tap = clamp(base + int2(x, y), int2(0), int2(size - 1));
        half2 packed = atlas.read(uint2(tap + int2(0, header))).rg;
        float blocker = (round(float(packed.r) * 255) + float(packed.g)) / 255;
        float2 weight = max(0.0, 2.0 - abs(float2(x, y) - f));
        covered += weight.x * weight.y * (depth > blocker);
    }
    return 1 - params.uniforms().custom_parameter().z * covered / 16;
}

// Specialize the pinned surface rather than maintaining a copy of VRMKit's lighting and UV math.
#define mtoonParameter(textures, column) atlasParameter(params, column)
#define mtoonSamplerParameter(textures, slot) atlasParameter(params, mtoonSamplerParameterStart + slot)
#define mtoonLightDirection(textures) float3(atlasParameter(params, mtoonRowLightDirection).xyz)
#define mtoonDirectLighting(lit, shade, shading, light) mtoonDirectLighting(lit, shade, shading * shadowVisibility(params), light)
#include "MToon.metal"

inline void writeLightDepth(realitykit::surface_parameters params) {
    float4 d = float4(params.textures().custom().read(uint2(2, 0)));
    float z = 255 * saturate(dot(d, float4(params.geometry().world_position(), 1)));
    params.surface().set_base_color(half3(0));
    params.surface().set_emissive_color(half3(floor(z) / 255, fract(z), 0));
    params.surface().set_opacity(1);
}

inline void standardAlpha(realitykit::surface_parameters params) {
    float4 alpha = params.uniforms().custom_parameter();
    if (alpha.x > 0) {
        constexpr sampler linear(filter::linear, address::repeat);
        half opacity = params.textures().base_color().sample(linear, mtoonTextureUV(params.geometry().uv0())).a;
        if (opacity * alpha.y < alpha.x) discard_fragment();
    }
}

[[visible]] void standardCaster(realitykit::surface_parameters params) {
    standardAlpha(params);
    writeLightDepth(params);
}

template <bool Cutout, bool Blend = false>
inline void depthAlpha(realitykit::surface_parameters params) {
    half4 flags = atlasParameter(params, mtoonRowExtraFlags);
    if (Cutout || Blend) {
        half4 transform = atlasParameter(params, mtoonRowUvTransform);
        half4 rotation = atlasParameter(params, mtoonRowUvTransformRotation);
        float2 uv = mtoonAnimatedUV(params.textures(), params.uniforms().time(), mtoonTextureUV(params.geometry().uv0()),
            atlasParameter(params, mtoonRowUvAnimation), atlasParameter(params, mtoonRowFeatureFlags),
            mtoonSamplerParameter(params.textures(), mtoonSamplerSlotUvAnimationMask), transform, rotation);
        half4 base = mtoonSample(params.textures().base_color(), mtoonTransformedUV(uv, transform, rotation),
            mtoonSamplerParameter(params.textures(), mtoonSamplerSlotBase));
        float opacity = mtoonOpacity<Cutout>(params.material_constants().opacity_threshold(), base,
            atlasParameter(params, mtoonRowBaseColor), flags, atlasParameter(params, mtoonRowShadeParams));
        if (Blend && opacity < 0.5) discard_fragment();
    }
}

template <bool Cutout, bool Blend = false>
inline void shadowSurfaceImpl(realitykit::surface_parameters params) {
    if (params.uniforms().view_to_projection()[3][3] < 0.5) {
        mtoonSurfaceImpl<Cutout>(params);
        return;
    }
    depthAlpha<Cutout, Blend>(params);
    writeLightDepth(params);
}

[[visible]] void shadowSurface(realitykit::surface_parameters params) { shadowSurfaceImpl<false>(params); }
[[visible]] void shadowBlendSurface(realitykit::surface_parameters params) { shadowSurfaceImpl<false, true>(params); }
[[visible]] void shadowCutoutSurface(realitykit::surface_parameters params) { shadowSurfaceImpl<true>(params); }

kernel void packRow(texture2d<float, access::read> source [[texture(0)]], texture2d<half, access::write> header [[texture(1)]],
                    constant uint &row [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    header.write(half4(source.read(uint2(i, 0))), uint2(i, row));
}

inline void cameraZ(realitykit::surface_parameters p) {
    float z = abs((p.uniforms().world_to_view() * float4(p.geometry().world_position(), 1)).z);
    float f = fract(z) * 256;
    p.surface().set_base_color(half3(0));
    p.surface().set_emissive_color(half3(floor(z) / 128, floor(f) / 256, fract(f)));
    p.surface().set_opacity(1);
}
[[visible]] void cameraDepth(realitykit::surface_parameters p) { cameraZ(p); }
[[visible]] void cameraCutoutDepth(realitykit::surface_parameters p) { depthAlpha<true>(p); cameraZ(p); }
[[visible]] void cameraStandardDepth(realitykit::surface_parameters p) { standardAlpha(p); cameraZ(p); }
[[visible]] void omitDepth(realitykit::surface_parameters p) { discard_fragment(); }
