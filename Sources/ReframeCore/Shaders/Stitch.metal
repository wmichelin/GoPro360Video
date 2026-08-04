#include <metal_stdlib>
using namespace metal;

// GoPro MAX dual-track EAC → equirectangular.
// Face packing / overlap blend follow the publicly documented MAX layout
// (Paul Bourke / Trek View MAX2sphere): track0 = LEFT|FRONT|RIGHT,
// track5 = DOWN|BACK|TOP with 90° CCW UV on the lower strip; side faces
// store dual-fisheye halves with a center blend band. Clean-room Metal
// implementation of that published layout — not derived from LGPL ffmpeg.

struct StitchParams {
    uint inputWidth;
    uint inputHeight;
    uint outputWidth;
    uint outputHeight;
    uint overlapPx; // total documented extra width (64 @ 4096); blend = half
    float rollRad;
    float pitchRad;
};

enum Face {
    FaceLeft = 0,
    FaceRight = 1,
    FaceTop = 2,
    FaceFront = 3,
    FaceBack = 4,
    FaceDown = 5
};

static float3 rotateLevel(float3 v, float roll, float pitch) {
    // z-up, y-forward frame (same as MAX face normals).
    float cp = cos(pitch);
    float sp = sin(pitch);
    float3 vp = float3(cp * v.x + sp * v.z, v.y, -sp * v.x + cp * v.z);
    float cr = cos(roll);
    float sr = sin(roll);
    return float3(cr * vp.x - sr * vp.z, vp.y, sr * vp.x + cr * vp.z);
}

static float3 equirectToDirection(float2 uv) {
    float lon = uv.x * (2.0f * M_PI_F) - M_PI_F;
    float lat = (0.5f - uv.y) * M_PI_F;
    float cl = cos(lat);
    return float3(cl * sin(lon), cl * cos(lon), sin(lat));
}

// Intersect direction with cube faces; apply EAC atan remap; return face + uv in [0,1]^2.
// Plane coeffs match MAX2sphere: ax+by+cz + d = 0 with d = -1 on each face.
static int findFaceUV(float3 p, thread float2 &faceUV) {
    const float fourDivPi = 4.0f / M_PI_F;
    const float3 n[6] = {
        float3(-1, 0, 0), // LEFT
        float3( 1, 0, 0), // RIGHT
        float3( 0, 0, 1), // TOP
        float3( 0, 1, 0), // FRONT
        float3( 0,-1, 0), // BACK
        float3( 0, 0,-1)  // DOWN
    };

    for (int k = 0; k < 6; k++) {
        float denom = -dot(n[k], p);
        if (fabs(denom) < 1e-8f) {
            continue;
        }
        float mu = -1.0f / denom;
        if (mu < 0.0f) {
            continue;
        }
        float3 q = mu * p;

        bool hit = false;
        float2 mapped;
        if (k == FaceLeft || k == FaceRight) {
            hit = (q.y >= -1.0f && q.y <= 1.0f && q.z >= -1.0f && q.z <= 1.0f);
            float qy = atan(q.y) * fourDivPi;
            float qz = atan(q.z) * fourDivPi;
            mapped = (k == FaceLeft)
                ? float2(qy + 1.0f, qz + 1.0f)
                : float2(1.0f - qy, qz + 1.0f);
        } else if (k == FaceFront || k == FaceBack) {
            hit = (q.x >= -1.0f && q.x <= 1.0f && q.z >= -1.0f && q.z <= 1.0f);
            float qx = atan(q.x) * fourDivPi;
            float qz = atan(q.z) * fourDivPi;
            mapped = (k == FaceFront)
                ? float2(qx + 1.0f, qz + 1.0f)
                : float2(1.0f - qx, qz + 1.0f);
        } else {
            hit = (q.x >= -1.0f && q.x <= 1.0f && q.y >= -1.0f && q.y <= 1.0f);
            float qx = atan(q.x) * fourDivPi;
            float qy = atan(q.y) * fourDivPi;
            mapped = (k == FaceDown)
                ? float2(1.0f - qx, 1.0f - qy)
                : float2(1.0f - qx, qy + 1.0f);
        }

        if (hit) {
            faceUV = clamp(mapped * 0.5f, float2(0.0f), float2(0.9999f));
            return k;
        }
    }

    faceUV = float2(0.5f);
    return FaceFront;
}

static float4 samplePixel(
    texture2d<float, access::sample> tex,
    sampler s,
    float px,
    float py,
    uint inputWidth,
    uint inputHeight
) {
    // Face UV math follows MAX2sphere (row 0 = image bottom). Metal / CVPixelBuffer
    // textures are top-down, so flip V here.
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

    // Lower strip faces are stored rotated 90° CCW in the track.
    if (face == FaceDown || face == FaceBack || face == FaceTop) {
        uv = float2(uv.y, 1.0f - uv.x);
    }

    texture2d<float, access::sample> tex = front;
    bool useRear = (face == FaceBack || face == FaceDown || face == FaceTop);
    if (useRear) {
        tex = rear;
    }

    if (face == FaceFront || face == FaceBack) {
        float px = float(sideW) + uv.x * float(centerW);
        float py = uv.y * float(inputHeight);
        return samplePixel(tex, s, px, py, inputWidth, inputHeight);
    }

    float duv = float(blendW) / float(sideW);
    float2 uvLeft = float2(2.0f * (0.5f - duv) * uv.x, uv.y);
    float2 uvRight = float2(
        2.0f * (0.5f - duv) * (uv.x - 0.5f) + 0.5f + duv,
        uv.y
    );

    float x0 = 0.0f;
    if (face == FaceRight || face == FaceTop) {
        x0 = float(sideW + centerW);
    }

    if (uvLeft.x <= 0.5f - 2.0f * duv) {
        return samplePixel(tex, s, x0 + uvLeft.x * float(sideW), uvLeft.y * float(inputHeight), inputWidth, inputHeight);
    }
    if (uvRight.x >= 0.5f + 2.0f * duv) {
        return samplePixel(tex, s, x0 + uvRight.x * float(sideW), uvRight.y * float(inputHeight), inputWidth, inputHeight);
    }

    float4 c1 = samplePixel(tex, s, x0 + uvLeft.x * float(sideW), uvLeft.y * float(inputHeight), inputWidth, inputHeight);
    float4 c2 = samplePixel(tex, s, x0 + uvRight.x * float(sideW), uvRight.y * float(inputHeight), inputWidth, inputHeight);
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

    // Standard equirect: u∈[0,1]→lon∈[−π,π], v=0 at top → lat=+π/2 (sky).
    float2 uv = float2(
        (float(gid.x) + 0.5f) / float(params.outputWidth),
        (float(gid.y) + 0.5f) / float(params.outputHeight)
    );
    float lon = uv.x * (2.0f * M_PI_F) - M_PI_F;
    float lat = (0.5f - uv.y) * M_PI_F;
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
    outTex.write(color, gid);
}
