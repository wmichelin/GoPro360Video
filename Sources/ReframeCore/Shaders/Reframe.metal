#include <metal_stdlib>
using namespace metal;

// Clean-room equirectangular → rectilinear / stereographic / panini reframe.

struct ReframeParams {
    uint outputWidth;
    uint outputHeight;
    float panRad;
    float tiltRad;
    float rollRad;
    float fovRad;
    uint projection; // 0 rectilinear, 1 stereographic, 2 panini, 3 tiny planet
};

static float3 rotateYPR(float3 v, float pan, float tilt, float roll) {
    // Roll about Z, tilt about X, pan about Y.
    float cr = cos(roll), sr = sin(roll);
    float3 vr = float3(cr * v.x - sr * v.y, sr * v.x + cr * v.y, v.z);
    float ct = cos(tilt), st = sin(tilt);
    float3 vt = float3(vr.x, ct * vr.y - st * vr.z, st * vr.y + ct * vr.z);
    float cp = cos(pan), sp = sin(pan);
    return float3(cp * vt.x + sp * vt.z, vt.y, -sp * vt.x + cp * vt.z);
}

static float2 directionToEquirect(float3 d) {
    d = normalize(d);
    float lon = atan2(d.x, d.z);
    float lat = asin(clamp(d.y, -1.0f, 1.0f));
    return float2(lon / (2.0f * M_PI_F) + 0.5f, 0.5f - lat / M_PI_F);
}

static float3 unproject(float2 ndc, float fov, uint projection) {
    // ndc in [-1,1] with aspect handled by caller via scaling x.
    if (projection == 0) {
        // Rectilinear / gnomonic
        float t = tan(fov * 0.5f);
        return normalize(float3(ndc.x * t, -ndc.y * t, 1.0f));
    }
    if (projection == 1 || projection == 3) {
        // Stereographic (tiny planet uses same math with extreme tilt/fov upstream)
        float r = length(ndc);
        float t = tan(fov * 0.5f);
        float scale = t;
        float2 p = ndc * scale;
        float rho2 = dot(p, p);
        return normalize(float3(2.0f * p.x, -2.0f * p.y, 1.0f - rho2));
    }
    // Panini (cylindrical-ish): keep vertical rectilinear, compress longitude
    float t = tan(fov * 0.5f);
    float x = ndc.x * t;
    float y = ndc.y * t;
    float d = 1.0f;
    float k = x * x / ((d + 1.0f) * (d + 1.0f));
    float lonFactor = (d + 1.0f) / (d + sqrt(max(1.0f - k, 0.0f)));
    return normalize(float3(x * lonFactor, -y, 1.0f));
}

kernel void reframe_equirect(
    texture2d<float, access::sample> equirect [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant ReframeParams& params [[buffer(0)]],
    sampler samp [[sampler(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= params.outputWidth || gid.y >= params.outputHeight) {
        return;
    }

    float aspect = float(params.outputWidth) / float(params.outputHeight);
    float2 ndc = float2(
        ((float(gid.x) + 0.5f) / float(params.outputWidth)) * 2.0f - 1.0f,
        ((float(gid.y) + 0.5f) / float(params.outputHeight)) * 2.0f - 1.0f
    );
    ndc.x *= aspect;

    float3 dir = unproject(ndc, params.fovRad, params.projection);
    dir = rotateYPR(dir, params.panRad, params.tiltRad, params.rollRad);
    float2 uv = directionToEquirect(dir);

    // Wrap longitude; clamp latitude.
    uv.x = fract(uv.x);
    uv.y = clamp(uv.y, 0.0f, 1.0f);

    float4 color = equirect.sample(samp, uv);
    outTex.write(color, gid);
}
