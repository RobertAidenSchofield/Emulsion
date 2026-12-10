#include <metal_stdlib>
using namespace metal;

// Linear AP1 → ACEScct (S-2016-001). Mid-grey 0.18 → 0.4136.
static float3 encodeACEScct(float3 lin) {
    float3 logPart = (log2(max(lin, 1e-10)) + 9.72) / 17.52;
    float3 toePart = 10.5402377416545 * lin + 0.0729055341958355;
    return select(logPart, toePart, lin <= 0.0078125);
}

// Grain noise: a PCG hash per lattice point, roughly normal (sum of two uniforms), smoothly
// interpolated between points one grain clump apart. Deterministic per seed, so a re-render
// (or the next band of rows) gives the same grain.
static uint pcg(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

static float lattice(uint2 p, uint seed) {
    uint h = pcg(p.x ^ pcg(p.y ^ pcg(seed)));
    float u1 = float(h & 0xffffu) / 65535.0, u2 = float(h >> 16) / 65535.0;
    return (u1 + u2 - 1.0) * 2.449;     // triangular, unit variance
}

/// Unit-variance grain at `q` (in clumps); per pixel when clumps are smaller than a pixel.
static float grainNoise(float2 q, bool perPixel, uint seed) {
    if (perPixel) { return lattice(uint2(q), seed); }
    float2 i = floor(q), f = q - i;
    f = f * f * (3.0 - 2.0 * f);
    uint2 c = uint2(i);
    float a = lattice(c, seed), b = lattice(c + uint2(1, 0), seed);
    float d = lattice(c + uint2(0, 1), seed), e = lattice(c + uint2(1, 1), seed);
    return mix(mix(a, b, f.x), mix(d, e, f.x), f.y) * 1.5;   // interpolation loses ~1/3 of the spread
}

// Effects for LUT films (the spectral engine models its own): see FilmDeveloper.lutRender.
struct LUTFilmParams {
    float4 gain;          // per channel: exposure × print exposure × enlarger filtration
    float4 halation;      // per channel share of light scattered back from the film base
    float grainStops;     // grain spread in stops of exposure, per pixel (0 = none)
    float grainCell;      // grain clump size, in pixels
    float grainChroma;    // share of grain that differs between the colour layers (0 for B&W)
    uint seed;
};

// M4.1 capture render: scene-linear AP1 (from CIRAWFilter) × exposure → ACEScct → film LUT → Display P3.
// The LUT holds spektrafilm's per-pixel colour chain (film, print, scan). Halation (the scene
// mixed with its blurred scatter, from a small texture) and grain (noise in log exposure, so the
// film's own curve shapes it, strongest in the mid-tones) are added around it.
kernel void filmDevelop(texture2d<float, access::read> scene [[texture(0)]],
                        texture3d<float> lut [[texture(1)]],
                        texture2d<float, access::write> print [[texture(2)]],
                        texture2d<float> scatter [[texture(3)]],
                        constant int &lutSize [[buffer(0)]],
                        constant LUTFilmParams &p [[buffer(1)]],
                        constant uint &rowOffset [[buffer(2)]],
                        uint2 tid [[thread_position_in_grid]]) {
    // Dispatched in bands of rows so the viewfinder can get GPU time in between.
    uint2 gid = uint2(tid.x, tid.y + rowOffset);
    uint2 size = uint2(print.get_width(), print.get_height());
    if (gid.x >= size.x || gid.y >= size.y) { return; }
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float3 lin = max(scene.read(gid).rgb, 0.0);
    if (any(p.halation.rgb > 0.0)) {
        float3 scattered = max(scatter.sample(s, (float2(gid) + 0.5) / float2(size)).rgb, 0.0);
        lin = mix(lin, scattered, p.halation.rgb);
    }
    float3 cct = encodeACEScct(lin * p.gain.rgb);
    if (p.grainStops > 0.0) {
        bool perPixel = p.grainCell <= 1.0;
        float2 q = perPixel ? float2(gid) : float2(gid) / p.grainCell;
        float shared = grainNoise(q, perPixel, p.seed);
        float3 layers = float3(grainNoise(q, perPixel, p.seed + 1u),
                               grainNoise(q, perPixel, p.seed + 2u),
                               grainNoise(q, perPixel, p.seed + 3u));
        float3 noise = shared * sqrt(1.0 - p.grainChroma) + layers * sqrt(p.grainChroma);
        cct += noise * (p.grainStops / 17.52);   // ACEScct's log segment: one stop = 1/17.52
    }
    float n = float(lutSize);
    float3 coord = saturate(cct) * ((n - 1) / n) + 0.5 / n;
    print.write(float4(lut.sample(s, coord).rgb, 1), gid);
}
