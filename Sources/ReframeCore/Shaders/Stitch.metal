#include <metal_stdlib>
using namespace metal;

// GoPro MAX dual-track EAC → equirectangular.
 // Layout and sampling follow Trek View / Paul Bourke MAX2sphere (Apache-2.0 docs):
 // track0 = LEFT | FRONT | RIGHT, track5 = DOWN | BACK | TOP (90° CCW on lower strip).
 // Equirect written with sky at the top of the texture.

struct StitchParams {
    uint inputWidth;
    uint inputHeight;
    uint outputWidth;
    uint outputHeight;
    uint overlapPx; // 64 @ 4096 → blend band = half
    float rollRad;
    float pitchRad;
};

constant int FACE_LEFT = 0;
constant int FACE_RIGHT = 1;
constant int FACE_TOP = 2;
constant int FACE_FRONT = 3;
constant int FACE_BACK = 4;
constant int FACE_DOWN = 5;

static float3 rotateLevel(float3 v, float roll, float pitch) {
    float cp = cos(pitch);
    float sp = sin(pitch);
    float3 vp = float3(cp * v.x + sp * v.z, v.y, -sp * v.x + cp * v.z);
    float cr = cos(roll);
    float sr = sin(roll);
    return float3(cr * vp.x - sr * vp.z, vp.y, sr * vp.x + cr * vp.z);
}

// Dominant-axis cubemap face + EAC atan UV in [0,1]^2 (MAX2sphere FindFaceUV).
static int findFaceUV(float3 p, thread float2 &faceUV) {
    const float fourDivPi = 4.0f / M_PI_F;
    float3 a = abs(p);
    int face;
    float3 q;

    if (a.y >= a.x && a.y >= a.z) {
        // ±Y → FRONT / BACK (MAX2sphere: forward is +Y)
        face = (p.y > 0.0f) ? FACE_FRONT : FACE_BACK;
        float inv = 1.0f / max(a.y, 1e-8f);
        q = p * inv; // on y=±1
        float qx = atan(q.x) * fourDivPi;
        float qz = atan(q.z) * fourDivPi;
        faceUV = (face == FACE_FRONT)
            ? float2(qx + 1.0f, qz + 1.0f) * 0.5f
            : float2(1.0f - qx, qz + 1.0f) * 0.5f;
    } else if (a.x >= a.z) {
        face = (p.x > 0.0f) ? FACE_RIGHT : FACE_LEFT;
        float inv = 1.0f / max(a.x, 1e-8f);
        q = p * inv;
        float qy = atan(q.y) * fourDivPi;
        float qz = atan(q.z) * fourDivPi;
        faceUV = (face == FACE_LEFT)
            ? float2(qy + 1.0f, qz + 1.0f) * 0.5f
            : float2(1.0f - qy, qz + 1.0f) * 0.5f;
    } else {
        face = (p.z > 0.0f) ? FACE_TOP : FACE_DOWN;
        float inv = 1.0f / max(a.z, 1e-8f);
        q = p * inv;
        float qx = atan(q.x) * fourDivPi;
        float qy = atan(q.y) * fourDivPi;
        faceUV = (face == FACE_DOWN)
            ? float2(1.0f - qx, 1.0f - qy) * 0.5f
            : float2(1.0f - qx, qy + 1.0f) * 0.5f;
    }

    faceUV = clamp(faceUV, float2(0.0f), float2(0.9999f));
    return face;
}

static float4 sampleTex(
    texture2d<float, access::sample> tex,
    sampler s,
    float px,
    float py,
    uint inputWidth,
    uint inputHeight
) {
    // MAX2sphere indexes row 0 at the visual bottom of each strip. Metal textures
    // (and AVFoundation pixel buffers) are top-down, so invert V.
    // MAX2sphere indexes iy=0 at the visual bottom (JPEG_Read). Metal and
    // CVPixelBuffer textures are top-down (row 0 = visual top), so invert V.
    float u = (px + 0.5f) / float(inputWidth);
    float v = 1.0f - (py + 0.5f) / float(inputHeight);
    return tex.sample(s, float2(clamp(u, 0.0f, 1.0f), clamp(v, 0.0f, 1.0f)));
}

