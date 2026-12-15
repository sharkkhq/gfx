// user/lib/gfx/blur_shadow.asm — Separable O(W*H) Box Blur & Multi-Layer Elevation Drop Shadows
// Dependencies: std/gfx/blit.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm
// Zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import, 100% PIC (`sysv_x64` + `aapcs64`).
// Reusable for Pelipper/Wingull frosted glass backdrop, Porygon window shadows, and VEX v1 blur.
// Regions: text

import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color

// ============================================================================
// Constants & Caller-Owned Structs
// ============================================================================

BLUR_MAX_RADIUS = 128

// Canonical Global Elevation Shadow Tiers (shared by Porygon, Wingull, Pelipper, Milotic)
// Every tier resolves to a calibrated two-layer (soft ambient + crisp grounded contact) linear-light drop shadow.
SHADOW_TIER_TOOLTIP          = 0    // Contact (1pt, 2pt, 24) + Ambient (2pt,  8pt, 42)
SHADOW_TIER_FLOATING         = 1    // Contact (1pt, 3pt, 28) + Ambient (3pt, 12pt, 50)
SHADOW_TIER_POPOVER          = 2    // Contact (1pt, 3pt, 36) + Ambient (5pt, 18pt, 70)
SHADOW_TIER_WINDOW_UNFOCUSED = 3    // Contact (1pt, 3pt, 28) + Ambient (3pt, 12pt, 50); supports focus_q16 -> FOCUSED
SHADOW_TIER_WINDOW_FOCUSED   = 4    // Contact (1pt, 4pt, 36) + Ambient (8pt, 26pt, 84)
SHADOW_TIER_DIALOG           = 5    // Contact (2pt, 4pt, 40) + Ambient (8pt, 24pt, 86)

// Caller-owned global elevation shadow request (36 bytes, align 4)
struct ElevationSpec, layout=c
    x:             i32      // +0   caster box left coordinate (px)
    y:             i32      // +4   caster box top coordinate (px)
    width:         i32      // +8   caster box width (px)
    height:        i32      // +12  caster box height (px)
    corner_radius: i32      // +16  caster outer corner radius (px)
    tier:          u32      // +20  SHADOW_TIER_* (0..5)
    scale_q16:     u32      // +24  Q16.16 display scale (65536 = 1x; 0 treated as 1x)
    alpha_u8:      u32      // +28  overall opacity multiplier (0..255; 255 = full strength)
    focus_q16:     u32      // +32  optional 0..65536 focus interpolation (WINDOW_UNFOCUSED -> WINDOW_FOCUSED)
end

assert ElevationSpec.SIZE          == 36
assert ElevationSpec.ALIGN         == 4
assert ElevationSpec.x             == 0
assert ElevationSpec.y             == 4
assert ElevationSpec.width         == 8
assert ElevationSpec.height        == 12
assert ElevationSpec.corner_radius == 16
assert ElevationSpec.tier          == 20
assert ElevationSpec.scale_q16     == 24
assert ElevationSpec.alpha_u8      == 28
assert ElevationSpec.focus_q16     == 32

// Soft rounded elevation drop shadow specification (32 bytes, align 4)
struct ShadowSpec, layout=c
    x:             i32      // +0   caster box left coordinate
    y:             i32      // +4   caster box top coordinate
    width:         i32      // +8   caster box width in pixels
    height:        i32      // +12  caster box height in pixels
    corner_radius: i32      // +16  caster outer corner radius in pixels
    offset_y:      i32      // +20  vertical drop shadow offset in pixels
    spread:        i32      // +24  shadow blur/spread radius in pixels (> 0)
    alpha:         u32      // +28  peak shadow alpha (0..255)
end

assert ShadowSpec.SIZE          == 32
assert ShadowSpec.ALIGN         == 4
assert ShadowSpec.x             == 0
assert ShadowSpec.y             == 4
assert ShadowSpec.width         == 8
assert ShadowSpec.height        == 12
assert ShadowSpec.corner_radius == 16
assert ShadowSpec.offset_y      == 20
assert ShadowSpec.spread        == 24
assert ShadowSpec.alpha         == 28

// Extended soft rounded elevation drop shadow / crisp catch-light specification (40 bytes, align 4)
// First 32 bytes are layout-identical to ShadowSpec; adds independent offset_x and RGB color.
struct ShadowSpecEx, layout=c
    x:             i32      // +0   caster box left coordinate
    y:             i32      // +4   caster box top coordinate
    width:         i32      // +8   caster box width in pixels
    height:        i32      // +12  caster box height in pixels
    corner_radius: i32      // +16  caster outer corner radius in pixels
    offset_y:      i32      // +20  vertical drop shadow offset in pixels
    spread:        i32      // +24  shadow blur/spread radius in pixels (0 = crisp offset bevel)
    alpha:         u32      // +28  peak shadow alpha (0..255, linear-light)
    offset_x:      i32      // +32  horizontal shadow offset in pixels (does not shift caster cutout)
    color_rgb:     u32      // +36  shadow RGB 0x00RRGGBB (0x000000 = black, 0xFFFFFF = catch-light)
end

assert ShadowSpecEx.SIZE          == 40
assert ShadowSpecEx.ALIGN         == 4
assert ShadowSpecEx.x             == 0
assert ShadowSpecEx.y             == 4
assert ShadowSpecEx.width         == 8
assert ShadowSpecEx.height        == 12
assert ShadowSpecEx.corner_radius == 16
assert ShadowSpecEx.offset_y      == 20
assert ShadowSpecEx.spread        == 24
assert ShadowSpecEx.alpha         == 28
assert ShadowSpecEx.offset_x      == 32
assert ShadowSpecEx.color_rgb     == 36

// Re-entrant band blur descriptor for single-core and multi-core 2-pass linear blur (24 bytes, align 8)
struct BlurBandSpec, layout=c
    pixels:        u64      // +0   base pixel buffer pointer (*u32)
    width:         u32      // +8   image width in pixels
    height:        u32      // +12  image height in pixels
    stride_px:     u32      // +16  row stride in pixels (>= width)
    radius:        u32      // +20  box blur radius (1..BLUR_MAX_RADIUS)
end

assert BlurBandSpec.SIZE      == 24
assert BlurBandSpec.ALIGN     == 8
assert BlurBandSpec.pixels    == 0
assert BlurBandSpec.width     == 8
assert BlurBandSpec.height    == 12
assert BlurBandSpec.stride_px == 16
assert BlurBandSpec.radius    == 20

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

// blur_box_separable(pixels: *u32, width: u32, height: u32, stride_px: u32, radius: u32, scratch_row: *u32)
// Exact sliding-window O(W*H) separable horizontal + vertical box blur in-place on premultiplied ARGB8888.
// Caller supplies scratch_row of at least max(width, height) * 4 bytes.
// hydro: function blur_box_separable(pixels: *u32, width: u32, height: u32, stride_px: u32, radius: u32, scratch_row: *u32)
contract blur_box_separable
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// blur_backdrop_linear_horiz_band(spec: *const BlurBandSpec, y0: u32, y1: u32, scratch_row: *u32)
// 100% re-entrant Pass 1 (horizontal linear-light blur) over rows [y0 .. min(y1, height)).
// hydro: function blur_backdrop_linear_horiz_band(spec: *const BlurBandSpec, y0: u32, y1: u32, scratch_row: *u32)
contract blur_backdrop_linear_horiz_band
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// blur_backdrop_linear_vert_band(spec: *const BlurBandSpec, x0: u32, x1: u32, scratch_row: *u32)
// 100% re-entrant Pass 2 (vertical linear-light blur) over columns [x0 .. min(x1, width)).
// Callers dispatching in parallel should align x0/x1 to 16-column (64-byte) L1 cacheline tiles.
// hydro: function blur_backdrop_linear_vert_band(spec: *const BlurBandSpec, x0: u32, x1: u32, scratch_row: *u32)
contract blur_backdrop_linear_vert_band
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2176
    stack_net 0
end

// blur_backdrop_linear(pixels: *u32, width: u32, height: u32, stride_px: u32, radius: u32, scratch_row: *u32)
// True 12-bit linear-light O(W*H) separable box blur for opaque sRGB backdrop surfaces (frosted glass / wallpaper).
// Eliminates gamma-2.2 dark fringing and muddy saturated blurs.
// hydro: function blur_backdrop_linear(pixels: *u32, width: u32, height: u32, stride_px: u32, radius: u32, scratch_row: *u32)
contract blur_backdrop_linear
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2304
    stack_net 0
end

// draw_elevation_shadow_ex(surf: *blit.BlitSurface, spec: *const ShadowSpecEx)
// Linear-light multi-layer rounded drop shadow or crisp offset bevel (spread=0), arbitrary RGB color & offset_x.
// hydro: function draw_elevation_shadow_ex(surf: *blit.BlitSurface, spec: *const ShadowSpecEx)
contract draw_elevation_shadow_ex
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end

// draw_elevation_shadow(surf: *blit.BlitSurface, spec: *const ShadowSpec)
// Multi-layer elementary-style soft rounded drop shadow clipped to surf.clip_*, skipping opaque caster interior.
// hydro: function draw_elevation_shadow(surf: *blit.BlitSurface, spec: *const ShadowSpec)
contract draw_elevation_shadow
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 704
    stack_net 0
end

// resolve_elevation_layers(spec: *const ElevationSpec, out_ambient: *ShadowSpec, out_contact: *ShadowSpec)
// Resolves one canonical global elevation tier (0..5) into DPI-scaled ambient + contact ShadowSpec layers.
// For SHADOW_TIER_WINDOW_UNFOCUSED, spec.focus_q16 (0..65536) smoothly interpolates toward SHADOW_TIER_WINDOW_FOCUSED.
// hydro: function resolve_elevation_layers(spec: *const ElevationSpec, out_ambient: *ShadowSpec, out_contact: *ShadowSpec)
contract resolve_elevation_layers
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

// draw_elevation_tier(surf: *blit.BlitSurface, spec: *const ElevationSpec)
// Renders the canonical two-layer (ambient + contact) global desktop elevation shadow onto a BlitSurface.
// hydro: function draw_elevation_tier(surf: *blit.BlitSurface, spec: *const ElevationSpec)
contract draw_elevation_tier
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 832
    stack_net 0
end

