#include <metal_stdlib>
using namespace metal;

constant float tight = 3.0;          // lobe falloff; lower fuses them more
constant float coreRadius = 0.68;
constant float bound = 1.70;         // encloses every lobe, so the march can stop
constant int   steps = 144;
constant int   maxLobes = 6;
constant float camera = 2.6;         // eye distance; smaller exaggerates depth
constant float3 sheen = float3(0.66, 0.76, 0.96);
constant float refraction = 0.30;    // how far the shell drags the desktop behind it

struct Uniforms {
    float  lobeTime;
    float  spread;
    int    count;
    float  glow;             // 0 resting, up on hover, highest while dragged
    float  spin;             // 0 wandering, 1 locked into the ring (dragging)
    float2 backdropOrigin;   // where the orb's own rect sits inside the capture
    float2 backdropSize;     // and how much of the capture it spans
};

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
static inline float4 lobe(int i, int n, float t, float spread, float spin) {
    float f = float(i);
    float a = t * (0.34 + 0.09 * f) + 2.39996 * f;
    float b = t * (0.23 + 0.07 * f) + 1.61803 * f;
    float wanderOrbit = spread * (0.72 + 0.28 * fract(f * 0.618));
    float3 wander = wanderOrbit * float3(cos(a) * cos(b), sin(a), cos(a) * sin(b));

    float theta = t + 6.28318531 * f / float(max(n, 1));
    float tilt  = 0.42;
    // The ring widens with the crowd, or six balls on a one-ball circle fuse
    // into a solid donut. Stays well inside the shell at the widest.
    float ringOrbit = spread * (0.78 + 0.06 * float(n));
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
                             thread float4 *s) {
    int n = clamp(count, 0, maxLobes);
    for (int i = 0; i < n; ++i) { s[i] = lobe(i, n, t, spread, spin); }

    // Two passes of gentle mutual repulsion: any pair closer than their
    // combined ball radii drifts apart along the line joining them. The gain
    // stays low, because a stiff push visibly snaps.
    for (int pass = 0; pass < 2; ++pass) {
        for (int i = 0; i < n; ++i) {
            float3 push = float3(0.0);
            for (int j = 0; j < n; ++j) {
                if (j == i) { continue; }
                float3 d = s[i].xyz - s[j].xyz;
                float  l = max(length(d), 1e-3);
                float  gapWanted = (s[i].w + s[j].w) * 0.58;
                if (l < gapWanted) { push += d / l * (gapWanted - l) * 0.10; }
            }
            s[i].xyz += push * (1.0 - spin);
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
                      texture2d<float> desktop [[texture(0)]]) {
    float2 sp = in.uv / 0.66;
    float4 lobes[maxLobes];
    int    n = placeLobes(u.lobeTime, u.spread, u.count, u.spin, lobes);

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
    float3 emitted = float3(0.0);
    float3 aura    = float3(0.0);
    float  covered = 0.0;
    float  through = 1.0;
    float  nearest = -1e9;
    float3 nrm     = -ray;
    bool   entered = false;

    for (int i = 0; i < steps; ++i) {
        float3 p = eye + ray * (near + (float(i) + 0.5) * dt);
        float3 grad;
        float  h = shellField(p, n, lobes, grad);
        nearest = max(nearest, h);

        // A wide, unoccluded bleed, kept faint: enough to tint the dark volume
        // around a ball, not enough to wash the shell out. Gathered outside the
        // shell as well, so it can colour the glass film and the halo.
        for (int j = 0; j < n; ++j) {
            float3 d = p - lobes[j].xyz;
            float  ballRadius = lobes[j].w * 0.62;
            aura += sessionColour[j].rgb
                  * exp(-tight * 0.16 * dot(d, d) / (ballRadius * ballRadius))
                  * dt * (0.14 + 0.30 * u.glow);
        }

        if (h <= 0.0) { continue; }
        if (!entered) { entered = true; nrm = normalize(grad); }

        for (int j = 0; j < n; ++j) {
            float4 s = lobes[j];
            float3 d = p - s.xyz;
            float  ballRadius = s.w * 0.62;
            float  q  = dot(d, d) / (ballRadius * ballRadius);
            float  r  = sqrt(q);

            // Three shells to a ball: the body, a white-hot centre, and a thin
            // bright skin at its own limb, so each one reads as a lit bubble
            // rather than a flat disc of colour.
            float  bulk = exp(-tight * q);
            float  core = exp(-tight * 3.0 * q);
            float  skin = exp(-60.0 * (r - 0.96) * (r - 0.96));
            float  density = clamp((bulk * 0.35 + core * 7.0 + skin * 4.0) * dt, 0.0, 1.0);
            float3 tint = mix(sessionColour[j].rgb, float3(1.0, 0.98, 0.94),
                              clamp(core * 1.6, 0.0, 1.0));
            emitted += tint * (1.0 + 0.7 * skin) * (1.0 + 0.55 * u.glow) * density * through;
            covered += density * through;
            through *= 1.0 - density;
        }
    }

    float3 sun  = normalize(float3(-0.42, 0.70, 0.58));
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
    bool   lensed = !is_null_texture(desktop);
    float3 seen   = float3(0.0);
    if (lensed) {
        constexpr sampler bilinear(mag_filter::linear, min_filter::linear,
                                   address::clamp_to_edge);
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

    // A glow laid over the desktop can only ever take light away from it, so on
    // a bright backdrop a saturated hue reads as a dark smudge instead of light.
    // Wash the colour pale and thin the halo as the backdrop brightens: over
    // white a faint tint still reads as a glow, a deep one reads as dirt.
    float behind = dot(seen, float3(0.2126, 0.7152, 0.0722));
    float pale   = smoothstep(0.34, 0.86, behind);
    glowTint = mix(glowTint, mix(glowTint, float3(1.0), 0.72), pale);

    // Soap-bubble glass: all but invisible face-on, a bright thin wall at the
    // limb, plus a tight specular so the shell catches highlights the way a
    // wet film does. Frosting it milky hid the balls and killed the depth.
    float3 glass  = mix(glowTint * 0.55, glowTint, fres)
                  * (0.45 + 0.55 * diff)
                  + pow(diff, 30.0) * 1.7;
    float  shellA = clamp(0.05 + 0.95 * pow(fres, 2.1), 0.0, 1.0);

    // The balls sit *over* the glass rather than adding to it. Adding washed
    // their hue out, because the glass film is nearly white.
    float  cover  = clamp(covered, 0.0, 1.0);
    float3 ball   = emitted / max(covered, 1e-4);
    float3 body   = mix(glass, ball, cover) + aura;
    float  mist   = clamp(dot(aura, float3(0.33)), 0.0, 0.5);
    float  bodyA  = clamp(shellA + (1.0 - shellA) * (cover + mist), 0.0, 1.0);

    // Brighter *and* wider: a halo that only gains alpha still hugs the
    // silhouette, and hugging reads as a harder edge rather than a glow.
    float halo = (0.22 + 0.50 * u.glow)
               * pow(clamp(1.0 + nearest / (0.34 + 0.22 * u.glow), 0.0, 1.0), 3.0)
               * (1.0 - 0.45 * pale);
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
    return float4(pre, a);
}
