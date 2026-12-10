#include <metal_stdlib>
using namespace metal;

// Adapted from three.js GTAOShader, PoissonDenoiseShader and SimplexNoise (Vendor/three/LICENSE).
using Depth = texture2d<float, access::read>;
inline int2 bounded(Depth t, int2 p) { return clamp(p, int2(0), int2(t.get_width(), t.get_height()) - 1); }
inline float zAt(Depth t, int2 p) {
    float3 rgb = t.read(uint2(bounded(t, p))).rgb;
    return dot(rgb, float3(128, 1, 1. / 256));
}
inline float3 viewPos(float2 xy, float z, float2 size, float focal) {
    return float3((xy - size * .5) * float2(1, -1) / focal, -1) * z;
}
inline float3 derivative(Depth t, int2 p, int2 d, float z, float2 size, float focal) {
    float l = zAt(t, p - d), r = zAt(t, p + d);
    bool left = abs(2 / l - 1 / zAt(t, p - 2 * d) - 1 / z) < abs(2 / r - 1 / zAt(t, p + 2 * d) - 1 / z);
    float sign = left ? -1 : 1;
    return sign * (viewPos(float2(p) + .5 + float2(d) * sign, left ? l : r, size, focal) -
                   viewPos(float2(p) + .5, z, size, focal));
}
constant int square[] = {9, 3, 22, 16, 15, 2, 21, 20, 14, 8, 25, 19, 13,
                         7, 1, 18, 12, 6,  5, 24, 11, 10, 4, 23, 17};
kernel void gtao(Depth depth [[texture(0)]], texture2d<half, access::write> ao [[texture(1)]],
                 constant float &focal [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    int2 p = int2(id);
    float2 size(depth.get_width(), depth.get_height()), xy = float2(id) + .5;
    float z = zAt(depth, p);
    if (z >= 100 || z <= 0) {
        ao.write(half4(0, 0, 0, 1), id);
        return;
    }
    float3 n = normalize(
        cross(derivative(depth, p, int2(0, 1), z, size, focal), derivative(depth, p, int2(1, 0), z, size, focal)));
    float3 pos = viewPos(xy, z, size, focal), view = normalize(-pos);
    float start = square[((depth.get_height() - 1 - id.y) % 5) * 5 + id.x % 5] * (2 * M_PI_F / 25), sum = 0;
    for (int i = 0; i < 3; i++) {
        float angle = start + i * M_PI_F / 3;
        float3 dir(cos(angle), sin(angle), 0), b = normalize(cross(dir, view)), t = cross(b, view);
        float3 ns = normalize(n - b * dot(n, b));
        float h = dot(view, cross(ns, b));
        float2 horizon(h, -h);
        for (int j = 1; j <= 6; j++)
            for (int k = 0; k < 2; k++) {
                float2 uv = xy + (k ? -1 : 1) * float2(dir.x, -dir.y) * (.025 * j / 6) * focal / z;
                float zs = zAt(depth, int2(uv));
                if (abs(zs - z) < .05)
                    horizon[k] +=
                        max(0.f,
                            (dot(view, normalize(viewPos(uv, zs, size, focal) - pos)) - horizon[k]) * 2 / (j + 1));
            }
        horizon = clamp(horizon, -1.f, 1.f);
        float2 sh = sqrt(1 - horizon * horizon) * horizon;
        sum += .5 * (dot(ns, t) * (acos(horizon.y) - acos(horizon.x) + sh.x - sh.y) +
                     dot(ns, view) * (2 - dot(horizon, horizon)));
    }
    ao.write(half4(float4(n, saturate(sum / 3))), id);
}

// three.js randomizes its simplex permutation at startup. A fixed hash keeps repeated frames stable.
inline uint permutation(uint i) {
    i = (i & 255u) * 747796405u + 2891336453u;
    return (((i >> ((i >> 28u) + 4u)) ^ i) * 277803737u) >> 24u;
}
inline float simplexCorner(int2 cell, float2 offset) {
    constexpr float2 grad[] = {{1, 1}, {-1, 1}, {1, -1}, {-1, -1}, {1, 0}, {-1, 0},
                               {1, 0}, {-1, 0}, {0, 1},  {0, -1},  {0, 1}, {0, -1}};
    uint index = permutation(cell.x + permutation(cell.y)) % 12;
    float w = max(0.f, .5 - dot(offset, offset));
    return w * w * w * w * dot(grad[index], offset);
}
inline float poissonRotation(uint2 p) {
    float2 xy = float2(p.yx % 64);
    float g = (3 - sqrt(3.f)) / 6;
    int2 cell = int2(floor(xy + (xy.x + xy.y) * (sqrt(3.f) - 1) / 2));
    float2 a = xy - float2(cell) + (cell.x + cell.y) * g;
    int2 step = a.x > a.y ? int2(1, 0) : int2(0, 1);
    float noise = 70 * (simplexCorner(cell, a) + simplexCorner(cell + step, a - float2(step) + g) +
                        simplexCorner(cell + 1, a - 1 + 2 * g));
    return floor((noise * .5 + .5) * 255) * (2 * M_PI_F / 255);
}
vertex float4 occlusionTriangle(uint vertexID [[vertex_id]]) {
    constexpr float2 corners[] = {{-1,-1}, {3,-1}, {-1,3}};
    return float4(corners[vertexID], 0, 1);
}
fragment float4 denoiseComposite(float4 location [[position]], Depth depth [[texture(0)]], texture2d<float> ao [[texture(1)]],
                                 constant float &focal [[buffer(0)]], constant float &strength [[buffer(1)]]) {
    uint2 id = uint2(location.xy);
    float4 c = ao.read(id);
    if (dot(c.xyz, c.xyz) == 0)
        discard_fragment();
    float2 xy = float2(id) + .5, size(depth.get_width(), depth.get_height());
    float3 pos = viewPos(xy, zAt(depth, int2(id)), size, focal);
    float sum = c.w, total = 1;
    float noise = poissonRotation(uint2(id.x, depth.get_height() - 1 - id.y));
    constexpr sampler linear(coord::pixel, filter::linear, address::clamp_to_edge);
    for (int i = 0; i < 16; i++) {
        float a = i * M_PI_F / 4, x = cos(a), y = sin(a);
        float2 uv = xy + float2(sin(noise) * (x + y), cos(noise) * (x - y)) * (1 + 7 * i / 15.f);
        int2 q = bounded(depth, int2(uv));
        float4 s = ao.read(uint2(q));
        s.w = ao.sample(linear, uv).w;
        float w = pow(saturate(dot(c.xyz, s.xyz)), 3.f) * (1 - abs(c.w - s.w) / 10) *
                  saturate(1 - abs(dot(pos - viewPos(uv, zAt(depth, q), size, focal), c.xyz)) / 2);
        sum += w * s.w;
        total += w;
    }
    return float4(mix(1.f, sum / total, strength));
}
