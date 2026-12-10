// spektrafilm's per-pixel colour chain on the GPU (M4.2).
//
// Each stage mirrors one spektrafilm pipeline step, using tables exported by
// tools/spectral/export_stock.py. Stage functions take and return float3 so they can be
// chained in one kernel (the app) or run one at a time against fixtures (the checks).
// Spatial effects (grain, halation, coupler diffusion) and output gamut compression
// are not here yet.

#include <metal_stdlib>
using namespace metal;

// Must match the Swift structs in SpectralPipeline.swift.
struct FilmExposeParams {
    float3x3 rgbToXYZ;     // linear AP1 → XYZ, CAT16-adapted to the film's reference illuminant
    float exposureScale;   // 2^EV × black/white correction
    uint lutSize;          // tc LUT is lutSize × lutSize × 3
};

struct CurveAxis {
    float start;           // log10 exposure of the first sample
    float step;
    uint count;
};

struct FilmDevelopParams {
    CurveAxis axis;
    float3 gamma;
    float3x3 couplers;     // corr = couplers * silver   (column k = donor layer k's row)
    float3 densityMax;
    uint couplersActive;
    uint positive;
};

struct SpectralParams {
    uint wavelengths;      // Λ (81)
    float3 preflash;       // print exposure only
    float exposureScale;   // print exposure only
    float3x3 xyzToRGB;     // scan only
};

// MARK: helpers ------------------------------------------------------------------------

static float3 log10Safe(float3 x) { return log10(fmax(x, 0.0f) + 1e-10f); }

// Mitchell–Netravali, B = C = 1/3 (spektrafilm fast_interp_lut.mitchell_weight).
static float mitchell(float t) {
    const float B = 1.0f / 3.0f, C = 1.0f / 3.0f;
    float x = fabs(t);
    if (x < 1) { return ((12 - 9 * B - 6 * C) * x * x * x + (-18 + 12 * B + 6 * C) * x * x + (6 - 2 * B)) / 6; }
    if (x < 2) { return ((-B - 6 * C) * x * x * x + (6 * B + 30 * C) * x * x + (-12 * B - 48 * C) * x + (8 * B + 24 * C)) / 6; }
    return 0;
}

static int mirrorIndex(int i, int size) {
    return i < 0 ? -i : (i >= size ? 2 * (size - 1) - i : i);
}

// Port of _cubic_interp_lut_at_2d: 4×4 Mitchell, mirrored edges, normalised weights.
// lut[x][y][c] row-major; tc in [0, 1].
static float3 cubic2D(device const float *lut, uint size, float2 tc) {
    int n = int(size);
    float2 coord = clamp(tc * float(n - 1), 0.0f, float(n - 1));
    int2 base = int2(floor(coord));
    float2 frac = coord - float2(base);
    if (coord.x >= float(n - 1)) { base.x = n - 2; frac.x = 1; }
    if (coord.y >= float(n - 1)) { base.y = n - 2; frac.y = 1; }

    float3 sum = 0;
    float weightSum = 0;
    for (int i = 0; i < 4; i++) {
        float wx = mitchell(frac.x - float(i - 1));
        int xi = mirrorIndex(base.x - 1 + i, n);
        for (int j = 0; j < 4; j++) {
            float w = wx * mitchell(frac.y - float(j - 1));
            int yj = mirrorIndex(base.y - 1 + j, n);
            device const float *v = lut + (xi * n + yj) * 3;
            sum += w * float3(v[0], v[1], v[2]);
            weightSum += w;
        }
    }
    return weightSum != 0 ? sum / weightSum : sum;
}

// np.interp on a uniform axis (start + step·i) / gamma, clamped at both ends; one channel.
static float interpCurve(float x, CurveAxis axis, float gamma, device const float *curves, uint channel) {
    float t = clamp((x * gamma - axis.start) / axis.step, 0.0f, float(axis.count - 1));
    uint i = min(uint(t), axis.count - 2);
    float f = t - float(i);
    return mix(curves[i * 3 + channel], curves[(i + 1) * 3 + channel], f);
}

