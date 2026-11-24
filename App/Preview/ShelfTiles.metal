#include <metal_stdlib>
using namespace metal;

// Must match ShelfTileParams in ShelfPreviews.swift.
struct ShelfTileParams {
    float2 cropOrigin;   // square crop of the upright frame, in its 0–1 coordinates
    float2 cropSize;
    int quarterTurns;    // clockwise rotation of the camera frame (as in the viewfinder)
    int lutSize;
};

// Same mapping as viewfinderVertex: display uv (upright) → camera-frame uv.
static float2 frameUV(float2 d, int quarterTurns) {
    switch (quarterTurns) {
        case 1:  return float2(d.y, 1 - d.x);
        case 2:  return float2(1 - d.x, 1 - d.y);
        case 3:  return float2(1 - d.y, d.x);
        default: return d;
    }
}

// One shelf tile: a square crop of the current viewfinder frame, box-downsampled
// (4×4 taps), through one stock's viewfinder LUT. Output is Display P3, encoded.
kernel void shelfTile(texture2d<float> frame [[texture(0)]],
                      texture3d<float> lut [[texture(1)]],
                      texture2d<float, access::write> tile [[texture(2)]],
                      constant ShelfTileParams &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= tile.get_width() || gid.y >= tile.get_height()) { return; }
    constexpr sampler s(filter::linear, address::clamp_to_edge);

    float2 size = float2(tile.get_width(), tile.get_height());
    float3 sum = 0;
    for (int j = 0; j < 4; j++) {
        for (int i = 0; i < 4; i++) {
            float2 d = (float2(gid) + (float2(i, j) + 0.5) / 4) / size;
            sum += saturate(frame.sample(s, frameUV(p.cropOrigin + d * p.cropSize, p.quarterTurns)).rgb);
        }
    }
    float n = float(p.lutSize);
    float3 coord = (sum / 16) * ((n - 1) / n) + 0.5 / n;
    tile.write(float4(lut.sample(s, coord).rgb, 1), gid);
}
