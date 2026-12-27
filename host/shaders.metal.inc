// The renderer's shaders. Everything is drawn in linear HDR: a procedural sky at half size, one
// instanced quad per shape on top of it, a bloom pyramid, then lens effects and tone mapping.
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4 view;    // width px, height px, seconds, px per unit
    float4 cam;     // x, y, roll, beat (1 on the beat, falling to 0)
    float4 mood;    // tilt x, tilt y, hue, energy
    float4 post;    // flash, aberration, dim, danger
    float4 piece;   // x, y of the falling piece, light strength, sky travel
    float4 light;   // colour of the falling piece, brightest value the display can show (1 = SDR white)
    float4 wave[6]; // x, y, radius, strength
};

struct Inst {
    float4 rect;  // centre x, y, half width, half height
    float4 color; // linear, may exceed 1
    float4 par;   // kind, rotation, a, b
    float4 ext;   // depth, corner radius, c, screen-fixed
};

struct VOut {
    float4 pos [[position]];
    float2 p;     // position inside the quad, units
    float2 world;
    float2 half_size [[flat]];
    float4 color [[flat]];
    float4 par [[flat]];
    float4 ext [[flat]];
    int kind [[flat]];
    int inst_glyph [[flat]];
};

constexpr sampler smooth_clamp(filter::linear, address::clamp_to_edge);
constexpr sampler text_sampler(filter::linear, mip_filter::linear, address::clamp_to_edge);

static float hash21(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

static float noise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash21(i), hash21(i + float2(1, 0)), f.x),
               mix(hash21(i + float2(0, 1)), hash21(i + 1.0), f.x), f.y);
}

static float fbm(float2 p) {
    float v = 0.0, a = 0.5;
    for (int i = 0; i < 5; i++) {
        v += a * noise(p);
        p = float2(1.6 * p.x + 1.2 * p.y, -1.2 * p.x + 1.6 * p.y) + 7.3;
        a *= 0.5;
    }
    return v;
}

static float3 palette(float h) { return 0.5 + 0.5 * cos(6.2832 * (h + float3(0.0, 0.33, 0.67))); }

static float box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// ---- sky ----

struct Full { float4 pos [[position]]; float2 uv; };