static float4 sampleFace(
    texture2d<float, access::sample> front,
    texture2d<float, access::sample> rear,
    sampler s,
    int face,
    float2 uv,
    uint inputWidth,
    uint inputHeight,
    uint overlapPx
) {
    uint centerW = inputHeight;
    uint sideW = (inputWidth - inputHeight) / 2u;
    uint blendW = max(1u, overlapPx / 2u);

    // Lower strip faces are stored rotated 90° CCW.
    if (face == FACE_DOWN || face == FACE_BACK || face == FACE_TOP) {
        uv = float2(uv.y, 1.0f - uv.x);
    }

    texture2d<float, access::sample> tex =
        (face == FACE_BACK || face == FACE_DOWN || face == FACE_TOP) ? rear : front;

    if (face == FACE_FRONT || face == FACE_BACK) {
        float px = float(sideW) + uv.x * float(centerW);
        float py = uv.y * float(inputHeight);
        return sampleTex(tex, s, px, py, inputWidth, inputHeight);
    }

    // Side faces: dual-fisheye halves with center blend (MAX2sphere GetColour).
    float duv = float(blendW) / float(sideW);
    float2 uvLeft = float2(2.0f * (0.5f - duv) * uv.x, uv.y);
    float2 uvRight = float2(
        2.0f * (0.5f - duv) * (uv.x - 0.5f) + 0.5f + duv,
        uv.y
    );
    float x0 = (face == FACE_RIGHT || face == FACE_TOP)
        ? float(sideW + centerW)
        : 0.0f;

    if (uvLeft.x <= 0.5f - 2.0f * duv) {
        return sampleTex(tex, s, x0 + uvLeft.x * float(sideW), uvLeft.y * float(inputHeight), inputWidth, inputHeight);
    }
    if (uvRight.x >= 0.5f + 2.0f * duv) {
        return sampleTex(tex, s, x0 + uvRight.x * float(sideW), uvRight.y * float(inputHeight), inputWidth, inputHeight);
    }

    float4 c1 = sampleTex(tex, s, x0 + uvLeft.x * float(sideW), uvLeft.y * float(inputHeight), inputWidth, inputHeight);
    float4 c2 = sampleTex(tex, s, x0 + uvRight.x * float(sideW), uvRight.y * float(inputHeight), inputWidth, inputHeight);
    float alpha = (uvLeft.x - 0.5f + 2.0f * duv) / (2.0f * duv);
    return mix(c1, c2, clamp(alpha, 0.0f, 1.0f));
}

kernel void gopromax_stitch(
    texture2d<float, access::sample> front [[texture(0)]],
    texture2d<float, access::sample> rear [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant StitchParams& params [[buffer(0)]],
    sampler samp [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.outputWidth || gid.y >= params.outputHeight) {
        return;
    }

    // Match MAX2sphere internal equirect (y=0 → lat=-π/2), then flip on write
    // so the stored texture has sky at the top (standard equirect / FCP).
    float u = (float(gid.x) + 0.5f) / float(params.outputWidth);
    float yInternal = (float(gid.y) + 0.5f) / float(params.outputHeight);
    float lon = u * (2.0f * M_PI_F) - M_PI_F;
    float lat = yInternal * M_PI_F - (0.5f * M_PI_F);
    float cl = cos(lat);
    float3 dir = float3(cl * sin(lon), cl * cos(lon), sin(lat));
    dir = rotateLevel(dir, params.rollRad, params.pitchRad);
    dir = normalize(dir);

    float2 faceUV;
    int face = findFaceUV(dir, faceUV);
    float4 color = sampleFace(
        front, rear, samp, face, faceUV,
        params.inputWidth, params.inputHeight, params.overlapPx
    );

    uint2 outCoord = uint2(gid.x, params.outputHeight - 1u - gid.y);
    outTex.write(color, outCoord);
}
