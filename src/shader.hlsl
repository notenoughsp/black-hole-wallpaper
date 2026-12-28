// Black hole and night sky for the desktop.
//
// Units G = c = M = 1. The hole spins with 90 % of the possible speed (Kerr metric), like
// many real ones. Places are given in Boyer-Lindquist coordinates.
//
// The light paths only depend on the pixel, because the camera circles around the
// symmetry axis of the disk. ps_bake solves them once per pixel; ps_scene then only
// looks up the result each frame, which keeps the running cost low.

cbuffer C : register(b0)
{
    float2 Res;       // size of the simulated picture
    float2 SrcTexel;  // texel size of the source texture (bloom passes)
    float2 Shift;     // position of the hole, in tangent units
    float TanX;       // tan(half horizontal field of view)
    float Aspect;     // height / width
    float Incl;       // camera angle from the disk axis
    float Roll;
    float Azimuth;    // camera position around the axis
    float Dim;
    float Gas;        // clock of the gas pattern, one unit = one pattern life
    float Unused;
    float PixAng;     // reference angle of one pixel
    float BloomAmt;
    float Frame;
    float CamR;
    float Lens;       // 1 = black hole, 0 = only the sky
    float SkyGain;    // brightness of clouds and milky way
    float Never;      // always 0. Loop lengths depend on it, otherwise the driver unrolls
    float Yaw;        // everything and needs many seconds for the first start.
    float Gas2;       // the same clock as Gas for the inner disk, where patterns live shorter
    float Pad;        // Yaw: how far a plain sky looks to the side of the hole.
    float4 Meteor;    // start x, y, angle, progress (below 0: none)
    float4 Flare[3];  // hot gas clouds: radius, start angle, age, brightness
};

Texture2D T0 : register(t0);
Texture2D T1 : register(t1);
Texture2D T2 : register(t2);
Texture2D T3 : register(t3);
Texture2D T4 : register(t4);
Texture2D T5 : register(t5);
SamplerState Lin : register(s0);     // clamp
SamplerState Aniso : register(s1);   // wrap
SamplerState Fine : register(s2);    // clamp, for the bent sky

static const float PI = 3.14159265;
static const float TAU = 6.2831853;

static const float SPIN = 0.9;
static const float A2 = SPIN * SPIN;
static const float UMAX = 0.6825;    // 1 / r just outside the horizon (r = 1.436)
static const float RIN = 2.3209;     // last stable orbit, further inside the gas falls in
static const float RMIN = 1.5;       // no light from further inside
static const float ROUT = 22.0;
static const float LIFE = 110.0;     // how long one gas pattern is used
static const float LIFE2 = 30.0;     // the same in the fast inner part
static const float GAIN = 2.55;       // exposure of the disk
static const float HOT = 5400;       // kelvin. Real disks are far hotter and only blue-white.
static const float SLOPE = 14.0;  // limit for grazing light

struct V { float4 pos : SV_Position; float2 uv : TEXCOORD0; };

