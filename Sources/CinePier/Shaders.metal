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

struct VideoColorParameters {
    float3x3 matrix;
    float4 sourceY;
    float4 outputY;
    float4 options; // transfer, EDR limit, linear drawable, shoulder coefficient
};

static float3 encodeSRGB(float3 x) {
    return select(1.055f * pow(x, 1.0f / 2.4f) - 0.055f, 12.92f * x, x <= 0.0031308f);
}

static float3 presentColor(float3 encoded, constant VideoColorParameters &p) {
    const int transfer = int(p.options.x);
    if (transfer == 0) return encoded;
    if (transfer == -1) {
        // Ideal black BT.1886. Above the linear toe the exponents cancel.
        return select(1.055f * encoded - 0.055f, 12.92f * pow(encoded, 2.4f), encoded <= 0.090474f);
    }
    float3 rgb;
    if (transfer == 4) {
        // ST 2084 absolute luminance normalized to BT.2100 diffuse white.
        float3 v = pow(saturate(encoded), 32.0f / 2523.0f);
        float3 ratio = max(v - 0.8359375f, 0.0f) / max(18.8515625f - 18.6875f * v, 1e-6f);
        rgb = (10000.0f / 203.0f) * pow(ratio, 16384.0f / 2610.0f);
    } else if (transfer == 5) {
        // HLG inverse OETF and BT.2100 OOTF for a 1,000 nit reference
        // display. Apply system gamma to luminance, not to each channel.
        float3 scene = select((exp((encoded - 0.55991073f) / 0.17883277f) + 0.28466892f) / 12.0f,
                              encoded * encoded / 3.0f, encoded <= 0.5f);
        rgb = (1000.0f / 203.0f) * scene * pow(max(0.0f, dot(scene, p.sourceY.xyz)), 0.2f);
    } else if (transfer == 1) {
        rgb = select(pow((encoded + 0.055f) / 1.055f, 2.4f), encoded / 12.92f, encoded <= 0.04045f);
    } else {
        rgb = pow(encoded, transfer == 2 ? 2.4f : 2.2f);
    }

    rgb = p.matrix * rgb;
    // Compress out-of-gamut negative channels toward a neutral of the same
    // luminance. Scale highlights together to retain channel ratios.
    float low = min(rgb.r, min(rgb.g, rgb.b));
    if (low < 0) {
        float y = max(0.0f, dot(rgb, p.outputY.xyz));
        rgb = mix(float3(y), rgb, y / max(y - low, 1e-7f));
    }
    float high = max(rgb.r, max(rgb.g, rgb.b));
    float limit = p.options.y;
    float knee = limit * 0.70f;
    if (transfer >= 4 && high > knee) {
        float d = high - knee;
        float compressed = knee + d / (1.0f + p.options.w * d);
        rgb *= min(limit, compressed) / high;
    } else if (high > limit) {
        rgb *= limit / high;
    }
    rgb = clamp(rgb, 0.0f, limit);
    return p.options.z == 1.0f ? rgb : encodeSRGB(rgb);
}

fragment float4 videoFragmentShader(VertexOut in [[stage_in]],
                                     texture2d<float> enhanced [[texture(0)]],
                                     texture2d<float> original [[texture(1)]],
                                     constant float2 &comparison [[buffer(0)]],
                                     constant VideoColorParameters &color [[buffer(1)]]) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    // ComparisonMode in VideoPresentation.swift. Use video UVs so that black
    // bars and window resizing never change the reveal fraction.
    bool showSource = comparison.x == 1.0
        || (comparison.x == 2.0 && in.uv.x < comparison.y)
        || (comparison.x == 3.0 && in.uv.y < comparison.y);
    // mpv bgr0 does not define alpha. Keep the video plane opaque.
    float3 rgb = showSource ? original.sample(s, in.uv, level(0)).rgb
                            : enhanced.sample(s, in.uv, level(0)).rgb;
    return float4(presentColor(rgb, color), 1.0);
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

    // Pixel coordinates put the Classic read on a texel center (n + .5)
    // and a 2× Neural read between four texels (2n + 1). Clamp the source
    // neighborhood before scaling so borders average whole blocks as well.
    constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
    float step = inputTexture.get_width() == width ? 1.0f : 2.0f;
    float2 center = (float2(gid) + 0.5f) * step;
    float2 loUV = max(center - step, float2(0.5f * step));
    float2 hiUV = min(center + step, (float2(width, height) - 0.5f) * step);

    float3 a = inputTexture.sample(s, loUV).rgb;
    float3 b = inputTexture.sample(s, float2(center.x, loUV.y)).rgb;
    float3 c = inputTexture.sample(s, float2(hiUV.x, loUV.y)).rgb;
    float3 d = inputTexture.sample(s, float2(loUV.x, center.y)).rgb;
    float3 e = inputTexture.sample(s, center).rgb;
    float3 f = inputTexture.sample(s, float2(hiUV.x, center.y)).rgb;
    float3 g = inputTexture.sample(s, float2(loUV.x, hiUV.y)).rgb;
    float3 h = inputTexture.sample(s, float2(center.x, hiUV.y)).rgb;
    float3 i = inputTexture.sample(s, hiUV).rgb;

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
/// Used by offline Max to bring a reconstructed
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

