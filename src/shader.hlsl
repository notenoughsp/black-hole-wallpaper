// Black hole and night sky for the desktop.
//
// Units G = c = M = 1 (horizon r = 2, edge of the shadow at b = sqrt(27)), no spin.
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
    float Time;       // seconds, for twinkling
    float PixAng;     // reference angle of one pixel
    float BloomAmt;
    float Frame;
    float CamR;
    float Lens;       // 1 = black hole, 0 = only the sky
    float SkyGain;    // brightness of clouds and milky way
    float Never;      // always 0. Loop lengths depend on it, otherwise the driver unrolls
    float Yaw;        // everything and needs many seconds for the first start.
    float2 Pad;       // Yaw: how far a plain sky looks to the side of the hole.
    float4 Meteor;    // start x, y, angle, progress (below 0: none)
    float4 Flare[3];  // hot gas clouds: radius, start angle, age, brightness
};

Texture2D T0 : register(t0);
Texture2D T1 : register(t1);
Texture2D T2 : register(t2);
Texture2D T3 : register(t3);
Texture2D T4 : register(t4);
SamplerState Lin : register(s0);     // clamp
SamplerState Aniso : register(s1);   // wrap

static const float PI = 3.14159265;
static const float TAU = 6.2831853;

static const float RMIN = 3.1;    // no light reaches us from further inside
static const float RIN = 6.0;     // last stable orbit, further inside the gas falls in
static const float ROUT = 22.0;
static const float LIFE = 110.0;  // how long one gas pattern is used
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

// Closest distance the light would have without gravity. The shadow ends at 5.196.
float impact(float3 rh, float3 d)
{
    return CamR / sqrt(1 - 2 / CamR) * length(d - dot(d, rh) * rh);
}

// ---------------------------------------------------------------- light paths (once)

struct Path
{
    float2 exit;    // direction of the light far away, below 0 if it never escaped
    float4 hit0;    // first crossing of the disk: r, phi, slopes dr/dz and r dphi/dz
    float2 hit1;    // second crossing: r, phi
};

// Follows u'' = 3u^2 - u (u = 1/r) in the plane of the light ray.
Path trace(float2 uv)
{
    float3 rh, d;
    camRay(uv, rh, d);
    float cx = dot(d, rh);
    float3 th = d - cx * rh;
    float sx = max(length(th), 1e-6);
    th /= sx;

    float u = 1 / CamR;
    float w = -u * sqrt(1 - 2 / CamR) * cx / sx;
    float next = atan2(-rh.z, th.z);
    if (next <= 0) next += PI;

    Path o;
    o.exit = -1;
    o.hit0 = 0;
    o.hit1 = 0;
    float psi = 0;
    int n = 0;
    bool esc = false;

    [loop] for (int k = 0; k < 1500; k++)
    {
        float h = min(0.03, 0.008 / (abs(w) + 1e-4));
        bool land = psi + h >= next;
        if (land) h = max(next - psi, 0);
        float k1 = 3 * u * u - u;
        float u2 = u + 0.5 * h * w, w2 = w + 0.5 * h * k1;
        float k2 = 3 * u2 * u2 - u2;
        float u3 = u + 0.5 * h * w2, w3 = w + 0.5 * h * k2;
        float k3 = 3 * u3 * u3 - u3;
        float u4 = u + h * w3, w4 = w + h * k3;
        float k4 = 3 * u4 * u4 - u4;
        float un = u + h / 6 * (w + 2 * w2 + 2 * w3 + w4);
        w += h / 6 * (k1 + 2 * k2 + 2 * k3 + k4);
        if (un <= 0) { psi += h * u / (u - un); esc = true; break; }
        u = un;
        psi = land ? next : psi + h;
        if (u >= 0.5) break;
        if (land)
        {
            float r = 1 / u;
            if (n < 2)
            {
                if (r > RMIN && r < ROUT)
                {
                    float3 er = cos(psi) * rh + sin(psi) * th;
                    float3 et = cos(psi) * th - sin(psi) * rh;
                    float2 v = float2(0.01 + 0.99 * (r - RMIN) / (ROUT - RMIN), atan2(er.y, er.x) / TAU + 0.5);
                    if (n == 0)
                    {
                        float ez = abs(et.z) < 1e-4 ? -1e-4 : et.z;
                        float2 sl = float2(-w / u, dot(et, float3(-er.y, er.x, 0))) / ez;
                        o.hit0 = float4(v, saturate(sl / (2 * SLOPE) + 0.5));
                    }
                    else o.hit1 = v;
                }
                n++;
            }
            next += PI;
        }
    }
    if (esc) o.exit = octEnc(cos(psi) * rh + sin(psi) * th);
    return o;
}