// apply_vibrancy_linear(pixels: *u32, width: u32, height: u32, stride_px: u32, sat_q8: u32)
// In-place 12-bit linear-light Rec.709 chroma saturation boost (Yosemite NSVisualEffectView vibrancy).
// sat_q8: 256 = 1.0x (identity), 384 = 1.5x chroma lift; preserves alpha channel and neutral grays exactly.
// hydro: function apply_vibrancy_linear(pixels: *u32, width: u32, height: u32, stride_px: u32, sat_q8: u32)
contract apply_vibrancy_linear
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// blur_box_separable(arg0=pixels, arg1=width, arg2=height, arg3=stride_px, arg4=radius, arg5=scratch_row)
blur_box_separable:
    do
        let pix_in @ abi.arg0, w_in @ abi.arg1, h_in @ abi.arg2
        let str_in @ abi.arg3, rad_in @ abi.arg4, scr_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if pix_in == 0 then
            ret
        end
        if scr_in == 0 then
            ret
        end
        w_in:32   := w_in:32
        h_in:32   := h_in:32
        str_in:32 := str_in:32
        rad_in:32 := rad_in:32
        if w_in == 0 then
            ret
        end
        if h_in == 0 then
            ret
        end
        if str_in <u w_in then
            ret
        end
        if rad_in == 0 then
            ret
        end
        if rad_in >u BLUR_MAX_RADIUS then
            rad_in = BLUR_MAX_RADIUS
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, width: u64, height: u64, stride_b: u64, rad: u64, scratch: u64, recip: u64, half32: u64, outer: u64, idx: u64, base_ptr: u64, last_idx: u64, tmp_px: u64), align 16
            let acc_a @ abi.s0, acc_r @ abi.s1, acc_g @ abi.s2, acc_b @ abi.s3
            let recip_r @ abi.s4, half_r @ abi.s5

            mem64[stack + frame.pixels] = pix_in
            mem64[stack + frame.width] = w_in
            mem64[stack + frame.height] = h_in
            t0 := str_in
            t0 <<= 2
            mem64[stack + frame.stride_b] = t0
            mem64[stack + frame.rad] = rad_in
            mem64[stack + frame.scratch] = scr_in

            // Precompute exact 32-bit reciprocal: recip = ((1 << 32) + r) / (2*r + 1)
            // Proven bit-exact to round(sum / (2*r + 1)) for ALL r in 1..128 and ALL sums 0..255*(2*r+1).
            a1 := rad_in
            a1 <<= 1
            a1 += 1
            a0 = 1
            a0 <<= 32
            a0 += rad_in
            invoke math.divide_unsigned_64
            recip_r := res
            mem64[stack + frame.recip] = recip_r
            movi @half_r, 0x80000000
            mem64[stack + frame.half32] = half_r

            // ================================================================
            // Pass 1: Horizontal sliding-window blur (row by row)
            // ================================================================
            t0 = mem64[stack + frame.width]
            t0 -= 1
            mem64[stack + frame.last_idx] = t0

            t0 = 0
            mem64[stack + frame.outer] = t0
            t1 = mem64[stack + frame.height]
            while t0 <u t1 do
                // base_ptr = pixels + y * stride_b
                a0 = mem64[stack + frame.stride_b]
                a0 *= t0
                a1 = mem64[stack + frame.pixels]
                a1 += a0
                mem64[stack + frame.base_ptr] = a1

                // Seed window at x = 0: (rad + 1) copies of row[0]
                a2:32 = mem32[a1]
                a3 = mem64[stack + frame.rad]
                a3 += 1

                acc_b := a2
                acc_b &= 0xFF
                acc_b *= a3

                acc_g := a2
                acc_g >>= 8
                acc_g &= 0xFF
                acc_g *= a3

                acc_r := a2
                acc_r >>= 16
                acc_r &= 0xFF
                acc_r *= a3

                acc_a := a2
                acc_a >>= 24
                acc_a &= 0xFF
                acc_a *= a3

                // Add right side k = 1 .. rad (clamped to width - 1)
                a0 = 1
                a3 = mem64[stack + frame.rad]
                while a0 <=u a3 do
                    t0 := a0
                    t1 = mem64[stack + frame.last_idx]
                    if t0 >u t1 then
                        t0 := t1
                    end
                    a2:32 = mem32[a1 + t0 * 4]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b += t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g += t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r += t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a += t0
                    a0 += 1
                end

                // Slide window across x = 0 .. width - 1
                a0 = 0
                a3 = mem64[stack + frame.width]
                while a0 <u a3 do
                    // Emit rounded average pixel to scratch[x]
                    t0 := acc_a
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 24
                    a2 := t0

                    t0 := acc_r
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 16
                    a2 |= t0

                    t0 := acc_g
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 8
                    a2 |= t0

                    t0 := acc_b
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    a2 |= t0

                    t1 = mem64[stack + frame.scratch]
                    mem32[t1 + a0 * 4] = a2:32

                    // Subtract leaving sample at max(0, x - rad)
                    t0 = mem64[stack + frame.rad]
                    if a0 >u t0 then
                        t1 := a0
                        t1 -= t0
                    else
                        t1 = 0
                    end
                    a2:32 = mem32[a1 + t1 * 4]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b -= t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g -= t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r -= t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a -= t0

                    // Add entering sample at min(last_idx, x + rad + 1)
                    t0 = mem64[stack + frame.rad]
                    t1 := a0
                    t1 += t0
                    t1 += 1
                    t0 = mem64[stack + frame.last_idx]
                    if t1 >u t0 then
                        t1 := t0
                    end
                    a2:32 = mem32[a1 + t1 * 4]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b += t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g += t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r += t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a += t0

                    a0 += 1
                end

                // Copy blurred row from scratch back to row buffer
                a0 = 0
                a2 = mem64[stack + frame.scratch]
                while a0 <u a3 do
                    t0:32 = mem32[a2 + a0 * 4]
                    mem32[a1 + a0 * 4] = t0:32
                    a0 += 1
                end

                t0 = mem64[stack + frame.outer]
                t0 += 1
                mem64[stack + frame.outer] = t0
                t1 = mem64[stack + frame.height]
            end

            // ================================================================
            // Pass 2: Vertical sliding-window blur (column by column)
            // ================================================================
            t0 = mem64[stack + frame.height]
            t0 -= 1
            mem64[stack + frame.last_idx] = t0

            t0 = 0
            mem64[stack + frame.outer] = t0
            t1 = mem64[stack + frame.width]
            while t0 <u t1 do
                // base_ptr = pixels + x * 4
                a1 = mem64[stack + frame.pixels]
                a0 := t0
                a0 <<= 2
                a1 += a0
                mem64[stack + frame.base_ptr] = a1

                // Seed window at y = 0: (rad + 1) copies of col[0]
                a2:32 = mem32[a1]
                a3 = mem64[stack + frame.rad]
                a3 += 1

                acc_b := a2
                acc_b &= 0xFF
                acc_b *= a3

                acc_g := a2
                acc_g >>= 8
                acc_g &= 0xFF
                acc_g *= a3

                acc_r := a2
                acc_r >>= 16
                acc_r &= 0xFF
                acc_r *= a3

                acc_a := a2
                acc_a >>= 24
                acc_a &= 0xFF
                acc_a *= a3

                // Add bottom side k = 1 .. rad (clamped to height - 1)
                a0 = 1
                a3 = mem64[stack + frame.rad]
                while a0 <=u a3 do
                    t0 := a0
                    t1 = mem64[stack + frame.last_idx]
                    if t0 >u t1 then
                        t0 := t1
                    end
                    t1 = mem64[stack + frame.stride_b]
                    t0 *= t1
                    a2:32 = mem32[a1 + t0]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b += t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g += t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r += t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a += t0
                    a0 += 1
                end

                // Slide window down y = 0 .. height - 1
                a0 = 0
                a3 = mem64[stack + frame.height]
                while a0 <u a3 do
                    t0 := acc_a
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 24
                    a2 := t0

                    t0 := acc_r
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 16
                    a2 |= t0

                    t0 := acc_g
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    t0 <<= 8
                    a2 |= t0

                    t0 := acc_b
                    t0 *= recip_r
                    t0 += half_r
                    t0 >>= 32
                    a2 |= t0

                    t1 = mem64[stack + frame.scratch]
                    mem32[t1 + a0 * 4] = a2:32

                    // Subtract leaving sample at max(0, y - rad)
                    t0 = mem64[stack + frame.rad]
                    if a0 >u t0 then
                        t1 := a0
                        t1 -= t0
                    else
                        t1 = 0
                    end
                    t0 = mem64[stack + frame.stride_b]
                    t1 *= t0
                    a2:32 = mem32[a1 + t1]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b -= t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g -= t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r -= t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a -= t0

                    // Add entering sample at min(last_idx, y + rad + 1)
                    t0 = mem64[stack + frame.rad]
                    t1 := a0
                    t1 += t0
                    t1 += 1
                    t0 = mem64[stack + frame.last_idx]
                    if t1 >u t0 then
                        t1 := t0
                    end
                    t0 = mem64[stack + frame.stride_b]
                    t1 *= t0
                    a2:32 = mem32[a1 + t1]
                    t0 := a2
                    t0 &= 0xFF
                    acc_b += t0
                    t0 := a2
                    t0 >>= 8
                    t0 &= 0xFF
                    acc_g += t0
                    t0 := a2
                    t0 >>= 16
                    t0 &= 0xFF
                    acc_r += t0
                    t0 := a2
                    t0 >>= 24
                    t0 &= 0xFF
                    acc_a += t0

                    a0 += 1
                end

                // Copy blurred column from scratch back into column x
                a0 = 0
                a2 = mem64[stack + frame.scratch]
                t1 = mem64[stack + frame.stride_b]
                while a0 <u a3 do
                    t0:32 = mem32[a2 + a0 * 4]
                    mem32[a1] = t0:32
                    a1 += t1
                    a0 += 1
                end

                t0 = mem64[stack + frame.outer]
                t0 += 1
                mem64[stack + frame.outer] = t0
                t1 = mem64[stack + frame.width]
            end
        end
        ret
    end

