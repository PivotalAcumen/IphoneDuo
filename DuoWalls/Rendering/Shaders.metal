#include <metal_stdlib>
using namespace metal;

// MARK: - Shared

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

struct DisplayParams {
    float2 parallax;
    float overscan;
    float time;
    float aspect;
    float sheen;
    float2 light;
    float4 background;
    float4 colors[5];
};

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash21(i), hash21(i + float2(1, 0)), u.x),
               mix(hash21(i + float2(0, 1)), hash21(i + float2(1, 1)), u.x), u.y);
}

static float fbm(float2 p) {
    float v = 0.0, a = 0.5;
    for (int i = 0; i < 3; i++) {
        v += a * vnoise(p);
        p = p * 2.03 + float2(17.1, 9.2);
        a *= 0.5;
    }
    return v;
}

kernel void clearTexture(texture2d<float, access::write> t [[texture(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= t.get_width() || gid.y >= t.get_height()) return;
    t.write(float4(0.0), gid);
}

// MARK: - Drift (stable fluids)

struct FluidParams {
    float2 velSize;
    float2 gravity;
    float dt;
    float time;
    float dissipation;
    float vorticity;
    float buoyancy;
    float ambient;
    float aspect;
    uint splatCount;
};

struct Splat {
    float2 pos;
    float2 force;
    float radius;
    float dye;
    float hue;
    float pad;
};

struct AdvectParams {
    float dt;
    float dissipation;
    float fade;
    float pad;
};

constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);

static uint2 clampCoord(int2 g, int W, int H) {
    return uint2(clamp(g, int2(0), int2(W - 1, H - 1)));
}

kernel void driftCurl(texture2d<float> vel [[texture(0)]],
                      texture2d<float, access::write> curl [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    int W = vel.get_width(), H = vel.get_height();
    if (int(gid.x) >= W || int(gid.y) >= H) return;
    int2 g = int2(gid);
    float L = vel.read(clampCoord(g + int2(-1, 0), W, H)).y;
    float R = vel.read(clampCoord(g + int2( 1, 0), W, H)).y;
    float B = vel.read(clampCoord(g + int2(0, -1), W, H)).x;
    float T = vel.read(clampCoord(g + int2(0,  1), W, H)).x;
    curl.write(float4(0.5 * ((R - L) - (T - B))), gid);
}

kernel void driftForces(texture2d<float> vel [[texture(0)]],
                        texture2d<float> curl [[texture(1)]],
                        texture2d<float> dye [[texture(2)]],
                        texture2d<float, access::write> outV [[texture(3)]],
                        constant FluidParams& p [[buffer(0)]],
                        constant Splat* splats [[buffer(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int W = vel.get_width(), H = vel.get_height();
    if (int(gid.x) >= W || int(gid.y) >= H) return;
    int2 g = int2(gid);
    float2 v = vel.read(gid).xy;

    // Vorticity confinement keeps the wisps curling.
    float cL = abs(curl.read(clampCoord(g + int2(-1, 0), W, H)).r);
    float cR = abs(curl.read(clampCoord(g + int2( 1, 0), W, H)).r);
    float cB = abs(curl.read(clampCoord(g + int2(0, -1), W, H)).r);
    float cT = abs(curl.read(clampCoord(g + int2(0,  1), W, H)).r);
    float c = curl.read(gid).r;
    float2 grad = 0.5 * float2(cR - cL, cT - cB);
    float2 N = grad / (length(grad) + 1e-5);
    float2 fVort = p.vorticity * float2(N.y * c, -N.x * c);

    // Slowly evolving divergence-free ambient current (curl of fbm).
    float2 uv = (float2(gid) + 0.5) / p.velSize;
    float2 np = uv * float2(p.aspect, 1.0) * 1.8 + float2(p.time * 0.011, p.time * 0.017);
    const float e = 0.02;
    float n1 = fbm(np + float2(0, e)), n2 = fbm(np - float2(0, e));
    float n3 = fbm(np + float2(e, 0)), n4 = fbm(np - float2(e, 0));
    float2 fAmb = float2(n1 - n2, -(n3 - n4)) / (2.0 * e) * p.ambient;

    // Tilt-driven buoyancy: dense smoke slides "downhill".
    float dens = dye.sample(linearClamp, uv).r;
    float2 fBuoy = p.gravity * dens * p.buoyancy;

    v += (fVort + fAmb + fBuoy) * p.dt;

    for (uint i = 0; i < p.splatCount; i++) {
        Splat sp = splats[i];
        float2 dd = (uv - sp.pos) * float2(p.aspect, 1.0);
        float w = exp(-dot(dd, dd) / (sp.radius * sp.radius));
        v += sp.force * w;
    }
    // Soft speed limit so touch flicks never explode.
    float sp = length(v);
    if (sp > 400.0) v *= 400.0 / sp;
    outV.write(float4(v, 0.0, 0.0), gid);
}

kernel void driftAdvect(texture2d<float> vel [[texture(0)]],
                        texture2d<float> src [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]],
                        constant AdvectParams& a [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 vs = float2(vel.get_width(), vel.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float2 v = vel.sample(linearClamp, uv).xy;
    float2 back = uv - a.dt * v / vs;
    float4 r = src.sample(linearClamp, back) * a.dissipation;
    r = max(r - a.fade, float4(0.0));
    dst.write(r, gid);
}

kernel void driftDivergence(texture2d<float> vel [[texture(0)]],
                            texture2d<float, access::write> div [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    int W = vel.get_width(), H = vel.get_height();
    if (int(gid.x) >= W || int(gid.y) >= H) return;
    int2 g = int2(gid);
    float2 C = vel.read(gid).xy;
    float L = g.x > 0     ? vel.read(uint2(g.x - 1, g.y)).x : -C.x;
    float R = g.x < W - 1 ? vel.read(uint2(g.x + 1, g.y)).x : -C.x;
    float B = g.y > 0     ? vel.read(uint2(g.x, g.y - 1)).y : -C.y;
    float T = g.y < H - 1 ? vel.read(uint2(g.x, g.y + 1)).y : -C.y;
    div.write(float4(0.5 * (R - L + T - B)), gid);
}

kernel void driftJacobi(texture2d<float> pIn [[texture(0)]],
                        texture2d<float> div [[texture(1)]],
                        texture2d<float, access::write> pOut [[texture(2)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int W = pIn.get_width(), H = pIn.get_height();
    if (int(gid.x) >= W || int(gid.y) >= H) return;
    int2 g = int2(gid);
    float L = pIn.read(clampCoord(g + int2(-1, 0), W, H)).r;
    float R = pIn.read(clampCoord(g + int2( 1, 0), W, H)).r;
    float B = pIn.read(clampCoord(g + int2(0, -1), W, H)).r;
    float T = pIn.read(clampCoord(g + int2(0,  1), W, H)).r;
    pOut.write(float4((L + R + B + T - div.read(gid).r) * 0.25), gid);
}

kernel void driftGradient(texture2d<float> vel [[texture(0)]],
                          texture2d<float> pr [[texture(1)]],
                          texture2d<float, access::write> outV [[texture(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    int W = vel.get_width(), H = vel.get_height();
    if (int(gid.x) >= W || int(gid.y) >= H) return;
    int2 g = int2(gid);
    float L = pr.read(clampCoord(g + int2(-1, 0), W, H)).r;
    float R = pr.read(clampCoord(g + int2( 1, 0), W, H)).r;
    float B = pr.read(clampCoord(g + int2(0, -1), W, H)).r;
    float T = pr.read(clampCoord(g + int2(0,  1), W, H)).r;
    float2 v = vel.read(gid).xy - 0.5 * float2(R - L, T - B);
    outV.write(float4(v, 0.0, 0.0), gid);
}

kernel void driftDyeSplat(texture2d<float> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          constant FluidParams& p [[buffer(0)]],
                          constant Splat* splats [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float4 d = src.read(gid);
    for (uint i = 0; i < p.splatCount; i++) {
        Splat sp = splats[i];
        float2 dd = (uv - sp.pos) * float2(p.aspect, 1.0);
        float w = exp(-dot(dd, dd) / (sp.radius * sp.radius));
        d.r += sp.dye * w;
        d.g += sp.dye * sp.hue * w;
    }
    dst.write(d, gid);
}

static float3 paletteColor(constant DisplayParams& d, float t) {
    t = fract(t) * 5.0;
    int i = int(floor(t)) % 5;
    float f = smoothstep(0.0, 1.0, fract(t));
    return mix(d.colors[i].rgb, d.colors[(i + 1) % 5].rgb, f);
}

fragment float4 driftDisplay(VOut in [[stage_in]],
                             texture2d<float> dye [[texture(0)]],
                             constant DisplayParams& d [[buffer(0)]]) {
    float2 uv = (in.uv - 0.5) / d.overscan + 0.5 + d.parallax;
    float4 c = dye.sample(linearClamp, uv);
    float density = max(c.r, 0.0);
    float hueC = c.g / max(c.r, 1e-3);

    float2 tx = 1.5 / float2(dye.get_width(), dye.get_height());
    float dx = dye.sample(linearClamp, uv + float2(tx.x, 0)).r - dye.sample(linearClamp, uv - float2(tx.x, 0)).r;
    float dy = dye.sample(linearClamp, uv + float2(0, tx.y)).r - dye.sample(linearClamp, uv - float2(0, tx.y)).r;
    float3 n = normalize(float3(-dx * 4.0, dy * 4.0, 1.0));
    float3 L = normalize(float3(d.light.x, d.light.y, 0.9));
    float diff = clamp(dot(n, L), 0.0, 1.0);
    float spec = pow(clamp(dot(reflect(-L, n), float3(0, 0, 1)), 0.0, 1.0), 24.0);

    float a = 1.0 - exp(-density * 1.6);
    float3 col = paletteColor(d, hueC + d.time * 0.003);
    float3 lit = col * (0.45 + 0.75 * diff) + spec * d.sheen;

    float2 vc = (in.uv - 0.5) * float2(d.aspect, 1.0);
    float3 bg = d.background.rgb * (1.15 - 0.6 * dot(vc, vc));
    float3 outc = mix(bg, lit, a);
    outc += (hash21(in.pos.xy + fract(d.time) * 97.0) - 0.5) * 0.02;
    return float4(saturate(outc), 1.0);
}

// MARK: - Arabesque (feedback ornament)

struct ArabesqueParams {
    float2 center;
    float zoom;
    float rotation;
    float blur;
    float mixAmt;
    float lum;
    float aspect;
    uint stampCount;
    float time;
    float2 pad;
};

struct Stamp {
    float2 pos;
    float radius;
    float pad;
    float4 color;
};

kernel void arabesqueFeedback(texture2d<float> prev [[texture(0)]],
                              texture2d<float, access::write> outT [[texture(1)]],
                              constant ArabesqueParams& p [[buffer(0)]],
                              constant Stamp* stamps [[buffer(1)]],
                              uint2 gid [[thread_position_in_grid]]) {
    uint W = outT.get_width(), H = outT.get_height();
    if (gid.x >= W || gid.y >= H) return;
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    float2 asp = float2(p.aspect, 1.0);
    float2 uv = (float2(gid) + 0.5) / float2(W, H);

    float2 q = (uv - p.center) * asp;
    float cs = cos(p.rotation), sn = sin(p.rotation);
    q = float2(cs * q.x + sn * q.y, -sn * q.x + cs * q.y) / p.zoom;
    float2 suv = p.center + q / asp;

    float4 c = prev.sample(s, suv);
    float2 tx = p.blur / float2(W, H);
    float4 b = (prev.sample(s, suv + float2(tx.x, 0)) + prev.sample(s, suv - float2(tx.x, 0)) +
                prev.sample(s, suv + float2(0, tx.y)) + prev.sample(s, suv - float2(0, tx.y)) + c) * 0.2;
    float3 col = mix(c, b, p.mixAmt).rgb * p.lum;

    float2 pa = uv * asp;
    for (uint i = 0; i < p.stampCount; i++) {
        Stamp st = stamps[i];
        float d = length(pa - st.pos * asp);
        if (d > st.radius) continue;
        float r = st.radius;
        float edge = 1.0 - smoothstep(r * 0.80, r, d);
        float shade = 0.62 + 0.38 * (1.0 - d / r);
        float rim = smoothstep(r * 0.70, r * 0.86, d) * (1.0 - smoothstep(r * 0.86, r, d));
        float3 sc = st.color.rgb * shade + rim * 0.18;
        col = mix(col, sc, edge * st.color.a);
    }
    outT.write(float4(col, 1.0), gid);
}

fragment float4 arabesqueDisplay(VOut in [[stage_in]],
                                 texture2d<float> fb [[texture(0)]],
                                 constant DisplayParams& d [[buffer(0)]]) {
    float2 uv = (in.uv - 0.5) / d.overscan + 0.5 + d.parallax;
    float3 c = fb.sample(linearClamp, uv).rgb;
    // A faint, deeper "echo" layer moves twice as far with tilt for depth.
    float2 uv2 = (in.uv - 0.5) / (d.overscan * 1.08) + 0.5 + d.parallax * 2.2;
    float3 echo = fb.sample(linearClamp, uv2).rgb;
    c = max(c, echo * 0.18);
    float2 vc = (in.uv - 0.5) * float2(d.aspect, 1.0);
    c *= clamp(1.08 - 0.9 * dot(vc, vc), 0.0, 1.0);
    c += (hash21(in.pos.xy + fract(d.time) * 61.0) - 0.5) * 0.012;
    return float4(saturate(c), 1.0);
}
