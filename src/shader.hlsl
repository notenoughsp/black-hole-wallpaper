// Black hole and night sky for the desktop.
//
// Units G = c = M = 1. The hole spins with 90 % of the possible speed (Kerr metric), like
// many real ones. Places are given in Boyer-Lindquist coordinates.
//
// The camera circles around the symmetry axis of the disk, which does not change the light paths,
// and floats very slowly up and down. ps_bake solves them pixel by pixel for a camera position
// every few seconds, a few rows per frame; ps_scene then only looks up the results of the
// position before and after the current moment, which keeps the running cost low.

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
    float Step;       // number of the pass while the gas gets stirred
    float PixAng;     // reference angle of one pixel
    float BloomAmt;
    float Frame;
    float CamR;
    float Lens;       // 1 = black hole, 0 = only the sky
    float SkyGain;    // brightness of clouds and milky way
    float Never;      // always 0. Loop lengths depend on it, otherwise the driver unrolls
    float Yaw;        // everything (Yaw: how far a plain sky looks to the side of the hole).
    float Gas2;       // the same clock as Gas for the inner disk, where patterns live shorter
    float Mix;        // how far the camera is between the two solved positions
    float4 Meteor;    // start x, y, angle, progress (below 0: none)
    float4 Flare[3];  // hot gas clouds: radius, start angle, age, brightness
};

Texture2D T0 : register(t0);
Texture2D T1 : register(t1);
Texture2D T2 : register(t2);
Texture2D T3 : register(t3);
Texture2D T4 : register(t4);
Texture2D T5 : register(t5);
Texture2D T6 : register(t6);
Texture2D T7 : register(t7);
Texture2D T8 : register(t8);         // T8 to T11 are for the next camera position
Texture2D T9 : register(t9);         // what T0, T1, T2 and T5 are for the last one
Texture2D T10 : register(t10);
Texture2D T11 : register(t11);
SamplerState Lin : register(s0);     // clamp
SamplerState Aniso : register(s1);   // wrap
SamplerState Fine : register(s2);    // clamp, for the bent sky
SamplerState Ring : register(s3);    // wraps around the disk, clamps at its edges

static const float PI = 3.14159265;
static const float TAU = 6.2831853;

static const float SPIN = 0.9;
static const float A2 = SPIN * SPIN;
static const float UMAX = 0.6825;    // 1 / r just outside the horizon (r = 1.436)
static const float RIN = 2.3209;     // last stable orbit, further inside the gas falls in
static const float RMIN = 1.5;       // no light from further inside
static const float ROUT = 22.0;
static const float RMAP = 27.0;      // light paths and gas are known up to here
static const float LIFE = 110.0;     // how long one gas pattern is used
static const float LIFE2 = 30.0;     // the same in the fast inner part
static const float GAIN = 2.35;       // exposure of the disk
static const float HOT = 5400;       // kelvin. Real disks are far hotter and only blue-white.
static const float WIND = 1.15;      // tiles of the gas pattern per factor e in radius
static const float KAPPA = 2.6;      // how opaque the gas is
static const float WOUND = 2.0;      // how much the orbits have already wound it up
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