// blur_backdrop_linear_horiz_band(arg0=spec:*BlurBandSpec, arg1=y0, arg2=y1, arg3=scratch_row)
// 100% re-entrant Pass 1: horizontal 12-bit linear-light sliding-window blur over rows [y0 .. min(y1, height)).
blur_backdrop_linear_horiz_band:
    do
        let spec_in @ abi.arg0, y0_in @ abi.arg1, y1_in @ abi.arg2, scr_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let s2l_r @ abi.arg4, l2s_r @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            ret
        end
        if scr_in == 0 then
            ret
        end
        y0_in:32 := y0_in:32
        y1_in:32 := y1_in:32
        t0 = mem64[spec_in + BlurBandSpec.pixels]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.width]
        if t0 == 0 then
            ret
        end
        t1:32 = mem32[spec_in + BlurBandSpec.stride_px]
        if t1 <u t0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.height]
        if t0 == 0 then
            ret
        end
        if y1_in >u t0 then
            y1_in := t0
        end
        if y0_in >=u y1_in then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.radius]
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, width: u64, stride_b: u64, rad: u64, scratch: u64, outer: u64, y_end: u64, last_idx: u64), align 16
            let acc_r @ abi.s0, acc_g @ abi.s1, acc_b @ abi.s2
            let recip_r @ abi.s3, half_r @ abi.s4, idx_r @ abi.s5

            t0 = mem64[spec_in + BlurBandSpec.pixels]
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.width]
            mem64[stack + frame.width] = t0
            t0 -= 1
            mem64[stack + frame.last_idx] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.stride_px]
            t0 <<= 2
            mem64[stack + frame.stride_b] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.radius]
            if t0 >u BLUR_MAX_RADIUS then
                t0 = BLUR_MAX_RADIUS
            end
            mem64[stack + frame.rad] = t0
            mem64[stack + frame.scratch] = scr_in
            mem64[stack + frame.outer] = y0_in
            mem64[stack + frame.y_end] = y1_in

            // recip = ((1 << 32) + (k >> 1)) / k where k = 2 * rad + 1
            a1 := t0
            a1 <<= 1
            a1 += 1
            movi @a0, 4294967296
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            recip_r := res
            movi @half_r, 2147483648

            // Fetch 12-bit linear LUT base pointers once (kept live in s2l_r/l2s_r across the band)
            invoke color.linear_lut_ptrs
            s2l_r := res
            l2s_r := res1

            t0 = mem64[stack + frame.outer]
            t1 = mem64[stack + frame.y_end]
            while t0 <u t1 do
                a1 = mem64[stack + frame.stride_b]
                a1 *= t0
                t0 = mem64[stack + frame.pixels]
                a1 += t0

                // Seed window at x = 0: (rad + 1) copies of row[0] in 12-bit linear light
                a2:32 = mem32[a1]
                a3 = mem64[stack + frame.rad]
                a3 += 1

                a0 := a2
                a0 &= 0xFF
                acc_b = mem16[s2l_r + a0 * 2]
                acc_b *= a3

                a0 := a2
                a0 >>= 8
                a0 &= 0xFF
                acc_g = mem16[s2l_r + a0 * 2]
                acc_g *= a3

                a0 := a2
                a0 >>= 16
                a0 &= 0xFF
                acc_r = mem16[s2l_r + a0 * 2]
                acc_r *= a3

                // Add right side k = 1 .. rad (clamped to width - 1)
                idx_r = 1
                a3 = mem64[stack + frame.rad]
                while idx_r <=u a3 do
                    t0 := idx_r
                    t1 = mem64[stack + frame.last_idx]
                    if t0 >u t1 then
                        t0 := t1
                    end
                    a2:32 = mem32[a1 + t0 * 4]
                    a0 := a2
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_b += t0
                    a0 := a2
                    a0 >>= 8
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_g += t0
                    a0 := a2
                    a0 >>= 16
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_r += t0
                    idx_r += 1
                end

                // Slide x = 0 .. width - 1
                idx_r = 0
                a3 = mem64[stack + frame.width]
                while idx_r <u a3 do
                    // Encode linear12 averages back to sRGB (alpha = 0xFF)
                    movi @t1, 0xFF000000

                    a0 := acc_b
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
                    if a0 >u 4095 then
                        a0 = 4095
                    end
                    t0 = mem8[l2s_r + a0]
                    t1 |= t0

                    a0 := acc_g
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
                    if a0 >u 4095 then
                        a0 = 4095
                    end
                    t0 = mem8[l2s_r + a0]
                    t0 <<= 8
                    t1 |= t0

                    a0 := acc_r
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
                    if a0 >u 4095 then
                        a0 = 4095
                    end
                    t0 = mem8[l2s_r + a0]
                    t0 <<= 16
                    t1 |= t0

                    a2 = mem64[stack + frame.scratch]
                    mem32[a2 + idx_r * 4] = t1:32

                    // Remove left sample max(0, x - rad)
                    t0 = mem64[stack + frame.rad]
                    if idx_r >u t0 then
                        t1 := idx_r
                        t1 -= t0
                    else
                        t1 = 0
                    end
                    a2:32 = mem32[a1 + t1 * 4]
                    a0 := a2
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_b -= t0
                    a0 := a2
                    a0 >>= 8
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_g -= t0
                    a0 := a2
                    a0 >>= 16
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_r -= t0

                    // Add right sample min(last_idx, x + rad + 1)
                    t0 = mem64[stack + frame.rad]
                    t1 := idx_r
                    t1 += t0
                    t1 += 1
                    t0 = mem64[stack + frame.last_idx]
                    if t1 >u t0 then
                        t1 := t0
                    end
                    a2:32 = mem32[a1 + t1 * 4]
                    a0 := a2
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_b += t0
                    a0 := a2
                    a0 >>= 8
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_g += t0
                    a0 := a2
                    a0 >>= 16
                    a0 &= 0xFF
                    t0 = mem16[s2l_r + a0 * 2]
                    acc_r += t0

                    idx_r += 1
                end

                // Copy blurred row from scratch back to row buffer
                idx_r = 0
                a2 = mem64[stack + frame.scratch]
                while idx_r <u a3 do
                    t0:32 = mem32[a2 + idx_r * 4]
                    mem32[a1 + idx_r * 4] = t0:32
                    idx_r += 1
                end

                t0 = mem64[stack + frame.outer]
                t0 += 1
                mem64[stack + frame.outer] = t0
                t1 = mem64[stack + frame.y_end]
            end
        end
        ret
    end