static float3 interpCurves(float3 x, CurveAxis axis, float3 gamma, device const float *curves) {
    return float3(interpCurve(x.r, axis, gamma.r, curves, 0),
                  interpCurve(x.g, axis, gamma.g, curves, 1),
                  interpCurve(x.b, axis, gamma.b, curves, 2));
}

// Σλ 10^(−D(λ)) · weights(λ), with D(λ) = cmy · channelDensity(λ) + base(λ).
static float3 integrateTransmittance(float3 cmy, uint wavelengths,
                                     device const float *channelDensity,
                                     device const float *baseDensity,
                                     device const float *weights) {
    float3 sum = 0;
    for (uint l = 0; l < wavelengths; l++) {
        device const float *cd = channelDensity + l * 3;
        float density = cmy.x * cd[0] + cmy.y * cd[1] + cmy.z * cd[2] + baseDensity[l];
        float transmittance = exp2(-density * 3.321928094887362f);   // 10^(−D) = 2^(−D·log2 10)
        device const float *w = weights + l * 3;
        sum += transmittance * float3(w[0], w[1], w[2]);
    }
    return sum;
}

// MARK: stages ---------------------------------------------------------------------------

// 1. Scene-linear AP1 → log10 film exposure (Hanatos 2025 spectral upsampling).
static float3 filmExpose(float3 rgb, constant FilmExposeParams &p, device const float *tcLut) {
    float3 xyz = p.rgbToXYZ * rgb;
    float b = xyz.x + xyz.y + xyz.z;
    float2 xy = xyz.xy / fmax(b, 1e-10f);
    float oneMinusX = 1 - xy.x;
    float2 tc = clamp(float2(oneMinusX * oneMinusX, xy.y / fmax(oneMinusX, 1e-10f)), 0.0f, 1.0f);
    float3 raw = cubic2D(tcLut, p.lutSize, tc) * (isfinite(b) ? b : 0.0f);
    return log10Safe(raw * p.exposureScale);
}

// 2. Film log exposure → CMY density, with DIR coupler inhibition (no spatial diffusion).
static float3 filmDevelop(float3 logE, constant FilmDevelopParams &p,
                          device const float *curves, device const float *curvesBeforeCouplers) {
    float3 density = interpCurves(logE, p.axis, p.gamma, curves);
    if (p.couplersActive == 0) { return density; }
    float3 silver = p.positive != 0 ? p.densityMax - density : density;
    float3 logE0 = logE - p.couplers * silver;
    return interpCurves(logE0, p.axis, p.gamma, curvesBeforeCouplers);
}

// 3. Film CMY → log10 exposure on the paper (enlarger light through the negative).
static float3 printExpose(float3 cmy, constant SpectralParams &p, device const float *channelDensity,
                          device const float *baseDensity, device const float *weights) {
    float3 raw = integrateTransmittance(cmy, p.wavelengths, channelDensity, baseDensity, weights) + p.preflash;
    raw = fmax(raw, 0.0f) + 1e-10f;          // 10^log10(·) round trip in spektrafilm
    return log10Safe(raw * p.exposureScale);
}

// 4. Paper log exposure → print CMY density.
static float3 printDevelop(float3 logE, CurveAxis axis, device const float *curves) {
    return interpCurves(logE, axis, float3(1), curves);
}

// sRGB / Display P3 transfer (colour-science eotf_inverse_sRGB; negatives stay linear).
static float3 encodeSRGB(float3 v) {
    return select(1.055f * pow(fmax(v, 0.0f), 1.0f / 2.4f) - 0.055f, v * 12.92f, v <= 0.0031308f);
}

// 5. Print CMY → output RGB (viewing light → CIE observer → XYZ → RGB), display-encoded.
static float3 scan(float3 cmy, constant SpectralParams &p, device const float *channelDensity,
                   device const float *baseDensity, device const float *weights) {
    float3 xyz = integrateTransmittance(cmy, p.wavelengths, channelDensity, baseDensity, weights);
    xyz = fmax(xyz, 0.0f) + 1e-10f;
    return encodeSRGB(p.xyzToRGB * xyz);
}

// MARK: kernels over float4 buffers (fixtures, and the app until it moves to textures) -----

