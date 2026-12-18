#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

/// Draws a full-screen triangle (no vertex buffer needed) and derives UVs
/// from the clip-space position. Cheaper than a quad + index buffer for a
/// single textured blit.
vertex VertexOut videoVertexShader(uint vertexID [[vertex_id]]) {
    // Clip-space positions for a triangle that fully covers the viewport.
    const float2 positions[3] = {
        float2(-1.0, -1.0),
        float2(-1.0,  3.0),
        float2( 3.0, -1.0)
    };

    VertexOut out;
    float2 p = positions[vertexID];
    out.position = float4(p, 0.0, 1.0);

    // Map clip space [-1,1] to UV space [0,1], flipping V because
    // CVPixelBuffer-backed textures are top-left origin while Metal's
    // texture sampling expects bottom-left origin for this mapping.
    out.uv = float2((p.x + 1.0) * 0.5, 1.0 - (p.y + 1.0) * 0.5);
    return out;
}

fragment float4 videoFragmentShader(VertexOut in [[stage_in]],
                                     texture2d<float> enhanced [[texture(0)]],
                                     texture2d<float> original [[texture(1)]],
                                     constant float2 &comparison [[buffer(0)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    // ComparisonMode in VideoPresentation.swift. Use video UVs so that black
    // bars and window resizing never change the reveal fraction.
    bool showSource = comparison.x == 1.0
        || (comparison.x == 2.0 && in.uv.x < comparison.y)
        || (comparison.x == 3.0 && in.uv.y < comparison.y);
    if (showSource) return original.sample(s, in.uv, level(0));
    return enhanced.sample(s, in.uv, level(0));
}

// MARK: - AI Image Enhancer

/// Copies a source window into the fixed-size Core ML tile. Coordinates
/// outside a small source frame clamp to its final row/column, preventing
/// uninitialised pixels from a previous tile from reaching the model.
kernel void stageTileKernel(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant uint2 &sourceOrigin [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) {
        return;
    }
    uint2 sourceMax = uint2(src.get_width() - 1, src.get_height() - 1);
    uint2 sourcePosition = min(sourceOrigin + gid, sourceMax);
    dst.write(src.read(sourcePosition), gid);
}

struct EnhanceParams {
    float sharpness;   // 0..1
    float denoise;     // 0..1
    float amount;      // blend of the whole enhancement, including reconstruction
};

/// Same-resolution image enhancement: a light edge-aware denoise followed by
/// contrast-adaptive sharpening (CAS-style, after AMD FidelityFX). The
/// sharpening strength adapts per pixel to local contrast, so already-crisp
/// edges aren't over-driven into halos while soft detail gets lifted —
/// "cleaner and more detailed without changing the resolution". Runs before
/// Super Resolution so the upscaler receives the improved image.
kernel void enhanceKernel(texture2d<float, access::sample> inputTexture [[texture(0)]],
                           texture2d<float, access::write> outputTexture [[texture(1)]],
                           texture2d<float, access::read> original [[texture(2)]],
                           constant EnhanceParams &params [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint width = outputTexture.get_width();
    uint height = outputTexture.get_height();
    if (gid.x >= width || gid.y >= height) {
        return;
    }

    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 texSize = float2(width, height);
    float2 uv = (float2(gid) + 0.5) / texSize;
    float2 px = 1.0 / texSize;

    // 3x3 neighborhood.
    float3 a = inputTexture.sample(s, uv + float2(-px.x, -px.y)).rgb;
    float3 b = inputTexture.sample(s, uv + float2( 0.0,  -px.y)).rgb;
    float3 c = inputTexture.sample(s, uv + float2( px.x, -px.y)).rgb;
    float3 d = inputTexture.sample(s, uv + float2(-px.x,  0.0)).rgb;
    float3 e = inputTexture.sample(s, uv).rgb;
    float3 f = inputTexture.sample(s, uv + float2( px.x,  0.0)).rgb;
    float3 g = inputTexture.sample(s, uv + float2(-px.x,  px.y)).rgb;
    float3 h = inputTexture.sample(s, uv + float2( 0.0,   px.y)).rgb;
    float3 i = inputTexture.sample(s, uv + float2( px.x,  px.y)).rgb;

    // Light edge-aware denoise: blend toward the cross average only in
    // flat regions (high local range = edge = leave untouched). Cleans up
    // compression noise/mosquito artifacts without smearing detail.
    float3 crossAvg = (b + d + f + h) * 0.25;
    float3 range = max(max(max(b, d), max(f, h)), e) - min(min(min(b, d), min(f, h)), e);
    float contrast = max(max(range.r, range.g), range.b);
    float flatness = 1.0 - smoothstep(0.025, 0.12, contrast);
    float3 base = mix(e, crossAvg, params.denoise * flatness * 0.55);

    // Restrict the negative lobe to mid-contrast detail. Low-contrast
    // quantisation noise and strong ink edges should not be sharpened.
    float3 lo = min(min(min(d, e), min(f, b)), h);
    float3 hi = max(max(max(d, e), max(f, b)), h);
    float3 localMin = min(lo, min(min(a, c), min(g, i)));
    float3 localMax = max(hi, max(max(a, c), max(g, i)));
    float3 dark = lo + localMin;
    float3 bright = hi + localMax;
    float3 amp = sqrt(saturate(min(dark, 2.0 - bright) / (bright + 1e-4)));
    float edge = smoothstep(0.04, 0.16, contrast) * (1.0 - smoothstep(0.32, 0.68, contrast));
    float3 weight = amp * (0.45 * params.sharpness * edge);
    float3 sharpened = base + (base - crossAvg) * weight / (1.0 - weight);
    float3 bounded = clamp(sharpened, localMin, localMax);
    float3 source = original.read(gid).rgb;
    outputTexture.write(float4(mix(source, bounded, params.amount), 1.0), gid);
}

/// Area-averaging downsample from a larger source to a smaller destination.
/// Used by the Neural/Max image enhancers to bring a 2x/4x reconstructed
/// image back to the frame's native size. Replaces MPSImageLanczosScale
/// (whose internal temp-texture allocation could abort). Averages an NxN
/// grid across each destination pixel's source footprint (N clamped to 4).
kernel void downsampleKernel(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width();
    uint h = dst.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 dstSize = float2(w, h);
    float2 srcSize = float2(src.get_width(), src.get_height());
    float2 ratio = srcSize / dstSize;                    // e.g. 2.0 or 4.0
    float2 texel = 1.0 / srcSize;
    int n = clamp(int(ceil(max(ratio.x, ratio.y))), 1, 4);
    float2 baseUV = (float2(gid) + 0.5) / dstSize;

    float4 acc = float4(0.0);
    for (int j = 0; j < n; ++j) {
        for (int i = 0; i < n; ++i) {
            float2 frac = (float2(i, j) + 0.5) / float(n) - 0.5;  // -0.5..0.5
            acc += src.sample(s, baseUV + frac * ratio * texel);
        }
    }
    dst.write(acc / float(n * n), gid);
}

// MARK: - Frame interpolation support kernels

/// Fills a texture with a flat/constant depth value. Video frames have no
/// real scene depth (there's no 3D geometry, just decoded 2D color), so this
/// stands in for the depth buffer MTLFXFrameInterpolator expects from game
/// engines. Dispatched once whenever the depth texture is (re)created, not
/// per-frame.
kernel void clearDepthKernel(texture2d<float, access::write> depthTexture [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= depthTexture.get_width() || gid.y >= depthTexture.get_height()) {
        return;
    }
    // 1.0 = "far plane" in a normalized [0,1] depth convention; since every
    // pixel is equally flat there's no disocclusion depth cue at all, which
    // is the fundamental trade-off of applying a game-oriented API to video.
    depthTexture.write(float4(1.0, 0.0, 0.0, 0.0), gid);
}

/// Custom motion-compensated blend used for the 3x interpolation mode (and
/// as a soft fallback if the native MetalFX interpolator is unsupported).
/// MTLFXFrameInterpolator only produces one fixed intermediate frame per
/// pair, so to get an arbitrary temporal phase `t` between `previousTexture`
/// and `currentTexture` we do a simple bidirectional backward-warp + linear
/// blend using the same optical-flow motion field, instead of Apple's ML
/// interpolator. This is a much cruder technique than MetalFX's (no
/// disocclusion/hole-filling), but it's straightforward, well-understood
/// math, and doesn't depend on an undocumented API capability.
///
/// Motion vector convention: `motionTexture` holds Vision's raw *forward*
/// flow — at a pixel of the previous frame, the (dx, dy) pixel-space
/// displacement to that content's location in the current frame (see
/// OpticalFlowEstimator's doc comment). The warp below wants the backward
/// convention, so the sampled vector is negated here.
kernel void warpBlendKernel(texture2d<float, access::sample> previousTexture [[texture(0)]],
                             texture2d<float, access::sample> currentTexture [[texture(1)]],
                             texture2d<float, access::sample> motionTexture [[texture(2)]],
                             texture2d<float, access::write> outputTexture [[texture(3)]],
                             constant float &t [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    uint width = outputTexture.get_width();
    uint height = outputTexture.get_height();
    if (gid.x >= width || gid.y >= height) {
        return;
    }

    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    float2 pixel = float2(gid) + float2(0.5, 0.5);
    float2 texSize = float2(width, height);

    // Negate: Vision provides forward flow (previous -> current); the warp
    // math below is written for backward flow (current -> previous).
    float2 motionSize = float2(motionTexture.get_width(), motionTexture.get_height());
    float2 flow = -motionTexture.sample(s, pixel / texSize).xy * (texSize / motionSize);

    // Move partway toward the previous frame's sample position as t -> 0,
    // and partway toward the un-shifted current position as t -> 1.
    float2 currentSamplePos = pixel - flow * (1.0 - t);
    float2 previousSamplePos = pixel + flow * t;

    float2 currentUV = currentSamplePos / texSize;
    float2 previousUV = previousSamplePos / texSize;

    float4 colorFromCurrent = currentTexture.sample(s, currentUV);
    float4 colorFromPrevious = previousTexture.sample(s, previousUV);

    float4 blended = mix(colorFromPrevious, colorFromCurrent, t);
    outputTexture.write(blended, gid);
}

/// Strength control for the offline Core ML enhancer.
kernel void blendEnhancementKernel(texture2d<float, access::read> original [[texture(0)]],
                                   texture2d<float, access::read> enhanced [[texture(1)]],
                                   texture2d<float, access::write> output [[texture(2)]],
                                   constant float &strength [[buffer(0)]],
                                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
    output.write(float4(mix(original.read(gid).rgb, enhanced.read(gid).rgb,
                            saturate(strength)), 1.0), gid);
}

/// 64 by 36 probe cells, sampled from the unprocessed source at low cadence.
/// Two counters distinguish uniform frames, textured scenes and flat fills
/// with crisp contours. Use the same normalized spacing for all resolutions.
kernel void sampleDetailKernel(texture2d<float, access::read> source [[texture(0)]],
                               device atomic_uint *counts [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    uint2 size = uint2(source.get_width(), source.get_height());
    uint2 pos = min(size - 1, uint2((float2(gid) + 0.5) * float2(size) / float2(64, 36)));
    uint2 step = max(uint2(1), size / uint2(320, 180));
    uint2 first = max(pos, step) - step;
    uint2 last = min(size - 1, pos + step);
    float3 center = source.read(pos).rgb;
    float3 dx = max(abs(center - source.read(uint2(first.x, pos.y)).rgb),
                    abs(center - source.read(uint2(last.x, pos.y)).rgb));
    float3 dy = max(abs(center - source.read(uint2(pos.x, first.y)).rgb),
                    abs(center - source.read(uint2(pos.x, last.y)).rgb));
    float3 delta = max(dx, dy);
    float contrast = max(max(delta.r, delta.g), delta.b);
    if (contrast < 0.025) atomic_fetch_add_explicit(&counts[0], 1u, memory_order_relaxed);
    if (contrast > 0.19) atomic_fetch_add_explicit(&counts[1], 1u, memory_order_relaxed);
}