// blur_backdrop_linear_vert_band(arg0=spec:*BlurBandSpec, arg1=x0, arg2=x1, arg3=scratch_row)
// 100% re-entrant Pass 2: vertical 12-bit linear-light sliding-window blur over columns [x0 .. min(x1, width)).
// Both the 16-column tiled loop (rad <= 24) and the fallback loop (rad > 24) are strictly bounded by x1_clamped.
blur_backdrop_linear_vert_band:
    do
        let spec_in @ abi.arg0, x0_in @ abi.arg1, x1_in @ abi.arg2, scr_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let s2l_r @ abi.arg4, l2s_r @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            ret
        end
        if scr_in == 0 then
            ret
        end
        x0_in:32 := x0_in:32
        x1_in:32 := x1_in:32
        t0 = mem64[spec_in + BlurBandSpec.pixels]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.width]
        if t0 == 0 then
            ret
        end
        t1:32 = mem32[spec_in + BlurBandSpec.stride_px]
        if t1 <u t0 then
            ret
        end
        if x1_in >u t0 then
            x1_in := t0
        end
        if x0_in >=u x1_in then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.height]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurBandSpec.radius]
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, height: u64, stride_b: u64, rad: u64, scratch: u64, outer: u64, x_end: u64, last_idx: u64, strip_base: u64, tile_w: u64, y_idx: u64, slot: u64, acc: u32[64], ring: u32[384]), align 16
            let acc_r @ abi.s0, acc_g @ abi.s1, acc_b @ abi.s2
            let recip_r @ abi.s3, half_r @ abi.s4, idx_r @ abi.s5

            t0 = mem64[spec_in + BlurBandSpec.pixels]
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.height]
            mem64[stack + frame.height] = t0
            t0 -= 1
            mem64[stack + frame.last_idx] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.stride_px]
            t0 <<= 2
            mem64[stack + frame.stride_b] = t0
            t0:32 = mem32[spec_in + BlurBandSpec.radius]
            if t0 >u BLUR_MAX_RADIUS then
                t0 = BLUR_MAX_RADIUS
            end
            mem64[stack + frame.rad] = t0
            mem64[stack + frame.scratch] = scr_in
            mem64[stack + frame.outer] = x0_in
            mem64[stack + frame.x_end] = x1_in

            // recip = ((1 << 32) + (k >> 1)) / k where k = 2 * rad + 1
            a1 := t0
            a1 <<= 1
            a1 += 1
            movi @a0, 4294967296
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            recip_r := res
            movi @half_r, 2147483648

            // Fetch 12-bit linear LUT base pointers once (kept live in s2l_r/l2s_r across the band)
            invoke color.linear_lut_ptrs
            s2l_r := res
            l2s_r := res1

            //   - rad <= 24: 16-column L1-cacheline strip-tiled with delayed ring buffer (zero scratch_row growth)
            //   - rad > 24:  fallback 1-column loop using caller scratch_row
            t0 = mem64[stack + frame.rad]
            if t0 <=u 24 then
                t0 = mem64[stack + frame.outer]
                t1 = mem64[stack + frame.x_end]
                while t0 <u t1 do
                    // tile_w = min(16, x_end - outer)
                    a3 := t1
                    a3 -= t0
                    if a3 >u 16 then
                        a3 = 16
                    end
                    mem64[stack + frame.tile_w] = a3

                    // strip_base = pixels + strip_x * 4
                    a1 = mem64[stack + frame.pixels]
                    a0 := t0
                    a0 <<= 2
                    a1 += a0
                    mem64[stack + frame.strip_base] = a1

                    // Seed acc[0..tile_w-1] ({b, g, r, _} per column) with (rad + 1) copies of row 0
                    a2 = mem64[stack + frame.rad]
                    a2 += 1
                    addr_stack @acc_r, frame.acc
                    idx_r = 0
                    while idx_r <u a3 do
                        t0:32 = mem32[a1 + idx_r * 4]

                        a0 := t0
                        a0 &= 0xFF
                        t1 = mem16[s2l_r + a0 * 2]
                        t1 *= a2
                        mem32[acc_r] = t1:32

                        a0 := t0
                        a0 >>= 8
                        a0 &= 0xFF
                        t1 = mem16[s2l_r + a0 * 2]
                        t1 *= a2
                        mem32[acc_r + 4] = t1:32

                        a0 := t0
                        a0 >>= 16
                        a0 &= 0xFF
                        t1 = mem16[s2l_r + a0 * 2]
                        t1 *= a2
                        mem32[acc_r + 8] = t1:32

                        acc_r += 16
                        idx_r += 1
                    end

                    // Add bottom side k = 1 .. rad (clamped to height - 1)
                    acc_g = 1
                    t1 = mem64[stack + frame.rad]
                    while acc_g <=u t1 do
                        t0 := acc_g
                        a0 = mem64[stack + frame.last_idx]
                        if t0 >u a0 then
                            t0 := a0
                        end
                        a0 = mem64[stack + frame.stride_b]
                        t0 *= a0
                        a1 = mem64[stack + frame.strip_base]
                        a1 += t0

                        addr_stack @acc_r, frame.acc
                        idx_r = 0
                        while idx_r <u a3 do
                            a2:32 = mem32[a1 + idx_r * 4]

                            a0 := a2
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            t1:32 = mem32[acc_r]
                            t1 += t0
                            mem32[acc_r] = t1:32

                            a0 := a2
                            a0 >>= 8
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            t1:32 = mem32[acc_r + 4]
                            t1 += t0
                            mem32[acc_r + 4] = t1:32

                            a0 := a2
                            a0 >>= 16
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            t1:32 = mem32[acc_r + 8]
                            t1 += t0
                            mem32[acc_r + 8] = t1:32

                            acc_r += 16
                            idx_r += 1
                        end

                        acc_g += 1
                        t1 = mem64[stack + frame.rad]
                    end

                    // Slide y = 0 .. height - 1 down the 16-column strip with delayed ring buffer
                    t0 = 0
                    mem64[stack + frame.y_idx] = t0
                    mem64[stack + frame.slot] = t0
                    t1 = mem64[stack + frame.height]
                    while t0 <u t1 do
                        // top_row_ptr = strip_base + max(0, y - rad) * stride_b (also flush dst when y >= rad)
                        a0 = mem64[stack + frame.rad]
                        if t0 >u a0 then
                            a1 := t0
                            a1 -= a0
                        else
                            a1 = 0
                        end
                        a2 = mem64[stack + frame.stride_b]
                        a1 *= a2
                        acc_r = mem64[stack + frame.strip_base]
                        acc_r += a1

                        // bot_row_ptr = strip_base + min(last_idx, y + rad + 1) * stride_b
                        a1 := t0
                        a1 += a0
                        a1 += 1
                        t1 = mem64[stack + frame.last_idx]
                        if a1 >u t1 then
                            a1 := t1
                        end
                        a1 *= a2
                        acc_g = mem64[stack + frame.strip_base]
                        acc_g += a1

                        // ring_slot_ptr = &ring[slot * 16]
                        a1 = mem64[stack + frame.slot]
                        a1 <<= 6
                        addr_stack @acc_b, frame.ring
                        acc_b += a1

                        // Inner column loop c = 0 .. tile_w - 1
                        a3 = mem64[stack + frame.tile_w]
                        addr_stack @a1, frame.acc
                        idx_r = 0
                        while idx_r <u a3 do
                            movi @t1, 0xFF000000

                            // Encode B
                            a0:32 = mem32[a1]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            if a0 >u 4095 then
                                a0 = 4095
                            end
                            t0 = mem8[l2s_r + a0]
                            t1 |= t0

                            // Encode G
                            a0:32 = mem32[a1 + 4]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            if a0 >u 4095 then
                                a0 = 4095
                            end
                            t0 = mem8[l2s_r + a0]
                            t0 <<= 8
                            t1 |= t0

                            // Encode R
                            a0:32 = mem32[a1 + 8]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            if a0 >u 4095 then
                                a0 = 4095
                            end
                            t0 = mem8[l2s_r + a0]
                            t0 <<= 16
                            t1 |= t0

                            // Preserve out_px in a2 while updating acc from untouched top_row & bot_row
                            a2 := t1

                            // Subtract top_row[c]
                            t1:32 = mem32[acc_r + idx_r * 4]
                            a0 := t1
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1]
                            a0 -= t0
                            mem32[a1] = a0:32

                            a0 := t1
                            a0 >>= 8
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1 + 4]
                            a0 -= t0
                            mem32[a1 + 4] = a0:32

                            a0 := t1
                            a0 >>= 16
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1 + 8]
                            a0 -= t0
                            mem32[a1 + 8] = a0:32

                            // Add bot_row[c]
                            t1:32 = mem32[acc_g + idx_r * 4]
                            a0 := t1
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1]
                            a0 += t0
                            mem32[a1] = a0:32

                            a0 := t1
                            a0 >>= 8
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1 + 4]
                            a0 += t0
                            mem32[a1 + 4] = a0:32

                            a0 := t1
                            a0 >>= 16
                            a0 &= 0xFF
                            t0 = mem16[s2l_r + a0 * 2]
                            a0:32 = mem32[a1 + 8]
                            a0 += t0
                            mem32[a1 + 8] = a0:32

                            // Once y >= rad, top_row_ptr == pixels[y - rad] is no longer needed: flush delayed ring slot
                            t0 = mem64[stack + frame.y_idx]
                            t1 = mem64[stack + frame.rad]
                            if t0 >=u t1 then
                                a0:32 = mem32[acc_b + idx_r * 4]
                                mem32[acc_r + idx_r * 4] = a0:32
                            end
                            mem32[acc_b + idx_r * 4] = a2:32

                            a1 += 16
                            idx_r += 1
                        end

                        // Advance slot = (slot + 1) % rad
                        a0 = mem64[stack + frame.slot]
                        a0 += 1
                        a1 = mem64[stack + frame.rad]
                        if a0 == a1 then
                            a0 = 0
                        end
                        mem64[stack + frame.slot] = a0

                        t0 = mem64[stack + frame.y_idx]
                        t0 += 1
                        mem64[stack + frame.y_idx] = t0
                        t1 = mem64[stack + frame.height]
                    end

                    // Flush remaining min(rad, height) tail rows from ring into pixels
                    a0 = mem64[stack + frame.height]
                    a1 = mem64[stack + frame.rad]
                    if a0 <=u a1 then
                        t0 = 0
                        a2 = 0
                    else
                        t0 := a0
                        t0 -= a1
                        a2 = mem64[stack + frame.slot]
                    end
                    a3 = mem64[stack + frame.tile_w]
                    while t0 <u a0 do
                        // dst_row = strip_base + flush_y * stride_b
                        t1 = mem64[stack + frame.stride_b]
                        t1 *= t0
                        acc_r = mem64[stack + frame.strip_base]
                        acc_r += t1

                        // ring_slot_ptr = &ring[flush_slot * 16]
                        t1 := a2
                        t1 <<= 6
                        addr_stack @acc_b, frame.ring
                        acc_b += t1

                        idx_r = 0
                        while idx_r <u a3 do
                            t1:32 = mem32[acc_b + idx_r * 4]
                            mem32[acc_r + idx_r * 4] = t1:32
                            idx_r += 1
                        end

                        a2 += 1
                        if a2 == a1 then
                            a2 = 0
                        end
                        t0 += 1
                    end

                    t0 = mem64[stack + frame.outer]
                    t0 += 16
                    mem64[stack + frame.outer] = t0
                    t1 = mem64[stack + frame.x_end]
                end
            else
                t0 = mem64[stack + frame.outer]
                t1 = mem64[stack + frame.x_end]
                while t0 <u t1 do
                    a1 = mem64[stack + frame.pixels]
                    a0 := t0
                    a0 <<= 2
                    a1 += a0

                    // Seed window at y = 0: (rad + 1) copies of col[0] in 12-bit linear light
                    a2:32 = mem32[a1]
                    a3 = mem64[stack + frame.rad]
                    a3 += 1

                    a0 := a2
                    a0 &= 0xFF
                    acc_b = mem16[s2l_r + a0 * 2]
                    acc_b *= a3

                    a0 := a2
                    a0 >>= 8
                    a0 &= 0xFF
                    acc_g = mem16[s2l_r + a0 * 2]
                    acc_g *= a3

                    a0 := a2
                    a0 >>= 16
                    a0 &= 0xFF
                    acc_r = mem16[s2l_r + a0 * 2]
                    acc_r *= a3

                    // Add bottom side k = 1 .. rad (clamped to height - 1)
                    idx_r = 1
                    a3 = mem64[stack + frame.rad]
                    while idx_r <=u a3 do
                        t0 := idx_r
                        t1 = mem64[stack + frame.last_idx]
                        if t0 >u t1 then
                            t0 := t1
                        end
                        t1 = mem64[stack + frame.stride_b]
                        t0 *= t1
                        a2:32 = mem32[a1 + t0]
                        a0 := a2
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_b += t0
                        a0 := a2
                        a0 >>= 8
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_g += t0
                        a0 := a2
                        a0 >>= 16
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_r += t0
                        idx_r += 1
                    end

                    // Slide y = 0 .. height - 1
                    idx_r = 0
                    a3 = mem64[stack + frame.height]
                    while idx_r <u a3 do
                        movi @t1, 0xFF000000

                        a0 := acc_b
                        a0 *= recip_r
                        a0 += half_r
                        a0 >>= 32
                        if a0 >u 4095 then
                            a0 = 4095
                        end
                        t0 = mem8[l2s_r + a0]
                        t1 |= t0

                        a0 := acc_g
                        a0 *= recip_r
                        a0 += half_r
                        a0 >>= 32
                        if a0 >u 4095 then
                            a0 = 4095
                        end
                        t0 = mem8[l2s_r + a0]
                        t0 <<= 8
                        t1 |= t0

                        a0 := acc_r
                        a0 *= recip_r
                        a0 += half_r
                        a0 >>= 32
                        if a0 >u 4095 then
                            a0 = 4095
                        end
                        t0 = mem8[l2s_r + a0]
                        t0 <<= 16
                        t1 |= t0

                        a2 = mem64[stack + frame.scratch]
                        mem32[a2 + idx_r * 4] = t1:32

                        // Remove top sample max(0, y - rad)
                        t0 = mem64[stack + frame.rad]
                        if idx_r >u t0 then
                            t1 := idx_r
                            t1 -= t0
                        else
                            t1 = 0
                        end
                        t0 = mem64[stack + frame.stride_b]
                        t1 *= t0
                        a2:32 = mem32[a1 + t1]
                        a0 := a2
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_b -= t0
                        a0 := a2
                        a0 >>= 8
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_g -= t0
                        a0 := a2
                        a0 >>= 16
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_r -= t0

                        // Add bottom sample min(last_idx, y + rad + 1)
                        t0 = mem64[stack + frame.rad]
                        t1 := idx_r
                        t1 += t0
                        t1 += 1
                        t0 = mem64[stack + frame.last_idx]
                        if t1 >u t0 then
                            t1 := t0
                        end
                        t0 = mem64[stack + frame.stride_b]
                        t1 *= t0
                        a2:32 = mem32[a1 + t1]
                        a0 := a2
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_b += t0
                        a0 := a2
                        a0 >>= 8
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_g += t0
                        a0 := a2
                        a0 >>= 16
                        a0 &= 0xFF
                        t0 = mem16[s2l_r + a0 * 2]
                        acc_r += t0

                        idx_r += 1
                    end

                    // Copy blurred column from scratch back into column x
                    idx_r = 0
                    a2 = mem64[stack + frame.scratch]
                    t1 = mem64[stack + frame.stride_b]
                    while idx_r <u a3 do
                        t0:32 = mem32[a2 + idx_r * 4]
                        mem32[a1] = t0:32
                        a1 += t1
                        idx_r += 1
                    end

                    t0 = mem64[stack + frame.outer]
                    t0 += 1
                    mem64[stack + frame.outer] = t0
                    t1 = mem64[stack + frame.x_end]
                end
            end
        end
        ret
    end

