#include <metal_stdlib>
using namespace metal;

// Linear AP1 → ACEScct (S-2016-001). Mid-grey 0.18 → 0.4136.
static float3 encodeACEScct(float3 lin) {
    float3 logPart = (log2(max(lin, 1e-10)) + 9.72) / 17.52;
    float3 toePart = 10.5402377416545 * lin + 0.0729055341958355;
    return select(logPart, toePart, lin <= 0.0078125);
}

// M4.1 capture render: scene-linear AP1 (from CIRAWFilter) × exposure → ACEScct → film LUT → Display P3.
// The LUT holds spektrafilm's per-pixel colour chain (film, print, scan); spatial effects
// (grain, halation, coupler diffusion) are not in it yet.
kernel void filmDevelop(texture2d<float, access::read> scene [[texture(0)]],
                        texture3d<float> lut [[texture(1)]],
                        texture2d<float, access::write> print [[texture(2)]],
                        constant int &lutSize [[buffer(0)]],
                        constant float &exposureGain [[buffer(1)]],
                        constant uint &rowOffset [[buffer(2)]],
                        uint2 tid [[thread_position_in_grid]]) {
    // Dispatched in bands of rows so the viewfinder can get GPU time in between.
    uint2 gid = uint2(tid.x, tid.y + rowOffset);
    if (gid.x >= print.get_width() || gid.y >= print.get_height()) { return; }
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float3 lin = max(scene.read(gid).rgb, 0.0) * exposureGain;
    float n = float(lutSize);
    float3 coord = saturate(encodeACEScct(lin)) * ((n - 1) / n) + 0.5 / n;
    print.write(float4(lut.sample(s, coord).rgb, 1), gid);
}