vertex Full full_vs(uint i [[vertex_id]]) {
    float2 p = float2((i << 1) & 2, i & 2);
    Full o;
    o.pos = float4(p * 2.0 - 1.0, 0, 1);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

fragment float4 sky_fs(Full in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float2 p = (in.uv - 0.5) * u.view.xy / u.view.y;
    p.y = -p.y;
    p += u.mood.xy * 0.12;
    float t = u.view.z * 0.045;
    float energy = u.mood.w, hue = u.mood.z, beat = u.cam.w;

    // Domain-warped clouds, in two colours that follow the level.
    float2 q = p * 1.7;
    float2 warp = float2(fbm(q + t), fbm(q + float2(5.2, 1.3) - t * 0.8));
    float2 warp2 = float2(fbm(q + 2.6 * warp + float2(1.7, 9.2) + t * 0.6), fbm(q + 2.6 * warp + float2(8.3, 2.8)));
    float f = fbm(q + 2.4 * warp2);
    float3 a = palette(hue), b = palette(hue + 0.22), c = palette(hue + 0.55);
    float3 col = mix(float3(0.004, 0.005, 0.014), a * 0.05, smoothstep(0.3, 0.9, f));
    col += b * 0.13 * pow(saturate(f * warp2.x * 1.9), 3.0);
    col += c * 0.05 * pow(saturate(length(warp) - 0.35), 2.0);

    // Shafts of light turning behind the well.
    float ang = atan2(p.y, p.x), rad = length(p);
    float rays = noise(float2(ang * 3.0 + t * 1.5, t * 2.0)) * noise(float2(-ang * 5.0 + t, 3.0 - t));
    float seam = smoothstep(0.0, 0.5, M_PI_F - abs(ang)); // atan2 jumps there
    col += a * rays * seam * (0.05 + 0.10 * energy + 0.05 * beat * energy) * smoothstep(1.3, 0.1, rad);
    col *= 0.85 + 0.35 * energy + 0.10 * beat * energy;
    col *= 1.0 - 0.45 * smoothstep(0.4, 1.2, rad);
    return float4(max(col, 0.0), 1);
}

// The sky at full size, with stars, which would not survive the half-size pass.
fragment float4 backdrop_fs(Full in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                            texture2d<float> sky [[texture(0)]]) {
    float3 col = sky.sample(smooth_clamp, in.uv).rgb;
    float2 p = (in.uv - 0.5) * u.view.xy / u.view.y;
    p.y = -p.y;
    for (int i = 0; i < 4; i++) {
        float z = fract(i * 0.25 + u.piece.w); // each layer flies towards the viewer, then starts again
        float2 q = p * mix(26.0, 3.0, z) + i * 17.3 + u.mood.xy * z * 2.0;
        float2 id = floor(q);
        float h = hash21(id + i * 31.0);
        if (h > 0.86) {
            float2 at = 0.25 + 0.5 * float2(hash21(id + 3.1), hash21(id + 7.7));
            float d = length(fract(q) - at);
            float twinkle = 0.6 + 0.4 * sin(u.view.z * (1.0 + 3.0 * h) + h * 90.0);
            float fade = smoothstep(0.0, 0.25, z) * smoothstep(1.0, 0.7, z);
            float s = exp(-d * d * 900.0) * 1.6 + exp(-d * d * 60.0) * 0.07;
            col += s * twinkle * fade * mix(float3(1), palette(h * 9.0), 0.35);
        }
    }
    return float4(col, 1);
}

// ---- shapes ----

enum { GLOW = 0, BLOCK = 1, SPARK = 2, PANEL = 3, GHOST = 4, GRID = 5, BEAM = 6, TRAIL = 7, GLYPH = 8, RING = 9, FILL = 10 };

vertex VOut shape_vs(uint vid [[vertex_id]], uint iid [[instance_id]],
                     constant Uniforms &u [[buffer(0)]], constant Inst *insts [[buffer(1)]]) {
    Inst s = insts[iid];
    int kind = int(s.par.x);
    float2 corner = float2(vid & 1, vid >> 1) * 2.0 - 1.0;
    float pad = (kind == PANEL || kind == GRID) ? 0.6 : (kind == BLOCK || kind == GHOST) ? 0.08 : 0.0;
    VOut o;
    o.p = corner * (s.rect.zw + pad);
    float sn = sin(s.par.y), cs = cos(s.par.y);
    float2 w = s.rect.xy + float2(cs * o.p.x - sn * o.p.y, sn * o.p.x + cs * o.p.y);
    o.world = w;
    float persp = 1.0;
    if (s.ext.w < 0.5) {
        // Tilt the whole scene as if it hung in front of the camera.
        float z = s.ext.x + w.x * u.mood.x + w.y * u.mood.y;
        persp = 1.0 / max(0.2, 1.0 - z * 0.045);
        w *= persp;
        float rs = sin(u.cam.z), rc = cos(u.cam.z);
        w = float2(rc * w.x - rs * w.y, rs * w.x + rc * w.y) + u.cam.xy;
    }
    o.pos = float4(w * u.view.w * 2.0 / u.view.xy, 0, 1);
    o.half_size = s.rect.zw;
    o.color = s.color;
    o.par = s.par;
    o.ext = s.ext;
    o.kind = kind;
    o.inst_glyph = int(s.par.z);
    return o;
}

static float4 over(float3 c, float a) { return float4(c * a, a); }

static float4 block(VOut in, constant Uniforms &u, texture2d<float> sky) {
    float2 h = in.half_size;
    float unit = min(h.x, h.y), r = unit * 0.3;
    float d = box(in.p, h, r);
    float cover = saturate(0.5 - d / max(fwidth(d), 1e-4));
    // A bevelled edge: the normal leans out near the rim and is flat in the middle.
    float2 q = abs(in.p) - h + r, sg = sign(in.p);
    float2 grad = (q.x > 0.0 && q.y > 0.0) ? normalize(q) * sg : (q.x > q.y ? float2(sg.x, 0) : float2(0, sg.y));
    float t = saturate(-d / (unit * 0.42));
    float lean = (1.0 - t) * (1.0 - t);
    float sn = sin(in.par.y), cs = cos(in.par.y);
    float2 g = float2(cs * grad.x - sn * grad.y, sn * grad.x + cs * grad.y);
    float3 n = normalize(float3(g * lean * 1.5 + in.p / unit * 0.10, 1.0));
    float3 l = normalize(float3(-0.45 + 0.25 * sin(u.view.z * 0.4), 0.8, 0.65));
    float diffuse = saturate(dot(n, l));
    float spec = pow(saturate(dot(n, normalize(l + float3(0, 0, 1)))), 48.0);

    float3 base = in.color.rgb;
    float2 uv = in.pos.xy / u.view.xy + float2(-n.x, n.y) * 0.05;
    float3 behind = sky.sample(smooth_clamp, uv).rgb;
    float3 col = base * (0.06 + 0.40 * diffuse);
    col += behind * (base + 0.08) * 2.5;                                   // tinted glass
    col += base * 0.26 * exp(-dot(in.p, in.p) / (unit * unit) * 2.6);      // lit core
    col += base * 0.50 * smoothstep(unit * 0.16, 0.0, -d);                 // bright rim
    col += mix(base, float3(1), 0.6) * spec * 1.3;
    float sweep = fract((in.world.x + in.world.y * 1.4) * 0.02 - u.view.z * 0.09) - 0.5;
    col += (base + 0.12) * 0.35 * exp(-sweep * sweep * 5000.0);            // passing glint
    float2 to_piece = in.world - u.piece.xy;
    col += u.light.rgb * u.piece.z * 0.30 * exp(-dot(to_piece, to_piece) * 0.16) * (0.4 + lean);
    col *= in.par.z;
    col = mix(col, float3(2.6) + base * 2.0, saturate(in.par.w));
    return over(col, cover * in.color.a);
}

fragment float4 shape_fs(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                         texture2d<float> sky [[texture(0)]], texture2d<float> glyphs [[texture(1)]]) {
    float2 h = in.half_size, p = in.p;
    float3 c = in.color.rgb;
    float alpha = in.color.a;
    switch (in.kind) {
    case GLOW: {
        float r = length(p / h);
        float s = saturate(1.0 - r);
        return float4(c * alpha * s * s * s, 0);
    }
    case BLOCK:
        return block(in, u, sky);
    case SPARK: {
        float2 q = p / h;
        float s = saturate(1.0 - abs(q.y)) * saturate(1.0 - q.x * q.x);
        return float4(c * alpha * s * s, 0);
    }
    case PANEL: {
        float d = box(p, h, in.ext.y);
        float cover = saturate(0.5 - d / max(fwidth(d), 1e-4));
        float2 uv = in.pos.xy / u.view.xy;
        float3 blur = 0;
        for (int i = 0; i < 8; i++) {
            float a = i * 0.785;
            blur += sky.sample(smooth_clamp, uv + float2(cos(a), sin(a)) * 0.012).rgb;
        }
        float3 glass = blur / 8.0 * 0.30 + float3(0.003, 0.004, 0.009);
        glass += c * 0.03 * smoothstep(-h.y, h.y, p.y);
        float line = exp(-abs(d) * 30.0);
        float halo = d > 0.0 ? exp(-d * 6.0) * 0.16 : 0.0;
        float top = 0.55 + 0.45 * p.y / h.y;
        float4 body = over(glass, cover * alpha);
        body.rgb += c * (line * top + halo) * in.par.z;
        return body;
    }
    case GHOST: {
        float d = box(p, h, min(h.x, h.y) * 0.3);
        float w = max(fwidth(d), 1e-4);
        float edge = saturate(0.5 - (abs(d + 0.035) - 0.028) / w);
        float inside = saturate(0.5 - d / w);
        float stripe = 0.5 + 0.5 * sin((in.world.x + in.world.y) * 9.0 - u.view.z * 3.0);
        return float4(c * alpha * (edge * 0.9 + inside * (0.05 + 0.06 * stripe)), edge * 0.2 * alpha);
    }
    case GRID: {
        // The well's cells, lit around the falling piece.
        if (abs(p.x) > h.x || abs(p.y) > h.y) discard_fragment();
        float2 cell = fract(p + h);
        float2 e = min(cell, 1.0 - cell);
        float w = fwidth(p.x) * 1.2;
        float line = max(smoothstep(w, 0.0, e.x), smoothstep(w, 0.0, e.y));
        float dots = smoothstep(0.09, 0.03, length(e));
        float2 q = in.world - u.piece.xy;
        float near = exp(-dot(q, q) * 0.05) * u.piece.z;
        float column = exp(-q.x * q.x * 0.35) * step(q.y, 0.0) * u.piece.z;
        float3 lit = c * 0.035 + u.light.rgb * (near * 0.20 + column * 0.06);
        return float4(lit * line + lit * dots * 2.0 + u.light.rgb * near * 0.020, 0);
    }
    case BEAM: {
        float2 q = p / h;
        float core = exp(-q.y * q.y * 22.0), wide = exp(-q.y * q.y * 4.0) * saturate(1.0 - abs(q.y));
        float ends = smoothstep(1.0, 0.72, abs(q.x));
        float flicker = 0.75 + 0.5 * noise(float2(p.x * 2.5 - u.view.z * 26.0, in.par.z * 40.0));
        return float4((c * wide * 0.7 + mix(c, float3(1), 0.75) * core * 2.4) * ends * flicker * alpha, 0);
    }
    case TRAIL: {
        float up = (p.y + h.y) / (2.0 * h.y);
        float across = 1.0 - pow(abs(p.x / h.x), 4.0);
        float streak = 0.55 + 0.45 * noise(float2(p.x * 14.0 + in.par.z * 9.0, p.y * 0.5));
        return float4(c * alpha * pow(1.0 - up, 1.6) * across * streak, 0);
    }
    case GLYPH: {
        float2 uv = p / h * 0.5 + 0.5;
        uv = (float2(in.inst_glyph % 16, in.inst_glyph / 16) + float2(uv.x, 1.0 - uv.y)) / float2(16, 6);
        float a = glyphs.sample(text_sampler, uv).r;
        return over(c, a * alpha);
    }
    case RING: {
        float r = length(p) / h.x;
        float s = exp(-pow((r - 0.86) * 18.0, 2.0)) + 0.25 * smoothstep(0.3, 0.86, r) * step(r, 0.86);
        return float4(c * alpha * s, 0);
    }
    default:
        return over(c, alpha);
    }
}

// ---- bloom ----

fragment float4 bright_fs(Full in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 px = 1.0 / float2(src.get_width(), src.get_height());
    float3 sum = 0;
    float total = 0;
    for (int i = 0; i < 4; i++) {
        float2 o = float2(i & 1, i >> 1) * 2.0 - 1.0;
        float3 c = min(src.sample(smooth_clamp, in.uv + o * px).rgb, 24.0);
        float w = 1.0 / (1.0 + max3(c.r, c.g, c.b)); // keeps single hot pixels from flickering
        sum += c * w;
        total += w;
    }
    float3 c = sum / total;
    float l = max3(c.r, c.g, c.b);
    return float4(c * smoothstep(0.35, 1.3, l), 1);
}

fragment float4 down_fs(Full in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 px = 1.0 / float2(src.get_width(), src.get_height());
    float3 c = src.sample(smooth_clamp, in.uv).rgb * 4.0;
    for (int i = 0; i < 4; i++) c += src.sample(smooth_clamp, in.uv + (float2(i & 1, i >> 1) * 2.0 - 1.0) * px).rgb;
    return float4(c / 8.0, 1);
}

fragment float4 up_fs(Full in [[stage_in]], texture2d<float> src [[texture(0)]]) {
    float2 px = 1.0 / float2(src.get_width(), src.get_height());
    float3 c = 0;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            c += src.sample(smooth_clamp, in.uv + float2(x, y) * px).rgb * float((2 - abs(x)) * (2 - abs(y)));
    return float4(c / 16.0 * 0.85, 1);
}

// ---- lens and film ----

// Above SDR white the film curve has nothing left to give, so on an HDR display the rest of the
// light goes on top of it, rolling off towards the display's limit. With a headroom of 1 this adds
// nothing, and everything darker than white looks the same on both kinds of display.
static float3 highlights(float3 x, float headroom) {
    float room = max(headroom - 1.0, 0.0);
    return room * (1.0 - exp(-max(x - 1.0, 0.0) * 0.45 / max(room, 1e-3)));
}

static float3 aces(float3 x) { return saturate(x * (2.51 * x + 0.03) / (x * (2.43 * x + 0.59) + 0.14)); }

fragment float4 final_fs(Full in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                         texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]]) {
    float2 units = u.view.xy / u.view.w; // size of the screen in world units
    float2 world = (in.uv - 0.5) * units * float2(1, -1);
    float2 bend = 0;
    float crest = 0;
    for (int i = 0; i < 6; i++) {
        float4 w = u.wave[i];
        if (w.w <= 0.001) continue;
        float2 d = world - w.xy;
        float r = max(length(d), 1e-3);
        float x = (r - w.z) / (0.5 + w.z * 0.12);
        float ring = exp(-x * x) * w.w;
        bend -= d / r * ring * 0.55;
        crest += ring;
    }
    float2 uv = in.uv + bend / units * float2(1, -1);
    float2 out_dir = (in.uv - 0.5);
    float2 split = out_dir * dot(out_dir, out_dir) * (0.006 + u.post.y * 0.022) + bend / units * float2(0.25, -0.25);
    float3 col;
    col.r = scene.sample(smooth_clamp, uv + split).r;
    col.g = scene.sample(smooth_clamp, uv).g;
    col.b = scene.sample(smooth_clamp, uv - split).b;
    col += bloom.sample(smooth_clamp, uv).rgb * (0.075 + 0.03 * u.mood.w);
    col += crest * 0.05 * palette(u.mood.z + 0.2);
    col += u.post.x * float3(0.75, 0.85, 1.0);

    float edge = dot(out_dir, out_dir) * 2.0;
    col *= 1.0 - 0.55 * edge * edge - 0.15 * edge;
    float pulse = 0.6 + 0.4 * sin(u.view.z * 6.0);
    col += float3(0.55, 0.01, 0.03) * u.post.w * pulse * smoothstep(0.15, 0.9, edge);
    col *= u.post.z;
    col = max(col * 1.05, 0.0);
    col = aces(col) + highlights(col, u.light.w);
    col += (hash21(in.pos.xy + fract(u.view.z) * 61.0) - 0.5) * (1.5 / 255.0 + 0.006 * sqrt(max(col, 0.0)));
    return float4(col, 1);
}