// blur_backdrop_linear(arg0=pixels, arg1=width, arg2=height, arg3=stride_px, arg4=radius, arg5=scratch_row)
// Thin wrapper over blur_backdrop_linear_horiz_band(0, h) + blur_backdrop_linear_vert_band(0, w) (zero duplication).
blur_backdrop_linear:
    do
        let pix_in @ abi.arg0, w_in @ abi.arg1, h_in @ abi.arg2
        let str_in @ abi.arg3, rad_in @ abi.arg4, scr_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let w_s @ abi.s0, h_s @ abi.s1, scr_s @ abi.s2
        let t0 @ abi.t0

        if pix_in == 0 then
            ret
        end
        if scr_in == 0 then
            ret
        end
        w_in:32   := w_in:32
        h_in:32   := h_in:32
        str_in:32 := str_in:32
        rad_in:32 := rad_in:32
        if w_in == 0 then
            ret
        end
        if h_in == 0 then
            ret
        end
        if str_in <u w_in then
            ret
        end
        if rad_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(spec: u8[BlurBandSpec.SIZE]), align 16
            w_s := w_in
            h_s := h_in
            scr_s := scr_in

            addr_stack @t0, frame.spec
            mem64[t0 + BlurBandSpec.pixels] = pix_in
            mem32[t0 + BlurBandSpec.width] = w_in:32
            mem32[t0 + BlurBandSpec.height] = h_in:32
            mem32[t0 + BlurBandSpec.stride_px] = str_in:32
            mem32[t0 + BlurBandSpec.radius] = rad_in:32

            a0 := t0
            a1 = 0
            a2 := h_s
            a3 := scr_s
            invoke blur_backdrop_linear_horiz_band

            addr_stack @a0, frame.spec
            a1 = 0
            a2 := w_s
            a3 := scr_s
            invoke blur_backdrop_linear_vert_band
        end
        ret
    end

// draw_elevation_shadow(arg0=surf:*BlitSurface, arg1=spec:*ShadowSpec)
// Backward-compatible adapter mapping ShadowSpec -> ShadowSpecEx (offset_x=0, color_rgb=0x000000).
draw_elevation_shadow:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a1 @ abi.arg1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, locals(ex: u8[ShadowSpecEx.SIZE]), align 16
            addr_stack @t1, frame.ex
            t0:32 = mem32[spec_in + ShadowSpec.x]
            mem32[t1 + ShadowSpecEx.x] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.y]
            mem32[t1 + ShadowSpecEx.y] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.width]
            mem32[t1 + ShadowSpecEx.width] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.height]
            mem32[t1 + ShadowSpecEx.height] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.corner_radius]
            mem32[t1 + ShadowSpecEx.corner_radius] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.offset_y]
            mem32[t1 + ShadowSpecEx.offset_y] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.spread]
            mem32[t1 + ShadowSpecEx.spread] = t0:32
            t0:32 = mem32[spec_in + ShadowSpec.alpha]
            mem32[t1 + ShadowSpecEx.alpha] = t0:32
            t0 = 0
            mem32[t1 + ShadowSpecEx.offset_x] = t0:32
            mem32[t1 + ShadowSpecEx.color_rgb] = t0:32
            a1 := t1
            invoke draw_elevation_shadow_ex
        end
        ret
    end