struct Bake { float2 a : SV_Target0; float4 b : SV_Target1; float4 c : SV_Target2; };

Bake ps_bake(V i)
{
    Path p = trace(i.uv);
    float2 h1 = p.hit1;
    float cover = h1.x > 0 ? 1 : 0;
    float spread = 0;

    // Next to the shadow the second image gets thinner than a pixel: average it.
    float3 rh, d;
    camRay(i.uv, rh, d);
    if (abs(impact(rh, d) - 5.3) < 0.6)
    {
        float2 sum = 0, first = h1;
        float lo = 1, hi = 0, n = 0;
        [loop] for (int k = 0; k < 16; k++)
        {
            float2 off = (float2(k & 3, k >> 2) - 1.5) / 4;
            float2 b = trace(i.uv + 1.8 * off / Res).hit1;
            if (b.x > 0)
            {
                if (first.x <= 0) first = b;
                b.y -= round(b.y - first.y);
                sum += b;
                lo = min(lo, b.x);
                hi = max(hi, b.x);
                n++;
            }
        }
        if (n > 0) h1 = float2(sum.x / n, frac(sum.y / n));
        cover = n / 16;
        spread = max(hi - lo, 0.002);
    }

    Bake o;
    o.a = p.exit;
    o.b = p.hit0;
    o.c = float4(h1, cover, spread);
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
    float2 q = uv + float2(pfbm(uv, int2(6, 5), 5, 0.55, 1), pfbm(uv, int2(6, 5), 5, 0.55, 2)) * float2(0.055, 0.034);
    q = frac(q + 2);
    q += float2(pfbm(q, int2(16, 12), 5, 0.55, 3), pfbm(q, int2(16, 12), 5, 0.55, 4)) * float2(0.016, 0.010);
    q = frac(q + 2);

    float streams = pfbm(q, int2(4, 13), 8, 0.60, 11);
    float grooves = pfbm(q, int2(2, 50), 6, 0.66, 12);
    float clumps = pfbm(q, int2(18, 14), 7, 0.60, 13);
    float dens = smoothstep(-0.58, 0.66, 0.60 * streams + 0.52 * grooves + 0.20 * clumps);

    float thread = 0.62 * pridge(q, int2(4, 24), 7, 21) + 0.50 * pridge(q, int2(7, 40), 6, 22);
    thread = smoothstep(0.34, 0.86, thread) * smoothstep(-0.5, 0.5, streams + 0.5 * clumps);

    float dust = smoothstep(0.05, 0.75, 0.7 * pfbm(q, int2(8, 12), 8, 0.62, 31) + 0.45 * pfbm(q, int2(4, 34), 6, 0.6, 32));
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
    {  20,   1, 0.42, 11, { 0.95, 0.20, 0.27 }, { 0.10, 0.40, 0.62 }, { 1.00, 0.60, 0.34 } },
    {  82,   8, 0.36, 23, { 0.16, 0.30, 0.90 }, { 0.36, 0.58, 1.00 }, { 0.70, 0.82, 1.00 } },
    { 140,  -1, 0.43, 37, { 0.80, 0.42, 0.13 }, { 0.05, 0.42, 0.50 }, { 1.00, 0.78, 0.42 } },
    { 203,   7, 0.38, 53, { 0.72, 0.14, 0.46 }, { 0.10, 0.50, 0.60 }, { 1.00, 0.46, 0.62 } },
    { 262,   0, 0.42, 71, { 0.42, 0.20, 0.92 }, { 0.14, 0.38, 0.95 }, { 0.86, 0.56, 1.00 } },
    { 322,   6, 0.38, 89, { 0.94, 0.30, 0.16 }, { 0.20, 0.36, 0.80 }, { 1.00, 0.66, 0.40 } },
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

// A cloud of glowing gas. Hot young stars have blown a cavity into it: its walls shine
// in one color, the thin gas inside in another. Dust in front of it swallows light.
void nebula(inout float3 col, float3 d, Cloud c)
{
    float2 s, k;
    sincos(radians(float2(c.lon, c.lat)), s, k);
    float3 v = (d - float3(k.y * k.x, k.y * s.x, s.y)) / c.size;
    float far = length(v);
    if (far > 1.9) return;
    float3 p = v * 1.25 + c.seed;
    float3 w1 = fbm3(p, 5);
    float3 w2 = fbm3(p * 2.2 + 1.3 * w1 + 7, 5);
    float3 q = p + 0.62 * w1 + 0.24 * w2;
    float dist = far + 0.42 * w1.x + 0.16 * w2.y;
    float body = smoothstep(1.20, 0.20, dist);
    float cave = smoothstep(0.75, 0.15, dist);
    float puffs = smoothstep(-0.55, 0.85, fbm(q * 2.4, 8, 0.60));
    float folds = ridged(q * 1.8 + 4, 8);
    float veil = ridged(q * 3.4 + 17, 7);

    float3 e = c.wall * body * (1 - 0.7 * cave) * (0.30 * puffs * puffs + 2.2 * folds * folds * puffs);
    e += c.inside * (0.75 * cave + 0.22 * body) * (0.16 + 0.55 * puffs + 0.9 * veil * veil);
    e += c.rim * body * 2.4 * pow(folds, 4);
    // The young stars light up the middle.
    e += (0.9 * c.inside + 0.16) * (1.5 * exp(-dist * dist * 9) + 2.2 * exp(-dist * dist * 40)) * (0.15 + 1.1 * puffs * puffs + 0.5 * veil);
    float dust = body * (1.1 * smoothstep(0.05, 0.80, fbm(q * 1.6 + 33, 7)) + 1.6 * smoothstep(0.45, 0.95, ridged(q * 1.3 + 51, 7)));
    col *= exp(-dust * float3(0.8, 1.0, 1.3));
    col += 0.115 * e * exp(-dust * float3(1.0, 1.3, 1.7));
}

// Everything in the sky that is not a single star, as an octahedral map.
float4 ps_sky(V i) : SV_Target
{
    float3 d = octDec(i.uv);
    float3 col = milkyWay(d) + float3(0.0011, 0.0017, 0.0040);
    [loop] for (int k = 0; k < CLOUDS + (int)Never; k++) nebula(col, d, Clouds[k]);
    col = lerp(dot(col, float3(0.25, 0.60, 0.15)), col, 1.25);
    return float4(max(col, 0), 1);
}

// ---------------------------------------------------------------- stars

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

// Few red and orange ones, many white, some blue. A little stronger than in nature.
float3 starColor(float h)
{
    float3 c = lerp(float3(1.0, 0.52, 0.26), float3(1.0, 0.80, 0.56), smoothstep(0.0, 0.16, h));
    c = lerp(c, float3(1.0, 0.96, 0.90), smoothstep(0.14, 0.40, h));
    return lerp(c, float3(0.62, 0.78, 1.15), smoothstep(0.45, 1.0, h));
}

float twinkle(float h)
{
    // Whole numbers of waves per 7200 seconds, because the clock starts over then.
    float2 f = floor(float2(1.1 + 2.3 * h, 0.7 + 1.3 * frac(h * 7.7)) * 1146) * (TAU / 7200);
    float2 s = sin(Time * f + h * float2(251, 97));
    return 1 + 0.35 * s.x * s.y;
}

// One possible star per cell of a grid on a cube face. q = place on that face,
// foot = angle that one pixel sees.
float3 starLayer(float3 d, float2 q, int face, float N, int seed, float density, float bright, float foot)
{
    float2 c = floor((q * 0.5 + 0.5) * N);
    float4 h = rnd(int3(c, face), seed);
    float3 col = 0;
    [branch] if (h.x < density)
    {
        float3 dv = d - fromFace((c + 0.25 + 0.5 * h.yz) / N * 2 - 1, face);
        float mag = 1 - h.x / density;
        float m2 = mag * mag, m8 = m2 * m2 * m2 * m2;
        float s0 = PixAng * (0.52 + 0.60 * m8);
        float s = max(s0, 0.6 * foot);
        float fade = saturate(2 - s * N * 5);                // too small to resolve: let it vanish
        float I = bright * (0.10 + 0.35 * m2 + 2.3 * m8 * m2 * m2) * (s0 * s0) / (s * s);
        col = starColor(h.w) * I * fade * twinkle(h.y) * exp(-dot(dv, dv) / (s * s));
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
    float tw = twinkle(h.y);
    float core = exp(-r * r / (2.4 * size));
    float halo = 0.050 / (1 + pow(r / (3.2 * size), 2.1));
    float2 k = abs(p);
    float len = 17 * size * (0.8 + 0.2 * tw);
    float rays = exp(-k.y * k.y * 0.9) * exp(-k.x / len) + exp(-k.x * k.x * 0.9) * exp(-k.y / len);
    rays *= 1 - smoothstep(1.35, 1.9, stretch);    // bent rays look like hooks
    float3 col = starColor(h.w);
    return (lerp(col, 1, 0.5) * 3.4 * core + col * (halo + 0.26 * rays)) * size * tw * calm * smoothstep(110, 60, r);
}

// e = direction of the light far away, ex and ey = its change to the next pixels
float3 skyLight(float3 e, float3 ex, float3 ey)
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

    float lod = log2(big / 0.0009) + log2(clamp(stretch * 0.4, 1, 6));
    float3 col = T4.SampleLevel(Lin, octEnc(d), max(lod, 0)).rgb;

    // More and more faint stars where the milky way is bright.
    float3 wide = T4.SampleLevel(Lin, octEnc(d), 6).rgb;
    float rich = saturate(dot(0.6 * col + 0.4 * wide, float3(0.3, 0.5, 0.2)) * 16);
    float2 q;
    int face = cubeFace(d, q);
    float3 st = starLayer(d, q, face, 19, 1, 0.55, 1.70, big);
    st += starLayer(d, q, face, 58, 2, 0.22 + 0.40 * rich, 0.62, big);
    st += starLayer(d, q, face, 140, 3, 0.12 + 0.60 * rich, 0.30, big);
    st += starLayer(d, q, face, 300, 4, 0.06 + 0.80 * rich, 0.150, big);
    st += starLayer(d, q, face, 540, 5, 0.02 + 0.95 * rich, 0.080, big);
    st *= 1 - smoothstep(6, 16, stretch);      // endless thin arcs look like scratches
    st += heroStars(d, q, face, dx, dy, xx, yy, xy, det, stretch);
    return col * SkyGain + st;
}

// ---------------------------------------------------------------- disk

// Color of glowing gas from ember red to blue-white.
float3 heat(float t)
{
    float3 c = lerp(float3(0.42, 0.030, 0.012), float3(1.00, 0.150, 0.020), smoothstep(0.18, 0.42, t));
    c = lerp(c, float3(1.00, 0.420, 0.100), smoothstep(0.36, 0.60, t));
    c = lerp(c, float3(1.00, 0.700, 0.340), smoothstep(0.58, 0.90, t));
    c = lerp(c, float3(1.00, 0.920, 0.800), smoothstep(0.86, 1.18, t));
    return lerp(c, float3(0.70, 0.84, 1.10), smoothstep(1.15, 1.70, t));
}

// Gas pattern at one place. It is carried along by the orbits. Two copies of different
// age fade into each other, at every radius at another moment, so that the winding up
// never shows and the disk never changes as a whole.
float3 gasAt(float r, float phi, float2 dr, float2 dphi, float blur)
{
    const float3 mean = float3(0.52, 0.16, 0.36);
    float lr = log(r), om = pow(r, -1.5);
    float3 sum = 0;
    float norm = 0;
    [unroll] for (int k = 0; k < 2; k++)
    {
        float x = Gas + 0.5 * k + 0.45 * lr;
        float n = floor(x), p = x - n, age = p * LIFE;
        float w = 1 - abs(2 * p - 1);
        n = fmod(n, 64);
        float2 uv = float2(phi - om * age / TAU + frac(n * 0.618034 + k * 0.37), lr * 0.62 + frac(n * 0.414214 + k * 0.53));
        // Derivatives by hand: phi wraps around and the hits jump at the disk edges.
        float du = om * (1.5 * age - 0.45 * LIFE) / (r * TAU);
        float2 gx = float2(dphi.x + du * dr.x, 0.62 * dr.x / r);
        float2 gy = float2(dphi.y + du * dr.y, 0.62 * dr.y / r);
        gy.y += (gy.y < 0 ? -1 : 1) * blur;
        sum += w * (T3.SampleGrad(Aniso, uv, clamp(gx, -0.05, 0.05), clamp(gy, -0.05, 0.05)).xyz - mean);
        norm += w * w;
    }
    return saturate(mean + sum / sqrt(norm));
}

// Hot clouds that flare up, get drawn out by the orbits and fade.
float flares(float r, float phi)
{
    float v = 0;
    [unroll] for (int k = 0; k < 3; k++)
    {
        float4 s = Flare[k];
        float q = phi - s.y - pow(r, -1.5) * s.z / TAU;
        q -= round(q);
        float2 e = float2((r - s.x) / 0.6, q * TAU * s.x / 1.4);
        v += s.w * exp(-dot(e, e));
    }
    return v;
}

// Light (rgb) and opacity (a) of the gas. z = height above the middle, -1..1.
// bz = angular momentum of the light around the disk axis, which gives the exact
// Doppler and gravity shift.
float4 gasLook(float r, float3 n, float hot, float z, float bz)
{
    float y = saturate((r - RIN) / (ROUT - RIN));
    float inner = smoothstep(RMIN, RIN * 1.15, r);
    inner *= inner;
    float outer = smoothstep(1.0, 0.15, y + 0.38 * (0.45 - n.x)) * smoothstep(0.97, 0.70, y);
    float g = sqrt(max(1 - 3 / r, 0)) / (1 - pow(r, -1.5) * bz);
    float t = pow(max(r / RIN, 0.8), -0.62) * g;
    t *= 0.86 + 0.16 * n.x + 0.30 * n.y + 0.25 * hot - 0.12 * z * z;
    float glow = (0.05 + 0.95 * n.x * n.x + 1.7 * n.y) * (1 - 0.7 * n.z) + 2.2 * hot;
    float3 c = heat(t) * 2.6 * pow(max(t, 0.05), 2.7) * glow * inner;
    return float4(c, inner * outer * (0.20 + 0.85 * n.x + 0.5 * n.z + hot));
}

// The disk seen directly: a sharp layer in the middle, wrapped in thin glowing haze
// that has real height, so it hides and lights what lies behind it.
// Returns light (rgb) and how much of the background still shines through (a).
float4 frontDisk(float4 h, float2 hx, float2 hy, float bz)
{
    if (h.x <= 0) return float4(0, 0, 0, 1);
    float r0 = RMIN + (h.x - 0.01) / 0.99 * (ROUT - RMIN);
    float phi0 = h.y + Azimuth / TAU;
    float2 dr = float2(hx.x, hy.x) * (ROUT - RMIN);
    float2 dphi = float2(hx.y, hy.y);
    dphi -= round(dphi);
    float2 slope = (h.zw * 2 - 1) * SLOPE;
    float path = min(length(float3(slope, 1)), 8);
    float hot = flares(r0, phi0);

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
        float4 s = gasLook(r, n, hot, z, bz);
        float op = 1 - exp(-0.55 * s.a * n.x * exp(-3.5 * z * z) * path / N);
        col += T * op * s.rgb * 0.9;
        T *= 1 - op;
    }
    float3 n = gasAt(r0, phi0, dr, dphi, 0);
    float4 s = gasLook(r0, n, hot, 0, bz);
    float op = 1 - exp(-2.0 * s.a * min(path, 2.5));
    col += T * op * s.rgb;
    T *= 1 - op;
    return float4(col, T);
}

