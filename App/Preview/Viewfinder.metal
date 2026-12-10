#include <metal_stdlib>
using namespace metal;

// Must match ViewfinderUniforms in LivePreviewRenderer.swift.
struct ViewfinderUniforms {
    float2 scale;       // aspect-fit scale in normalized device coordinates
    int quarterTurns;   // clockwise rotation of the camera frame: 0–3 × 90°
    int mirror;         // bit 0: flip left–right on screen (rear camera facing the user, the subject's view)
                        // bit 1: flip the sensor frame before rotating (front cameras, as AVFoundation does)
};

// Must match FilmUniforms in LivePreviewRenderer.swift.
struct FilmUniforms {
    int lutSize;        // N of the N³ cube
    int lutInput;       // 0 = Display P3, 1 = sRGB (see LUTInput)
    int bypass;         // 1 = show the camera frame unchanged
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

// Four-vertex triangle strip covering the aspect-fit rectangle.
vertex VertexOut viewfinderVertex(uint vid [[vertex_id]],
                                  constant ViewfinderUniforms &u [[buffer(0)]]) {
    const float2 corners[4] = { {-1, -1}, {1, -1}, {-1, 1}, {1, 1} };
    float2 p = corners[vid];

    // Display uv: (0,0) top-left, v grows downward.
    float2 d = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
    if (u.mirror & 1) { d.x = 1 - d.x; }

    // Rotating the frame clockwise by 90° means display (u, v) reads frame (v, 1 - u).
    float2 uv;
    switch (u.quarterTurns) {
        case 1:  uv = float2(d.y, 1 - d.x); break;
        case 2:  uv = float2(1 - d.x, 1 - d.y); break;
        case 3:  uv = float2(1 - d.y, d.x); break;
        default: uv = d; break;
    }
    // AVFoundation mirrors front cameras in the sensor's own (landscape) frame, then rotates;
    // the rotation coordinator's angles assume that order. At 90°/270° mirroring on screen
    // instead turns the picture upside down (the inner display's front camera).
    if (u.mirror & 2) { uv.x = 1 - uv.x; }

    VertexOut out;
    out.position = float4(p * u.scale, 0, 1);
    out.uv = uv;
    return out;
}

// sRGB / Display P3 transfer function (both use the same curve).
static float3 decodeSRGB(float3 v) {
    return select(pow((v + 0.055) / 1.055, 2.4), v / 12.92, v <= 0.04045);
}
static float3 encodeSRGB(float3 v) {
    return select(1.055 * pow(v, 1.0 / 2.4) - 0.055, v * 12.92, v <= 0.0031308);
}

// Display P3 (encoded) → sRGB (encoded), clipped to the sRGB gamut.
static float3 displayP3ToSRGB(float3 p3) {
    const float3x3 p3ToSRGB = float3x3(   // columns
        float3( 1.2249, -0.0420, -0.0197),
        float3(-0.2247,  1.0419, -0.0786),
        float3( 0.0000,  0.0000,  1.0979));
    return encodeSRGB(saturate(p3ToSRGB * decodeSRGB(p3)));
}

// M3: camera frame (Display P3, display-encoded) → film LUT → display. Colour only.
fragment half4 viewfinderFilm(VertexOut in [[stage_in]],
                              texture2d<float> frame [[texture(0)]],
                              texture3d<float> lut [[texture(1)]],
                              constant FilmUniforms &f [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 rgb = saturate(frame.sample(s, in.uv).rgb);
    if (f.bypass != 0) { return half4(half3(rgb), 1); }

    if (f.lutInput == 1) { rgb = displayP3ToSRGB(rgb); }

    // Sample texel centres: 0 → 0.5/N, 1 → 1 - 0.5/N.
    float n = float(f.lutSize);
    float3 coord = rgb * ((n - 1) / n) + 0.5 / n;
    return half4(half3(lut.sample(s, coord).rgb), 1);
}