// draw_elevation_shadow_ex(arg0=surf:*BlitSurface, arg1=spec:*ShadowSpecEx)
// True 12-bit linear-light soft rounded drop shadow OR crisp offset bevel (spread=0),
// supporting arbitrary RGB color (including light catch-lights) and independent offset_x,
// masking out the unshifted caster rounded rectangle cleanly.
draw_elevation_shadow_ex:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u64, cy: u64, pixels: u64, stride: u64, bx: u64, sx: u64, by: u64, bw: u64, bh: u64, rad: u64, rad2: u64, max_d: u64, inv_max_d: u64, peak_a: u64, shadow_argb: u64, bx1: u64, sx1: u64, cy1: u64, iy0: u64, iy1: u64, skip_x0: u64, skip_x1: u64, skip_y0: u64, skip_y1: u64, x0: u64, rad2_sq: u64, cix0: u64, cix1: u64, ciy0: u64, y1: u64, py: u64, ciy1: u64, dst_ptr: u64, cqy: u64, row_s0: u64, row_s1: u64, s2l: u64, l2s: u64, is_black: u64, ls_r: u64, ls_g: u64, ls_b: u64, mid_x0: u64, mid_x1: u64, row_band_ok: u64), align 16
            let px @ abi.s0, x1_r @ abi.s1, ix0_r @ abi.s2, ix1_r @ abi.s3, qy_r @ abi.s4, qx @ abi.s5

            mem64[stack + frame.surf] = surf_in
            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.stride] = t0

            // Load & validate ShadowSpecEx (keep spec pointer in ix0_r during setup)
            ix0_r := spec_in
            t0:32 = mem32[ix0_r + ShadowSpecEx.width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bw] = t0

            t1:32 = mem32[ix0_r + ShadowSpecEx.height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bh] = t1

            a0:32 = mem32[ix0_r + ShadowSpecEx.spread]
            a0 <<= 32
            a0 >>>= 32
            if a0 <s 0 then
                goto .ret
            end
            a1 := a0
            a1 <<= 1                // max_d = 2 * spread (0 = crisp offset bevel)
            mem64[stack + frame.max_d] = a1

            a2:32 = mem32[ix0_r + ShadowSpecEx.alpha]
            if a2 == 0 then
                goto .ret
            end
            if a2 >u 255 then
                a2 = 255
            end
            mem64[stack + frame.peak_a] = a2

            a2:32 = mem32[ix0_r + ShadowSpecEx.color_rgb]
            movi @a0, 0x00FFFFFF
            a2 &= a0
            movi @a0, 0xFF000000
            a2 |= a0
            mem64[stack + frame.shadow_argb] = a2

            // Clamp corner_radius to [0, min(bw, bh) / 2]
            a2:32 = mem32[ix0_r + ShadowSpecEx.corner_radius]
            a2 <<= 32
            a2 >>>= 32
            if a2 <s 0 then
                a2 = 0
            end
            if t1 <s t0 then
                t0 := t1
            end
            t0 >>= 1
            if a2 >s t0 then
                a2 := t0
            end
            mem64[stack + frame.rad] = a2
            t0 := a2
            t0 <<= 1                // rad2 = 2 * rad (half-pixel units)
            mem64[stack + frame.rad2] = t0
            t1 := t0
            t1 *= t0                // rad2_sq = (2 * rad)^2 for exact corner arc cutout
            mem64[stack + frame.rad2_sq] = t1

            // Unshifted caster origin (bx, cy), bounds [bx, bx1) x [cy, cy1), and caster core arc centers
            t0:32 = mem32[ix0_r + ShadowSpecEx.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx] = t0

            t1 := t0
            t1 += a2
            mem64[stack + frame.skip_x0] = t1
            t1 <<= 1
            mem64[stack + frame.cix0] = t1

            t1 := t0
            a0 = mem64[stack + frame.bw]
            t1 += a0
            mem64[stack + frame.bx1] = t1
            t1 -= a2
            mem64[stack + frame.skip_x1] = t1
            t1 <<= 1
            mem64[stack + frame.cix1] = t1

            // Shifted shadow horizontal origin sx = bx + offset_x, sx1 = sx + bw
            a0:32 = mem32[ix0_r + ShadowSpecEx.offset_x]
            a0 <<= 32
            a0 >>>= 32
            t0 += a0
            mem64[stack + frame.sx] = t0
            t1 := t0
            a0 = mem64[stack + frame.bw]
            t1 += a0
            mem64[stack + frame.sx1] = t1

            t0:32 = mem32[ix0_r + ShadowSpecEx.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.cy] = t0
            t1 := t0
            t1 += a2
            mem64[stack + frame.skip_y0] = t1
            t1 <<= 1
            mem64[stack + frame.ciy0] = t1
            t1 := t0
            a0 = mem64[stack + frame.bh]
            t1 += a0
            mem64[stack + frame.cy1] = t1
            t1 -= a2
            mem64[stack + frame.skip_y1] = t1
            t1 <<= 1
            mem64[stack + frame.ciy1] = t1

            // Shadow box vertical origin by = cy + offset_y
            a0:32 = mem32[ix0_r + ShadowSpecEx.offset_y]
            a0 <<= 32
            a0 >>>= 32
            t0 += a0
            mem64[stack + frame.by] = t0

            // Shifted shadow core arc-center X in 2x half-pixel coordinates
            ix0_r = mem64[stack + frame.sx]
            ix0_r += a2
            ix0_r <<= 1

            ix1_r = mem64[stack + frame.sx1]
            ix1_r -= a2
            ix1_r <<= 1

            t0 = mem64[stack + frame.by]
            t0 += a2
            t0 <<= 1
            mem64[stack + frame.iy0] = t0

            t0 = mem64[stack + frame.by]
            t1 = mem64[stack + frame.bh]
            t0 += t1
            t0 -= a2
            t0 <<= 1
            mem64[stack + frame.iy1] = t0

            // Precompute fixed-point scale inv_max_d = ((255 << 16) + (max_d >> 1)) / max_d when spread > 0
            a1 = mem64[stack + frame.max_d]
            if a1 ~= 0 then
                movi @a0, 16711680      // 255 << 16
                t0 := a1
                t0 >>= 1
                a0 += t0
                invoke math.divide_unsigned_64
                mem64[stack + frame.inv_max_d] = res
            else
                t0 = 0
                mem64[stack + frame.inv_max_d] = t0
            end

            // Clipped outer shadow bounding box: [sx - spread, sx1 + spread) x [by - spread, by + bh + spread)
            px = mem64[stack + frame.surf]
            a0 = mem64[stack + frame.max_d]
            a0 >>= 1                // spread

            t0 = mem64[stack + frame.sx]
            t0 -= a0
            t1:32 = mem32[px + blit.BlitSurface.clip_x0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.x0] = t0

            t0 = mem64[stack + frame.sx1]
            t0 += a0
            t1:32 = mem32[px + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[px + blit.BlitSurface.width]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            x1_r := t0
            t1 = mem64[stack + frame.x0]
            if t1 >=s x1_r then
                goto .ret
            end

            t0 = mem64[stack + frame.by]
            t0 -= a0
            t1:32 = mem32[px + blit.BlitSurface.clip_y0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.py] = t0

            t0 = mem64[stack + frame.by]
            t1 = mem64[stack + frame.bh]
            t0 += t1
            t0 += a0
            t1:32 = mem32[px + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[px + blit.BlitSurface.height]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.y1] = t0
            t1 = mem64[stack + frame.py]
            if t1 >=s t0 then
                goto .ret
            end

            // Fetch shared linear-light LUT pointers ONCE before scanline loop
            invoke color.linear_lut_ptrs
            mem64[stack + frame.s2l] = res
            mem64[stack + frame.l2s] = res1
            a4 := res

            a0 = mem64[stack + frame.shadow_argb]
            movi @t0, 0x00FFFFFF
            t1 := a0
            t1 &= t0
            if t1 == 0 then
                t0 = 1
                mem64[stack + frame.is_black] = t0
                t0 = 0
                mem64[stack + frame.ls_r] = t0
                mem64[stack + frame.ls_g] = t0
                mem64[stack + frame.ls_b] = t0
            else
                t0 = 0
                mem64[stack + frame.is_black] = t0
                t0 := a0
                t0 >>= 16
                t0 &= 0xFF
                t0 = mem16[a4 + t0 * 2]
                mem64[stack + frame.ls_r] = t0
                t0 := a0
                t0 >>= 8
                t0 &= 0xFF
                t0 = mem16[a4 + t0 * 2]
                mem64[stack + frame.ls_g] = t0
                t0 := a0
                t0 &= 0xFF
                t0 = mem16[a4 + t0 * 2]
                mem64[stack + frame.ls_b] = t0
            end

            // Clipped horizontal straight-edge interior span [mid_x0, mid_x1) where qx == 0
            t0 = mem64[stack + frame.sx]
            t1 = mem64[stack + frame.rad]
            t0 += t1
            a0 = mem64[stack + frame.x0]
            if a0 >s t0 then
                t0 := a0
            end
            mem64[stack + frame.mid_x0] = t0

            t0 = mem64[stack + frame.sx1]
            t0 -= t1
            if x1_r <s t0 then
                t0 := x1_r
            end
            mem64[stack + frame.mid_x1] = t0

            t1 = mem64[stack + frame.py]
            t0 = mem64[stack + frame.y1]

            // Scanline loop
            while t1 <s t0 do
                // Compute vertical shadow core distance qy & caster core distance cqy at pixel center py2 = 2*py + 1
                a0 := t1
                a0 <<= 1
                a0 += 1
                a1 = mem64[stack + frame.iy0]
                a2 = mem64[stack + frame.iy1]
                if a0 <s a1 then
                    qy_r := a1
                    qy_r -= a0
                elseif a0 >s a2 then
                    qy_r := a0
                    qy_r -= a2
                else
                    qy_r = 0
                end

                a1 = mem64[stack + frame.ciy0]
                a2 = mem64[stack + frame.ciy1]
                if a0 <s a1 then
                    a1 -= a0
                    mem64[stack + frame.cqy] = a1
                elseif a0 >s a2 then
                    a0 -= a2
                    mem64[stack + frame.cqy] = a0
                else
                    a0 = 0
                    mem64[stack + frame.cqy] = a0
                end

                // Precompute O(1) horizontal unshifted caster interior skip span [row_s0, row_s1) for scanline py
                a2 = 0
                a0 = mem64[stack + frame.cy]
                a1 = mem64[stack + frame.cy1]
                if t1 >=s a0 then
                    if t1 <s a1 then
                        a0 = mem64[stack + frame.skip_y0]
                        a1 = mem64[stack + frame.skip_y1]
                        if t1 >=s a0 then
                            if t1 <s a1 then
                                a0 = mem64[stack + frame.bx]
                                a1 = mem64[stack + frame.bx1]
                            else
                                a0 = mem64[stack + frame.skip_x0]
                                a1 = mem64[stack + frame.skip_x1]
                            end
                        else
                            a0 = mem64[stack + frame.skip_x0]
                            a1 = mem64[stack + frame.skip_x1]
                        end
                    else
                        a0 := x1_r
                        a1 := x1_r
                        a2 = 1
                    end
                else
                    a0 := x1_r
                    a1 := x1_r
                    a2 = 1
                end
                mem64[stack + frame.row_s0] = a0
                mem64[stack + frame.row_s1] = a1
                if a2 ~= 0 then
                    a0 = mem64[stack + frame.mid_x0]
                    a1 = mem64[stack + frame.mid_x1]
                    if a0 >=s a1 then
                        a2 = 0
                    end
                end
                mem64[stack + frame.row_band_ok] = a2

                // Base pixel pointer for (x0, py)
                t0 = mem64[stack + frame.stride]
                t0 *= t1
                px = mem64[stack + frame.x0]
                t0 += px
                t0 <<= 2
                a0 = mem64[stack + frame.pixels]
                a0 += t0
                mem64[stack + frame.dst_ptr] = a0

                while px <s x1_r do
                    // Fast horizontal straight-edge band (above/below caster, qx == 0 across [mid_x0, mid_x1))
                    t0 = mem64[stack + frame.row_band_ok]
                    if t0 ~= 0 then
                        t1 = mem64[stack + frame.mid_x0]
                        if px == t1 then
                            // Compute row shadow alpha ONCE for dist_core = qy_r
                            t0 := qy_r
                            t1 = mem64[stack + frame.rad2]
                            if t0 >u t1 then
                                t0 -= t1
                            else
                                t0 = 0
                            end
                            t1 = mem64[stack + frame.max_d]
                            if t1 == 0 then
                                if t0 == 0 then
                                    t0 = mem64[stack + frame.peak_a]
                                else
                                    t0 = 0
                                end
                            elseif t0 <u t1 then
                                t1 -= t0
                                a0 = mem64[stack + frame.inv_max_d]
                                t1 *= a0
                                movi @a0, 32768
                                t1 += a0
                                t1 >>= 16
                                if t1 >u 255 then
                                    t1 = 255
                                end
                                t0 := t1
                                t0 *= t1
                                t0 >>= 8
                                t0 *= t1
                                t0 >>= 8
                                a0 := t0
                                a0 *= t1
                                a0 >>= 8
                                t0 += a0
                                t0 >>= 1
                                a1 = mem64[stack + frame.peak_a]
                                t0 *= a1
                                t0 += 128
                                t0 >>= 8
                                if t0 >u 255 then
                                    t0 = 255
                                end
                            else
                                t0 = 0
                            end

                            qx = mem64[stack + frame.mid_x1]
                            if t0 == 0 then
                                // Entire straight-edge span has 0 shadow alpha: skip in O(1)
                                a0 := qx
                                a0 -= px
                                a0 <<= 2
                                a1 = mem64[stack + frame.dst_ptr]
                                a1 += a0
                                mem64[stack + frame.dst_ptr] = a1
                                px := qx
                                goto .check_x
                            end

                            a1 = mem64[stack + frame.is_black]
                            if a1 ~= 0 then
                                // Tight inline black-shadow darkening across [mid_x0, mid_x1)
                                a4 = mem64[stack + frame.s2l]
                                a5 = mem64[stack + frame.l2s]
                                a3 = 255
                                a3 -= t0                    // inv_a (0..254)
                                a1 = mem64[stack + frame.dst_ptr]
                                while px <s qx do
                                    a0:32 = mem32[a1]
                                    t0 := a0
                                    t0 >>= 24
                                    if t0 == 255 then
                                        if a3 == 0 then
                                            movi @t0, 0xFF000000
                                            mem32[a1] = t0:32
                                        else
                                            // Inline linear-light darkening: B, G, R -> a2 (single store!)
                                            // dst pixel in a0, inv_a in a3, s2l in a4, l2s in a5
                                            movi @a2, 0xFF000000

                                            t0 := a0
                                            t0 &= 0xFF
                                            t0 = mem16[a4 + t0 * 2]
                                            t0 *= a3
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            t0 = mem8[a5 + t0]
                                            a2 |= t0

                                            t0 := a0
                                            t0 >>= 8
                                            t0 &= 0xFF
                                            t0 = mem16[a4 + t0 * 2]
                                            t0 *= a3
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            t0 = mem8[a5 + t0]
                                            t0 <<= 8
                                            a2 |= t0

                                            t0 := a0
                                            t0 >>= 16
                                            t0 &= 0xFF
                                            t0 = mem16[a4 + t0 * 2]
                                            t0 *= a3
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            t0 = mem8[a5 + t0]
                                            t0 <<= 16
                                            a2 |= t0
                                            mem32[a1] = a2:32
                                        end
                                    else
                                        // Rare translucent destination fallback
                                        mem64[stack + frame.dst_ptr] = a1
                                        a2 = 255
                                        a2 -= a3
                                        mem64[stack + frame.row_band_ok] = a3   // stash inv_a across call
                                        a1 = mem64[stack + frame.shadow_argb]
                                        invoke color.blend_linear_over
                                        a1 = mem64[stack + frame.dst_ptr]
                                        mem32[a1] = res:32
                                        a3 = mem64[stack + frame.row_band_ok]
                                        a4 = mem64[stack + frame.s2l]
                                        a5 = mem64[stack + frame.l2s]
                                    end
                                    a1 += 4
                                    px += 1
                                end
                                mem64[stack + frame.dst_ptr] = a1
                                t0 = 0
                                mem64[stack + frame.row_band_ok] = t0
                                goto .check_x
                            end
                        end
                    end

                    // O(1) interior skip check for this scanline
                    t0 = mem64[stack + frame.row_s0]
                    t1 = mem64[stack + frame.row_s1]
                    if t0 <s t1 then
                        if px >=s t0 then
                            if px <s t1 then
                                if t1 >s x1_r then
                                    t1 := x1_r
                                end
                                a0 := t1
                                a0 -= px
                                a0 <<= 2
                                a1 = mem64[stack + frame.dst_ptr]
                                a1 += a0
                                mem64[stack + frame.dst_ptr] = a1
                                px := t1
                                goto .check_x
                            end
                        end
                    end

                    // Exact unshifted caster rounded-corner cutout: never paint shadow inside the caster rounded rect!
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.cy]
                    if t0 >=s t1 then
                        t1 = mem64[stack + frame.cy1]
                        if t0 <s t1 then
                            t0 = mem64[stack + frame.bx]
                            if px >=s t0 then
                                t0 = mem64[stack + frame.bx1]
                                if px <s t0 then
                                    a0 := px
                                    a0 <<= 1
                                    a0 += 1
                                    a1 = mem64[stack + frame.cix0]
                                    a2 = mem64[stack + frame.cix1]
                                    if a0 <s a1 then
                                        a1 -= a0
                                        a0 := a1
                                    elseif a0 >s a2 then
                                        a0 -= a2
                                    else
                                        a0 = 0
                                    end
                                    a0 *= a0
                                    t1 = mem64[stack + frame.cqy]
                                    t1 *= t1
                                    a0 += t1
                                    t1 = mem64[stack + frame.rad2_sq]
                                    if a0 <=u t1 then
                                        t1 = mem64[stack + frame.dst_ptr]
                                        t1 += 4
                                        mem64[stack + frame.dst_ptr] = t1
                                        px += 1
                                        goto .check_x
                                    end
                                end
                            end
                        end
                    end

                    // Compute horizontal shifted shadow core distance qx at pixel center px2 = 2*px + 1
                    a0 := px
                    a0 <<= 1
                    a0 += 1
                    if a0 <s ix0_r then
                        qx := ix0_r
                        qx -= a0
                    elseif a0 >s ix1_r then
                        qx := a0
                        qx -= ix1_r
                    else
                        qx = 0
                    end

                    // Exact Euclidean distance to shifted shadow core rect (0 sqrt on straight edges!)
                    if qx == 0 then
                        t0 := qy_r
                    elseif qy_r == 0 then
                        t0 := qx
                    else
                        a0 := qx
                        a0 *= qx
                        t1 := qy_r
                        t1 *= qy_r
                        a0 += t1
                        invoke math.isqrt_64
                        t0 := res
                    end

                    // d_out = max(0, dist_core - 2*rad)
                    t1 = mem64[stack + frame.rad2]
                    if t0 >u t1 then
                        t0 -= t1
                    else
                        t0 = 0
                    end

                    t1 = mem64[stack + frame.max_d]
                    if t1 == 0 then
                        // Crisp 0-blur offset bevel: full peak_a inside shifted silhouette (d_out == 0)
                        if t0 == 0 then
                            t0 = mem64[stack + frame.peak_a]
                        else
                            t0 = 0
                        end
                    elseif t0 <u t1 then
                        // u = max_d - d_out (1..max_d), strictly monotonic decreasing with distance
                        t1 -= t0
                        a0 = mem64[stack + frame.inv_max_d]
                        t1 *= a0
                        movi @a0, 32768
                        t1 += a0
                        t1 >>= 16
                        if t1 >u 255 then
                            t1 = 255
                        end

                        // Smooth Gaussian-tail elementary falloff: profile = ((t^3) + (t^4)) >> 1
                        t0 := t1
                        t0 *= t1
                        t0 >>= 8            // t^2 (0..254)
                        t0 *= t1
                        t0 >>= 8            // t^3 (ambient penumbra)
                        a0 := t0
                        a0 *= t1
                        a0 >>= 8            // t^4 (soft outer feathering)
                        t0 += a0
                        t0 >>= 1

                        // Scale by peak shadow alpha
                        a1 = mem64[stack + frame.peak_a]
                        t0 *= a1
                        t0 += 128
                        t0 >>= 8
                        if t0 >u 255 then
                            t0 = 255
                        end
                    else
                        t0 = 0
                    end

                    if t0 ~= 0 then
                        a1 = mem64[stack + frame.dst_ptr]
                        a0:32 = mem32[a1]
                        a2 := t0
                        t1 := a0
                        t1 >>= 24
                        if t1 == 255 then
                            if a2 == 255 then
                                t0 = mem64[stack + frame.shadow_argb]
                                mem32[a1] = t0:32
                            else
                                a4 = mem64[stack + frame.s2l]
                                a5 = mem64[stack + frame.l2s]
                                a3 = 255
                                a3 -= a2                // inv_a
                                movi @qx, 0xFF000000    // qx is dead after SDF; use as accumulator
                                t0 = mem64[stack + frame.is_black]
                                if t0 ~= 0 then
                                    // Inline black-shadow linear-light darkening over opaque dst
                                    t0 := a0
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    t0 = mem8[a5 + t0]
                                    qx |= t0

                                    t0 := a0
                                    t0 >>= 8
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    t0 = mem8[a5 + t0]
                                    t0 <<= 8
                                    qx |= t0

                                    t0 := a0
                                    t0 >>= 16
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    t0 = mem8[a5 + t0]
                                    t0 <<= 16
                                    qx |= t0
                                    mem32[a1] = qx:32
                                else
                                    // Inline colored-shadow / catch-light linear-light blend over opaque dst
                                    t0 := a0
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t1 = mem64[stack + frame.ls_b]
                                    t1 *= a2
                                    t0 += t1
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    if t0 >u 4095 then
                                        t0 = 4095
                                    end
                                    t0 = mem8[a5 + t0]
                                    qx |= t0

                                    t0 := a0
                                    t0 >>= 8
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t1 = mem64[stack + frame.ls_g]
                                    t1 *= a2
                                    t0 += t1
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    if t0 >u 4095 then
                                        t0 = 4095
                                    end
                                    t0 = mem8[a5 + t0]
                                    t0 <<= 8
                                    qx |= t0

                                    t0 := a0
                                    t0 >>= 16
                                    t0 &= 0xFF
                                    t0 = mem16[a4 + t0 * 2]
                                    t0 *= a3
                                    t1 = mem64[stack + frame.ls_r]
                                    t1 *= a2
                                    t0 += t1
                                    t0 += 128
                                    t1 := t0
                                    t1 >>= 8
                                    t0 += t1
                                    t0 >>= 8
                                    if t0 >u 4095 then
                                        t0 = 4095
                                    end
                                    t0 = mem8[a5 + t0]
                                    t0 <<= 16
                                    qx |= t0
                                    mem32[a1] = qx:32
                                end
                            end
                        else
                            a1 = mem64[stack + frame.shadow_argb]
                            invoke color.blend_linear_over
                            a1 = mem64[stack + frame.dst_ptr]
                            mem32[a1] = res:32
                        end
                    end

                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    px += 1
                .check_x:
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

