#include <metal_stdlib>
using namespace metal;

constant float tight = 3.0;          // lobe falloff; lower fuses them more
constant float coreRadius = 0.76;
constant float bound = 1.70;         // encloses every lobe, so the march can stop
constant int   steps = 144;
constant int   maxLobes = 10;
constant float camera = 2.6;         // eye distance; smaller exaggerates depth
constant float3 sheen = float3(0.66, 0.76, 0.96);
constant float refraction = 0.30;    // how far the shell drags the desktop behind it
constant float refBall = 0.32;       // a session ball's radius; see `lit()`
constant float childCut = 0.35;      // below this a ball is a subagent, not a session

// Optical depth accrues per march step, so a ball a fifth the size is crossed
// by a fifth as many steps and comes out a fifth as solid — a subagent's pebble
// rendered as a dark speck rather than a lit bead. Scaling by how much smaller
// than a session ball it is makes density a property of the ball rather than of
// how many samples happened to land in it. Clamped: full-size balls keep
// exactly the look they had, and the gain cannot run away on a tiny one.
static inline float erfApprox(float x) {
    float t = x * x;
    const float a = 0.147;
    return sign(x) * sqrt(1.0 - exp(-t * (1.2732395447 + a * t) / (1.0 + a * t)));
}

static inline float lit(float ballRadius) {
    return clamp(refBall / max(ballRadius, 1e-4), 1.0, 5.0);
}

struct Uniforms {
    float  lobeTime;
    float  spread;
    int    count;
    float  glow;             // 0 resting, up on hover, highest while dragged
    float  spin;             // 0 wandering, 1 locked into the ring (dragging)
    float2 backdropOrigin;   // where the orb's own rect sits inside the capture
    float2 backdropSize;     // and how much of the capture it spans
};

// Value noise, and the cheapest hash that does not band. Only the lightning
// uses these, and only for balls that are actually arcing.
static inline float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static inline float vnoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash21(i),                 hash21(i + float2(1.0, 0.0)), f.x),
               mix(hash21(i + float2(0.0, 1.0)), hash21(i + float2(1.0, 1.0)), f.x), f.y);
}

