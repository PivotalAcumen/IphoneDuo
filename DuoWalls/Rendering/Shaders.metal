#include <metal_stdlib>
using namespace metal;

// MARK: - Shared

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    return mix(mix(hash21(i), hash21(i + float2(1, 0)), u.x),
               mix(hash21(i + float2(0, 1)), hash21(i + float2(1, 1)), u.x), u.y);
}

static float fbm2(float2 p) {
    // Each octave is rotated so value-noise lattice lines never align into visible seams.
    const float2x2 r1 = float2x2(0.80, 0.60, -0.60, 0.80);
    const float2x2 r2 = float2x2(0.36, 0.93, -0.93, 0.36);
    return 0.6 * vnoise(r1 * p) + 0.4 * vnoise(r2 * p * 2.07 + float2(17.1, 9.2));
}

kernel void clearTexture(texture2d<float, access::write> t [[texture(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= t.get_width() || gid.y >= t.get_height()) return;
    t.write(float4(0.0), gid);
}

/// A decaying touch disturbance, in height-normalized coordinates (y down).
struct Impulse {
    float2 pos;
    float2 vel;
    float strength;
    float radius;
    float2 pad;
};

static float4 toClip(float2 p, float aspect) {
    return float4(p.x / aspect * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
}

// MARK: - Drift (a field of shaded rods combed by a curl-noise flow)

struct RodParams {
    float2 grid;        // columns, rows (including margin)
    float aspect;
    float time;
    float2 parallax;
    float2 light;
    float spacing;      // cell size in height units
    float sheen;
    uint impulseCount;
    float pad;
    float4 colors[5];
};

struct RodOut {
    float4 pos [[position]];
    float2 local;                       // x along the rod, y across, in radius units
    float halfLen [[flat]];             // half the straight segment, in radius units
    float3 axis [[flat]];
    float3 color [[flat]];
    float brightness [[flat]];
};

static float3 paletteColor(constant RodParams& d, float t) {
    t = fract(t) * 5.0;
    int i = int(floor(t)) % 5;
    float f = smoothstep(0.0, 1.0, fract(t));
    return mix(d.colors[i].rgb, d.colors[(i + 1) % 5].rgb, f);
}

static float2 curlField(float2 p, float t) {
    float2 q = p * 0.95 + float2(t * 0.016, -t * 0.011);
    const float e = 0.02;
    float n1 = fbm2(q + float2(0, e)), n2 = fbm2(q - float2(0, e));
    float n3 = fbm2(q + float2(e, 0)), n4 = fbm2(q - float2(e, 0));
    return float2(n1 - n2, -(n3 - n4)) / (2.0 * e);
}

vertex RodOut driftRodVertex(uint vid [[vertex_id]],
                             uint iid [[instance_id]],
                             constant RodParams& p [[buffer(0)]],
                             constant Impulse* imps [[buffer(1)]]) {
    uint cols = uint(p.grid.x);
    float2 cell = float2(iid % cols, iid / cols);
    float h1 = hash21(cell + 0.37), h2 = hash21(cell + 11.9), h3 = hash21(cell * 1.7 + 4.1);
    float t = p.time;

    float2 anchor = (cell - 2.0 + float2(h1, h2)) * p.spacing;

    float2 flow = curlField(anchor, t);
    float flowMag = length(flow);
    float2 planar = flow / max(flowMag, 1e-4);

    // Rods rise out of the plane in broad, slowly moving patches; near vortex cores they stand up.
    float rise = (fbm2(anchor * 0.9 + float2(31.7, 7.3) + t * 0.014) - 0.5) * 2.2;
    rise += (1.0 - smoothstep(0.0, 0.9, flowMag)) * 0.45;

    // Touches comb the rods flat along the swipe and swirl them.
    for (uint i = 0; i < p.impulseCount; i++) {
        Impulse im = imps[i];
        float2 d = anchor - im.pos;
        float w = im.strength * exp(-dot(d, d) / (im.radius * im.radius));
        float sp = length(im.vel);
        float2 push = sp > 1e-3 ? im.vel / sp : float2(-d.y, d.x) / max(length(d), 1e-3);
        planar = normalize(mix(planar, push, clamp(w * 1.4, 0.0, 0.95)) + 1e-5);
        rise *= 1.0 - clamp(w, 0.0, 1.0) * 0.9;
    }
    rise = clamp(rise, -0.92, 0.92);
    float3 axis = float3(planar * sqrt(1.0 - rise * rise), rise);

    float radius = p.spacing * (0.155 + 0.03 * h3);
    float fullLen = p.spacing * (3.6 + 0.9 * h1);
    float projHalf = 0.5 * fullLen * length(axis.xy);

    float2 c = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0);
    float halfLenR = projHalf / radius;
    float2 local = float2(c.x * (halfLenR + 1.15), c.y * 1.15);
    float2 a2 = planar;
    float2 n2 = float2(-a2.y, a2.x);
    float depth = 0.6 + 0.8 * h3;
    float2 world = anchor + p.parallax * depth + (a2 * local.x + n2 * local.y) * radius;

    float dens = smoothstep(0.2, 0.8, fbm2(anchor * 0.7 + float2(13.0, 5.0) - t * 0.009));
    float facing = 0.7 + 0.3 * rise;            // tipped toward the viewer catches more light
    RodOut o;
    o.pos = toClip(world, p.aspect);
    o.local = local;
    o.halfLen = halfLenR;
    o.axis = axis;
    o.color = paletteColor(p, fbm2(anchor * 0.6 + 50.0 + t * 0.006) * 1.6 + t * 0.002);
    o.brightness = (0.5 + 0.7 * dens) * facing * (0.85 + 0.3 * h2);
    return o;
}

fragment float4 driftRodFragment(RodOut in [[stage_in]],
                                 constant RodParams& p [[buffer(0)]]) {
    float x = in.local.x, y = in.local.y;
    float ex = max(abs(x) - in.halfLen, 0.0);
    float d = length(float2(ex, y));
    float aa = max(fwidth(d), 1e-3);
    float alpha = 1.0 - smoothstep(1.0 - aa, 1.0 + aa * 0.5, d);
    if (alpha <= 0.001) discard_fragment();

    // Cylinder normal with hemispherical caps.
    float3 axis = normalize(in.axis + float3(1e-5, 0, 0));
    float3 e1 = cross(axis, float3(0, 0, 1));
    e1 = length(e1) > 1e-3 ? normalize(e1) : float3(1, 0, 0);
    float3 e2 = normalize(cross(e1, axis));
    if (e2.z < 0.0) e2 = -e2;
    float capX = (abs(x) > in.halfLen) ? (x - sign(x) * in.halfLen) : 0.0;
    float s = clamp(y, -1.0, 1.0);
    float cx = clamp(capX, -1.0, 1.0);
    float nz = sqrt(max(1.0 - s * s - cx * cx, 0.0));
    float3 n = normalize(e1 * s + axis * cx + e2 * nz);

    float3 L = normalize(float3(p.light.x, p.light.y, 0.85));
    float diff = max(dot(n, L), 0.0);
    float spec = pow(max(dot(reflect(-L, n), float3(0, 0, 1)), 0.0), 28.0);

    // Tail fades into the dark, head is bright.
    float along = in.halfLen > 0.01 ? clamp(x / (in.halfLen + 1.0) * 0.5 + 0.5, 0.0, 1.0) : 0.8;
    float ramp = mix(0.12, 1.0, smoothstep(0.0, 1.0, along));

    float3 col = in.color * (0.22 + 1.05 * diff) * ramp + spec * p.sheen * (0.4 + 0.6 * ramp);
    col *= in.brightness;
    return float4(col * alpha, alpha);
}

// MARK: - Arabesque (a perspective lattice of bokeh discs)

struct ArabParams {
    float2 grid;        // columns, rows
    float aspect;
    float time;
    float2 camera;      // world-space camera offset (tilt + drift)
    float spacing;      // world units between discs
    float focusZ;
    float patternA;
    float patternB;
    float mixAB;
    float hueShift;
    uint impulseCount;
    float saturation;
    float2 gradientDir;
};

struct ArabOut {
    float4 pos [[position]];
    float2 p;                   // height-normalized screen position
    float2 a [[flat]];          // disc center
    float2 b [[flat]];          // trail end
    float ra [[flat]];
    float rb [[flat]];
    float blur [[flat]];
    float3 color [[flat]];
};

static float3 hsv2rgb(float3 c) {
    float3 k = fract(c.x + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0;
    return c.z * mix(float3(1.0), clamp(abs(k) - 1.0, 0.0, 1.0), c.y);
}

/// Returns (brightness, push toward viewer) for a cell.
static float2 arabPattern(int kind, float2 ij, float2 grid, float t) {
    float2 uv = ij / max(grid - 1.0, float2(1.0));
    float h = hash21(ij + 3.3);
    switch (kind) {
    case 0: { // Wave: bands roll across the lattice
        float ph = uv.x * 6.0 + uv.y * 1.5 - t * 1.3;
        float b = smoothstep(0.15, 0.85, 0.5 + 0.5 * sin(ph));
        return float2(0.2 + 0.8 * b, 0.5 + 0.5 * sin(ph + 0.9));
    }
    case 1: { // Rows: lines sweep down, leaving a fading wake
        float k = fmod(t * 2.4, grid.y + 5.0) - 1.0;
        float d = k - ij.y;
        float b = d >= 0.0 ? exp(-d * 0.8) : exp(d * 4.0);
        return float2(b, b);
    }
    case 2: { // Columns
        float k = fmod(t * 2.8, grid.x + 5.0) - 1.0;
        float d = k - ij.x;
        float b = d >= 0.0 ? exp(-d * 0.7) : exp(d * 4.0);
        return float2(b, b);
    }
    case 3: { // Rings from the center
        float d = length(ij - (grid - 1.0) * 0.5);
        float v = 0.5 + 0.5 * cos(d * 1.1 - t * 2.4);
        float b = smoothstep(0.55, 0.95, v);
        return float2(0.12 + 0.88 * b, b);
    }
    case 4: { // Checker that flips
        float v = 0.5 + 0.5 * cos(3.14159 * (ij.x + ij.y) + t * 2.2);
        float b = smoothstep(0.2, 0.8, v);
        return float2(0.15 + 0.85 * b, b * 0.8);
    }
    case 5: { // Twinkle
        float v = 0.5 + 0.5 * sin(t * (0.9 + h * 1.8) + h * 40.0);
        float b = smoothstep(0.7, 1.0, v);
        return float2(0.1 + 0.9 * b, b);
    }
    default: { // Diagonal sweep
        float ph = (uv.x - uv.y) * 4.5 - t * 1.6;
        float b = smoothstep(0.35, 1.0, 0.5 + 0.5 * sin(ph));
        return float2(0.15 + 0.85 * b, b);
    }
    }
}

vertex ArabOut arabesqueVertex(uint vid [[vertex_id]],
                               uint iid [[instance_id]],
                               constant ArabParams& p [[buffer(0)]],
                               constant Impulse* imps [[buffer(1)]]) {
    uint cols = uint(p.grid.x);
    float2 ij = float2(iid % cols, iid / cols);
    float t = p.time;

    float2 pa = arabPattern(int(p.patternA), ij, p.grid, t);
    float2 pb = arabPattern(int(p.patternB), ij, p.grid, t);
    float2 bp = mix(pa, pb, p.mixAB);
    float bright = bp.x, push = bp.y;

    const float zPlane = 3.0;
    float2 w = (ij - (p.grid - 1.0) * 0.5) * p.spacing;
    float2 center = float2(p.aspect * 0.5, 0.5);
    float2 screenFlat = center + (w - p.camera) / zPlane;

    for (uint i = 0; i < p.impulseCount; i++) {
        Impulse im = imps[i];
        float2 d = screenFlat - im.pos;
        float k = im.strength * exp(-dot(d, d) / (im.radius * im.radius));
        bright = max(bright, k);
        push += k * 1.2;
    }

    float z0 = zPlane - push * 0.45;
    float z1 = max(z0 - (0.12 + 0.9 * push) * 0.8, 1.0);
    float2 A = center + (w - p.camera) / z0;
    float2 B = center + (w - p.camera) / z1;
    float rWorld = p.spacing * 0.33;
    float ra = rWorld / z0, rb = rWorld / z1 * 1.15;
    float blur = 0.3 + min(abs(z0 - p.focusZ) * 0.6, 1.0);

    float2 uvc = ij / max(p.grid - 1.0, float2(1.0)) - 0.5;
    float hue = p.hueShift + dot(uvc, p.gradientDir) * 0.5 + 0.04 * sin(t * 0.3 + ij.y);
    float3 col = hsv2rgb(float3(hue, p.saturation, 0.8)) * bright * bright;

    float2 dir = B - A;
    float len = length(dir);
    float2 ax = len > 1e-5 ? dir / len : float2(1, 0);
    float2 nx = float2(-ax.y, ax.x);
    float rmax = max(ra, rb) * (1.0 + blur) * 1.7;
    float2 c = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : -1.0);
    float2 q = A + ax * mix(-ra * (1.0 + blur) * 1.7, len + rb * (1.0 + blur) * 1.7, c.x) + nx * c.y * rmax;

    ArabOut o;
    o.pos = bright < 0.02 ? float4(0, 0, 0, 1) : toClip(q, p.aspect);
    o.p = q;
    o.a = A; o.b = B; o.ra = ra; o.rb = rb; o.blur = blur;
    o.color = col;
    return o;
}

fragment float4 arabesqueFragment(ArabOut in [[stage_in]]) {
    float2 p = in.p;
    // Bokeh disc: soft body with a brighter rim.
    float dd = length(p - in.a) / in.ra;
    float soft = in.blur;
    float body = 1.0 - smoothstep(1.0 - soft * 0.6, 1.0 + soft, dd);
    float rim = smoothstep(0.55, 0.92, dd) * body;
    float halo = exp(-dd * dd * 1.4) * 0.14;
    float disc = body * 0.55 + rim * 0.3 + halo;

    // Streak toward the viewer: a widening, fading tube.
    float2 ab = in.b - in.a;
    float l2 = dot(ab, ab);
    float trail = 0.0;
    if (l2 > 1e-8) {
        float u = clamp(dot(p - in.a, ab) / l2, 0.0, 1.0);
        float r = mix(in.ra, in.rb, u);
        float d = length(p - (in.a + ab * u)) / r;
        float bl = soft + u * 0.6;
        trail = (1.0 - smoothstep(1.0 - bl * 0.6, 1.0 + bl, d)) * 0.3 * exp(-2.2 * u) * smoothstep(0.0, 0.12, u);
    }
    float v = max(disc, trail);
    return float4(in.color * v, 1.0);
}