// resolve_elevation_layers(arg0=spec:*ElevationSpec, arg1=out_ambient:*ShadowSpec, arg2=out_contact:*ShadowSpec)
// Resolves one canonical global elevation tier (0..5) into DPI-scaled ambient + contact ShadowSpec layers.
resolve_elevation_layers:
    do
        let spec_in @ abi.arg0, amb_in @ abi.arg1, con_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            ret
        end
        if amb_in == 0 then
            ret
        end
        if con_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let spec_p @ abi.s0, amb_p @ abi.s1, con_p @ abi.s2
            let sc_q @ abi.s3, alpha_m @ abi.s4, focus_q @ abi.s5

            spec_p := spec_in
            amb_p  := amb_in
            con_p  := con_in

            // Copy shared caster geometry (x, y, width, height, corner_radius) to both layers
            t0:32 = mem32[spec_p + ElevationSpec.x]
            mem32[amb_p + ShadowSpec.x] = t0:32
            mem32[con_p + ShadowSpec.x] = t0:32
            t0:32 = mem32[spec_p + ElevationSpec.y]
            mem32[amb_p + ShadowSpec.y] = t0:32
            mem32[con_p + ShadowSpec.y] = t0:32
            t0:32 = mem32[spec_p + ElevationSpec.width]
            mem32[amb_p + ShadowSpec.width] = t0:32
            mem32[con_p + ShadowSpec.width] = t0:32
            t0:32 = mem32[spec_p + ElevationSpec.height]
            mem32[amb_p + ShadowSpec.height] = t0:32
            mem32[con_p + ShadowSpec.height] = t0:32
            t0:32 = mem32[spec_p + ElevationSpec.corner_radius]
            mem32[amb_p + ShadowSpec.corner_radius] = t0:32
            mem32[con_p + ShadowSpec.corner_radius] = t0:32

            sc_q:32 = mem32[spec_p + ElevationSpec.scale_q16]
            if sc_q == 0 then
                movi @sc_q, math.SCALE_ONE
            end

            alpha_m:32 = mem32[spec_p + ElevationSpec.alpha_u8]
            if alpha_m >u 255 then
                alpha_m = 255
            end

            focus_q = 0
            a5:32 = mem32[spec_p + ElevationSpec.tier]
            if a5 == SHADOW_TIER_WINDOW_UNFOCUSED then
                focus_q:32 = mem32[spec_p + ElevationSpec.focus_q16]
                movi @t0, math.SCALE_ONE
                if focus_q >=u t0 then
                    a5 = SHADOW_TIER_WINDOW_FOCUSED
                    focus_q = 0
                end
            end

            // Select canonical preset table:
            //   a2 = amb_oy_pt, a3 = amb_sp_pt, a4 = amb_alpha
            //   contact raw logical presets stored directly into con_p temporarily
            if a5 == SHADOW_TIER_TOOLTIP then
                a2 = 2
                a3 = 8
                a4 = 42
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 2
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 24
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_FLOATING then
                a2 = 3
                a3 = 12
                a4 = 50
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 3
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 28
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_POPOVER then
                a2 = 5
                a3 = 18
                a4 = 70
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 3
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 36
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_WINDOW_UNFOCUSED then
                a2 = 3
                a3 = 12
                a4 = 50
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 3
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 28
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_WINDOW_FOCUSED then
                a2 = 8
                a3 = 26
                a4 = 84
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 4
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 36
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            else
                // SHADOW_TIER_DIALOG (and safe fallback for any unknown tier)
                a2 = 8
                a3 = 24
                a4 = 86
                t0 = 2
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 4
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 40
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            end

            // Scale ambient offset_y
            a0 := a2
            a1 := sc_q
            invoke math.scale_q16_min1
            if focus_q ~= 0 then
                a5 := res
                a0 = 8
                a1 := sc_q
                invoke math.scale_q16_min1
                if res >u a5 then
                    res -= a5
                    res *= focus_q
                    movi @t0, 32768
                    res += t0
                    res >>= 16
                    res += a5
                else
                    res := a5
                end
            end
            mem32[amb_p + ShadowSpec.offset_y] = res:32

            // Scale ambient spread
            a0 := a3
            a1 := sc_q
            invoke math.scale_q16_min1
            if focus_q ~= 0 then
                a5 := res
                a0 = 26
                a1 := sc_q
                invoke math.scale_q16_min1
                if res >u a5 then
                    res -= a5
                    res *= focus_q
                    movi @t0, 32768
                    res += t0
                    res >>= 16
                    res += a5
                else
                    res := a5
                end
            end
            mem32[amb_p + ShadowSpec.spread] = res:32

            // Compute ambient alpha (interpolated by focus_q if active, then scaled by alpha_m / 255)
            t0 := a4
            if focus_q ~= 0 then
                t1 = 84
                t1 -= t0
                t1 *= focus_q
                movi @a0, 32768
                t1 += a0
                t1 >>= 16
                t0 += t1
            end
            t0 *= alpha_m
            t0 += 128
            t1 := t0
            t1 >>= 8
            t0 += t1
            t0 >>= 8
            mem32[amb_p + ShadowSpec.alpha] = t0:32

            // Scale contact offset_y (WINDOW_UNFOCUSED & WINDOW_FOCUSED both use 1pt)
            a0:32 = mem32[con_p + ShadowSpec.offset_y]
            a1 := sc_q
            invoke math.scale_q16_min1
            mem32[con_p + ShadowSpec.offset_y] = res:32

            // Scale contact spread
            a0:32 = mem32[con_p + ShadowSpec.spread]
            a1 := sc_q
            invoke math.scale_q16_min1
            if focus_q ~= 0 then
                a5 := res
                a0 = 4
                a1 := sc_q
                invoke math.scale_q16_min1
                if res >u a5 then
                    res -= a5
                    res *= focus_q
                    movi @t0, 32768
                    res += t0
                    res >>= 16
                    res += a5
                else
                    res := a5
                end
            end
            mem32[con_p + ShadowSpec.spread] = res:32

            // Compute contact alpha
            t0:32 = mem32[con_p + ShadowSpec.alpha]
            if focus_q ~= 0 then
                t1 = 36
                t1 -= t0
                t1 *= focus_q
                movi @a0, 32768
                t1 += a0
                t1 >>= 16
                t0 += t1
            end
            t0 *= alpha_m
            t0 += 128
            t1 := t0
            t1 >>= 8
            t0 += t1
            t0 >>= 8
            mem32[con_p + ShadowSpec.alpha] = t0:32
        end
        ret
    end