V vs_full(uint id : SV_VertexID)
{
    V o;
    o.uv = float2((id << 1) & 2, id & 2);
    o.pos = float4(o.uv * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}

// ---------------------------------------------------------------- helpers

float2 octEnc(float3 n)
{
    n /= abs(n.x) + abs(n.y) + abs(n.z);
    float2 s = float2(n.x >= 0 ? 1 : -1, n.y >= 0 ? 1 : -1);
    float2 p = n.z >= 0 ? n.xy : (1 - abs(n.yx)) * s;
    return p * 0.5 + 0.5;
}

float3 octDec(float2 e)
{
    e = e * 2 - 1;
    float3 n = float3(e, 1 - abs(e.x) - abs(e.y));
    float t = saturate(-n.z);
    n.xy += float2(n.x >= 0 ? -t : t, n.y >= 0 ? -t : t);
    return normalize(n);
}

uint4 pcg(uint4 v)
{
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    v ^= v >> 16;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    return v;
}

float4 rnd(int3 c, int seed)
{
    return float4(pcg(uint4(asuint(c), asuint(seed)))) * (1.0 / 4294967296.0);
}

void camRay(float2 uv, out float3 rh, out float3 d)
{
    float2 p = (uv * 2 - 1) * float2(TanX, -TanX * Aspect) - Shift;
    float cy = cos(Yaw), sy = sin(Yaw);
    float3 v = float3(cy * p.x + sy, p.y, cy - sy * p.x);
    float cr = cos(Roll), sr = sin(Roll);
    v.xy = float2(cr * v.x - sr * v.y, sr * v.x + cr * v.y);
    float s = sin(Incl), c = cos(Incl);
    rh = float3(s, 0, c);
    d = normalize(-rh * v.z + v.x * float3(0, 1, 0) + v.y * float3(-c, 0, s));
}

// What stays the same along a light path: xi = angular momentum around the axis, eta = Carter's
// constant, both per energy. n and v: direction and its change, w = change of 1 / r, all
// followed backwards from the camera (an observer who does not turn, at CamR).
void launch(float3 rh, float3 d, out float xi, out float eta, out float3 v, out float w)
{
    float s = rh.x, c = rh.z, r = CamR;
    float3 th = float3(c, 0, -s);
    float sig = r * r + A2 * c * c, D = r * r - 2 * r + A2;
    float M = (r * r + A2) * (r * r + A2) - A2 * D * s * s;
    float gp = sqrt(M / sig) * s, turn = 2 * SPIN * r / M;
    float e = sqrt(sig * D / M) - turn * gp * d.y;
    xi = -gp * d.y / e;
    float tp = -sqrt(sig) * dot(d, th) / e;
    eta = tp * tp + c * c * (xi * xi / (s * s) - A2);
    v = -(tp * th + xi / s * float3(0, 1, 0));
    w = -sqrt(sig * D) * dot(d, rh) / (e * r * r);
}

// About how far a light path passes the edge of the shadow, below 0: it falls in.
float edge(float xi, float eta)
{
    float b2 = eta + xi * xi, K = eta + (xi - SPIN) * (xi - SPIN);
    float u = 2 * (b2 - A2) / (3 * K + sqrt(max(9 * K * K - 8 * A2 * eta * (b2 - A2), 0)));
    return 0.5 * sqrt(b2) * -(1 + u * u * (A2 - b2 + u * (2 * K - A2 * eta * u)));
}

float orbit(float r) { return 1 / (pow(r, 1.5) + SPIN); }    // turning speed of the gas

// How fast the gas falls in, inside the last stable orbit (Mummery and Balbus 2022).
float infall(float r) { return 0.5359 * pow(max(RIN / r - 1, 0), 1.5); }

// Exact Doppler and gravity shift of the light. Gas on a circular orbit, or falling in from
// the last stable one with the energy and angular momentum it had there.
// way = 1 if the light starts outwards, -1 inwards.
float shift(float r, float xi, float eta, float way)
{
    float q = pow(r, -1.5);
    if (r >= RIN) return sqrt(1 - 3 / r + 2 * SPIN * q) / (1 + SPIN * q) / (1 - orbit(r) * xi);
    const float E = 0.84425, L = 2.09978;
    float D = r * r - 2 * r + A2;
    float ut = ((r * r + A2 + 2 * A2 / r) * E - 2 * SPIN * L / r) / D;
    float up = ((1 - 2 / r) * L + 2 * SPIN * E / r) / D;
    float k = r * r + A2 - SPIN * xi;
    float pr = way * sqrt(max(k * k - D * (eta + (xi - SPIN) * (xi - SPIN)), 0)) / D;
    return 1 / max(ut - xi * up + pr * infall(r), 0.05);
}

// Light of a glowing body as our eyes see it, for a temperature in kelvin (6500 = white, 1).
float3 planck(float T)
{
    float x = 1000 / clamp(T, 1100, 40000);
    return exp(float3(4.2841, 4.7320, 5.6561) + x * (float3(-34.1747, -36.0927, -43.8951) + x * (float3(54.3683, 45.5326, 66.0921) + x * (float3(-103.7901, -86.3422, -150.9388) + x * float3(67.8681, 56.2594, 103.0833)))));
}

// Temperature of the disk, 1 at the hottest place (Page and Thorne 1974, for this spin).
float warmth(float r)
{
    float x = max(1 - sqrt(RIN / r), 0);
    return pow(r, -0.75) * sqrt(x + 0.012) * (7.4279 + x * (-10.4022 + x * (14.5588 + x * -8.2261)));
}

// Light of gas with this temperature. The true range from bright to dark is far too big for
// a screen, so it is squeezed like in a photo with several exposures.
float3 glow(float T)
{
    float3 c = planck(T);
    return c * pow(max(dot(c, float3(0.2126, 0.7152, 0.0722)), 1e-7), -0.47);
}

// Hot gas shines less at a flat angle.
float limb(float r, float g, float eta) { return 0.45 + 0.93 * saturate(g * sqrt(max(eta, 0)) / r); }

// ---------------------------------------------------------------- light paths (once)

struct Path
{
    float2 exit;    // direction of the light far away, below 0 if it never escaped
    float4 hit0;    // first crossing of the disk: r, phi, slopes dr/dz and r dphi/dz
    float2 hit1;    // second crossing: r, phi
    float3 late;    // light of the disk from all further crossings
};

// The equations of motion are used in a form without square roots and without poles:
// n = direction (turned back by the dragging of space, psi) and u = 1 / r.
struct Ray { float xi, eta, b2, K, scale; };

float4 pull(float4 p, Ray c)
{
    float z = p.z, u = p.w;
    float4 f;
    f.xyz = float3(0, 0, A2 * z) - (c.b2 + 2 * A2 * z * z) * p.xyz;
    f.w = u * (A2 - c.b2 + u * (3 * c.K - 2 * A2 * c.eta * u));
    return f * c.scale * c.scale;
}

// Change of psi and of the travel time.
float2 drift(float4 p, Ray c)
{
    float u = max(p.w, 0.004), u2 = u * u, D = 1 - 2 * u + A2 * u2;
    float a = SPIN * u * (2 - SPIN * c.xi * u) / D;
    float t = (1 + A2 * u2) * (1 + (A2 - SPIN * c.xi) * u2) / (u2 * D) + SPIN * c.xi - A2 * (1 - p.z * p.z);
    return float2(-a, t) * c.scale;
}

float zero(float x, float v, float a)
{
    float t = -x / v;
    t = -x / (v + 0.5 * a * t);
    return -x / (v + 0.5 * a * t);
}

Path trace(float2 uv)
{
    float3 rh, d, v;
    float w;
    Ray c;
    camRay(uv, rh, d);
    launch(rh, d, c.xi, c.eta, v, w);
    c.b2 = c.eta + c.xi * c.xi;
    c.K = c.eta + (c.xi - SPIN) * (c.xi - SPIN);
    c.scale = 1 / sqrt(c.b2 + 1);
    float4 p = float4(rh, 1 / CamR), m = float4(v, w) * c.scale;
    float2 q = 0;

    Path o;
    o.exit = -1;
    o.hit0 = 0;
    o.hit1 = 0;
    o.late = 0;
    int n = 0;
    bool esc = false;

    [loop] for (int k = 0; k < 900 + (int)Never; k++)
    {
        float h = min(0.03, 0.008 / (abs(m.w) + 1e-4));
        float4 f1 = pull(p, c);
        bool land = false;
        if (p.z * m.z < 0)
        {
            float t = zero(p.z, m.z, f1.z);
            if (t > 0 && t < h) { h = t; land = true; }
        }
        if (m.w < 0)
        {
            float t = -p.w / m.w;
            if (t < h) { h = t; land = false; esc = true; }
        }
        float4 p2 = p + 0.5 * h * m, m2 = m + 0.5 * h * f1, f2 = pull(p2, c);
        float4 p3 = p + 0.5 * h * m2, m3 = m + 0.5 * h * f2, f3 = pull(p3, c);
        float4 p4 = p + h * m3, m4 = m + h * f3, f4 = pull(p4, c);
        q += h / 6 * (drift(p, c) + 2 * drift(p2, c) + 2 * drift(p3, c) + drift(p4, c));
        p += h / 6 * (m + 2 * m2 + 2 * m3 + m4);
        m += h / 6 * (f1 + 2 * f2 + 2 * f3 + f4);
        if (esc || p.w > UMAX) break;
        if (land)
        {
            float t = -p.z / m.z;
            p += t * m;
            p.z = 0;
            float r = 1 / p.w;
            if (r > RMIN && r < ROUT)
            {
                // The light needed longer from some places than from others. Meanwhile the
                // gas moved on: we see it where it was, so its angle gets that much added.
                float phi = atan2(p.y, p.x) + q.x + orbit(r) * (q.y - CamR);
                float2 at = float2(0.01 + 0.99 * (r - RMIN) / (ROUT - RMIN), frac(phi / TAU + 0.5));
                if (n == 0)
                {
                    float ez = abs(m.z) < 1e-4 ? -1e-4 : m.z;
                    float2 sl = float2(-m.w / p.w, p.x * m.y - p.y * m.x + drift(p, c).x) / ez;
                    o.hit0 = float4(at, saturate(sl / (2 * SLOPE) + 0.5));
                }
                else if (n == 1) o.hit1 = at;
                else
                {
                    float g = shift(r, c.xi, c.eta, -1);
                    float fade = smoothstep(RMIN, 1.8, r) * smoothstep(1, 0.6, (r - RIN) / (ROUT - RIN));
                    o.late += 0.55 * pow(0.6, n - 2) * fade * limb(r, g, c.eta) * glow(HOT * warmth(r) * g);
                }
            }
            n++;
        }
    }
    if (esc)
    {
        float s, co;
        sincos(q.x, s, co);
        o.exit = octEnc(normalize(float3(co * p.x - s * p.y, s * p.x + co * p.y, p.z)));
    }
    return o;
}

struct Bake { float2 a : SV_Target0; float4 b : SV_Target1; float4 c : SV_Target2; float4 d : SV_Target3; };

Bake ps_bake(V i)
{
    Path p = trace(i.uv);
    float2 h1 = p.hit1;
    float3 late = p.late;
    float cover = h1.x > 0 ? 1 : 0;
    float spread = 0;

    // Next to the shadow all further images get thinner than a pixel: average them.
    float3 rh, d, v;
    float w, xi, eta;
    camRay(i.uv, rh, d);
    launch(rh, d, xi, eta, v, w);
    float near = edge(xi, eta);
    if (near > -0.45 && near < 0.40)
    {
        float2 sum = 0, first = h1;
        float lo = 1, hi = 0, n = 0, all = 0;
        late = 0;
        [loop] for (int k = 0; k < 64 + (int)Never; k++)
        {
            float2 off = (float2(k & 7, k >> 3) - 3.5) / 2.5;
            float wt = exp(-dot(off, off) * 0.9);
            Path s = trace(i.uv + off / Res);
            all += wt;
            late += wt * min(s.late, 30);
            if (s.hit1.x > 0)
            {
                float2 b = s.hit1;
                if (first.x <= 0) first = b;
                b.y -= round(b.y - first.y);
                sum += wt * b;
                n += wt;
                if (wt > 0.3) { lo = min(lo, b.x); hi = max(hi, b.x); }
            }
        }
        late /= all;
        if (n > 0) h1 = float2(sum.x / n, frac(sum.y / n));
        cover = n / all;
        spread = max(0.45 * (hi - lo), 0.002);    // the rays cover a bit more than two pixels
    }

    Bake o;
    o.a = p.exit;
    o.b = p.hit0;
    o.c = float4(h1, cover, spread);
    o.d = float4(late, 1);
    return o;
}

// ---------------------------------------------------------------- gas pattern (once)

float pgrad(int2 i, int2 per, int seed, float2 o)
{
    float a = rnd(int3(i % per, 0), seed).x * TAU;
    return dot(float2(cos(a), sin(a)), o);
}

// Tileable noise, about -1..1.
float pnoise(float2 p, int2 per, int seed)
{
    float2 c = floor(p), f = p - c;
    float2 u = f * f * f * (f * (f * 6 - 15) + 10);
    int2 i = int2(c);
    float a = lerp(pgrad(i, per, seed, f), pgrad(i + int2(1, 0), per, seed, f - float2(1, 0)), u.x);
    float b = lerp(pgrad(i + int2(0, 1), per, seed, f - float2(0, 1)), pgrad(i + int2(1, 1), per, seed, f - 1), u.x);
    return 1.5 * lerp(a, b, u.y);
}

float pfbm(float2 uv, int2 per, int oct, float gain, int seed)
{
    float v = 0, a = 1, n = 0;
    [loop] for (int i = 0; i < oct + (int)Never; i++)
    {
        v += a * pnoise(uv * per, per, seed + i * 101);
        n += a * a; a *= gain; per *= 2;
    }
    return v / sqrt(n);
}

float pridge(float2 uv, int2 per, int oct, int seed)
{
    float v = 0, a = 1, n = 0, w = 1;
    [loop] for (int i = 0; i < oct + (int)Never; i++)
    {
        float r = saturate(1 - 1.7 * abs(pnoise(uv * per, per, seed + i * 101)));
        r *= r;
        v += a * r * w;
        w = saturate(r * 2);
        n += a; a *= 0.6; per *= 2;
    }
    return v / n;
}

// u runs around the disk, v outwards. x = density, y = glowing threads, z = dark dust.
float4 ps_noise(V i) : SV_Target
{
    float2 uv = i.uv;
    float2 q = uv + float2(pfbm(uv, int2(8, 3), 5, 0.55, 1), pfbm(uv, int2(8, 3), 5, 0.55, 2)) * float2(0.022, 0.050);
    q = frac(q + 2);
    q += float2(pfbm(q, int2(22, 7), 5, 0.55, 3), pfbm(q, int2(22, 7), 5, 0.55, 4)) * float2(0.008, 0.022);
    q = frac(q + 2);

    // Only a little drawn out: the orbits turn these lumps into spiral arms by themselves.
    float streams = pfbm(q, int2(7, 8), 8, 0.62, 11);
    float grooves = pfbm(q, int2(4, 30), 6, 0.64, 12);
    float clumps = pfbm(q, int2(26, 14), 7, 0.62, 13);
    float dens = smoothstep(-0.58, 0.66, 0.66 * streams + 0.30 * grooves + 0.34 * clumps);

    float thread = 0.62 * pridge(q, int2(7, 12), 7, 21) + 0.50 * pridge(q, int2(12, 22), 6, 22);
    thread = smoothstep(0.34, 0.86, thread) * smoothstep(-0.5, 0.5, streams + 0.5 * clumps);

    float dust = smoothstep(0.05, 0.75, 0.7 * pfbm(q, int2(14, 7), 8, 0.62, 31) + 0.45 * pfbm(q, int2(10, 14), 6, 0.6, 32));
    return float4(dens, thread, dust, 1);
}

// ---------------------------------------------------------------- sky (once)

static const float3x3 TURN = { 0.00, 0.80, 0.60, -0.80, 0.36, -0.48, -0.60, -0.48, 0.64 };

// Smooth noise in space, about -1..1.
float noise(float3 p)
{
    float3 c = floor(p), f = p - c;
    float3 u = f * f * f * (f * (f * 6 - 15) + 10);
    int3 i = int3(c);
    float sum = 0;
    [unroll] for (int k = 0; k < 8; k++)
    {
        int3 o = int3(k & 1, (k >> 1) & 1, k >> 2);
        float3 w = lerp(1 - u, u, o);
        sum += w.x * w.y * w.z * dot(rnd(i + o, 0).xyz * 2 - 1, f - o);
    }
    return 1.3 * sum;
}

// Three independent ones at once.
float3 noise3(float3 p)
{
    float3 c = floor(p), f = p - c;
    float3 u = f * f * f * (f * (f * 6 - 15) + 10);
    int3 i = int3(c);
    float3 sum = 0;
    [unroll] for (int k = 0; k < 8; k++)
    {
        int3 o = int3(k & 1, (k >> 1) & 1, k >> 2);
        float3 d = f - o, w = lerp(1 - u, u, o);
        float4 a = rnd(i + o, 1) * 2 - 1, b = rnd(i + o, 2) * 2 - 1;
        sum += w.x * w.y * w.z * float3(dot(a.xyz, d), dot(b.xyz, d), dot(float3(a.w, b.w, a.x * b.y + a.y * b.z), d));
    }
    return 1.3 * sum;
}

float fbm(float3 p, int oct, float gain = 0.52)
{
    float v = 0, a = 1, n = 0;
    [loop] for (int i = 0; i < oct + (int)Never; i++)
    {
        v += a * noise(p);
        n += a * a; a *= gain;
        p = mul(TURN, p) * 2.03 + 3.7;
    }
    return v / sqrt(n);
}

float3 fbm3(float3 p, int oct)
{
    float3 v = 0;
    float a = 1, n = 0;
    [loop] for (int i = 0; i < oct + (int)Never; i++)
    {
        v += a * noise3(p);
        n += a * a; a *= 0.52;
        p = mul(TURN, p) * 2.03 + 3.7;
    }
    return v / sqrt(n);
}

// Net of thin connected folds, 0..1.
float ridged(float3 p, int oct)
{
    float v = 0, a = 1, n = 0, w = 1;
    [loop] for (int i = 0; i < oct + (int)Never; i++)
    {
        float r = saturate(1 - 1.9 * abs(noise(p)));
        r *= r;
        v += a * r * w;
        w = saturate(r * 2);
        n += a; a *= 0.60;
        p = mul(TURN, p) * 2.03 + 3.7;
    }
    return v / n;
}

struct Cloud { float lon; float lat; float size; float seed; float3 wall; float3 inside; float3 rim; };

static const int CLOUDS = 6;
static const Cloud Clouds[CLOUDS] = {
    {  20,   1, 0.42, 11, { 1.00, 0.24, 0.26 }, { 0.22, 0.58, 0.66 }, { 1.00, 0.80, 0.66 } },
    {  82,   8, 0.36, 23, { 0.24, 0.38, 0.85 }, { 0.40, 0.62, 1.00 }, { 0.74, 0.85, 1.00 } },
    { 140,  -1, 0.43, 37, { 0.90, 0.46, 0.18 }, { 0.14, 0.50, 0.56 }, { 1.00, 0.80, 0.52 } },
    { 203,   7, 0.38, 53, { 0.95, 0.22, 0.36 }, { 0.26, 0.54, 0.72 }, { 1.00, 0.72, 0.74 } },
    { 262,   0, 0.42, 71, { 0.66, 0.22, 0.50 }, { 0.22, 0.42, 0.95 }, { 0.84, 0.74, 1.00 } },
    { 322,   6, 0.38, 89, { 1.00, 0.22, 0.16 }, { 0.32, 0.44, 0.66 }, { 1.00, 0.74, 0.54 } },
};

// The milky way: star light in a band, a warm bulge, dark dust in front.
float3 milkyWay(float3 d)
{
    const float3 axis = normalize(float3(0.26, 0.12, 0.96));
    const float3 center = normalize(cross(axis, float3(0.2, 1, 0.1)));
    float3 w = fbm3(d * 1.9 + 3.1, 5);
    float3 p = d + 0.10 * w;
    float lat = dot(p, axis) + 0.03;
    float bulge = smoothstep(0.55, 1.0, dot(normalize(p), center));
    float halo = exp(-lat * lat / (0.040 + 0.03 * bulge));
    float band = exp(-lat * lat / (0.010 + 0.022 * bulge));
    float puffs = smoothstep(-0.60, 0.80, fbm(p * 4.2 + 1.1 * w + 20, 8, 0.60));
    float3 col = halo * float3(0.0085, 0.0140, 0.0330);
    col += band * (0.15 + 0.95 * puffs * puffs) * lerp(float3(0.050, 0.064, 0.105), float3(0.190, 0.128, 0.078), bulge);

    float near = exp(-lat * lat / 0.018), mid = exp(-lat * lat / 0.005);
    float net = ridged(p * 2.9 + 0.8 * fbm3(p * 3.3 + 60, 4), 8);
    float mass = smoothstep(-0.10, 0.75, fbm(p * 4.6 + 1.5 * w + 90, 8));
    float dust = 3.0 * smoothstep(0.30, 0.85, net) * near + 3.0 * mass * mid;
    return col * exp(-dust * float3(0.60, 0.90, 1.30));
}

// How much gas and dust is at a place in a cloud, 0 to 1. The young stars sit at 'star' and
// have blown a bubble around them that is open towards us.
float dense(float3 p, float3 star, float3 mid, float seed, int oct)
{
    float3 q = p + 0.30 * noise3(p * 1.4 + seed) + 0.13 * noise3(p * 3.3 + seed + 9);
    float lumps = fbm(q * 1.8 + seed * 1.7, oct, 0.62);
    float net = ridged(q * 1.5 + seed + 31, min(oct, 6));
    float v = saturate(0.62 - 0.72 * length(q) + 0.80 * lumps + 0.75 * (net - 0.32));
    float3 b = q - star;
    b -= 0.55 * dot(b, mid) * mid;
    return v * v * (3 - 2 * v) * smoothstep(0.22, 0.62, length(b) + 0.26 * lumps);
}

// A cloud of gas in space, with real depth. Where the light of the young stars reaches the
// gas it shines: thin gas in the bubble in one color, the dense walls in another. Dust throws
// shadows, reflects the star light and hides what is behind.
void nebula(inout float3 col, float3 d, Cloud c)
{
    float2 s, k;
    sincos(radians(float2(c.lon, c.lat)), s, k);
    float3 mid = float3(k.y * k.x, k.y * s.x, s.y);
    float3 v = (d - mid) / c.size;
    if (dot(v, v) > 2.4) return;
    const int STEPS = 48;
    const float dz = 2.6 / STEPS;
    float3 star = -0.42 * mid;
    float3 sum = 0, T = 1, at = 0;
    float weight = 1e-4;
    [loop] for (int i = 0; i < STEPS + (int)Never; i++)
    {
        float3 p = v + mid * ((i + 0.5) * dz - 1.3);
        float3 to = p - star;
        float r2 = dot(to, to), n = dense(p, star, mid, c.seed, 7), shade = 0, rim = 0;
        [branch] if (n > 0.004)
        {
            shade = dense(p - to * min(0.12, 0.05 / sqrt(r2 + 1e-4)), star, mid, c.seed, 5);
            rim = saturate(1.6 * (n - shade));               // edge of a dense wall that faces the stars
            [loop] for (int j = 0; j < 3 + (int)Never; j++)
                shade += dense(star + to * (0.80 - 0.26 * j), star, mid, c.seed, 3);
        }
        float lit = exp(-1.25 * shade * sqrt(r2)) / (r2 + 0.060);
        float3 e = c.wall * n * (1 - 0.5 * n) * 4.6 * lit;               // glowing walls
        e += (0.65 * c.wall + 0.35 * c.rim) * rim * 13 * lit;
        e += c.inside * (0.42 * exp(-5.0 * r2) + 2.2 * n * exp(-3.5 * r2)) * lit;    // thin hot gas
        e += (0.4 * c.rim + 0.3 * c.inside) * 0.55 * exp(-26 * r2);      // glare of the stars themselves
        e += c.rim * n * n * 1.0 * lit;                                  // dust in star light
        e += c.wall * n * 0.03;                                          // faint light from outside
        sum += T * e * dz;
        at += T.g * n * p;
        weight += T.g * n;
        T *= exp(-n * 7 * dz * float3(0.72, 1.0, 1.36));
    }
    // Fine threads and dark knots on the surface that we look at.
    float3 q = at / weight;
    q += 0.10 * fbm3(q * 4 + c.seed, 4);
    float fine = smoothstep(-0.75, 0.85, fbm(q * 5 + c.seed, 7, 0.52));
    float thread = ridged(q * 3.2 + c.seed + 13, 6);
    sum *= (0.58 + 0.72 * fine) * (0.82 + 0.75 * thread * thread);
    col = col * T + 0.052 * sum;
}

int cubeFace(float3 d, out float2 q)
{
    float3 a = abs(d);
    if (a.x >= a.y && a.x >= a.z) { q = d.yz / a.x; return d.x > 0 ? 0 : 1; }
    if (a.y >= a.z)               { q = d.xz / a.y; return d.y > 0 ? 2 : 3; }
    q = d.xy / a.z; return d.z > 0 ? 4 : 5;
}

float3 fromFace(float2 q, int face)
{
    float s = (face & 1) ? -1 : 1;
    if (face < 2) return normalize(float3(s, q));
    if (face < 4) return normalize(float3(q.x, s, q.y));
    return normalize(float3(q, s));
}

// Now and then a far galaxy, seen at some angle: a yellow core in a blue-white disk with arms.
float3 galaxies(float3 d, float N, int seed)
{
    float2 q;
    int face = cubeFace(d, q);
    float2 c = floor((q * 0.5 + 0.5) * N);
    float4 h = rnd(int3(c, face), seed), k = rnd(int3(c, face), seed + 1);
    if (h.x > 0.55) return 0;
    float3 m = fromFace((c + 0.3 + 0.4 * h.yz) / N * 2 - 1, face), v = d - m;
    float3 e1 = normalize(cross(m, float3(0.3, 0.9, 0.31))), e2 = cross(m, e1);
    float size = (0.05 + 0.13 * k.x * k.x * k.x) / N;
    float2 p = float2(dot(v, e1), dot(v, e2)) / size, t;
    sincos(k.y * TAU, t.x, t.y);
    p = float2(t.y * p.x - t.x * p.y, (t.x * p.x + t.y * p.y) / lerp(0.22, 0.95, k.z));
    float r = length(p);
    if (r > 6) return 0;
    float arms = 1 + 0.75 * sin(2 * atan2(p.y, p.x) + (k.w > 0.5 ? 5 : -5) * log(r + 0.15)) * smoothstep(0.4, 1.2, r);
    float3 col = float3(1.0, 0.80, 0.58) * 1.6 * exp(-r * 3.2) + float3(0.66, 0.78, 1.0) * 0.34 * arms * exp(-r * 1.25);
    return 0.16 * (0.30 + 0.70 * h.w) * col;
}

// Everything in the sky that is not a single star, as an octahedral map.
float4 ps_sky(V i) : SV_Target
{
    float3 d = octDec(i.uv);
    float3 col = milkyWay(d) + float3(0.0011, 0.0017, 0.0040);
    float veil = exp(-30 * dot(col, float3(0.3, 0.5, 0.2)));
    col += veil * (galaxies(d, 9, 201) + 0.7 * galaxies(d, 26, 211));
    [loop] for (int k = 0; k < CLOUDS + (int)Never; k++) nebula(col, d, Clouds[k]);
    return float4(max(lerp(dot(col, float3(0.25, 0.60, 0.15)), col, 1.08), 0), 1);
}

// ---------------------------------------------------------------- stars

// Colors of real star surfaces from 3000 to 25000 kelvin.
float3 starColor(float h)
{
    float3 c = planck(3000 * pow(8.3, h));
    return c / max(c.r, max(c.g, c.b));
}

// One possible star per cell of a grid on a cube face. q = place on that face, toX and toY turn
// a place in the sky into pixels. However much the hole bends the light, a star stays a point
// and only gets brighter or fainter (gain). foot = angle that one pixel sees.
float3 starLayer(float3 d, float2 q, int face, float N, int seed, float density, float bright, float foot,
                 float3 toX, float3 toY, float gain, float fine)
{
    float2 c = floor((q * 0.5 + 0.5) * N);
    float4 h = rnd(int3(c, face), seed);
    float3 col = 0;
    density = min(density, 0.62);       // fuller, and one would see the grid
    [branch] if (h.x < density)
    {
        float3 dv = d - fromFace((c + 0.10 + 0.8 * h.yz) / N * 2 - 1, face);
        float mag = 1 - h.x / density;
        float m2 = mag * mag, m8 = m2 * m2 * m2 * m2;
        float s = (0.56 + 0.55 * m8) * fine;
        float2 p = float2(dot(dv, toX), dot(dv, toY)) / s;
        float fade = saturate(2 - s * foot * N * 5);         // too close together: let them vanish
        float I = bright * (0.10 + 0.35 * m2 + 2.3 * m8 * m2 * m2) * gain;
        col = starColor(h.w) * I * fade * exp(-dot(p, p));
    }
    return col;
}

// A few bright stars with a halo and fine rays, always upright on the screen.
float3 heroStars(float3 d, float2 q, int face, float3 dx, float3 dy, float xx, float yy, float xy, float det, float stretch)
{
    const float N = 7;
    float2 c = floor((q * 0.5 + 0.5) * N);
    float4 h = rnd(int3(c, face), 77);
    if (h.x > 0.60) return 0;
    float3 dv = d - fromFace((c + 0.3 + 0.4 * h.yz) / N * 2 - 1, face);
    // Offset from the star in pixels, in units that do not depend on the resolution.
    float a = dot(dv, dx), b = dot(dv, dy);
    float unit = sqrt(sqrt(det)) / PixAng;
    float2 p = float2(yy * a - xy * b, xx * b - xy * a) / det * min(unit, 1.5);
    float calm = smoothstep(0.35, 0.7, unit) * smoothstep(2.2, 1.3, unit);    // not where light is bent a lot
    float r = length(p);
    if (r > 110) return 0;
    float mag = 1 - h.x / 0.60;
    float size = 0.40 + 0.95 * mag * mag;
    float core = exp(-r * r / (2.4 * size));
    float halo = 0.050 / (1 + pow(r / (3.2 * size), 2.1));
    float2 k = abs(p);
    float len = 17 * size;
    float rays = exp(-k.y * k.y * 0.9) * exp(-k.x / len) + exp(-k.x * k.x * 0.9) * exp(-k.y / len);
    rays *= 1 - smoothstep(1.35, 1.9, stretch);    // bent rays look like hooks
    float3 col = starColor(h.w);
    return (lerp(col, 1, 0.5) * 3.4 * core + col * (halo + 0.26 * rays)) * size * calm * smoothstep(110, 60, r);
}

// e = direction of the light far away, ex and ey = its change to the next pixels, far = 0 right
// next to the shadow, where the whole sky repeats itself within a pixel
float3 skyLight(float3 e, float3 ex, float3 ey, float far)
{
    float s, c;
    sincos(Azimuth, s, c);
    float3x3 turn = { c, -s, 0, s, c, 0, 0, 0, 1 };
    float3 d = mul(turn, e), dx = mul(turn, ex), dy = mul(turn, ey);

    // How much the hole enlarges and stretches this spot of the sky.
    float xx = dot(dx, dx), yy = dot(dy, dy), xy = dot(dx, dy);
    float det = max(xx * yy - xy * xy, 1e-22);
    float mid = 0.5 * (xx + yy), dif = sqrt(max(mid * mid - det, 0));
    float big = sqrt(mid + dif), small = sqrt(max(det / (mid + dif), 1e-18));
    float stretch = big / small;

    // Next to the hole a pixel sees a long thin piece of the sky. The map folds at some places
    // behind the camera, so take the smaller step of both sides.
    float2 at = octEnc(d), g1 = octEnc(d + dx) - at, g2 = at - octEnc(d - dx);
    float2 gx = dot(g1, g1) < dot(g2, g2) ? g1 : g2;
    g1 = octEnc(d + dy) - at; g2 = at - octEnc(d - dy);
    float2 gy = dot(g1, g1) < dot(g2, g2) ? g1 : g2;
    float3 col = T4.SampleGrad(Fine, at, gx, gy).rgb;

    // More and more faint stars where the milky way is bright.
    float3 wide = T4.SampleLevel(Lin, octEnc(d), 6).rgb;
    float rich = saturate(dot(0.6 * col + 0.4 * wide, float3(0.3, 0.5, 0.2)) * 16);
    float nest = 0;
    [unroll] for (int k = 0; k < CLOUDS; k++)
    {
        float2 si, co;
        sincos(radians(float2(Clouds[k].lon, Clouds[k].lat)), si, co);
        float3 v = (d - float3(co.y * co.x, co.y * si.x, si.y)) / Clouds[k].size;
        nest += exp(-dot(v, v) * 5);
    }
    float2 q;
    int face = cubeFace(d, q);
    float3 toX = (yy * dx - xy * dy) / det, toY = (xx * dy - xy * dx) / det;
    float fine = max(Res.x / 2560, 1);
    float gain = clamp(PixAng * PixAng / (fine * fine * sqrt(det)), 0, 5);
    float3 st = starLayer(d, q, face, 19, 1, 0.55, 1.70, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 58, 2, 0.22 + 0.30 * rich + 0.45 * nest, 0.62 * (1 + 0.5 * nest), big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 140, 3, 0.12 + 0.50 * rich + 0.35 * nest, 0.30 * (1 + 0.5 * nest), big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 300, 4, 0.06 + 0.80 * rich, 0.150, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 540, 5, 0.02 + 0.95 * rich, 0.080, big, toX, toY, gain, fine);
    st *= 1 - smoothstep(8, 22, stretch);
    st += heroStars(d, q, face, dx, dy, xx, yy, xy, det, stretch);
    return col * SkyGain + st * far;
}

// ---------------------------------------------------------------- disk

// Gas pattern at one place. It is carried along by the orbits. Two copies of different
// age fade into each other, at every radius at another moment, so that the winding up
// never shows and the disk never changes as a whole.
float3 gasAt(float r, float phi, float2 dr, float2 dphi, float blur)
{
    const float3 mean = float3(0.52, 0.16, 0.36);
    float lr = log(r), om = orbit(r);
    float slip = 1.5 * om / (1 + SPIN * pow(r, -1.5));
    float outside = smoothstep(4.6, 6.4, r);
    float3 sum = 0;
    float norm = 0;
    [unroll] for (int k = 0; k < 4; k++)
    {
        float share = k < 2 ? outside : 1 - outside, life = k < 2 ? LIFE : LIFE2;
        [branch] if (share > 0)
        {
            float x = (k < 2 ? Gas : Gas2) + 0.5 * (k & 1) + 0.45 * lr;
            float n = floor(x), p = x - n, age = p * life;
            float w = (1 - abs(2 * p - 1)) * share;
            n = fmod(n, 64) + (k < 2 ? 0 : 7);
            float2 uv = float2(phi - om * age / TAU + frac(n * 0.618034 + k * 0.37), lr * 0.62 + frac(n * 0.414214 + k * 0.53));
            // Derivatives by hand: phi wraps around and the hits jump at the disk edges.
            float du = (slip * age - om * 0.45 * life) / (r * TAU);
            float2 gx = float2(dphi.x + du * dr.x, 0.62 * dr.x / r);
            float2 gy = float2(dphi.y + du * dr.y, 0.62 * dr.y / r);
            gy.y += (gy.y < 0 ? -1 : 1) * blur;
            sum += w * (T3.SampleGrad(Aniso, uv, clamp(1.3 * gx, -0.05, 0.05), clamp(1.3 * gy, -0.05, 0.05)).xyz - mean);
            norm += w * w;
        }
    }
    return saturate(mean + sum / sqrt(max(norm, 1e-4)));
}

// Hot clouds that flare up, get drawn out by the orbits and fade.
float flares(float r, float phi)
{
    float v = 0;
    [unroll] for (int k = 0; k < 3; k++)
    {
        float4 s = Flare[k];
        float q = phi - s.y - orbit(r) * s.z / TAU;
        q -= round(q);
        float2 e = float2((r - s.x) / (0.10 * s.x), q * TAU / 0.22);
        v += s.w * exp(-dot(e, e));
    }
    return v;
}

// Light (rgb) and opacity (a) of the gas. z = height above the middle, -1..1.
// xi, eta: see launch, way: see shift.
float4 gasLook(float r, float3 n, float hot, float z, float xi, float eta, float way)
{
    float y = saturate((r - RIN) / (ROUT - RIN));
    float inner = smoothstep(RMIN, 1.75, r) / (1 + 12 * infall(r));    // falling gas is thin
    float outer = smoothstep(1.0, 0.15, y + 0.38 * (0.45 - n.x)) * smoothstep(0.97, 0.70, y);
    float g = shift(r, xi, eta, way);
    float T = HOT * warmth(r) * g * (0.90 + 0.14 * n.x + 0.24 * n.y + 0.22 * hot - 0.08 * z * z);
    float much = (0.16 + 0.84 * n.x + 1.1 * n.y) * (1 - 0.6 * n.z) + 1.2 * hot;
    float3 c = GAIN * glow(T) * much * limb(r, g, eta) * inner;
    return float4(c, inner * sqrt(outer) * (0.55 + 0.95 * n.x + 0.6 * n.z + hot));
}

// The disk seen directly: a sharp layer in the middle, wrapped in thin glowing haze
// that has real height, so it hides and lights what lies behind it.
// Returns light (rgb) and how much of the background still shines through (a).
float4 frontDisk(float4 h, float2 hx, float2 hy, float xi, float eta)
{
    if (h.x <= 0) return float4(0, 0, 0, 1);
    float r0 = RMIN + (h.x - 0.01) / 0.99 * (ROUT - RMIN);
    float phi0 = h.y + Azimuth / TAU;
    float2 dr = float2(hx.x, hy.x) * (ROUT - RMIN);
    float2 dphi = float2(hx.y, hy.y);
    dphi -= round(dphi);
    float2 slope = (h.zw * 2 - 1) * SLOPE;
    float path = min(length(float3(slope, 1)), 8);
    float hot = flares(r0, phi0), way = slope.x < 0 ? -1 : 1;

    float H = 0.045 * r0;
    const int N = 6;                // steps from the top down to the middle
    float blur = max(abs(slope.x) * H / N / r0, 0.02) * 0.62;
    float3 col = 0;
    float T = 1;
    [loop] for (int k = 0; k < N; k++)
    {
        float z = 1 - (k + 0.5) / N;
        float r = clamp(r0 + slope.x * z * H, RMIN, ROUT);
        float phi = phi0 + slope.y * z * H / (r0 * TAU);
        float3 n = gasAt(r, phi, dr, dphi, blur);
        float4 s = gasLook(r, n, hot, z, xi, eta, way);
        float op = 1 - exp(-0.55 * s.a * n.x * exp(-3.5 * z * z) * path / N);
        col += T * op * s.rgb * 0.9;
        T *= 1 - op;
    }
    float3 n = gasAt(r0, phi0, dr, dphi, 0);
    float4 s = gasLook(r0, n, hot, 0, xi, eta, way);
    float op = 1 - exp(-3.0 * s.a * min(path, 2.5));
    col += T * op * s.rgb;
    T *= 1 - op;
    return float4(col, T);
}

// The disk seen around the back of the hole. Thin is enough here.
float4 backDisk(float r, float phi, float2 dr, float2 dphi, float xi, float eta)
{
    float3 n = gasAt(r, phi, dr, dphi, 0);
    float4 s = gasLook(r, n, flares(r, phi), 0, xi, eta, -1);
    float op = 1 - exp(-2.2 * s.a);
    return float4(s.rgb * op, op);
}

// Change from this pixel to the next one, read from the neighbors. ddx and ddy must not be used
// for this: the compiler moves them into branches that a neighbor may skip, and then they are
// random and show up as bright dots.
float2 toNext(Texture2D t, int3 p, int3 o, float2 here)
{
    float2 a = t.Load(p + o).xy, b = t.Load(p - o).xy;
    return a.x > 0 ? a - here : b.x > 0 ? here - b : 0;
}

float3 turnToNext(int3 p, int3 o, float3 here)
{
    float2 a = T0.Load(p + o).xy, b = T0.Load(p - o).xy;
    return a.x > 0 ? octDec(a) - here : b.x > 0 ? here - octDec(b) : 0;
}

float4 ps_scene(V i) : SV_Target
{
    float3 rh, d;
    camRay(i.uv, rh, d);
    int3 p = int3(i.pos.xy, 0);
    float2 exit = T0.Load(p).xy;
    float4 h0 = T1.Load(p), h1 = T2.Load(p);
    bool hole = Lens > 0;
    bool open = !hole || exit.x >= 0;
    float3 e = hole ? octDec(max(exit, 0)) : d;
    const int3 X = int3(1, 0, 0), Y = int3(0, 1, 0);
    float3 ex = ddx(d), ey = ddy(d);
    if (hole) { ex = turnToNext(p, X, e); ey = turnToNext(p, Y, e); }
    float2 ax = toNext(T1, p, X, h0.xy), ay = toNext(T1, p, Y, h0.xy);
    float2 bx = toNext(T2, p, X, h1.xy), by = toNext(T2, p, Y, h1.xy);

    float3 col = 0;
    float T = 1, far = 1;
    [branch] if (hole)
    {
        float xi, eta, w;
        float3 v;
        launch(rh, d, xi, eta, v, w);
        far = smoothstep(0.35, 0.9, edge(xi, eta));

        float4 f = frontDisk(h0, ax, ay, xi, eta);
        col = f.rgb;
        T = f.a;

        [branch] if (h1.x > 0 && T > 0.003)
        {
            float phi = h1.y + Azimuth / TAU;
            float4 s = 0;
            float span = min(h1.w > 0 ? h1.w : length(float2(bx.x, by.x)), 0.05);
            if (span > 0.003)
            {
                // One pixel sees a whole range of radii here: add them up.
                float turn = PixAng * CamR / (TAU * 5.5);
                [loop] for (int k = 0; k < 6; k++)
                {
                    float x = clamp(h1.x + span * ((k + 0.5) / 6 - 0.5), 0.0101, 1);
                    float r = RMIN + (x - 0.01) / 0.99 * (ROUT - RMIN);
                    s += backDisk(r, phi, float2(span / 6 * (ROUT - RMIN), 0), float2(0, turn), xi, eta) / 6;
                }
            }
            else
            {
                float r = RMIN + (h1.x - 0.01) / 0.99 * (ROUT - RMIN);
                by.y -= round(by.y);
                bx.y -= round(bx.y);
                s = backDisk(r, phi, float2(bx.x, by.x) * (ROUT - RMIN), float2(bx.y, by.y), xi, eta);
            }
            s *= h1.z;
            col += T * s.rgb;
            T *= 1 - s.a;
        }

        // All further images of the disk pile up in a hair-thin ring around the shadow.
        col += T * GAIN * T5.Load(p).rgb;
    }

    [branch] if (open && T > 0.003) col += T * skyLight(e, ex, ey, far);

    if (!hole && Meteor.w >= 0)
    {
        float2 q = (i.uv * 2 - 1) * float2(1, -Aspect);
        float2 dir = float2(cos(Meteor.z), sin(Meteor.z));
        float2 rel = q - Meteor.xy - dir * Meteor.w * 0.62;
        float along = dot(rel, dir), across = dot(rel, float2(-dir.y, dir.x));
        float tail = along < 0 ? exp(along / 0.075) : exp(-along * along / 0.0000025);
        float wd = 0.0011 * (0.35 + 0.65 * tail);
        float glow = exp(-across * across / (wd * wd)) + 0.05 * exp(-abs(across) / 0.006);
        col += float3(0.75, 0.92, 1.15) * 2.4 * tail * glow * sin(PI * Meteor.w);
    }

    // The target only keeps 5 to 6 bits per color: a little noise hides the steps.
    float n = frac(52.9829189 * frac(dot(i.pos.xy, float2(0.06711056, 0.00583715))));
    return float4(min(col * (1 + (n - 0.5) / 40), 60), 1);
}

// ---------------------------------------------------------------- glow and film

float4 ps_down(V i) : SV_Target
{
    float2 t = SrcTexel;
    float3 c = 0.5 * T0.SampleLevel(Lin, i.uv, 0).rgb;
    c += 0.125 * T0.SampleLevel(Lin, i.uv + float2(-t.x, -t.y), 0).rgb;
    c += 0.125 * T0.SampleLevel(Lin, i.uv + float2(t.x, -t.y), 0).rgb;
    c += 0.125 * T0.SampleLevel(Lin, i.uv + float2(-t.x, t.y), 0).rgb;
    c += 0.125 * T0.SampleLevel(Lin, i.uv + float2(t.x, t.y), 0).rgb;
    return float4(c, 1);
}

float4 ps_up(V i) : SV_Target
{
    float3 c = 0;
    [unroll] for (int y = -1; y <= 1; y++)
        [unroll] for (int x = -1; x <= 1; x++)
            c += (2 - abs(x)) * (2 - abs(y)) / 16.0 * T0.SampleLevel(Lin, i.uv + float2(x, y) * SrcTexel, 0).rgb;
    return float4(c * BloomAmt, 1);
}

float3 filmic(float3 c) { return saturate(c * (2.51 * c + 0.03) / (c * (2.43 * c + 0.59) + 0.14)); }

float4 ps_final(V i) : SV_Target
{
    float3 c = T0.SampleLevel(Lin, i.uv, 0).rgb + BloomAmt * T1.SampleLevel(Lin, i.uv, 0).rgb;
    float2 q = i.uv - 0.5;
    c *= Dim * (1 - 0.6 * dot(q, q));
    // Per channel the highlights turn white, by brightness they keep their color: mix.
    float l = max(max(c.r, max(c.g, c.b)), 1e-5);
    c = lerp(filmic(c), c / l * filmic(l.xxx).x, 0.50);
    c = pow(saturate(c), 1 / 2.2);
    float n = frac(52.9829189 * frac(dot(i.pos.xy + 5.588 * fmod(Frame, 64), float2(0.06711056, 0.00583715))));
    return float4(c + (n - 0.5) / 255, 1);
}
