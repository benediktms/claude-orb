// The card's glass. Drawn here rather than by `NSGlassEffectView`, because
// macOS renders this process's glass materials against black for as long as the
// orb's screen capture is running — any capture that excludes its own app
// suppresses them. The capture is the one thing in this process that can still
// read behind-window pixels, so the cards refract it the way the orb does.
#include <metal_stdlib>
using namespace metal;

struct GlassUniforms {
    float2 backdropOrigin;   // where the card's own rect sits inside the capture
    float2 backdropSize;     // and how much of the capture it spans
    float2 size;             // the card in points
    float  radius;           // corner radius, in points
    float  highlight;        // 0 resting, 1 hovered
    float  hasBackdrop;      // 0 until the capture is granted and running
    float  light;            // 1 when the desktop is in light mode
};

struct GlassVertex {
    float4 position [[position]];
    float2 uv;
};

/// One triangle over the whole viewport. uv counts from the card's top-left, so
/// it maps straight onto the capture, which counts down from the display's top.
vertex GlassVertex glassVertex(uint id [[vertex_id]]) {
    const float2 corners[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
    GlassVertex out;
    out.position = float4(corners[id], 0, 1);
    out.uv = float2((corners[id].x + 1) * 0.5, (1 - corners[id].y) * 0.5);
    return out;
}

/// Signed distance to a rounded rectangle: negative inside, zero on the edge.
static inline float roundedBox(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

constant float blurRadius = 13.0;    // points; the frost of the glass
constant float lensDepth = 11.0;     // points the rim drags the backdrop inward
constant int   taps = 12;            // spiral samples per fragment

/// Where the pane's brightness rolls off to. Every label on the card is light on
/// dark, so a white window behind the glass has to come down until the text
/// clears it. This is the one knob on the trade: raise it and the card is more
/// see-through over bright content, lower it and the labels read better.
constant float ceiling = 0.52;

/// The same knob mirrored for a light desktop, where the labels are dark on a
/// pale pane and the trade runs the other way: how much *darkness* a backdrop is
/// allowed to keep before black text stops clearing it. Tighter than the dark
/// ceiling because black on near-white is the less forgiving of the two.
constant float floorRoom = 0.14;

/// Enough of a hash to turn the spiral's own pattern into noise. Without it a
/// high-contrast backdrop — terminal text — prints the sample pattern into the
/// glass as visible grain.
static inline float dither(float2 p) {
    return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

fragment float4 glassFragment(GlassVertex in [[stage_in]],
                              constant GlassUniforms &u [[buffer(0)]],
                              texture2d<float> backdrop [[texture(0)]]) {
    // mip_filter, because the taps read a level whose texels are already about
    // as far apart as the taps themselves: that is what makes a dozen samples
    // cover a wide blur without printing their own pattern.
    constexpr sampler smooth(address::clamp_to_edge, filter::linear,
                             mip_filter::linear);

    float2 halfSize = u.size * 0.5;
    float2 centred = in.uv * u.size - halfSize;
    float d = roundedBox(centred, halfSize, u.radius);
    float coverage = saturate(0.5 - d);          // one point of feather on the edge
    if (coverage <= 0.0) {
        discard_fragment();
    }

    // Thickness read off the distance field: 0 in the middle of the card, 1 at
    // the rim. Glass is thickest where you see it edge-on, and that is where it
    // bends and brightens.
    float rim = saturate(1.0 + d / lensDepth);

    // The capture is aimed at the whole panel, but a drag — a drag onto another
    // display above all — leaves the card outside the captured region for as long
    // as the aim takes to catch up, and sampling outside it clamps to whatever
    // colour happens to sit on the region's edge. A pane painted from one edge
    // column of an unrelated display is worse than no pane at all: it is a flat
    // wrong colour that shows none of the backdrop and reads as a bug. So the
    // card falls back to its plain pane until the registration is valid again.
    bool aimed = u.hasBackdrop > 0.5
              && all(u.backdropOrigin > -0.02)
              && all(u.backdropOrigin + u.backdropSize < 1.02);

    float3 colour;
    if (aimed) {
        float2 perPoint = u.backdropSize / u.size;
        // Rays near the rim are pulled towards the card's centre, which is what
        // separates thick glass from a blurred hole punched in the desktop.
        float2 bend = -normalize(centred + float2(1e-4)) * rim * rim * lensDepth;
        float2 base = u.backdropOrigin + in.uv * u.backdropSize;
        float jitter = dither(in.uv * u.size) * 6.283185;
        // Which mip level to read: the one whose texels are roughly the spacing
        // of the taps, so the gaps between them are already filled in.
        float pixelsPerPoint = u.backdropSize.x * float(backdrop.get_width()) / max(u.size.x, 1.0);
        float lod = max(log2(blurRadius * pixelsPerPoint / sqrt(float(taps))), 0.0);
        float3 sum = float3(0.0);
        for (int i = 0; i < taps; ++i) {
            // Golden-angle spiral: even coverage without a separable second pass.
            float angle = 2.399963 * float(i) + jitter;
            float spread = sqrt((float(i) + 0.5) / float(taps));
            float2 offset = float2(cos(angle), sin(angle)) * spread * blurRadius;
            sum += backdrop.sample(smooth, base + (offset + bend) * perPoint, level(lod)).rgb;
        }
        colour = sum / float(taps);
    } else {
        // No capture grant: a plain dark pane, which is what the cards looked
        // like before they refracted anything.
        colour = u.light > 0.5 ? float3(0.90) : float3(0.13);
    }

    // Every label on the card is light on dark, so the pane needs a brightness
    // ceiling: over a white window the backdrop is scaled down until it clears
    // the text, and a dark desktop passes through untouched. Scaling rather than
    // mixing towards grey keeps the backdrop's own colour and structure, and is
    // monotone — a bright window scrolling past darkens the glass smoothly
    // instead of crossing a threshold.
    // On a light desktop the whole trade is mirrored: the pane needs a darkness
    // ceiling instead of a brightness one, and lifts towards black instead of
    // white. Inverting the colour and running the identical curve is that
    // mirror — every constant below then means the same thing in both modes.
    bool pale = u.light > 0.5;
    if (pale) { colour = 1.0 - colour; }
    float cap = pale ? floorRoom : ceiling;

    float luma = dot(colour, float3(0.2126, 0.7152, 0.0722));
    float headroom = saturate(1.0 - luma / cap);
    // A rolloff, not a clamp. Clamping normalises each fragment on its own, so
    // everything above the ceiling lands exactly on it and the glass goes flat —
    // a white page and a grey window behind it come out the same colour. This
    // curve is monotone and never quite reaches the ceiling, so what is behind
    // the card still differs from itself. Scaling the colour by the curve rather
    // than curving each channel keeps the backdrop's hue.
    float rolled = luma / (1.0 + luma / cap);
    colour *= rolled / max(luma, 1e-4);
    // Then the glass's own white lift — but only as far as the ceiling leaves
    // room for. Lifting a backdrop that is already at the ceiling only crushes
    // the range that survived the scaling, and the card stops looking see-through.
    // The hover's share is unconditional, or hovering over a white window would
    // change nothing but the rim.
    colour = mix(colour, float3(1.0), 0.09 * headroom + 0.07 * u.highlight);
    if (pale) { colour = 1.0 - colour; }

    // And the specular edge, brightest along the top where the light sits.
    float edge = smoothstep(2.2, 0.0, abs(d + 1.0));
    float top = 0.55 + 0.45 * saturate(-centred.y / max(halfSize.y, 1.0));
    colour += (pale ? -0.6 : 1.0) * edge * top * (0.22 + 0.30 * u.highlight);

    return float4(colour * coverage, coverage);   // premultiplied, as the orb emits
}