// draw_elevation_tier(arg0=surf:*BlitSurface, arg1=spec:*ElevationSpec)
// Renders the canonical two-layer (soft ambient + crisp contact) global elevation shadow onto surf.
draw_elevation_tier:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let t0 @ abi.t0

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, locals(amb: u8[ShadowSpec.SIZE], con: u8[ShadowSpec.SIZE]), align 16
            let surf_p @ abi.s0
            surf_p := surf_in

            a0 := spec_in
            addr_stack @a1, frame.amb
            addr_stack @a2, frame.con
            invoke resolve_elevation_layers

            addr_stack @a1, frame.amb
            t0:32 = mem32[a1 + ShadowSpec.alpha]
            if t0 ~= 0 then
                a0 := surf_p
                invoke draw_elevation_shadow
            end

            addr_stack @a1, frame.con
            t0:32 = mem32[a1 + ShadowSpec.alpha]
            if t0 ~= 0 then
                a0 := surf_p
                invoke draw_elevation_shadow
            end
        end
        ret
    end

// apply_vibrancy_linear(arg0=pixels:*u32, arg1=width:u32, arg2=height:u32, arg3=stride_px:u32, arg4=sat_q8:u32)
// In-place 12-bit linear-light Rec.709 chroma boost for Yosemite frosted-glass vibrancy.
apply_vibrancy_linear:
    do
        let pix_in @ abi.arg0, w_in @ abi.arg1, h_in @ abi.arg2, str_in @ abi.arg3, sat_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if pix_in == 0 then
            ret
        end
        w_in:32   := w_in:32
        h_in:32   := h_in:32
        str_in:32 := str_in:32
        sat_in:32 := sat_in:32
        if w_in == 0 then
            ret
        end
        if h_in == 0 then
            ret
        end
        if str_in <u w_in then
            ret
        end
        if sat_in == 256 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(row_ptr: u64, row_bytes: u64, w_cnt: u64, h_rem: u64, sat_q: u64, s2l: u64, l2s: u64), align 16
            let cur_p @ abi.s0, x_rem @ abi.s1, s2l_p @ abi.s2, l2s_p @ abi.s3, lum_y @ abi.s4, out_px @ abi.s5

            mem64[stack + frame.row_ptr] = pix_in
            t0 := str_in
            t0 <<= 2
            mem64[stack + frame.row_bytes] = t0
            mem64[stack + frame.w_cnt] = w_in
            mem64[stack + frame.h_rem] = h_in
            mem64[stack + frame.sat_q] = sat_in

            invoke color.linear_lut_ptrs
            s2l_p := res
            l2s_p := res1
            mem64[stack + frame.s2l] = s2l_p
            mem64[stack + frame.l2s] = l2s_p

            a5 = mem64[stack + frame.sat_q]
            t0 = mem64[stack + frame.h_rem]
            while t0 ~= 0 do
                cur_p = mem64[stack + frame.row_ptr]
                x_rem = mem64[stack + frame.w_cnt]
                while x_rem ~= 0 do
                    a0:32 = mem32[cur_p]
                    // Extract sRGB R, G, B -> 12-bit linear (a1=lr, a2=lg, a3=lb)
                    t1 := a0
                    t1 >>= 16
                    t1 &= 0xFF
                    a1 = mem16[s2l_p + t1 * 2]

                    t1 := a0
                    t1 >>= 8
                    t1 &= 0xFF
                    a2 = mem16[s2l_p + t1 * 2]

                    t1 := a0
                    t1 &= 0xFF
                    a3 = mem16[s2l_p + t1 * 2]

                    // Skip neutral grays (lr == lg == lb) with zero work
                    if a1 ~= a2 then
                        goto .boost
                    end
                    if a2 ~= a3 then
                        goto .boost
                    end
                    goto .next_x

                .boost:
                    // Rec.709 linear luminance: Y = (54*lr + 183*lg + 19*lb + 128) >> 8
                    lum_y := a1
                    t0 = 54
                    lum_y *= t0
                    t1 := a2
                    t0 = 183
                    t1 *= t0
                    lum_y += t1
                    t1 := a3
                    t0 = 19
                    t1 *= t0
                    lum_y += t1
                    lum_y += 128
                    lum_y >>= 8

                    // Taper chroma lift smoothly near Y -> 0 (Y < 64) to avoid amplifying 8-bit dark shadow noise
                    a4 := a5
                    if lum_y <u 64 then
                        if a5 >u 256 then
                            a4 -= 256
                            a4 *= lum_y
                            a4 >>= 6
                            a4 += 256
                        end
                    end

                    // Preserve alpha byte
                    movi @t1, 0xFF000000
                    out_px := a0
                    out_px &= t1

                    // Boost R
                    t1 := a1
                    t1 -= lum_y
                    t1 *= a4
                    t1 += 128
                    t1 >>>= 8
                    t1 += lum_y
                    if t1 <s 0 then
                        t1 = 0
                    elseif t1 >s 4095 then
                        t1 = 4095
                    end
                    t1 = mem8[l2s_p + t1]
                    t1 <<= 16
                    out_px |= t1

                    // Boost G
                    t1 := a2
                    t1 -= lum_y
                    t1 *= a4
                    t1 += 128
                    t1 >>>= 8
                    t1 += lum_y
                    if t1 <s 0 then
                        t1 = 0
                    elseif t1 >s 4095 then
                        t1 = 4095
                    end
                    t1 = mem8[l2s_p + t1]
                    t1 <<= 8
                    out_px |= t1

                    // Boost B
                    t1 := a3
                    t1 -= lum_y
                    t1 *= a4
                    t1 += 128
                    t1 >>>= 8
                    t1 += lum_y
                    if t1 <s 0 then
                        t1 = 0
                    elseif t1 >s 4095 then
                        t1 = 4095
                    end
                    t1 = mem8[l2s_p + t1]
                    out_px |= t1

                    mem32[cur_p] = out_px:32

                .next_x:
                    cur_p += 4
                    x_rem -= 1
                end

                t1 = mem64[stack + frame.row_ptr]
                a4 = mem64[stack + frame.row_bytes]
                t1 += a4
                mem64[stack + frame.row_ptr] = t1

                t0 = mem64[stack + frame.h_rem]
                t0 -= 1
                mem64[stack + frame.h_rem] = t0
            end
        end
        ret
    end

end