// The disk seen around the back of the hole. Thin is enough here.
float4 backDisk(float r, float phi, float2 dr, float2 dphi, float bz)
{
    float3 n = gasAt(r, phi, dr, dphi, 0);
    float4 s = gasLook(r, n, flares(r, phi), 0, bz);
    float op = 1 - exp(-2.2 * s.a);
    return float4(s.rgb * op, op);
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
    float3 ex = ddx(e), ey = ddy(e);
    float2 ax = ddx(h0.xy), ay = ddy(h0.xy), bx = ddx(h1.xy), by = ddy(h1.xy);

    float3 col = 0;
    float T = 1;
    [branch] if (hole)
    {
        // b_z = z part of (position x photon momentum); the photon flies along -d
        float3 th = d - dot(d, rh) * rh;
        float bz = -CamR / sqrt(1 - 2 / CamR) * cross(rh, th).z;

        float4 f = frontDisk(h0, ax, ay, bz);
        col = f.rgb;
        T = f.a;

        [branch] if (h1.x > 0 && T > 0.003)
        {
            float phi = h1.y + Azimuth / TAU;
            float4 s = 0;
            if (h1.w > 0)
            {
                // One pixel sees a whole range of radii here: add them up.
                float turn = PixAng * CamR / (TAU * 5.5);
                [loop] for (int k = 0; k < 6; k++)
                {
                    float x = clamp(h1.x + h1.w * ((k + 0.5) / 6 - 0.5), 0.0101, 1);
                    float r = RMIN + (x - 0.01) / 0.99 * (ROUT - RMIN);
                    s += backDisk(r, phi, float2(h1.w / 6 * (ROUT - RMIN), 0), float2(0, turn), bz) / 6;
                }
            }
            else
            {
                float r = RMIN + (h1.x - 0.01) / 0.99 * (ROUT - RMIN);
                by.y -= round(by.y);
                bx.y -= round(bx.y);
                s = backDisk(r, phi, float2(bx.x, by.x) * (ROUT - RMIN), float2(bx.y, by.y), bz);
            }
            s *= h1.z;
            col += T * s.rgb;
            T *= 1 - s.a;
        }

        // All further images of the disk pile up in a hair-thin ring at b = sqrt(27).
        // It is narrower than a pixel, so it is drawn with a soft profile instead.
        float sg = max(0.022, 0.8 * PixAng * CamR);
        float dv = (impact(rh, d) - 5.205) / sg;
        float g = 0.77 / (1 - 0.047 * clamp(bz, -6, 6));
        col += T * heat(1.15 * g) * 2.6 * pow(g, 2.6) * (0.022 / sg) * exp(-dv * dv);
    }

    [branch] if (open && T > 0.003) col += T * skyLight(e, ex, ey);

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
    if (Lens > 0)
    {
        // Wide, very faint streak from the brightest gas, like in a film camera.
        float3 st = 0;
        [unroll] for (int k = -8; k <= 8; k++)
            st += max(T2.SampleLevel(Lin, i.uv + float2(k * 0.028, 0), 0).rgb - 0.8, 0) * exp(-abs(k) * 0.28);
        c += st * float3(0.45, 0.62, 1.0) * 0.0035;
    }
    float2 q = i.uv - 0.5;
    c *= Dim * (1 - 0.6 * dot(q, q));
    // Per channel the highlights turn white, by brightness they keep their color: mix.
    float l = max(max(c.r, max(c.g, c.b)), 1e-5);
    c = lerp(filmic(c), c / l * filmic(l.xxx).x, 0.50);
    c = pow(saturate(c), 1 / 2.2);
    float n = frac(52.9829189 * frac(dot(i.pos.xy + 5.588 * fmod(Frame, 64), float2(0.06711056, 0.00583715))));
    return float4(c + (n - 0.5) / 255, 1);
}