struct StageParams {
    FilmExposeParams filmExpose;
    FilmDevelopParams filmDevelop;
    SpectralParams printExpose;
    CurveAxis printAxis;
    SpectralParams scan;
};

// first/last select which stages run: 0 film expose … 4 scan.
kernel void spectralStages(device const float4 *input  [[buffer(0)]],
                           device float4 *output       [[buffer(1)]],
                           constant StageParams &p     [[buffer(2)]],
                           device const float *tcLut              [[buffer(3)]],
                           device const float *filmCurves         [[buffer(4)]],
                           device const float *filmCurves0        [[buffer(5)]],
                           device const float *filmChannelDensity [[buffer(6)]],
                           device const float *filmBaseDensity    [[buffer(7)]],
                           device const float *printExposeWeights [[buffer(8)]],
                           device const float *printCurves        [[buffer(9)]],
                           device const float *printChannelDensity[[buffer(10)]],
                           device const float *printBaseDensity   [[buffer(11)]],
                           device const float *scanWeights        [[buffer(12)]],
                           constant uint2 &stageRange  [[buffer(13)]],
                           constant uint &count        [[buffer(14)]],
                           uint id [[thread_position_in_grid]]) {
    if (id >= count) { return; }
    float3 v = input[id].xyz;
    for (uint stage = stageRange.x; stage <= stageRange.y; stage++) {
        switch (stage) {
            case 0: v = filmExpose(v, p.filmExpose, tcLut); break;
            case 1: v = filmDevelop(v, p.filmDevelop, filmCurves, filmCurves0); break;
            case 2: v = printExpose(v, p.printExpose, filmChannelDensity, filmBaseDensity, printExposeWeights); break;
            case 3: v = printDevelop(v, p.printAxis, printCurves); break;
            case 4: v = scan(v, p.scan, printChannelDensity, printBaseDensity, scanWeights); break;
        }
    }
    output[id] = float4(v, 1);
}

// =========================================================================================
// Full render on textures (M4.2): the same stages split so spatial effects can run between
// them, as in spektrafilm's non-LUT pipeline:
//   AP1 ──filmRaw──▶ raw E ──(halation/scatter blurs)──▶ log ──develop + coupler blur──▶ density
//   ──grain──▶ density ──print──▶ print density ──scan table──▶ linear RGB ──unsharp, encode──▶ out
// =========================================================================================

