#include <metal_stdlib>
using namespace metal;

constant float tight = 3.0;          // lobe falloff; lower fuses them more
constant float coreRadius = 0.68;
constant float bound = 1.70;         // encloses every lobe, so the march can stop
constant int   steps = 48;
constant int   maxLobes = 6;
constant float camera = 2.6;         // eye distance; smaller exaggerates depth
constant float3 sheen = float3(0.66, 0.76, 0.96);

struct Uniforms {
    float  lobeTime;
    float  spread;
    int    count;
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

// Session i's 3D centre in xyz and its radius in w. Two angles advance at
// different rates, so a session wanders over its orbit sphere and passes both
// in front of and behind the others. The golden angle spaces the starts.
static inline float4 lobe(int i, float t, float spread) {
    float f = float(i);
    float a = t * (0.34 + 0.09 * f) + 2.39996 * f;
    float b = t * (0.23 + 0.07 * f) + 1.61803 * f;
    float orbit = spread * (0.72 + 0.28 * fract(f * 0.618));
    return float4(orbit * cos(a) * cos(b),
                  orbit * sin(a),
                  orbit * cos(a) * sin(b),
                  0.60 - 0.03 * f);
}

// Lobe centres for this frame, relaxed so no two balls overlap. Purely a
// function of the uniforms, so every fragment agrees and the clamped push
// introduces no shading artefact. Returns the clamped session count.
static inline int placeLobes(float t, float spread, int count, thread float4 *s) {
    int n = clamp(count, 0, maxLobes);
    for (int i = 0; i < n; ++i) { s[i] = lobe(i, t, spread); }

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
            s[i].xyz += push;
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
                      constant float4 *sessionColour [[buffer(1)]]) {
    float2 sp = in.uv / 0.66;
    float4 lobes[maxLobes];
    int    n = placeLobes(u.lobeTime, u.spread, u.count, lobes);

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
            float  skin = exp(-26.0 * (r - 0.96) * (r - 0.96));
            float  density = clamp((bulk * 0.35 + core * 7.0 + skin * 4.0) * dt, 0.0, 1.0);
            float3 tint = mix(sessionColour[j].rgb, float3(1.0, 0.98, 0.94),
                              clamp(core * 1.6, 0.0, 1.0));
            emitted += tint * (1.0 + 0.7 * skin) * density * through;
            covered += density * through;
            through *= 1.0 - density;

            // A wide, unoccluded bleed, kept faint: enough to tint the dark
            // volume around a ball, not enough to wash the shell out.
            aura += sessionColour[j].rgb * exp(-tight * 0.16 * q) * dt * 0.14;
        }
    }

    float3 sun  = normalize(float3(-0.42, 0.70, 0.58));
    float  diff = clamp(dot(nrm, sun), 0.0, 1.0);
    float  fres = clamp(1.0 - abs(dot(nrm, ray)), 0.0, 1.0);

    // Soap-bubble glass: all but invisible face-on, a bright thin wall at the
    // limb, plus a tight specular so the shell catches highlights the way a
    // wet film does. Frosting it milky hid the balls and killed the depth.
    float3 glass  = mix(float3(0.42, 0.58, 0.86), sheen, fres)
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

    // One continuous alpha across body and halo. Fading the body out *before*
    // the halo begins leaves a transparent annulus, which reads as a black ring.
    float edge = smoothstep(-0.02, 0.02, nearest);
    float halo = 0.22 * pow(clamp(1.0 + nearest / 0.55, 0.0, 1.0), 3.0);
    float lit  = edge * bodyA;
    float a    = lit + halo * (1.0 - edge);
    float3 c   = mix(sheen, body, lit / max(a, 1e-4));
    return float4(c * a, a);
}