// The same noise with its analytic gradient, out of the same four hashes. The
// lightning needs the gradient to turn a ridge's *amplitude* into a distance:
// value noise's slope varies several-fold from cell to cell, so an untouched
// ridge is a hairline in one cell and a blotch in the next.
static inline float3 vnoised(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u  = f * f * (3.0 - 2.0 * f);
    float2 du = 6.0 * f * (1.0 - f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    float k1 = b - a, k2 = c - a, k3 = a - b - c + d;
    return float3(a + k1 * u.x + k2 * u.y + k3 * u.x * u.y,
                  du.x * (k1 + k3 * u.y),
                  du.y * (k2 + k3 * u.x));
}

// Lightning crawling on one ball, in the screen plane around it. `dir` is the
// outward unit direction from its centre, `rr` the distance in ball radii,
// `fp` one device pixel measured in those same radii, and `seed` decorrelates
// one ball from the next.
//
// Returns x: the hot core's shape, y: its corona, z: how much skin and strike
// there is here at all.
//
// A bolt is drawn as a *distance* to a crease, not as the crease's amplitude:
// dividing the ridge by its own gradient makes every filament the same width
// no matter how steep the noise happens to be under it, and that width is then
// set in pixels. Two octaves are unioned with min() rather than summed —
// summing lights only the points where both octaves happen to vanish at once,
// which is sparkle, where a union of two crease sets is a fork.
constant float kSpread = 0.95;   // noise cells across the ball's chart — density lives here
constant float kFace   = 0.40;   // how much of a bolt survives away from the limb
constant float kLac    = 2.20;   // octave separation
constant float kFoot   = 1.70;   // the warp's share of the footprint — tune here
constant float kCore   = 1.30;   // core width, ~1.75 px
constant float kSkirt  = 0.055;  // corona width, ~8.5 px
constant float kRate   = 2.0;    // strike groups per unit of lobeTime, which
                                 // runs at 1.6-3.4/s: a strike every ~0.3s

static inline float3 filament(float2 dir, float rr, float t, float fp, float seed) {
    t -= 1024.0 * floor(t * (1.0 / 1024.0));   // float32 runs out of fraction past ~8e6

    // The skin. A discharge crawls over the whole of the ball, so a bolt is lit
    // everywhere on it and merely *brighter* at the limb, where the sheet is
    // seen edge-on rather than through. Zero at 1.26, which is where the caller
    // culls, so the cull cannot show as an arc of a circle.
    float nz   = sqrt(max(1.0 - rr * rr, 0.0));
    float c1   = 1.0 - nz;
    float skin = (kFace + (1.0 - kFace) * c1 * c1) * smoothstep(1.26, 0.96, rr);
    if (skin < 0.003) { return float3(0.0); }

    // The chart the noise is sampled in: the sphere flattened out from the
    // point facing away, which is smooth straight through the centre and
    // stretches towards the limb by exactly as much as the sphere's own
    // curvature squashes it there. Sampling over the raw screen direction
    // instead makes every crease a spoke aimed at the centre, and sampling over
    // the flat disc paints a decal rather than something lying on a surface.
    float  nzc  = max(nz, 0.20);        // parks the limb's singularity
    float  arc  = 2.0 * rr / (1.0 + nzc);
    float  dadr = (2.0 / (1.0 + nzc)) * (1.0 + rr * rr / (nzc * (1.0 + nzc)));
    float2 P    = dir * arc;

    // Strike and decay, not a symmetric blink: a discharge is a fast rise, a
    // fast fall, and a channel still glowing behind it. Phase is offset per
    // patch of surface and per ball, so nothing strikes in lockstep, and around
    // half the slots are duds, which is what makes the rhythm read as weather
    // rather than as a metronome.
    float seg = vnoise(P * 0.95 + seed);
    float ph  = t * kRate + seed * 3.7 + seg * 1.35;
    float idx = floor(ph);
    float fr  = ph - idx;
    idx -= 512.0 * floor(idx * (1.0 / 512.0));
    float amp = smoothstep(0.32, 0.78, hash21(float2(idx, seed + 3.1)));
    // The decay constants are tied to kRate, not to the slot: a slot is now
    // most of a second, and a flash that lasted a fixed fraction of it would be
    // a swell rather than a strike. Roughly 150 ms of bolt, then the channel
    // glowing down, then a dark second.
    float env = amp * smoothstep(0.0, 0.08, fr)
              * (exp2(-fr * 11.0) + 0.16 * exp2(-fr * 3.5));
    if (env < 0.004) { return float3(0.0); }

    // A divergence-free warp: the curl of a scalar field shears the sampling
    // frame *along* its own contours, which drags creases out into long sinuous
    // bolts. A plain warp squashes them instead, and a squashed crease buckles
    // back into a spoke. One lookup, because the gradient comes with it.
    float3 wn   = vnoised(P * 1.90 + t * 0.21);
    float2 warp = float2(wn.z, -wn.y);

    float2 q = P * kSpread + warp * (0.25 + 0.45 * arc);
    float  z = t * 0.30;

    // How much of q one pixel covers, worked out rather than measured: this
    // runs behind the caller's `continue`, and a derivative taken in branched
    // flow reads whatever the lanes that took the other path were holding.
    float foot = fp * kSpread * dadr * kFoot;   // radial: the larger of the two

    float2 mq = q;
    float  mz = z;
    float  D = 1e9, inv = 1.0;
    for (int o = 0; o < 2; ++o) {
        float3 nn = vnoised(mq + mz);
        float  sd = 2.0 * nn.x - 1.0;
        D   = min(D, inv * abs(sd) / (2.0 * length(nn.yz) + 1e-4));
        mq  = float2x2(0.80, 0.60, -0.60, 0.80) * mq * kLac;  // the rotation kills
        mz *= 1.40;                                           // the lattice's grain
        inv *= 1.0 / kLac;
    }

    float dpx = D / max(foot, 1e-5);          // distance to the bolt, in pixels
    return float3(exp2(-kCore  * dpx * dpx),
                  exp2(-kSkirt * dpx * dpx),
                  skin * env);
}

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 tri[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    VOut o;
    o.pos = float4(tri[vid], 0, 1);
    o.uv  = tri[vid];
    return o;
}

// Session i's 3D centre in xyz and its radius in w. Two motions, crossfaded by
// `spin`: at rest two angles advance at different rates, so a session wanders
// over its orbit sphere and passes both in front of and behind the others (the
// golden angle spaces the starts); held down, every ball snaps onto one tilted
// circle, evenly spaced and turning at one rate, so the ring reads as a single
// rigid body. The tilt is what keeps the ring from reading as a flat dial.
static inline float4 lobe(int i, int ringIndex, int ringCount,
                          float t, float spread, float spin) {
    float f = float(i);
    float a = t * (0.34 + 0.09 * f) + 2.39996 * f;
    float b = t * (0.23 + 0.07 * f) + 1.61803 * f;
    float wanderOrbit = spread * (0.72 + 0.28 * fract(f * 0.618));
    float3 wander = wanderOrbit * float3(cos(a) * cos(b), sin(a), cos(a) * sin(b));

    // The ring is spaced over the sessions alone, so the subagents riding along
    // with them leave no gap in it.
    float theta = t + 6.28318531 * float(ringIndex) / float(max(ringCount, 1));
    float tilt  = 0.42;
    // The ring widens with the crowd, or six balls on a one-ball circle fuse
    // into a solid donut. Stays well inside the shell at the widest.
    float ringOrbit = spread * (0.78 + 0.06 * float(ringCount));
    float3 ring = ringOrbit * float3(cos(theta),
                                     sin(theta) * cos(tilt),
                                     sin(theta) * sin(tilt));

    return float4(mix(wander, ring, spin), mix(0.60 - 0.03 * f, 0.58, spin));
}

// Lobe centres for this frame, relaxed so no two wandering balls overlap.
// Purely a function of the uniforms, so every fragment agrees and the clamped
// push introduces no shading artefact. The push fades out as the ring takes
// over: even spacing already keeps them apart, and repulsion would only pull
// the ring out of true. Returns the clamped session count.
static inline int placeLobes(float t, float spread, int count, float spin,
                             constant float4 *colour, thread float4 *s) {
    int n = clamp(count, 0, maxLobes);
    // Only sessions take the ring. A subagent's pebble keeps wandering however
    // hard the orb is spun, because a pebble swinging out on the same circle
    // reads as a session rather than as something riding along with one.
    int sessions = 0;
    for (int i = 0; i < n; ++i) { if (colour[i].w >= childCut) { ++sessions; } }

    // The ball's own radius scales by its model, which rides in the unused
    // alpha of its colour. Applied before the repulsion, so a big ball claims
    // the room it needs and a subagent's pebble is pushed around by it.
    int placed = 0;
    for (int i = 0; i < n; ++i) {
        bool child = colour[i].w < childCut;
        s[i] = lobe(i, child ? i : placed, sessions, t, spread, child ? 0.0 : spin);
        s[i].w *= max(colour[i].w, 0.05);
        if (!child) { ++placed; }
    }

    // Two passes of gentle mutual repulsion: any pair closer than their
    // combined ball radii drifts apart along the line joining them. The gain
    // stays low, because a stiff push visibly snaps. Sessions and pebbles
    // repel only their own kind — a pebble is a passenger, so letting it shove
    // a session off its orbit made the roster jitter for something that
    // carries no status of its own.
    for (int pass = 0; pass < 2; ++pass) {
        for (int i = 0; i < n; ++i) {
            bool   iChild = colour[i].w < childCut;
            float3 push = float3(0.0);
            for (int j = 0; j < n; ++j) {
                if (j == i) { continue; }
                if ((colour[j].w < childCut) != iChild) { continue; }
                float3 d = s[i].xyz - s[j].xyz;
                float  l = max(length(d), 1e-3);
                float  gapWanted = (s[i].w + s[j].w) * 0.58;
                if (l < gapWanted) { push += d / l * (gapWanted - l) * 0.10; }
            }
            s[i].xyz += push * (iChild ? 1.0 : 1.0 - spin);
        }
    }

    // Keep them inside the shell, or the repulsion would eventually eject one.
    for (int i = 0; i < n; ++i) {
        float r = length(s[i].xyz);
        if (r > 0.70) { s[i].xyz *= 0.70 / r; }
    }
    return n;
}

// Signed height of the shell: positive inside, zero at the surface. A core plus
// one lobe per session, fused by a softmax of sphere caps and normalised by the
// bound on that sum — smooth in every derivative, so no crease appears where
// lobes meet. `grad` receives the analytic gradient, which is the normal.
static inline float shellField(float3 p, int count, thread const float4 *lobes,
                               thread float3 &grad) {
    float  s0 = tight / (coreRadius * coreRadius);
    float  w0 = exp(-s0 * dot(p, p));
    float  F  = w0;
    float3 G  = -2.0 * s0 * w0 * p;
    for (int i = 0; i < count; ++i) {
        float4 s = lobes[i];
        float3 d = p - s.xyz;
        float  k = tight / (s.w * s.w);
        float  w = exp(-k * dot(d, d));
        F += w;
        G -= 2.0 * k * w * d;
    }
    F = max(F, 1e-8);
    float ceiling = 1.0 + log(float(1 + count)) / tight;
    grad = G / (F * tight) / ceiling;
    return (1.0 + log(F) / tight) / ceiling;
}

fragment float4 fmain(VOut in [[stage_in]],
                      constant Uniforms &u [[buffer(0)]],
                      constant float4 *sessionColour [[buffer(1)]],
                      constant float  *sessionArc [[buffer(2)]],
                      texture2d<float> desktop [[texture(0)]]) {
    float2 sp = in.uv / 0.66;
    // One device pixel in `sp` units. Taken here, in unbranched flow, because
    // the lightning loop below needs it from inside a `continue`.
    float  pxs = fwidth(sp.x);
    float4 lobes[maxLobes];
    int    n = placeLobes(u.lobeTime, u.spread, u.count, u.spin, sessionColour, lobes);

    // Perspective, not orthographic: the ray fans out from the eye, so a lobe
    // nearer the viewer covers more pixels than the same lobe further back.
    float3 eye = float3(0.0, 0.0, camera);
    float3 ray = normalize(float3(sp, 0.0) - eye);
    float  mid = dot(-eye, ray);
    float  gap = mid * mid - (dot(eye, eye) - bound * bound);
    if (gap <= 0.0) { return float4(0.0); }
    gap = sqrt(gap);
    float near = max(mid - gap, 0.0);

    // Front to back, so a nearer ball absorbs the light of the ones behind it
    // without any sorting.
    float  dt      = (mid + gap - near) / float(steps);
    float3 sun     = normalize(float3(-0.42, 0.70, 0.58));

    // How bright the desktop behind the orb is: 0 over a dark one, 1 over
    // white. Read straight through rather than through the lens, and read here
    // rather than after the march, because the balls need it too — the
    // refraction offset is a small fraction of the band this smoothstep spans,
    // so taking it from the unbent position costs nothing visible.
    constexpr sampler bilinear(mag_filter::linear, min_filter::linear,
                               address::clamp_to_edge);
    float  pale = 0.0;
    // Not merely whether there is a texture, but whether it is aimed at us. A
    // drag onto another display leaves the registration pointing off the far edge
    // of a capture of the display we have left, and sampling there clamps to an
    // edge column — from which the orb concluded the desktop behind it was dark
    // and rendered its dark-desktop appearance over a white page.
    bool aimed = all(u.backdropOrigin > -0.02)
              && all(u.backdropOrigin + u.backdropSize < 1.02);
    if (aimed && !is_null_texture(desktop)) {
        float2 straight = float2(in.uv.x, -in.uv.y) * 0.5 + 0.5;
        float3 behind = desktop.sample(bilinear,
                                       u.backdropOrigin + straight * u.backdropSize).rgb;
        pale = smoothstep(0.34, 0.86, dot(behind, float3(0.2126, 0.7152, 0.0722)));
    }
    float3 emitted = float3(0.0);
    float3 aura    = float3(0.0);
    float  covered = 0.0;
    float  through = 1.0;
    float  nearest = -1e9;
    float3 nrm     = -ray;
    bool   entered = false;

    float far = mid + gap;
    for (int j = 0; j < n; ++j) {
        float3 oc = eye - lobes[j].xyz;
        float  ballRadius = lobes[j].w * 0.62;
        float  a  = tight * 0.16 / (ballRadius * ballRadius);
        float  m  = -dot(oc, ray);
        float  h2 = max(dot(oc, oc) - m * m, 0.0);
        float  root = sqrt(a);
        aura += sessionColour[j].rgb * exp(-a * h2)
              * 0.8862269255 / root
              * (erfApprox(root * (far - m)) - erfApprox(root * (near - m)))
              * lit(ballRadius) * (0.14 + 0.30 * u.glow);
    }

    for (int i = 0; i < steps; ++i) {
        float3 p = eye + ray * (near + (float(i) + 0.5) * dt);
        float3 grad;
        float  h = shellField(p, n, lobes, grad);
        nearest = max(nearest, h);

        if (h <= 0.0) { continue; }
        if (!entered) { entered = true; nrm = normalize(grad); }
        if (through < 0.004) { continue; }

        for (int j = 0; j < n; ++j) {
            float4 s = lobes[j];
            float3 d = p - s.xyz;
            float  ballRadius = s.w * 0.62;
            float  q  = dot(d, d) / (ballRadius * ballRadius);
            float  r  = sqrt(q);
            // Where this ray passes the ball's centre, as a fraction of its
            // radius: 0 through the middle of the visible disc, 1 grazing its
            // limb. Constant the whole way along the ray, which is what makes it
            // the marble's *face* coordinate. Everything that has to read as
            // surface — the hot pip, the shading towards the limb, the skin —
            // keys off this. Keying off `r` instead shades the volume, and a
            // solid body then hides its own centre: the march runs front to
            // back, so it is opaque long before it reaches the middle.
            float  along = dot(d, ray);
            float  disc  = sqrt(max(dot(d, d) - along * along, 0.0)) / ballRadius;

            // A session's ball is a glass marble: a solid body out to a hard
            // edge, a white-hot centre, a bright skin at its own limb and a
            // specular caught off the same light the shell uses. The body was a
            // gaussian, which fades to vapour well inside the ball's own limb —
            // that reads as haze on a dark desktop and as nothing at all on a
            // white one. A subagent's pebble keeps the gaussian and drops the
            // rest, so it stays a wisp of vapour riding along.
            bool   child = sessionColour[j].w < childCut;
            // The edge is softened by about a pixel, in the ball's own units, so
            // it is antialiased at every size instead of a fixed fraction that
            // is hard on a big ball and mush on a small one.
            float  soft = clamp(pxs * 1.6 / ballRadius, 0.02, 0.30);
            // Descending, written the long way round: smoothstep is undefined
            // when its edges are given high to low, and silently comes out as a
            // faint wash rather than a solid body.
            float  bulk = child ? exp(-tight * 0.30 * q)
                                : 1.0 - smoothstep(1.0 - soft, 1.0, r);
            float  core = child ? 0.0 : exp(-tight * 12.0 * disc * disc);
            float  skin = child ? 0.0 : exp(-26.0 * (disc - 0.88) * (disc - 0.88));
            // Only the body makes a marble solid. The pip and the skin shade what
            // the body already covers and add no density of their own — given
            // density they punch through whatever is in front, so a marble
            // behind another one showed as a bright ring around a dark middle.
            float  density = clamp(bulk * (child ? 1.1 : 1.6)
                                   * dt * lit(ballRadius) * (child ? 0.55 : 1.0),
                                   0.0, 1.0);
            // Across the marble's face: the status hue through the body,
            // deepening towards the limb the way a glass bead does, and a
            // white-hot pip at the centre. Without the gradient a solid body is
            // a flat disc of colour — the density alone cannot shade it, because
            // the march is front to back and the front face is all that shows.
            //
            // The pip is a fraction of the ball wide, so on a pebble it covers
            // the whole visible disc and the hue is lost — it went white the
            // moment it was bright enough to see. Narrowed by the same factor it
            // was brightened by, so a big ball keeps its glare and a small one
            // keeps its colour.
            // How far the hue drops towards the limb. Over white that drop is
            // what gives the bead its glass edge; over a dark desktop the
            // marble reads only by being brighter than what it sits on, and
            // halving it there left the bead looking unlit.
            float  deep = mix(0.74, 0.50, pale);
            float3 face = mix(sessionColour[j].rgb, sessionColour[j].rgb * deep,
                              smoothstep(0.1, 1.0, disc));
            float3 tint = mix(face, float3(1.0, 0.98, 0.94),
                              clamp(core * 1.6 / lit(ballRadius), 0.0, 1.0));
            // The march runs front to back, so the first samples inside a ball
            // are its front face and d/radius there is the facing normal.
            float  gloss = child ? 0.0
                         : pow(clamp(dot(d / ballRadius, sun), 0.0, 1.0), 26.0);
            // The pip and the specular are light the marble throws, added rather
            // than mixed, so the centre blooms instead of merely going pale.
            emitted += (tint * (1.0 + 0.8 * skin) + core * 2.4 + gloss * 1.4)
                     * (1.0 + 0.55 * u.glow) * density * through;
            covered += density * through;
            through *= 1.0 - density;

        }
    }

    float  diff = clamp(dot(nrm, sun), 0.0, 1.0);
    float  fres = clamp(1.0 - abs(dot(nrm, ray)), 0.0, 1.0);

    // One continuous alpha across body and halo. Fading the body out *before*
    // the halo begins leaves a transparent annulus, which reads as a black ring.
    // Fixed in field units, the fade was a different number of pixels at every
    // point on the silhouette, which is what makes an edge crawl. Taken from the
    // screen-space gradient it is about a pixel wide wherever it lands.
    float grain = max(fwidth(nearest), 1e-5);
    float edge  = smoothstep(-grain, grain, nearest);

    // The shell is a lens over the desktop behind it. Offsetting along the
    // refracted ray leaves the centre untouched, where the film faces the eye
    // and bends nothing — so the orb stays as see-through as it was — and
    // displaces hardest at the limb, which is where glass actually shows.
    // Outside the shell the bend is zero, so this is the plain backdrop, which
    // is what the wash below reads.
    bool   lensed = aimed && !is_null_texture(desktop);
    float3 seen   = float3(0.0);
    if (lensed) {
        // The *deviation*, not the refracted ray itself: the ray already fans
        // out with perspective, and keeping that term slid the whole interior
        // sideways instead of bending it.
        float2 bend = (refract(ray, nrm, 1.0 / 1.34) - ray).xy * refraction * edge;
        // The capture runs top-down, so v is flipped and so is the bend's v.
        float2 me   = float2(in.uv.x, -in.uv.y) * 0.5 + 0.5;
        float2 base = u.backdropOrigin + (me + float2(bend.x, -bend.y)) * u.backdropSize;
        seen = desktop.sample(bilinear, base).rgb;
    }

    // The film and the halo glow in the light leaking out of the balls behind
    // that very pixel, so an orange session haloes orange and a blue one blue,
    // and a mixed orb gradates instead of averaging to grey. No white mixed in:
    // the specular below is the only glint, so the hue stays fully saturated.
    // `sheen` is just the fallback for an orb with nothing inside it.
    float  bleed    = max(aura.r, max(aura.g, aura.b));
    float3 glowTint = bleed > 1e-4 ? aura / bleed : sheen;

    // A glow laid over the desktop can only ever take light away from it, so on a
    // bright backdrop the only cue that survives is hue. Deepening that hue was
    // the first answer and it was the wrong one: chroma pushed into a ring one
    // wall thick reads as a rainbow outline drawn around the orb, not as light.
    // The area the colour covers is what carries it instead — see the halo
    // below, which widens over a bright backdrop rather than saturating.

    // Soap-bubble glass: all but invisible face-on, a bright thin wall at the
    // limb, plus a tight specular so the shell catches highlights the way a
    // wet film does. Frosting it milky hid the balls and killed the depth.
    float3 glass  = mix(glowTint * 0.55, glowTint, fres)
                  * (0.45 + 0.55 * diff);

    // Face-on the film is a dim tint, and a dim tint over a white page
    // composites as grey shade rather than as glass — which is what made the
    // orb a dark blob on a light backdrop. Over a pale one the film is matched
    // to what is behind it instead, so face-on it disappears the way real glass
    // does, while the limb keeps its bright wall. The specular is added after,
    // so the glint survives the match.
    // At the limb the wall takes the tint straight, rather than the brighter of
    // the wall and the backdrop: over white the brighter one *is* white, which
    // erased the one ring that reads as a glowing shell.
    if (lensed) { glass = mix(glass, mix(seen, glowTint, fres), pale); }
    glass += pow(diff, 30.0) * 1.7;
    // The wall's own opacity, and the whole reason the shell printed as a
    // rainbow outline over a white page: at the limb this reached 1, so the ring
    // replaced the desktop with undiluted hue. Letting the page through it
    // instead lightens the ring to a tint of that same hue — less saturated
    // without being any less coloured, which is what mixing it towards white
    // could never do (over white that erases it outright).
    float  shellA = clamp(0.05 + (0.95 - 0.42 * pale) * pow(fres, 2.1), 0.0, 1.0);

    // The balls sit *over* the glass rather than adding to it. Adding washed
    // their hue out, because the glass film is nearly white.
    // Over a dark film a marble reads because it is brighter than what it sits
    // on; over a white one it has to be denser than the film to read at all, or
    // it comes out a pale ghost of itself.
    float  cover  = clamp(covered * (1.0 + 0.45 * pale), 0.0, 1.0);
    float3 ball   = emitted / max(covered, 1e-4);
    float3 body   = mix(glass, ball, cover) + aura;
    float  mist   = clamp(dot(aura, float3(0.33)), 0.0, 0.5);
    float  bodyA  = clamp(shellA + (1.0 - shellA) * (cover + mist), 0.0, 1.0);

    // Brighter *and* wider: a halo that only gains alpha still hugs the
    // silhouette, and hugging reads as a harder edge rather than a glow.
    // The bright-backdrop gain goes on the resting term only. Scaling the whole
    // sum drove the hover to a fully opaque ring, which reads as an outline
    // rather than a glow, and it was the resting glow that was faint.
    // The widening is where a bright backdrop is answered. Alpha here is
    // subtraction of the desktop, so over white a narrow glow has only a
    // hard-edged sliver to spend it in; spread over twice the distance the same
    // light reads as spill off the shell, and the hue carries it without having
    // to be pushed. Softened as it widens, or the wider band reads as a disc.
    float reach = (0.34 + 0.22 * u.glow) * (1.0 + 0.60 * pale);
    float halo = min(1.0, (0.22 * (1.0 + 1.30 * pale) + 0.50 * u.glow)
               * pow(clamp(1.0 + nearest / reach, 0.0, 1.0), 3.0 + 0.8 * pale));
    float lit  = edge * bodyA;
    float a    = lit + halo * (1.0 - edge);
    float3 c   = mix(glowTint, body, lit / max(a, 1e-4));
    float3 pre = c * a;                          // the blend expects premultiplied

    // Wherever the lens is painted the pixel must go opaque: the real desktop
    // showing through a displaced copy of itself is a double image.
    if (lensed) {
        pre += seen * edge * (1.0 - a);
        a   += edge * (1.0 - a);
    }

    // Lightning last, and additive: a bolt is light thrown into the bubble, so
    // it lies over the glass and the balls alike rather than being occluded by
    // them. Screen space, not the march — filaments are thinner than a march
    // step, so tracing them costs a hundred noise lookups to render a gap.
    for (int j = 0; j < n; ++j) {
        if (sessionArc[j] <= 0.001) { continue; }
        // Project the ball onto the same plane the ray fan starts from, so its
        // bolts sit where it is drawn: nearer balls throw wider arcs.
        float4 s     = lobes[j];
        float  scale = camera / max(camera - s.z, 1e-3);
        float2 at    = s.xy * scale;
        float2 v     = sp - at;
        float  len   = length(v);
        float  R     = max(s.w * 0.62 * scale, 1e-4);
        float  rr    = len / R;
        if (rr > 1.26) { continue; }

        float3 fl = filament(v / max(len, 1e-4), rr, u.lobeTime,
                             pxs / R, float(j) * 4.719);

        // Brightness comes from the arc, never from the palette, or a navy
        // session would throw a dimmer bolt than a pale one.
        float3 hue = sessionColour[j].rgb;
        hue *= 1.0 / max(max(hue.r, max(hue.g, hue.b)), 1e-3);
        float  g = 2.3 * sessionArc[j] * (1.0 + 0.6 * u.glow) * fl.z;

        // White core, coloured corona, split by width rather than by
        // brightness, so a faint strike is still a white line with a hue around
        // it instead of a coloured smudge.
        float3 light = (mix(hue, float3(1.0), clamp(0.25 + 0.85 * fl.x, 0.0, 1.0)) * fl.x
                     +  hue * fl.y * 0.55) * g;
        // Rolled off on the brightest channel, together: clipping each channel
        // on its own whitens red first and shifts the hue as a bolt brightens.
        light *= 1.0 / (1.0 + 0.40 * max(light.r, max(light.g, light.b)));

        // Additive, and at almost no alpha. Alpha here is *subtraction of the
        // desktop*, so spending it across the whole corona was darkening the
        // wallpaper by more than the bolt gave back — a brown veil on anything
        // pale. Only the opaque core occludes.
        pre += light;
        a    = min(a + clamp(fl.x * g * 0.30, 0.0, 1.0), 1.0);
    }
    return float4(pre, a);
}