// Text tracks are composited later. For bitmap or burnt-in captions
// preserve stationary detail in the usual upper and lower caption bands.
// Comparing both endpoints also suppresses displaced copies of a glyph.
inline float colorError(float4 a, float4 b) {
    float3 v = abs(a.rgb - b.rgb);
    return max(max(v.x, v.y), v.z);
}

inline bool staticEdge(float4 center, float4 a, float4 b) {
    return colorError(center, a) > 0.22 && colorError(a, b) < 0.035;
}

// Matching endpoints alone do not prove a stationary feature. A small
// moving object can pass through the same background between endpoints.
// Restrict restoration to bright caption ink and stable stroke contours.
inline bool stableCaption(texture2d<float> previous, texture2d<float> current,
                          uint2 p, float4 a, float4 b, float y) {
    if ((y >= 0.12 && y <= 0.72) || colorError(a, b) >= 0.016) return false;
    if (a.r > 0.98 && a.g > 0.98 && (a.b > 0.92 || a.b < 0.15)) return true;
    uint2 lo = max(p, uint2(2)) - 2;
    uint2 hi = min(p + 2, uint2(previous.get_width(), previous.get_height()) - 1);
    uint2 left = uint2(lo.x, p.y), right = uint2(hi.x, p.y);
    uint2 up = uint2(p.x, lo.y), down = uint2(p.x, hi.y);
    return staticEdge(a, previous.read(left), current.read(left))
        || staticEdge(a, previous.read(right), current.read(right))
        || staticEdge(a, previous.read(up), current.read(up))
        || staticEdge(a, previous.read(down), current.read(down));
}

/// Arbitrary phases and native warm-up use the same forward Vision flow.
/// Reproject both endpoints in source pixel units and reject low-confidence
/// correspondences instead of cross-fading unrelated colors at occlusions.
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

    float2 uv = pixel / texSize;
    float4 first = previousTexture.sample(s, uv);
    float4 second = currentTexture.sample(s, uv);
    if (stableCaption(previousTexture, currentTexture, gid, first, second, uv.y)) {
        outputTexture.write(first, gid);
        return;
    }

    float2 field = float2(motionTexture.get_width(), motionTexture.get_height());
    float2 motion = motionTexture.sample(s, uv).xy / field;
    float2 from = uv - motion * t;
    float2 to = uv + motion * (1.0 - t);
    float4 anchor = t <= 0.5 ? first : second;
    if (!all(abs(motion) < 0.25) || !all(min(from, to) >= 0) || !all(max(from, to) <= 1)) {
        outputTexture.write(anchor, gid);
        return;
    }

    float4 a = previousTexture.sample(s, from);
    float4 b = currentTexture.sample(s, to);
    float error = colorError(a, b);
    // A vector taken from the other side of a moving silhouette can
    // disagree with the field at the reprojected previous position.
    float jump = length(motionTexture.sample(s, from).xy - motion * field);
    float seam = smoothstep(1.5, 6.0, jump) * smoothstep(0.02, 0.12, error);
    float reject = max(seam, smoothstep(0.10, 0.32, error));
    outputTexture.write(mix(mix(a, b, t), anchor, reject), gid);
}

// Restore only stationary pixels after native interpolation. Dispatch over
// the two bands, without reading or copying MetalFX's full output texture.
kernel void protectCaptionKernel(texture2d<float> previous [[texture(0)]],
                                 texture2d<float> current [[texture(1)]],
                                 texture2d<float, access::write> output [[texture(2)]],
                                 uint2 p [[thread_position_in_grid]]) {
    uint height = output.get_height();
    if (p.y >= (height * 12 + 99) / 100) { p.y += height * 60 / 100; }
    if (p.x >= output.get_width() || p.y >= height) { return; }
    float4 first = previous.read(p);
    if (stableCaption(previous, current, p, first, current.read(p), (float(p.y) + 0.5) / float(height))) {
        output.write(first, p);
    }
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