float radiusOf(float x) { return RMIN + (x - 0.01) / 0.99 * (RMAP - RMIN); }    // of a stored place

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
    return c * pow(max(dot(c, float3(0.2126, 0.7152, 0.0722)), 1e-7), -0.42);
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
            if (r > RMIN && r < RMAP)
            {
                // The light needed longer from some places than from others. Meanwhile the
                // gas moved on: we see it where it was, so its angle gets that much added.
                float phi = atan2(p.y, p.x) + q.x + orbit(r) * (q.y - CamR);
                float2 at = float2(0.01 + 0.99 * (r - RMIN) / (RMAP - RMIN), frac(phi / TAU + 0.5));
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

// The gas is really stirred: lumps of it are carried along by whirls of many sizes until they
// are drawn out into the threads and folds of turbulence. One tile reaches once around the disk
// (x) and by a factor of 2.4 outwards (y). The four channels are four heights in the disk.

// Whirls: speed along x and y, twice. It comes from a stream function, so nothing piles up.
float4 ps_flow(V i) : SV_Target
{
    const float e = 1.0 / 2048;
    float2 uv = i.uv + 1, ex = float2(e, 0), ey = float2(0, e);
    float4 f;
    f.x = pfbm(uv + ey, int2(12, 3), 2, 0.45, 71) - pfbm(uv - ey, int2(12, 3), 2, 0.45, 71);
    f.y = pfbm(uv - ex, int2(12, 3), 2, 0.45, 71) - pfbm(uv + ex, int2(12, 3), 2, 0.45, 71);
    f.z = pfbm(uv + ey, int2(12, 3), 2, 0.45, 83) - pfbm(uv - ey, int2(12, 3), 2, 0.45, 83);
    f.w = pfbm(uv - ex, int2(12, 3), 2, 0.45, 83) - pfbm(uv + ex, int2(12, 3), 2, 0.45, 83);
    return f * float4(1, 0.25, 1, 0.25) * 100;
}

// The lumps before the stirring: noise in space, cut at four heights.
float4 ps_lumps(V i) : SV_Target
{
    float4 v = 0;
    float a = 1, n = 0;
    int2 per = int2(14, 6);
    [loop] for (int o = 0; o < 6 + (int)Never; o++)
    {
        float2 p = i.uv * per, c = floor(p), f = p - c, u = f * f * f * (f * (f * 6 - 15) + 10);
        float4 z = 0.04 * per.y * float4(0, 1, 2, 3) + 0.37 * o, cz = floor(z), fz = z - cz;
        float4 uz = fz * fz * fz * (fz * (fz * 6 - 15) + 10);
        [loop] for (int k = 0; k < 4; k++)
        {
            int2 e = int2(k & 1, k >> 1);
            int2 at = (int2(c) + e) % per;
            float2 w = lerp(1 - u, u, e);
            [unroll] for (int h = 0; h < 4; h++)
            {
                float3 g0 = rnd(int3(at, cz[h]), 11 + o).xyz * 2 - 1, g1 = rnd(int3(at, cz[h] + 1), 11 + o).xyz * 2 - 1;
                v[h] += a * w.x * w.y * lerp(dot(g0, float3(f - e, fz[h])), dot(g1, float3(f - e, fz[h] - 1)), uz[h]);
            }
        }
        n += a * a; a *= 0.55; per *= 2;
    }
    return saturate(0.5 + 1.0 * v / sqrt(n));
}

float2 whirls(float2 uv, int height)
{
    float2 v = 0;
    float a = 1, f = 1;
    [unroll] for (int k = 0; k < 4; k++)
    {
        // Every size drifts on its own, so the whirls keep changing. The big ones reach through
        // the whole disk, the small ones are different at every height.
        float2 at = uv * f + float2(0.37, 0.21) * k + float2(0.031, 0.083) * height * k * k + Step * float2(0.0021, k & 1 ? -0.0043 : 0.0037);
        float4 w = T1.SampleLevel(Aniso, at, 0);
        v += a * (k & 1 ? w.zw : w.xy);
        a *= 0.72; f *= 2;
    }
    return v * float2(0.25, 1);
}

// Sharp interpolation (Catmull-Rom), otherwise the threads would melt away.
float4 crisp(Texture2D t, float2 uv)
{
    float2 size;
    t.GetDimensions(size.x, size.y);
    float2 p = uv * size, c = floor(p - 0.5) + 0.5, f = p - c;
    float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
    float2 m = w1 + w2, a = (c - 1) / size, b = (c + w2 / m) / size, d = (c + 2) / size;
    float4 v = t.SampleLevel(Aniso, b, 0) * m.x * m.y;
    v += t.SampleLevel(Aniso, float2(a.x, b.y), 0) * w0.x * m.y + t.SampleLevel(Aniso, float2(d.x, b.y), 0) * w3.x * m.y;
    v += t.SampleLevel(Aniso, float2(b.x, a.y), 0) * m.x * w0.y + t.SampleLevel(Aniso, float2(b.x, d.y), 0) * m.x * w3.y;
    return v / (m.x * m.y + (w0.x + w3.x) * m.y + m.x * (w0.y + w3.y));
}

float4 ps_stir(V i) : SV_Target
{
    const float h = 0.0042;
    float4 gas = 0;
    [unroll] for (int k = 0; k < 4; k++)
    {
        float2 v = whirls(i.uv, k);
        v = whirls(i.uv - 0.5 * h * v, k);
        float2 from = i.uv - h * v;
        gas[k] = saturate(lerp(crisp(T0, from), T0.SampleLevel(Aniso, from, 0), 0.15)[k]);
    }
    // A little fresh gas all the time keeps the contrast.
    return lerp(gas, T2.SampleLevel(Aniso, i.uv + Step * float2(0.0113, 0.0271), 0), 0.008);
}

// Density at the four heights, with thin sheets where gas got pressed together.
float4 ps_noise(V i) : SV_Target
{
    const float2 e = float2(1.0 / 4096, 1.0 / 1024);
    float4 gas = T0.SampleLevel(Aniso, i.uv, 0);
    float4 gx = T0.SampleLevel(Aniso, i.uv + float2(e.x, 0), 0) - T0.SampleLevel(Aniso, i.uv - float2(e.x, 0), 0);
    float4 gy = T0.SampleLevel(Aniso, i.uv + float2(0, e.y), 0) - T0.SampleLevel(Aniso, i.uv - float2(0, e.y), 0);
    float4 wide = 0.030 + 0.8 * sqrt(gx * gx + gy * gy);
    float4 at = (gas - 0.56) / wide;
    float4 sheet = exp(-at * at) * 0.030 / wide * (1 + 12 * (wide - 0.030));
    float4 body = smoothstep(0.18, 0.88, gas);
    return saturate(0.70 * body + 0.45 * sheet * smoothstep(0.0, 0.5, T0.SampleLevel(Aniso, i.uv + 0.31, 4)));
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

// The sky is that of a planet in a galaxy like ours: 8.2 kiloparsecs from its center, in the
// middle of the dust. IN points to the center, UP is the axis of the galaxy.
static const float3 IN = { 0.8660, -0.5, 0 };
static const float3 UP = { 0.0782, 0.1355, 0.9877 };
static const float3 ALONG = { 0.4939, 0.8554, -0.1564 };

// Noise with as many octaves as one can see, the last one fades in.
float fbmTo(float3 p, float oct, float gain)
{
    float v = 0, a = 1, n = 0;
    [loop] for (int i = 0; i < (int)ceil(oct) + (int)Never; i++)
    {
        v += a * saturate(oct - i) * noise(p);
        n += a * a; a *= gain;
        p = mul(TURN, p) * 2.03 + 3.7;
    }
    return v / sqrt(n);
}

// The milky way. The light of all its stars is added up along the line of sight, through clouds
// of dust that dim it and turn it red.
float3 milkyWay(float3 d)
{
    const float SEEN = TAU / 16384;                     // angle that one texel sees
    float3 v = float3(dot(d, IN), dot(d, ALONG), dot(d, UP));
    float3 sum = 0, T = 1;
    float s = 0.05;
    [loop] for (int k = 0; k < 60 + (int)Never; k++)
    {
        float ds = 0.105 * s, at = s + 0.5 * ds;
        s += ds;
        float3 p = v * at;
        float2 c = float2(8.2 - p.x, -p.y);
        float R = length(c), z = abs(p.z + 0.02);
        if (z > 3 || R > 16) break;
        // Stars: the flat disk, the long bar in the middle, young blue ones in the spiral arms
        float many = exp((8.2 - max(R, 1.5)) / (R < 8.2 ? 2.6 : 4.0));
        float3 q = float3(0.891 * c.x - 0.454 * c.y, 0.454 * c.x + 0.891 * c.y, z) / float3(1.9, 0.75, 0.50);
        float bar = 75 * exp(-1.6 * pow(dot(q, q), 0.6));
        float arm = 0.5 + 0.5 * cos(4 * (atan2(c.y, c.x) - log(R / 8.2) / 0.222) + 0.9);
        arm = arm * arm * arm * smoothstep(2.5, 4.0, R);
        float oct = clamp(log2(0.5 / (SEEN * at * 5.0)), 2, 10);
        float puffs = max(0.75 + 1.7 * fbmTo(p * 1.6 + 7, min(oct, 6), 0.58), 0.10);
        float3 light = many * (0.62 * (exp(-z / 0.26) + 0.02 * exp(-z / 0.9)) * float3(0.98, 0.90, 0.80) + 4.6 * arm * exp(-z / 0.11) * float3(0.74, 0.86, 1.15));
        light = (light + bar * float3(1.0, 0.82, 0.60)) * puffs * smoothstep(0.05, 0.9, at);     // near stars are drawn one by one
        // Dust: thin threads and sheets, mostly close to the plane
        float flat = exp((8.2 - max(R, 3.2)) / 3.2) * exp(-z / 0.095) * (0.5 + 1.1 * arm) * smoothstep(0.06, 0.16, at);
        float dust = 0;
        [branch] if (flat > 0.01)
        {
            float3 w = p * 5.0;
            w += 0.55 * noise3(w * 0.7 + 3) + 0.22 * noise3(w * 1.9 + 11);
            float n = fbmTo(w, oct, 0.60) + 0.75 * (ridged(w * 0.8 + 21, (int)min(oct, 7)) - 0.33);
            dust = flat * (0.08 + 13.0 * pow(saturate(0.40 + 0.62 * n), 5));
            // Glowing hydrogen where young stars are born
            float born = saturate(fbmTo(w * 1.7 + 50, min(oct, 7), 0.55) + 0.55 * arm - 0.95) * smoothstep(0.5, 1.3, at);
            light += 1100 * born * born * exp((8.2 - R) / 3 - z / 0.05) * lerp(float3(1.0, 0.20, 0.26), float3(1.0, 0.50, 0.52), saturate(3 * born));
        }
        float3 t = exp(-1.55 * dust * ds * float3(0.75, 1.0, 1.32));
        sum += T * light * ds * (0.5 + 0.5 * t);
        T *= t;
    }
    // Bring out the faint parts, like in every photo of the night sky.
    sum *= 0.0165;
    float l = dot(sum, float3(0.3, 0.5, 0.2));
    return 1.0 * sum * max(1 - 0.0036 / l, 0) * pow(l + 0.01, -0.20);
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
    if (h.x > 0.05) return 0;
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
    float3 col = milkyWay(d);
    // Too many stars to see each of them: they make the light grainy.
    float grain = -log(max(rnd(int3(i.uv * 8192, 0), 7).x, 0.01));
    col = col * lerp(1, grain, 0.22) + float3(0.0008, 0.0011, 0.0019);
    float veil = exp(-30 * dot(col, float3(0.3, 0.5, 0.2)));
    col += veil * (galaxies(d, 9, 201) + 0.7 * galaxies(d, 26, 211));
return float4(max(lerp(dot(col, float3(0.25, 0.60, 0.15)), col, 1.30), 0), 1);
}

float4 ps_half(V i) : SV_Target { return T0.SampleLevel(Lin, i.uv, 0); }

// Packs 4 x 4 texels into 16 bytes (format BC6H, mode 11): two colors, and for every texel its
// place on the line between them. Step = mip level to read.
uint4 ps_pack(V i) : SV_Target
{
    float3 c[16], lo = 65535, hi = 0;
    int k;
    [unroll] for (k = 0; k < 16; k++)
    {
        c[k] = f32tof16(T0.Load(int3(int2(i.pos.xy) * 4 + int2(k & 3, k >> 2), (int)Step)).rgb);
        lo = min(lo, c[k]); hi = max(hi, c[k]);
    }
    uint3 a = (uint3)min(lo / 31, 1023), b = (uint3)min(hi / 31, 1023);
    float3 from = a * 31.0 + 15.5, dir = b * 31.0 + 15.5 - from;
    dir /= max(dot(dir, dir), 1);
    uint n[16];
    [unroll] for (k = 0; k < 16; k++) n[k] = (uint)round(15 * saturate(dot(c[k] - from, dir)));
    if (n[0] > 7)       // its highest bit is not stored
    {
        uint3 t = a; a = b; b = t;
        [unroll] for (k = 0; k < 16; k++) n[k] = 15 - n[k];
    }
    uint4 o = uint4(3 | a.x << 5 | a.y << 15 | a.z << 25, a.z >> 7 | b.x << 3 | b.y << 13 | b.z << 23, b.z >> 9 | n[0] << 1, 0);
    [unroll] for (k = 1; k < 8; k++) o.z |= n[k] << (4 * k);
    [unroll] for (k = 8; k < 16; k++) o.w |= n[k] << (4 * k - 32);
    return o;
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
        float I = bright / (1 + 4.5 * h.x / density) * gain;
        float s = (0.60 + 0.30 * saturate(I)) * fine;
        float2 p = float2(dot(dv, toX), dot(dv, toY)) / s;
        float fade = saturate(2 - s * foot * N * 5);         // too close together: let them vanish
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
    float3 wide = T4.SampleLevel(Lin, octEnc(d), 7).rgb;
    float rich = saturate(dot(0.6 * col + 0.4 * wide, float3(0.3, 0.5, 0.2)) * 16);
    float2 q;
    int face = cubeFace(d, q);
    float3 toX = (yy * dx - xy * dy) / det, toY = (xx * dy - xy * dx) / det;
    float fine = max(Res.x / 2560, 1);
    float gain = clamp(PixAng * PixAng / (fine * fine * sqrt(det)), 0, 5);
    float3 st = starLayer(d, q, face, 19, 1, 0.50, 4.0, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 50, 2, 0.30 + 0.30 * rich, 1.60, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 118, 3, 0.26 + 0.36 * rich, 0.62 + 0.3 * rich, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 270, 4, 0.22 + 0.40 * rich, 0.25 + 0.5 * rich, big, toX, toY, gain, fine);
    st += starLayer(d, q, face, 560, 5, 0.14 + 0.48 * rich, 0.10 + 0.4 * rich, big, toX, toY, gain, fine);
    st *= 1 - smoothstep(8, 22, stretch);
    st += heroStars(d, q, face, dx, dy, xx, yy, xy, det, stretch);
    return col * SkyGain + st * far;
}

// ---------------------------------------------------------------- disk

// The stirred gas at one place, at four heights. It is carried along by the orbits. Two copies of
// different age fade into each other, at every radius at another moment, so that the winding up
// never shows and the disk never changes as a whole.
float4 gasAt(float r, float phi, float2 dr, float2 dphi)
{
    const float mean = 0.38;
    float lr = log(r), om = orbit(r);
    float slip = 1.5 * om / (1 + SPIN * pow(r, -1.5));
    float outside = smoothstep(4.6, 6.4, r);
    float4 sum = 0;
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
            float2 uv = float2(phi - om * age / TAU + WOUND * lr / TAU + frac(n * 0.618034 + k * 0.37), lr * WIND + frac(n * 0.414214 + k * 0.53));
            float du = (slip * age - om * 0.45 * life + WOUND) / (r * TAU);
            float2 gx = float2(dphi.x + du * dr.x, WIND * dr.x / r);
            float2 gy = float2(dphi.y + du * dr.y, WIND * dr.y / r);
            sum += w * (T3.SampleGrad(Aniso, uv, gx, gy) - mean);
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

// Half thickness of the disk: thin near the hole, higher and higher further out.
float thick(float r) { return 0.017 * r * max(1 - 0.80 * sqrt(RIN / r), 0.15); }

// The gas around the hole as a map, drawn once per frame: x = angle, y = row, evenly spaced in
// the root of the radius, so that the fast inner part gets more of them.
static const float ROW0 = sqrt(RMIN), ROWS = sqrt(RMAP) - ROW0;
float rowOf(float r) { return (sqrt(r) - ROW0) / ROWS; }
float radiusAt(float row) { row = ROW0 + row * ROWS; return row * row; }
float rowStep(float r) { return 0.5 / (sqrt(r) * ROWS); }    // rows per radius

// The channels of the map are the density at the heights -1, -1/3, 1/3 and 1 times 'thick',
// stored as root of a quarter of it.
float4 ps_gas(V i) : SV_Target
{
    float r = radiusAt(i.uv.y);
    float4 n = gasAt(r, i.uv.x, float2(0, SrcTexel.y / rowStep(r)), float2(SrcTexel.x, 0));
    float y = saturate((r - RIN) / (ROUT - RIN));
    float inner = smoothstep(RMIN, 1.75, r) / (1 + 12 * infall(r));    // falling gas is thin
float cut = 0.72 * smoothstep(0.35, 1.15, y);          // further out only the dense threads are left
    n = saturate((n - cut) / (1 - 0.6 * cut));
    return sqrt(0.25 * inner * smoothstep(1.05, 0.78, y) * (0.06 * (1 - y) + 2.2 * n * n + 1.5 * flares(r, i.uv.x)));
}

// Pattern at a height, given in units of 'thick', and the density there.
float layer(float4 m, float s) { return dot(4 * m * m, saturate(1 - abs(1.5 * clamp(s, -1, 1) + 1.5 - float4(0, 1, 2, 3)))); }
float thin(float s) { return exp(-0.6 * s * s); }

// How much light from the hot center reaches the gas at the heights 1.4 and 0.4: dense gas on
// the way throws shadows outwards.
float2 ps_light(V i) : SV_Target
{
    const float LAMP = 2.4;       // height of the light above the hole
    float r = radiusAt(i.uv.y), way = 0.012, last = 0;
    float2 z0 = float2(1.4, 0.4) * thick(r), dark = 0;
    [loop] for (int k = 0; k < 12 + (int)Never; k++)
    {
        float q = r * (1 - way);
        if (q < RMIN) break;
        float2 s = (LAMP + (z0 - LAMP) * q / r) / thick(q);
        float4 m = T6.SampleLevel(Ring, float2(i.uv.x, rowOf(q)), 0.5 + 0.3 * k);
        dark += float2(layer(m, s.x) * thin(s.x), layer(m, s.y) * thin(s.y)) * (way - last) * r / thick(q);
        last = way;
        way *= 1.4;
    }
    return exp(-0.8 * dark);
}

// Heat of the gas (temperature to the power of 4): made by friction, and by the light from the
// center.
float heat(float r) { float t = warmth(r); t *= t; return t * t; }
float heatedBy(float r) { return 5.0 / max(r * r, 36); }

// The disk seen directly. The light path is followed through the gas. Deep inside it is hotter
// than at the surface. Returns light (rgb) and how much of the background shines through (a).
float4 frontDisk(float4 h, float2 hx, float2 hy, float xi, float eta)
{
    if (h.x <= 0) return float4(0, 0, 0, 1);
    float r0 = radiusOf(h.x), phi0 = h.y + Azimuth / TAU;
    float2 slope = (h.zw * 2 - 1) * SLOPE;
    float flat = length(slope), path = sqrt(1 + flat * flat), H = thick(r0);
    const float TOP = 2.1;
    float ds = 2 * TOP / clamp(5 * flat, 14, 38);

    // What one pixel sees, widened to the next step
    float k0 = (RMAP - RMIN) / 0.99 * rowStep(r0);
    float2 gx = float2(hx.y - round(hx.y), hx.x * k0), gy = float2(hy.y - round(hy.y), hy.x * k0);
    float2 go = float2(slope.y / (r0 * TAU), slope.x * rowStep(r0)) * ds * H;
    gy += dot(gy, go) < 0 ? -go : go;

    float T = 1, W = 1e-5, tau = 0;
    float3 sum = 0;
    [loop] for (int k = 0; k < 38; k++)
    {
        float s = TOP - (k + 0.5) * ds;
        if (s < -TOP) break;
        float2 q = float2(r0 + slope.x * s * H, slope.y * s * H);
        float r = length(q);
        float2 at = float2(atan(q.y / max(q.x, 0.1)) / TAU, rowOf(r));
        float n = layer(T6.SampleGrad(Ring, float2(phi0 + at.x, at.y), gx, gy), s * r0 / r);
        float dt = KAPPA * n * thin(s * r0 / r) * ds;
        tau += 0.5 * dt;
        float w = T * (1 - exp(-dt * path));
        float2 li = T7.SampleLevel(Ring, float2(phi0 + at.x, at.y), 0).xy;
        float e = (heat(r) * (0.75 + 0.35 * min(tau, 1.5)) + heatedBy(r) * lerp(li.y, li.x, saturate(s - 0.4))) * (0.12 + 1.1 * n);
        sum += w * float3(at, e);
        W += w;
        T *= exp(-dt * path);
        tau += 0.5 * dt;
        if (T < 0.01) break;
    }
    T = max(T - 0.01, 0) / 0.99;        // no step where the loop stopped
    sum /= W;
    float g = shift(radiusAt(sum.y), xi, eta, slope.x < 0 ? -1 : 1);
    return float4(GAIN * glow(HOT * sqrt(sqrt(sum.z)) * g) * (1 - T), T);
}

// The disk seen around the back of the hole. Thin is enough here.
float4 backDisk(float r, float phi, float2 dr, float2 dphi, float xi, float eta)
{
    float2 at = float2(phi, rowOf(r));
    float4 m = T6.SampleGrad(Ring, at, float2(dphi.x, dr.x * rowStep(r)), float2(dphi.y, dr.y * rowStep(r)));
    float n = dot(4 * m * m, float4(0.35, 0.30, 0.20, 0.15)), g = shift(r, xi, eta, -1);
    float e = (heat(r) * limb(r, g, eta) + heatedBy(r) * T7.SampleLevel(Ring, at, 0).x) * (0.12 + 1.1 * n);
    float op = 1 - exp(-3.5 * KAPPA * n);
    return float4(GAIN * glow(HOT * sqrt(sqrt(e)) * g) * op, op);
}

// The solved light paths of a pixel, mixed for the current camera position. Where light leaves to,
// open = 0 if it never escaped.
float3 exitAt(int3 p, out float open)
{
    float2 a = T0.Load(p).xy, b = T8.Load(p).xy;
    open = lerp(a.x > 0, b.x > 0, Mix);
    if (a.x <= 0) a = b;
    if (b.x <= 0) b = a;
    return normalize(lerp(octDec(max(a, 0)), octDec(max(b, 0)), Mix));
}

// Where it hits the disk
float4 hitAt(Texture2D t, Texture2D u, int3 p, bool second)
{
    float4 a = t.Load(p), b = u.Load(p);
    float cover = lerp(a.z, b.z, Mix);
    if (a.x <= 0) a = b;
    if (b.x <= 0) b = a;
    b.y -= round(b.y - a.y);
    a = lerp(a, b, Mix);
    if (second) a.z = cover;
    return a;
}

// Change from this pixel to the next one, read from the neighbors. ddx and ddy must not be used
// for this: the compiler moves them into branches that a neighbor may skip, and then they are
// random and show up as bright dots.
float2 toNext(Texture2D t, Texture2D u, int3 p, int3 o, float2 here)
{
    float2 a = hitAt(t, u, p + o, false).xy, b = hitAt(t, u, p - o, false).xy;
    return a.x > 0 ? a - here : b.x > 0 ? here - b : 0;
}

float3 turnToNext(int3 p, int3 o, float3 here)
{
    float m, n;
    float3 a = exitAt(p + o, m), b = exitAt(p - o, n);
    return m > 0 ? a - here : n > 0 ? here - b : 0;
}

float4 ps_scene(V i) : SV_Target
{
    float3 rh, d;
    camRay(i.uv, rh, d);
    int3 p = int3(i.pos.xy, 0);
    bool hole = Lens > 0;
    float4 h0 = hitAt(T1, T9, p, false), h1 = hitAt(T2, T10, p, true);
    float open;
    float3 e = exitAt(p, open);
    if (!hole) { e = d; open = 1; }
    const int3 X = int3(1, 0, 0), Y = int3(0, 1, 0);
    float3 ex = ddx(d), ey = ddy(d);
    if (hole) { ex = turnToNext(p, X, e); ey = turnToNext(p, Y, e); }
    float2 ax = toNext(T1, T9, p, X, h0.xy), ay = toNext(T1, T9, p, Y, h0.xy);
    float2 bx = toNext(T2, T10, p, X, h1.xy), by = toNext(T2, T10, p, Y, h1.xy);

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
            by.y -= round(by.y);
            bx.y -= round(bx.y);
            float span = min(h1.w > 0 ? h1.w : length(float2(bx.x, by.x)), 0.05);
            if (span > 0.003)
            {
                // One pixel sees a whole range of radii here: add them up. Next to the shadow it
                // sees all around the disk, too.
                float turn = max(PixAng * CamR / (TAU * 5.5), length(float2(bx.y, by.y)));
                [loop] for (int k = 0; k < 6; k++)
                {
                    float x = clamp(h1.x + span * ((k + 0.5) / 6 - 0.5), 0.0101, 1);
                    float r = radiusOf(x);
                    s += backDisk(r, phi, float2(span / 6 * (RMAP - RMIN), 0), float2(0, turn), xi, eta) / 6;
                }
            }
            else
            {
                float r = radiusOf(h1.x);
                float2 dr = float2(bx.x, by.x) * (RMAP - RMIN);
                dr.y += (dr.y < 0 ? -0.03 : 0.03) * r;       // the way through the thickness of the gas
                s = backDisk(r, phi, dr, float2(bx.y, by.y), xi, eta);
            }
            s *= h1.z;
            col += T * s.rgb;
            T *= 1 - s.a;
        }

        // All further images of the disk pile up in a hair-thin ring around the shadow.
        col += T * GAIN * lerp(T5.Load(p).rgb, T11.Load(p).rgb, Mix);
    }

    T *= open;
    [branch] if (T > 0.003) col += T * skyLight(e, ex, ey, far);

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