// 1a. Film exposure, linear (halation and scatter act on linear light before the log).
kernel void sfFilmRaw(texture2d<float, access::read> scene [[texture(0)]],
                      texture2d<float, access::write> raw [[texture(1)]],
                      constant FilmExposeParams &p [[buffer(0)]],
                      constant float &gain [[buffer(1)]],
                      device const float *tcLut [[buffer(2)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= raw.get_width() || gid.y >= raw.get_height()) { return; }
    float3 rgb = scene.read(gid).rgb * gain;
    float3 xyz = p.rgbToXYZ * rgb;
    float b = xyz.x + xyz.y + xyz.z;
    float2 xy = xyz.xy / fmax(b, 1e-10f);
    float oneMinusX = 1 - xy.x;
    float2 tc = clamp(float2(oneMinusX * oneMinusX, xy.y / fmax(oneMinusX, 1e-10f)), 0.0f, 1.0f);
    float3 e = cubic2D(tcLut, p.lutSize, tc) * (isfinite(b) ? b : 0.0f) * p.exposureScale;
    raw.write(float4(e, 1), gid);
}

// Weighted sum: out = a·x + b·y, per channel (blur mixing for halation, scatter, couplers).
kernel void sfMix(texture2d<float, access::read> x [[texture(0)]],
                  texture2d<float, access::read> y [[texture(1)]],
                  texture2d<float, access::write> out [[texture(2)]],
                  constant float3 &a [[buffer(0)]],
                  constant float3 &b [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
    out.write(float4(a * x.read(gid).rgb + b * y.read(gid).rgb, 1), gid);
}

// log10 of linear exposure (end of filming.expose).
kernel void sfLog(texture2d<float, access::read> src [[texture(0)]],
                  texture2d<float, access::write> dst [[texture(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    dst.write(float4(log10Safe(src.read(gid).rgb), 1), gid);
}

// out = a + b + c − offset (summing the blurred grain sub-layers, removing density_min).
kernel void sfSum3(texture2d<float, access::read> a [[texture(0)]],
                   texture2d<float, access::read> b [[texture(1)]],
                   texture2d<float, access::read> c [[texture(2)]],
                   texture2d<float, access::write> out [[texture(3)]],
                   constant float3 &offset [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
    out.write(float4(a.read(gid).rgb + b.read(gid).rgb + c.read(gid).rgb - offset, 1), gid);
}

// 2a. Develop, first pass: coupler inhibitor amount per pixel (blurred before use).
kernel void sfCouplerAmount(texture2d<float, access::read> logE [[texture(0)]],
                            texture2d<float, access::write> amount [[texture(1)]],
                            constant FilmDevelopParams &p [[buffer(0)]],
                            device const float *curves [[buffer(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= amount.get_width() || gid.y >= amount.get_height()) { return; }
    float3 density = interpCurves(logE.read(gid).rgb, p.axis, p.gamma, curves);
    float3 silver = p.positive != 0 ? p.densityMax - density : density;
    amount.write(float4(p.couplers * silver, 1), gid);
}

// 2b. Develop, second pass: density from the pre-coupler curves at log E − (blurred) inhibition.
kernel void sfDevelop(texture2d<float, access::read> logE [[texture(0)]],
                      texture2d<float, access::read> inhibition [[texture(1)]],
                      texture2d<float, access::write> density [[texture(2)]],
                      constant FilmDevelopParams &p [[buffer(0)]],
                      device const float *curves [[buffer(1)]],
                      device const float *curvesBeforeCouplers [[buffer(2)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= density.get_width() || gid.y >= density.get_height()) { return; }
    float3 logEv = logE.read(gid).rgb;
    float3 d = p.couplersActive != 0
        ? interpCurves(logEv - inhibition.read(gid).rgb, p.axis, p.gamma, curvesBeforeCouplers)
        : interpCurves(logEv, p.axis, p.gamma, curves);
    density.write(float4(d, 1), gid);
}

// MARK: grain -------------------------------------------------------------------------------

// Must match GrainParamsGPU in SpectralRenderer.swift. Arrays are [layer] of per-channel float3.
struct GrainParams {
    float3 densityMaxLayer[3];     // incl. the layer's share of density_min
    float3 densityMinLayer[3];
    float3 particlesPerPixel[3];
    float3 uniformity;
    float3 tableDensityMax;        // total-density span of the layer table
    uint tableSize;
    uint seed;
    uint positive;
};

// PCG hash → uniform in (0, 1).
static uint pcg(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}
struct Rng {
    uint state;
    float next() { state = pcg(state); return (float(state >> 8) + 0.5f) * (1.0f / 16777216.0f); }
    float normal() {   // Box–Muller
        float u1 = next(), u2 = next();
        return sqrt(-2 * log(u1)) * cos(6.283185307f * u2);
    }
};

// Same regimes as spektrafilm fast_stats: Knuth below 30, normal approximation above.
static float poisson(thread Rng &rng, float lambda) {
    if (lambda <= 0) { return 0; }
    if (lambda >= 30) { return max(0.0f, round(lambda + sqrt(lambda) * rng.normal())); }
    float limit = exp(-lambda), product = 1, k = 0;
    while (true) {
        product *= rng.next();
        if (product <= limit) { return k; }
        k += 1;
    }
}

// Direct below 25 trials, normal approximation when n·p·(1−p) > 10, else inversion.
static float binomial(thread Rng &rng, float n, float p) {
    if (n <= 0) { return 0; }
    if (n < 25) {
        float k = 0;
        for (int i = 0; i < int(n); i++) { k += rng.next() < p ? 1 : 0; }
        return k;
    }
    float var = n * p * (1 - p);
    if (var > 10) { return clamp(round(n * p + sqrt(var) * rng.normal()), 0.0f, n); }
    // Inversion from the smaller tail: (1 − p)^n underflows float32 (GPUs flush denormals)
    // when p is large, e.g. 0.15^47 ≈ 2e-39, which would return n every time.
    bool flip = p > 0.5f;
    float ps = flip ? 1 - p : p;
    float q = 1 - ps, ratio = ps / q, prob = pow(q, n), cdf = prob, u = rng.next(), k = 0;
    while (u > cdf && k < n) { prob *= ratio * (n - k) / (k + 1); cdf += prob; k += 1; }
    return flip ? n - k : k;
}

// spektrafilm layer_particle_model, method poisson_binomial: developed silver per sub-layer.
static float particleGrain(thread Rng &rng, float density, float densityMax, float particles, float uniformity) {
    float p = clamp(density / densityMax, 1e-6f, 1 - 1e-6f);
    float odParticle = densityMax / particles;
    float saturation = 1 - p * uniformity * (1 - 1e-6f);
    float seeds = poisson(rng, particles / saturation);
    return binomial(rng, seeds, p) * odParticle * saturation;
}

// 3a. Grain: split each pixel's density into 3 sub-layers and draw developed grains for each.
// Writes one texture per sub-layer (channels = colour layers); they are blurred (dye clouds),
// summed and blurred again on the host side.
kernel void sfGrainLayers(texture2d<float, access::read> density [[texture(0)]],
                          texture2d<float, access::write> layer0 [[texture(1)]],
                          texture2d<float, access::write> layer1 [[texture(2)]],
                          texture2d<float, access::write> layer2 [[texture(3)]],
                          constant GrainParams &g [[buffer(0)]],
                          device const float *layerTable [[buffer(1)]],   // [i][layer][channel]
                          uint2 gid [[thread_position_in_grid]]) {
    uint w = density.get_width();
    if (gid.x >= w || gid.y >= density.get_height()) { return; }
    float3 d = density.read(gid).rgb;
    float3 out[3];
    for (int c = 0; c < 3; c++) {
        float t = clamp(d[c] / g.tableDensityMax[c], 0.0f, 1.0f) * float(g.tableSize - 1);
        uint i = min(uint(t), g.tableSize - 2);
        float f = t - float(i);
        for (int l = 0; l < 3; l++) {
            float layerDensity = mix(layerTable[(i * 3 + l) * 3 + c], layerTable[((i + 1) * 3 + l) * 3 + c], f);
            layerDensity += g.densityMinLayer[l][c];
            Rng rng { pcg(g.seed ^ pcg((gid.y * w + gid.x) * 9u + uint(l * 3 + c))) };
            out[l][c] = particleGrain(rng, layerDensity, g.densityMaxLayer[l][c],
                                      g.particlesPerPixel[l][c], g.uniformity[c]);
        }
    }
    layer0.write(float4(out[0], 1), gid);
    layer1.write(float4(out[1], 1), gid);
    layer2.write(float4(out[2], 1), gid);
}

// MARK: print and scan -----------------------------------------------------------------------

// 4. Print: film density → paper log E → print density (both per-pixel).
kernel void sfPrint(texture2d<float, access::read> film [[texture(0)]],
                    texture2d<float, access::write> print [[texture(1)]],
                    constant SpectralParams &p [[buffer(0)]],
                    constant CurveAxis &axis [[buffer(1)]],
                    device const float *filmChannelDensity [[buffer(2)]],
                    device const float *filmBaseDensity [[buffer(3)]],
                    device const float *weights [[buffer(4)]],
                    device const float *printCurves [[buffer(5)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= print.get_width() || gid.y >= print.get_height()) { return; }
    float3 logE = printExpose(film.read(gid).rgb, p, filmChannelDensity, filmBaseDensity, weights);
    print.write(float4(printDevelop(logE, axis, printCurves), 1), gid);
}

struct ScanTableParams {
    float3 densityMin;
    float3 densityMax;
    uint size;
};

// 5a. Scan: print density → linear output RGB (gamut-compressed) by trilinear lookup.
kernel void sfScanTable(texture2d<float, access::read> print [[texture(0)]],
                        texture2d<float, access::write> rgb [[texture(1)]],
                        constant ScanTableParams &p [[buffer(0)]],
                        device const float *table [[buffer(1)]],   // size³×3, red fastest
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= rgb.get_width() || gid.y >= rgb.get_height()) { return; }
    uint n = p.size;
    float3 t = clamp((print.read(gid).rgb - p.densityMin) / (p.densityMax - p.densityMin), 0.0f, 1.0f) * float(n - 1);
    uint3 i = min(uint3(t), uint3(n - 2));
    float3 f = t - float3(i);
    float3 acc = 0;
    for (uint k = 0; k < 8; k++) {
        uint3 o = uint3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
        uint3 j = i + o;
        float3 w3 = select(1 - f, f, bool3(o));
        device const float *v = table + ((j.z * n + j.y) * n + j.x) * 3;
        acc += w3.x * w3.y * w3.z * float3(v[0], v[1], v[2]);
    }
    rgb.write(float4(acc, 1), gid);
}

// 5b. Scanner unsharp mask and display encoding: out = encode(x + amount·(x − blur(x))).
kernel void sfUnsharpEncode(texture2d<float, access::read> x [[texture(0)]],
                            texture2d<float, access::read> blurred [[texture(1)]],
                            texture2d<float, access::write> out [[texture(2)]],
                            constant float &amount [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
    float3 v = x.read(gid).rgb;
    v += amount * (v - blurred.read(gid).rgb);
    out.write(float4(encodeSRGB(v), 1), gid);
}

// MARK: blur ---------------------------------------------------------------------------------

// Separable Gaussian, per-channel sigma, scipy 'reflect' edges, truncate 3σ (as fast_gaussian_filter).
static int reflectIndex(int i, int n) {
    if (i >= 0 && i < n) { return i; }
    int period = 2 * n;
    i = ((i % period) + period) % period;
    return i < n ? i : period - 1 - i;
}

kernel void sfBlurPass(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant float3 &sigma [[buffer(0)]],
                       constant uint &vertical [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = int(dst.get_width()), h = int(dst.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) { return; }
    int3 radius = int3(3 * sigma + 0.5f);
    int r = max(radius.x, max(radius.y, radius.z));
    float3 sum = 0, weight = 0;
    for (int k = -r; k <= r; k++) {
        float3 wk = select(exp(-0.5f * float(k * k) / fmax(sigma * sigma, 1e-12f)), float3(0), int3(abs(k)) > radius);
        int2 at = vertical != 0 ? int2(gid.x, reflectIndex(int(gid.y) + k, h))
                                : int2(reflectIndex(int(gid.x) + k, w), gid.y);
        sum += wk * src.read(uint2(at)).rgb;
        weight += wk;
    }
    dst.write(float4(sum / weight, 1), gid);
}

// 2× box downsample (odd edges replicate) and bilinear upsample, for the blur pyramid.
kernel void sfDownsample2(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    uint2 maxIdx = uint2(src.get_width() - 1, src.get_height() - 1);
    uint2 base = gid * 2;
    float3 s = src.read(min(base, maxIdx)).rgb + src.read(min(base + uint2(1, 0), maxIdx)).rgb
             + src.read(min(base + uint2(0, 1), maxIdx)).rgb + src.read(min(base + uint2(1, 1), maxIdx)).rgb;
    dst.write(float4(s * 0.25f, 1), gid);
}

kernel void sfUpsample(texture2d<float, access::sample> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    dst.write(float4(src.sample(s, uv).rgb, 1), gid);
}

// The developed negative itself, as seen on a light box under the viewing light (Develop's
// negative / print book on iPhone Duo): film density → transmittance → XYZ → Display P3.
kernel void sfNegative(texture2d<float, access::read> film [[texture(0)]],
                       texture2d<float, access::write> out [[texture(1)]],
                       constant SpectralParams &p [[buffer(0)]],
                       device const float *filmChannelDensity [[buffer(1)]],
                       device const float *filmBaseDensity [[buffer(2)]],
                       device const float *weights [[buffer(3)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) { return; }
    float3 xyz = integrateTransmittance(film.read(gid).rgb, p.wavelengths, filmChannelDensity, filmBaseDensity, weights);
    out.write(float4(encodeSRGB(p.xyzToRGB * (fmax(xyz, 0.0f) + 1e-10f)), 1), gid);
}
