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
// Every tier resolves to a Yosemite-calibrated two-layer (airy downward ambient + subtle contact) linear-light drop shadow.
SHADOW_TIER_TOOLTIP          = 0    // Contact (1pt, 2pt, 14) + Ambient ( 3pt, 10pt, 26)
SHADOW_TIER_FLOATING         = 1    // Contact (1pt, 2pt, 14) + Ambient ( 4pt, 12pt, 34)
SHADOW_TIER_POPOVER          = 2    // Contact (1pt, 3pt, 18) + Ambient ( 8pt, 22pt, 46)
SHADOW_TIER_WINDOW_UNFOCUSED = 3    // Contact (1pt, 2pt, 12) + Ambient ( 4pt, 16pt, 28); supports focus_q16 -> FOCUSED
SHADOW_TIER_WINDOW_FOCUSED   = 4    // Contact (1pt, 3pt, 20) + Ambient (12pt, 32pt, 56)
SHADOW_TIER_DIALOG           = 5    // Contact (1pt, 4pt, 22) + Ambient (12pt, 30pt, 60)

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

// Downsampled CSS Gaussian blur flags
BLUR_FLAG_OPAQUE    = 1     // Skip alpha premul/unpremul, force output A = 0xFF
BLUR_FLAG_HAS_GRADE = 2     // Apply W3C linear-light saturate (bits 8..19) & brightness (bits 20..31)
BLUR_SAT_SHIFT      = 8     // 12-bit Q8 fixed-point saturate (0..4095; 0=0% grayscale, 256=100%, 461=180%)
BLUR_SAT_MASK       = 0xFFF
BLUR_BRI_SHIFT      = 20    // 12-bit Q8 fixed-point brightness (0..4095; 0=0% black, 256=100%)
BLUR_BRI_MASK       = 0xFFF

// Downsampled Gaussian pyramid plan (24 bytes, align 4)
struct BlurPyramidPlan, layout=c
    shift_d: u32        // +0   downsample shift (0..5; D = 1 << shift_d)
    r1:      u32        // +4   pass 1 box radius in coarse texels
    r2:      u32        // +8   pass 2 box radius in coarse texels
    r3:      u32        // +12  pass 3 box radius in coarse texels
    dw:      u32        // +16  coarse width  = ceil(box_w / D)
    dh:      u32        // +20  coarse height = ceil(box_h / D)
end

assert BlurPyramidPlan.SIZE    == 24
assert BlurPyramidPlan.ALIGN   == 4
assert BlurPyramidPlan.shift_d == 0
assert BlurPyramidPlan.r1      == 4
assert BlurPyramidPlan.r2      == 8
assert BlurPyramidPlan.r3      == 12
assert BlurPyramidPlan.dw      == 16
assert BlurPyramidPlan.dh      == 20

// Linear12 downsample descriptor (32 bytes, align 8)
struct BlurDownsampleSpec, layout=c
    dst_lin12: u64      // +0   *u16 (dw * dh * 4 u16s: R, G, B, A in 0..4095)
    box_x0:    i32      // +8   source box left (px)
    box_y0:    i32      // +12  source box top (px)
    box_w:     u32      // +16  source box width (px)
    box_h:     u32      // +20  source box height (px)
    shift_d:   u32      // +24  downsample shift (0..5; D = 1 << shift_d)
    flags:     u32      // +28  bit 0 = BLUR_FLAG_OPAQUE
end

assert BlurDownsampleSpec.SIZE      == 32
assert BlurDownsampleSpec.ALIGN     == 8
assert BlurDownsampleSpec.dst_lin12 == 0
assert BlurDownsampleSpec.box_x0    == 8
assert BlurDownsampleSpec.box_y0    == 12
assert BlurDownsampleSpec.box_w     == 16
assert BlurDownsampleSpec.box_h     == 20
assert BlurDownsampleSpec.shift_d   == 24
assert BlurDownsampleSpec.flags     == 28

// Bilinear linear12 -> sRGB upsample + analytic SDF rounded-corner clip descriptor (56 bytes, align 8)
struct BlurUpsampleSpec, layout=c
    src_lin12: u64      // +0   *const u16 (dw * dh * 4 u16s: R, G, B, A in 0..4095)
    dw:        u32      // +8   coarse width (texels)
    dh:        u32      // +12  coarse height (texels)
    shift_d:   u32      // +16  downsample shift (0..5)
    flags:     u32      // +20  bit 0 = BLUR_FLAG_OPAQUE
    box_x0:    i32      // +24  unclipped rounded-rect left (px)
    box_y0:    i32      // +28  unclipped rounded-rect top (px)
    box_w:     i32      // +32  unclipped rounded-rect width (px)
    box_h:     i32      // +36  unclipped rounded-rect height (px)
    r_tl:      u32      // +40  top-left corner radius (px)
    r_tr:      u32      // +44  top-right corner radius (px)
    r_br:      u32      // +48  bottom-right corner radius (px)
    r_bl:      u32      // +52  bottom-left corner radius (px)
end

assert BlurUpsampleSpec.SIZE      == 56
assert BlurUpsampleSpec.ALIGN     == 8
assert BlurUpsampleSpec.src_lin12 == 0
assert BlurUpsampleSpec.dw        == 8
assert BlurUpsampleSpec.dh        == 12
assert BlurUpsampleSpec.shift_d   == 16
assert BlurUpsampleSpec.flags     == 20
assert BlurUpsampleSpec.box_x0    == 24
assert BlurUpsampleSpec.box_y0    == 28
assert BlurUpsampleSpec.box_w     == 32
assert BlurUpsampleSpec.box_h     == 36
assert BlurUpsampleSpec.r_tl      == 40
assert BlurUpsampleSpec.r_tr      == 44
assert BlurUpsampleSpec.r_br      == 48
assert BlurUpsampleSpec.r_bl      == 52

// Full CSS Gaussian blur rect descriptor (72 bytes, align 8)
struct BlurGaussRectSpec, layout=c
    box_x0:        i32  // +0   unclipped rounded-rect left (px)
    box_y0:        i32  // +4   unclipped rounded-rect top (px)
    box_w:         i32  // +8   unclipped rounded-rect width (px)
    box_h:         i32  // +12  unclipped rounded-rect height (px)
    r_tl:          u32  // +16  top-left corner radius (px)
    r_tr:          u32  // +20  top-right corner radius (px)
    r_br:          u32  // +24  bottom-right corner radius (px)
    r_bl:          u32  // +28  bottom-left corner radius (px)
    sigma_px:      u32  // +32  CSS blur standard deviation in pixels
    flags:         u32  // +36  bit 0 = BLUR_FLAG_OPAQUE, bit 1 = BLUR_FLAG_HAS_GRADE, bits 8..19 = sat_q8, bits 20..31 = bri_q8
    scratch_ptr:   u64  // +40  caller-owned scratch buffer pointer
    scratch_bytes: u64  // +48  caller-owned scratch buffer capacity in bytes
    src_x0:        i32  // +56  optional source rect left (when src_w != 0)
    src_y0:        i32  // +60  optional source rect top (when src_w != 0)
    src_w:         u32  // +64  optional source rect width (0 -> defaults to box_*)
    src_h:         u32  // +68  optional source rect height (0 -> defaults to box_*)
end

assert BlurGaussRectSpec.SIZE          == 72
assert BlurGaussRectSpec.ALIGN         == 8
assert BlurGaussRectSpec.box_x0        == 0
assert BlurGaussRectSpec.box_y0        == 4
assert BlurGaussRectSpec.box_w         == 8
assert BlurGaussRectSpec.box_h         == 12
assert BlurGaussRectSpec.r_tl          == 16
assert BlurGaussRectSpec.r_tr          == 20
assert BlurGaussRectSpec.r_br          == 24
assert BlurGaussRectSpec.r_bl          == 28
assert BlurGaussRectSpec.sigma_px      == 32
assert BlurGaussRectSpec.flags         == 36
assert BlurGaussRectSpec.scratch_ptr   == 40
assert BlurGaussRectSpec.scratch_bytes == 48
assert BlurGaussRectSpec.src_x0        == 56
assert BlurGaussRectSpec.src_y0        == 60
assert BlurGaussRectSpec.src_w         == 64
assert BlurGaussRectSpec.src_h         == 68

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
    stack_max 2240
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
    stack_max 2368
    stack_net 0
end

// blur_gaussian_css(pixels: *u32, width: u32, height: u32, stride_px: u32, sigma_px: u32, scratch_row: *u32)
// W3C CSS backdrop-filter: blur(sigma) / SVG feGaussianBlur 3-pass separable Gaussian approximation
// in 12-bit linear light (Kovesi exact odd-box decomposition: (s-1, s-1, s) for s >= 2, (1, 1) for s == 1).
// Eliminates 2-pass tent cross-streaks while preserving O(W*H) runtime independent of sigma.
// hydro: function blur_gaussian_css(pixels: *u32, width: u32, height: u32, stride_px: u32, sigma_px: u32, scratch_row: *u32)
contract blur_gaussian_css
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 2496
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

// Internal helper: _blur_solve_radii(sigma_px: u64, shift_d: u64) -> radii_packed: u64 (r1 | r2<<8 | r3<<16)
contract _blur_solve_radii
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

// blur_plan_pyramid(box_w: u32, box_h: u32, sigma_px: u32, out_plan: *BlurPyramidPlan)
// Pure integer planner choosing downsample shift (0..5) and variance-compensated 3-pass box radii.
// hydro: function blur_plan_pyramid(box_w: u32, box_h: u32, sigma_px: u32, out_plan: *BlurPyramidPlan)
contract blur_plan_pyramid
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

// blur_downsample_lin12(surf: *const blit.BlitSurface, spec: *const BlurDownsampleSpec)
// Replicate-clamped box downsample from sRGB ARGB8888 surface to premultiplied 12-bit linear u16[4].
// hydro: function blur_downsample_lin12(surf: *const blit.BlitSurface, spec: *const BlurDownsampleSpec)
contract blur_downsample_lin12
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// blur_lin12_3pass(buf_u16x4: *u16, dw: u32, dh: u32, radii_packed: u32, scratch_row: *u64)
// 3-pass separable H+V sliding-window box blur directly in 12-bit linear u16[4] (0 LUT lookups).
// hydro: function blur_lin12_3pass(buf_u16x4: *u16, dw: u32, dh: u32, radii_packed: u32, scratch_row: *u64)
contract blur_lin12_3pass
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

// blur_lin12_grade(buf: *u16, dw: u32, dh: u32, sat_q8: u32, bri_q8: u32)
// In-place W3C Filter Effects Level 2 saturate + brightness in 12-bit BT.709 linear light u16[4].
// hydro: function blur_lin12_grade(buf: *u16, dw: u32, dh: u32, sat_q8: u32, bri_q8: u32)
contract blur_lin12_grade
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

// blur_upsample_lin12(surf: *blit.BlitSurface, spec: *const BlurUpsampleSpec)
// Half-texel bilinear linear12 -> sRGB upsample with analytic SDF rounded-corner AA clipping.
// hydro: function blur_upsample_lin12(surf: *blit.BlitSurface, spec: *const BlurUpsampleSpec)
contract blur_upsample_lin12
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 576
    stack_net 0
end

// blur_gaussian_css_rect(surf: *blit.BlitSurface, spec: *const BlurGaussRectSpec)
// Re-entrant, zero-cap downsampled 12-bit linear CSS Gaussian blur with rounded-corner AA.
// hydro: function blur_gaussian_css_rect(surf: *blit.BlitSurface, spec: *const BlurGaussRectSpec)
contract blur_gaussian_css_rect
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 960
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
                    // Encode linear12 averages back to sRGB (alpha = 0xFF; provably <= 4095 for all rad <= 128)
                    movi @t1, 0xFF000000

                    a0 := acc_b
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
                    t0 = mem8[l2s_r + a0]
                    t1 |= t0

                    a0 := acc_g
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
                    t0 = mem8[l2s_r + a0]
                    t0 <<= 8
                    t1 |= t0

                    a0 := acc_r
                    a0 *= recip_r
                    a0 += half_r
                    a0 >>= 32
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

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, height: u64, stride_b: u64, rad: u64, scratch: u64, outer: u64, x_end: u64, last_idx: u64, strip_base: u64, tile_w: u64, y_idx: u64, slot: u64, acc: u32[64], out_row: u32[16], ring: u32[384]), align 16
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

                        // Inner column loop c = 0 .. tile_w - 1 (branch-free: y >= rad hoisted out below)
                        a3 = mem64[stack + frame.tile_w]
                        addr_stack @a1, frame.acc
                        addr_stack @a2, frame.out_row
                        idx_r = 0
                        while idx_r <u a3 do
                            movi @t1, 0xFF000000

                            // Encode B (provably <= 4095 for all rad <= 128)
                            a0:32 = mem32[a1]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            t0 = mem8[l2s_r + a0]
                            t1 |= t0

                            // Encode G
                            a0:32 = mem32[a1 + 4]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            t0 = mem8[l2s_r + a0]
                            t0 <<= 8
                            t1 |= t0

                            // Encode R
                            a0:32 = mem32[a1 + 8]
                            a0 *= recip_r
                            a0 += half_r
                            a0 >>= 32
                            t0 = mem8[l2s_r + a0]
                            t0 <<= 16
                            t1 |= t0

                            // Stage encoded pixel into out_row[c]
                            mem32[a2 + idx_r * 4] = t1:32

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

                            a1 += 16
                            idx_r += 1
                        end

                        // Hoisted ring flush: once y >= rad, flush ring[slot] -> top_row and store out_row -> ring[slot]
                        t0 = mem64[stack + frame.y_idx]
                        t1 = mem64[stack + frame.rad]
                        if t0 >=u t1 then
                            idx_r = 0
                            while idx_r <u a3 do
                                a0:32 = mem32[acc_b + idx_r * 4]
                                mem32[acc_r + idx_r * 4] = a0:32
                                a0:32 = mem32[a2 + idx_r * 4]
                                mem32[acc_b + idx_r * 4] = a0:32
                                idx_r += 1
                            end
                        else
                            idx_r = 0
                            while idx_r <u a3 do
                                a0:32 = mem32[a2 + idx_r * 4]
                                mem32[acc_b + idx_r * 4] = a0:32
                                idx_r += 1
                            end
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
                        t0 = mem8[l2s_r + a0]
                        t1 |= t0

                        a0 := acc_g
                        a0 *= recip_r
                        a0 += half_r
                        a0 >>= 32
                        t0 = mem8[l2s_r + a0]
                        t0 <<= 8
                        t1 |= t0

                        a0 := acc_r
                        a0 *= recip_r
                        a0 += half_r
                        a0 >>= 32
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
                a2 = 3
                a3 = 10
                a4 = 26
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 2
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 14
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_FLOATING then
                a2 = 4
                a3 = 12
                a4 = 34
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 2
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 14
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_POPOVER then
                a2 = 8
                a3 = 22
                a4 = 46
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 3
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 18
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_WINDOW_UNFOCUSED then
                a2 = 4
                a3 = 16
                a4 = 28
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 2
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 12
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            elseif a5 == SHADOW_TIER_WINDOW_FOCUSED then
                a2 = 12
                a3 = 32
                a4 = 56
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 3
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 20
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            else
                // SHADOW_TIER_DIALOG (and safe fallback for any unknown tier)
                a2 = 12
                a3 = 30
                a4 = 60
                t0 = 1
                mem32[con_p + ShadowSpec.offset_y] = t0:32
                t0 = 4
                mem32[con_p + ShadowSpec.spread]   = t0:32
                t0 = 22
                mem32[con_p + ShadowSpec.alpha]    = t0:32
            end

            // Scale ambient offset_y
            a0 := a2
            a1 := sc_q
            invoke math.scale_q16_min1
            if focus_q ~= 0 then
                a5 := res
                a0 = 12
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
                a0 = 32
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
                t1 = 56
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
                a0 = 3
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
                t1 = 20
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

// blur_gaussian_css(arg0=pixels, arg1=width, arg2=height, arg3=stride_px, arg4=sigma_px, arg5=scratch_row)
// W3C CSS backdrop-filter: blur(sigma) / SVG feGaussianBlur 3-pass separable linear-light Gaussian approximation.
blur_gaussian_css:
    do
        let pix_in @ abi.arg0, w_in @ abi.arg1, h_in @ abi.arg2
        let str_in @ abi.arg3, sig_in @ abi.arg4, scr_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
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
        sig_in:32 := sig_in:32
        if w_in == 0 then
            ret
        end
        if h_in == 0 then
            ret
        end
        if str_in <u w_in then
            ret
        end
        if sig_in == 0 then
            ret
        end
        if sig_in >u BLUR_MAX_RADIUS then
            sig_in = BLUR_MAX_RADIUS
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let s_pix @ abi.s0, s_w @ abi.s1, s_h @ abi.s2, s_str @ abi.s3, s_sig @ abi.s4, s_scr @ abi.s5
            s_pix := pix_in
            s_w   := w_in
            s_h   := h_in
            s_str := str_in
            s_sig := sig_in
            s_scr := scr_in

            if s_sig == 1 then
                // sigma = 1px: 2 passes of radius 1 (effective sigma = 1.15px)
                a0 := s_pix
                a1 := s_w
                a2 := s_h
                a3 := s_str
                a4 = 1
                a5 := s_scr
                invoke blur_backdrop_linear

                a0 := s_pix
                a1 := s_w
                a2 := s_h
                a3 := s_str
                a4 = 1
                a5 := s_scr
                invoke blur_backdrop_linear
            else
                // sigma >= 2px: Kovesi exact 3-box Gaussian decomposition: (sigma-1, sigma-1, sigma)
                t0 := s_sig
                t0 -= 1
                a0 := s_pix
                a1 := s_w
                a2 := s_h
                a3 := s_str
                a4 := t0
                a5 := s_scr
                invoke blur_backdrop_linear

                t0 := s_sig
                t0 -= 1
                a0 := s_pix
                a1 := s_w
                a2 := s_h
                a3 := s_str
                a4 := t0
                a5 := s_scr
                invoke blur_backdrop_linear

                a0 := s_pix
                a1 := s_w
                a2 := s_h
                a3 := s_str
                a4 := s_sig
                a5 := s_scr
                invoke blur_backdrop_linear
            end
        end
        ret
    end

// ============================================================================
// Downsampled 12-Bit Linear-Light CSS Gaussian Blur Pyramid
// ============================================================================

// _blur_solve_radii(arg0=sigma_px, arg1=shift_d) -> ret0 = r1 | (r2 << 8) | (r3 << 16)
// Computes variance-compensated mixed odd-box radii (r1 <= r2 <= r3, each 0..255) minimizing:
//   |4 * D^2 * ((3 - k) * r * (r + 1) + k * (r + 1) * (r + 2)) - 3 * (4 * sigma^2 - (D^2 - 1))|
// Special case: sigma == 1 and shift_d == 0 -> (0, 1, 1).
_blur_solve_radii:
    do
        let sig_in @ abi.arg0, sh_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if sig_in == 0 then
            res = 0
            ret
        end
        if sig_in == 1 then
            if sh_in == 0 then
                // (0, 1, 1): r1=0, r2=1, r3=1
                movi @res, 0x00010100
                ret
            end
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let d2_r @ abi.s0, target_r @ abi.s1, cur_r @ abi.s2
            let best_err @ abi.s3, best_r @ abi.s4, best_k @ abi.s5

            // Preserve sig_in before invoke (ret0 aliases arg0 on aapcs64)
            target_r := sig_in

            // D^2 = 1 << (2 * shift_d)
            a0 = 1
            a1 := sh_in
            a1 <<= 1
            invoke math.shift_left_var_64
            d2_r := res

            // rhs_inner = 4 * sigma^2 - (D^2 - 1); clamp <= 0 -> radii (0, 0, 0)
            t0 := target_r
            t0 *= target_r
            t0 <<= 2
            t1 := d2_r
            t1 -= 1
            if t0 <=u t1 then
                res = 0
            else
                t0 -= t1
                // target = 3 * (4 * sigma^2 - (D^2 - 1))
                target_r := t0
                target_r += t0
                target_r += t0

                // Seed cur_r near floor(sqrt(target / (12 * D^2))) - 1
                a1 := d2_r
                t1 = 12
                a1 *= t1
                a0 := target_r
                invoke math.divide_unsigned_64
                a0 := res
                invoke math.isqrt_64
                cur_r := res
                if cur_r >u 0 then
                    cur_r -= 1
                end
                if cur_r >u 255 then
                    cur_r = 255
                end

                // Scale factor 4 * D^2 in d2_r
                d2_r <<= 2

                movi @best_err, 0x7FFFFFFFFFFFFFFF
                best_r = 0
                best_k = 0

                // Scan monotonically increasing (r, k) pairs until 4*D^2*S > target (max ~6 steps)
                a2 = 1
                while a2 ~= 0 do
                    // k = 0, 1, 2; S = (r + 1) * (3 * r + 2 * k)
                    a3 = 0
                    while a3 <u 3 do
                        t0 := cur_r
                        t0 += cur_r
                        t0 += cur_r
                        t1 := a3
                        t1 <<= 1
                        t0 += t1
                        t1 := cur_r
                        t1 += 1
                        t0 *= t1
                        t0 *= d2_r

                        if t0 >=u target_r then
                            t1 := t0
                            t1 -= target_r
                        else
                            t1 := target_r
                            t1 -= t0
                        end

                        if t1 <u best_err then
                            best_err := t1
                            best_r := cur_r
                            best_k := a3
                        end

                        if t0 >u target_r then
                            a2 = 0
                            a3 = 3
                        else
                            a3 += 1
                        end
                    end

                    if a2 ~= 0 then
                        cur_r += 1
                        if cur_r >=u 255 then
                            a2 = 0
                        end
                    end
                end

                // Unpack (best_r, best_k) -> (r1, r2, r3) with r1 <= r2 <= r3, clamped <= 255
                t0 := best_r
                t1 := best_r
                a1 := best_r
                if best_k >=u 1 then
                    a1 += 1
                end
                if best_k >=u 2 then
                    t1 += 1
                end
                if t0 >u 255 then
                    t0 = 255
                end
                if t1 >u 255 then
                    t1 = 255
                end
                if a1 >u 255 then
                    a1 = 255
                end

                t1 <<= 8
                a1 <<= 16
                t0 |= t1
                t0 |= a1
                res := t0
            end
        end
        ret
    end

// blur_plan_pyramid(arg0=box_w, arg1=box_h, arg2=sigma_px, arg3=out_plan:*BlurPyramidPlan)
blur_plan_pyramid:
    do
        let bw_in @ abi.arg0, bh_in @ abi.arg1, sig_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if out_in == 0 then
            ret
        end
        bw_in:32  := bw_in:32
        bh_in:32  := bh_in:32
        sig_in:32 := sig_in:32

        if bw_in == 0 then
            t0 = 0
            mem32[out_in + BlurPyramidPlan.shift_d] = t0:32
            mem32[out_in + BlurPyramidPlan.r1]      = t0:32
            mem32[out_in + BlurPyramidPlan.r2]      = t0:32
            mem32[out_in + BlurPyramidPlan.r3]      = t0:32
            mem32[out_in + BlurPyramidPlan.dw]      = t0:32
            mem32[out_in + BlurPyramidPlan.dh]      = t0:32
            ret
        end
        if bh_in == 0 then
            t0 = 0
            mem32[out_in + BlurPyramidPlan.shift_d] = t0:32
            mem32[out_in + BlurPyramidPlan.r1]      = t0:32
            mem32[out_in + BlurPyramidPlan.r2]      = t0:32
            mem32[out_in + BlurPyramidPlan.r3]      = t0:32
            mem32[out_in + BlurPyramidPlan.dw]      = t0:32
            mem32[out_in + BlurPyramidPlan.dh]      = t0:32
            ret
        end
        if sig_in == 0 then
            t0 = 0
            mem32[out_in + BlurPyramidPlan.shift_d] = t0:32
            mem32[out_in + BlurPyramidPlan.r1]      = t0:32
            mem32[out_in + BlurPyramidPlan.r2]      = t0:32
            mem32[out_in + BlurPyramidPlan.r3]      = t0:32
            mem32[out_in + BlurPyramidPlan.dw]      = bw_in:32
            mem32[out_in + BlurPyramidPlan.dh]      = bh_in:32
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            let s_bw @ abi.s0, s_bh @ abi.s1, s_sig @ abi.s2, s_out @ abi.s3, s_sh @ abi.s4
            s_bw  := bw_in
            s_bh  := bh_in
            s_sig := sig_in
            s_out := out_in

            // shift_d = 0; while (sigma_px >> (shift_d + 1)) >= 3 and shift_d < 5 do shift_d += 1 end
            s_sh = 0
            t0 := s_sig
            t0 >>= 1
            while t0 >=u 3 do
                if s_sh >=u 5 then
                    t0 = 0
                else
                    s_sh += 1
                    t0 >>= 1
                end
            end

            // dw = (box_w + D - 1) >> shift_d; dh = (box_h + D - 1) >> shift_d
            a0 = 1
            a1 := s_sh
            invoke math.shift_left_var_64
            t1 := res
            t1 -= 1

            a0 := s_bw
            a0 += t1
            a1 := s_sh
            invoke math.shift_arith_right_var_64
            mem32[s_out + BlurPyramidPlan.dw] = res:32

            a0 := s_bh
            a0 += t1
            a1 := s_sh
            invoke math.shift_arith_right_var_64
            mem32[s_out + BlurPyramidPlan.dh] = res:32

            mem32[s_out + BlurPyramidPlan.shift_d] = s_sh:32

            // Solve variance-compensated (r1, r2, r3)
            a0 := s_sig
            a1 := s_sh
            invoke _blur_solve_radii
            t0 := res
            t0 &= 0xFF
            mem32[s_out + BlurPyramidPlan.r1] = t0:32
            t0 := res
            t0 >>= 8
            t0 &= 0xFF
            mem32[s_out + BlurPyramidPlan.r2] = t0:32
            t0 := res
            t0 >>= 16
            t0 &= 0xFF
            mem32[s_out + BlurPyramidPlan.r3] = t0:32
        end
        ret
    end

// blur_downsample_lin12(arg0=surf:*const BlitSurface, arg1=spec:*const BlurDownsampleSpec)
// Replicate-clamped box downsample from sRGB ARGB8888 surface to premultiplied linear12 u16[4].
blur_downsample_lin12:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end
        t0 = mem64[surf_in + blit.BlitSurface.pixels]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.width]
        if t0 == 0 then
            ret
        end
        t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
        if t1 <u t0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.height]
        if t0 == 0 then
            ret
        end
        t0 = mem64[spec_in + BlurDownsampleSpec.dst_lin12]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurDownsampleSpec.box_w]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurDownsampleSpec.box_h]
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, sw: u64, sh: u64, stride_b: u64, box_x0: i64, box_y0: i64, box_w: u64, box_h: u64, d_val: u64, dw: u64, dh: u64, half_d2: u64, inv_d2: u64, opaque: u64, cy: u64, cx: u64, ky: u64, dst_ptr: u64), align 16
            let s2l_r @ abi.s0, sum_r @ abi.s1, sum_g @ abi.s2, sum_b @ abi.s3, sum_a @ abi.s4, inner_r @ abi.s5

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.width]
            mem64[stack + frame.sw] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.height]
            mem64[stack + frame.sh] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            t0 <<= 2
            mem64[stack + frame.stride_b] = t0

            t0 = mem64[spec_in + BlurDownsampleSpec.dst_lin12]
            mem64[stack + frame.dst_ptr] = t0

            t0:32 = mem32[spec_in + BlurDownsampleSpec.box_x0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.box_x0] = t0

            t0:32 = mem32[spec_in + BlurDownsampleSpec.box_y0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.box_y0] = t0

            t0:32 = mem32[spec_in + BlurDownsampleSpec.box_w]
            mem64[stack + frame.box_w] = t0
            t0:32 = mem32[spec_in + BlurDownsampleSpec.box_h]
            mem64[stack + frame.box_h] = t0

            t0:32 = mem32[spec_in + BlurDownsampleSpec.flags]
            t0 &= BLUR_FLAG_OPAQUE
            mem64[stack + frame.opaque] = t0

            t0:32 = mem32[spec_in + BlurDownsampleSpec.shift_d]
            if t0 >u 5 then
                t0 = 5
            end
            sum_r := t0

            // D = 1 << shift_d
            a0 = 1
            a1 := sum_r
            invoke math.shift_left_var_64
            mem64[stack + frame.d_val] = res
            sum_g := res

            // half_d2 = (D * D) >> 1; inv_d2 = 1 << (32 - 2 * shift_d)
            t0 := sum_g
            t0 *= sum_g
            t0 >>= 1
            mem64[stack + frame.half_d2] = t0

            a1 = 32
            t0 := sum_r
            t0 <<= 1
            a1 -= t0
            a0 = 1
            invoke math.shift_left_var_64
            mem64[stack + frame.inv_d2] = res

            // dw = (box_w + D - 1) >> shift_d; dh = (box_h + D - 1) >> shift_d
            t1 := sum_g
            t1 -= 1
            a0 = mem64[stack + frame.box_w]
            a0 += t1
            a1 := sum_r
            invoke math.shift_arith_right_var_64
            mem64[stack + frame.dw] = res

            a0 = mem64[stack + frame.box_h]
            a0 += t1
            a1 := sum_r
            invoke math.shift_arith_right_var_64
            mem64[stack + frame.dh] = res

            invoke color.linear_lut_ptrs
            s2l_r := res

            t0 = 0
            mem64[stack + frame.cy] = t0
            t1 = mem64[stack + frame.dh]
            while t0 <u t1 do
                a0 = 0
                mem64[stack + frame.cx] = a0
                a1 = mem64[stack + frame.dw]
                while a0 <u a1 do
                    sum_r = 0
                    sum_g = 0
                    sum_b = 0
                    sum_a = 0

                    // Check opaque interior fast path (zero per-pixel clamps, zero alpha math)
                    t0 = mem64[stack + frame.opaque]
                    a4 = 0
                    if t0 ~= 0 then
                        a2 = mem64[stack + frame.d_val]
                        t0 = mem64[stack + frame.cy]
                        t0 *= a2
                        t1 := t0
                        t1 += a2
                        a3 = mem64[stack + frame.box_h]
                        if t1 <=u a3 then
                            a3 = mem64[stack + frame.box_y0]
                            t0 += a3
                            if t0 >=s 0 then
                                t1 := t0
                                t1 += a2
                                a3 = mem64[stack + frame.sh]
                                if t1 <=s a3 then
                                    t0 = mem64[stack + frame.cx]
                                    t0 *= a2
                                    t1 := t0
                                    t1 += a2
                                    a3 = mem64[stack + frame.box_w]
                                    if t1 <=u a3 then
                                        a3 = mem64[stack + frame.box_x0]
                                        t0 += a3
                                        if t0 >=s 0 then
                                            t1 := t0
                                            t1 += a2
                                            a3 = mem64[stack + frame.sw]
                                            if t1 <=s a3 then
                                                a4 = 1
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end

                    if a4 ~= 0 then
                        // Fast path: interior opaque D x D block (no clamping, 3 s2l lookups/px)
                        a2 = mem64[stack + frame.d_val]
                        t0 = mem64[stack + frame.cy]
                        t0 *= a2
                        t1 = mem64[stack + frame.box_y0]
                        t0 += t1
                        t1 = mem64[stack + frame.stride_b]
                        t0 *= t1
                        a3 = mem64[stack + frame.pixels]
                        a3 += t0

                        t0 = mem64[stack + frame.cx]
                        t0 *= a2
                        t1 = mem64[stack + frame.box_x0]
                        t0 += t1
                        t0 <<= 2
                        a3 += t0

                        a5 = mem64[stack + frame.stride_b]
                        sum_a = 0
                        while sum_a <u a2 do
                            inner_r = 0
                            while inner_r <u a2 do
                                a4:32 = mem32[a3 + inner_r * 4]
                                t0 := a4
                                t0 &= 0xFF
                                t1 = mem16[s2l_r + t0 * 2]
                                sum_b += t1
                                t0 := a4
                                t0 >>= 8
                                t0 &= 0xFF
                                t1 = mem16[s2l_r + t0 * 2]
                                sum_g += t1
                                t0 := a4
                                t0 >>= 16
                                t0 &= 0xFF
                                t1 = mem16[s2l_r + t0 * 2]
                                sum_r += t1
                                inner_r += 1
                            end
                            a3 += a5
                            sum_a += 1
                        end
                    else
                        // General replicate-clamped path (handles partial edges, negative box coords, and translucent alpha)
                        t0 = 0
                        mem64[stack + frame.ky] = t0
                        a2 = mem64[stack + frame.d_val]
                        while t0 <u a2 do
                            // ly = min(cy * D + ky, box_h - 1)
                            a3 = mem64[stack + frame.cy]
                            a3 *= a2
                            a3 += t0
                            t1 = mem64[stack + frame.box_h]
                            t1 -= 1
                            if a3 >u t1 then
                                a3 := t1
                            end
                            // sy = clamp(box_y0 + ly, 0, sh - 1)
                            t1 = mem64[stack + frame.box_y0]
                            a3 += t1
                            if a3 <s 0 then
                                a3 = 0
                            end
                            t1 = mem64[stack + frame.sh]
                            t1 -= 1
                            if a3 >s t1 then
                                a3 := t1
                            end
                            t1 = mem64[stack + frame.stride_b]
                            a3 *= t1
                            t1 = mem64[stack + frame.pixels]
                            a3 += t1

                            inner_r = 0
                            while inner_r <u a2 do
                                // lx = min(cx * D + kx, box_w - 1)
                                a4 = mem64[stack + frame.cx]
                                a4 *= a2
                                a4 += inner_r
                                t1 = mem64[stack + frame.box_w]
                                t1 -= 1
                                if a4 >u t1 then
                                    a4 := t1
                                end
                                // sx = clamp(box_x0 + lx, 0, sw - 1)
                                t1 = mem64[stack + frame.box_x0]
                                a4 += t1
                                if a4 <s 0 then
                                    a4 = 0
                                end
                                t1 = mem64[stack + frame.sw]
                                t1 -= 1
                                if a4 >s t1 then
                                    a4 := t1
                                end

                                a4:32 = mem32[a3 + a4 * 4]
                                t1 = mem64[stack + frame.opaque]
                                if t1 ~= 0 then
                                    t0 := a4
                                    t0 &= 0xFF
                                    t1 = mem16[s2l_r + t0 * 2]
                                    sum_b += t1
                                    t0 := a4
                                    t0 >>= 8
                                    t0 &= 0xFF
                                    t1 = mem16[s2l_r + t0 * 2]
                                    sum_g += t1
                                    t0 := a4
                                    t0 >>= 16
                                    t0 &= 0xFF
                                    t1 = mem16[s2l_r + t0 * 2]
                                    sum_r += t1
                                else
                                    // Straight ARGB -> premultiplied linear12 via exact /255: ((v + (v >> 8)) >> 8)
                                    a5 := a4
                                    a5 >>= 24
                                    a5 &= 0xFF
                                    if a5 ~= 0 then
                                        t0 := a4
                                        t0 &= 0xFF
                                        t0 = mem16[s2l_r + t0 * 2]
                                        t0 *= a5
                                        t0 += 128
                                        t1 := t0
                                        t1 >>= 8
                                        t0 += t1
                                        t0 >>= 8
                                        sum_b += t0

                                        t0 := a4
                                        t0 >>= 8
                                        t0 &= 0xFF
                                        t0 = mem16[s2l_r + t0 * 2]
                                        t0 *= a5
                                        t0 += 128
                                        t1 := t0
                                        t1 >>= 8
                                        t0 += t1
                                        t0 >>= 8
                                        sum_g += t0

                                        t0 := a4
                                        t0 >>= 16
                                        t0 &= 0xFF
                                        t0 = mem16[s2l_r + t0 * 2]
                                        t0 *= a5
                                        t0 += 128
                                        t1 := t0
                                        t1 >>= 8
                                        t0 += t1
                                        t0 >>= 8
                                        sum_r += t0

                                        t0 := a5
                                        t1 = 4095
                                        t0 *= t1
                                        t0 += 128
                                        t1 := t0
                                        t1 >>= 8
                                        t0 += t1
                                        t0 >>= 8
                                        sum_a += t0
                                    end
                                end
                                inner_r += 1
                            end

                            t0 = mem64[stack + frame.ky]
                            t0 += 1
                            mem64[stack + frame.ky] = t0
                        end
                    end

                    // Exact power-of-2 rounded average: ((sum + half_d2) * inv_d2) >> 32
                    a2 = mem64[stack + frame.half_d2]
                    a3 = mem64[stack + frame.inv_d2]
                    a4 = mem64[stack + frame.dst_ptr]

                    t0 := sum_r
                    t0 += a2
                    t0 *= a3
                    t0 >>= 32
                    mem16[a4] = t0

                    t0 := sum_g
                    t0 += a2
                    t0 *= a3
                    t0 >>= 32
                    mem16[a4 + 2] = t0

                    t0 := sum_b
                    t0 += a2
                    t0 *= a3
                    t0 >>= 32
                    mem16[a4 + 4] = t0

                    t1 = mem64[stack + frame.opaque]
                    if t1 ~= 0 then
                        t0 = 4095
                    else
                        t0 := sum_a
                        t0 += a2
                        t0 *= a3
                        t0 >>= 32
                    end
                    mem16[a4 + 6] = t0

                    a4 += 8
                    mem64[stack + frame.dst_ptr] = a4

                    a0 = mem64[stack + frame.cx]
                    a0 += 1
                    mem64[stack + frame.cx] = a0
                    a1 = mem64[stack + frame.dw]
                end

                t0 = mem64[stack + frame.cy]
                t0 += 1
                mem64[stack + frame.cy] = t0
                t1 = mem64[stack + frame.dh]
            end
        end
        ret
    end

// blur_lin12_3pass(arg0=buf_u16x4:*u16, arg1=dw, arg2=dh, arg3=radii_packed, arg4=scratch_row:*u64)
// 3-pass separable H+V sliding-window box blur in 12-bit linear u16[4] (zero LUT lookups, zero wraparound).
blur_lin12_3pass:
    do
        let buf_in @ abi.arg0, dw_in @ abi.arg1, dh_in @ abi.arg2
        let rad_in @ abi.arg3, scr_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if buf_in == 0 then
            ret
        end
        if scr_in == 0 then
            ret
        end
        dw_in:32  := dw_in:32
        dh_in:32  := dh_in:32
        rad_in:32 := rad_in:32
        if dw_in == 0 then
            ret
        end
        if dh_in == 0 then
            ret
        end
        if rad_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(buf: u64, dw: u64, dh: u64, row_b: u64, last_x: u64, last_y: u64, scratch: u64, radii: u64, pass_i: u64, rad: u64, outer: u64, half: u64), align 16
            let acc_r @ abi.s0, acc_g @ abi.s1, acc_b @ abi.s2, acc_a @ abi.s3
            let recip_r @ abi.s4, idx_r @ abi.s5

            mem64[stack + frame.buf] = buf_in
            mem64[stack + frame.dw] = dw_in
            mem64[stack + frame.dh] = dh_in
            t0 := dw_in
            t0 <<= 3
            mem64[stack + frame.row_b] = t0
            t0 := dw_in
            t0 -= 1
            mem64[stack + frame.last_x] = t0
            t0 := dh_in
            t0 -= 1
            mem64[stack + frame.last_y] = t0
            mem64[stack + frame.scratch] = scr_in
            mem64[stack + frame.radii] = rad_in
            movi @t0, 2147483648
            mem64[stack + frame.half] = t0

            t0 = 0
            mem64[stack + frame.pass_i] = t0
            while t0 <u 3 do
                t1 = mem64[stack + frame.radii]
                a0 := t1
                a0 &= 0xFF
                t1 >>= 8
                mem64[stack + frame.radii] = t1

                if a0 ~= 0 then
                    mem64[stack + frame.rad] = a0
                    // recip = ((1 << 32) + rad) / (2 * rad + 1)
                    a1 := a0
                    a1 <<= 1
                    a1 += 1
                    movi @t0, 4294967296
                    a0 += t0
                    invoke math.divide_unsigned_64
                    recip_r := res

                    // ---- Horizontal pass (skip if dw == 1) ----
                    t0 = mem64[stack + frame.dw]
                    if t0 >u 1 then
                        t0 = 0
                        mem64[stack + frame.outer] = t0
                        t1 = mem64[stack + frame.dh]
                        while t0 <u t1 do
                            a1 = mem64[stack + frame.row_b]
                            a1 *= t0
                            t0 = mem64[stack + frame.buf]
                            a1 += t0

                            // Seed with (rad + 1) copies of row[0]
                            a3 = mem64[stack + frame.rad]
                            a3 += 1
                            acc_r = mem16[a1]
                            acc_r *= a3
                            acc_g = mem16[a1 + 2]
                            acc_g *= a3
                            acc_b = mem16[a1 + 4]
                            acc_b *= a3
                            acc_a = mem16[a1 + 6]
                            acc_a *= a3

                            // Add right side k = 1 .. rad (clamped to last_x)
                            idx_r = 1
                            a3 = mem64[stack + frame.rad]
                            while idx_r <=u a3 do
                                t0 := idx_r
                                t1 = mem64[stack + frame.last_x]
                                if t0 >u t1 then
                                    t0 := t1
                                end
                                a2 := a1
                                t0 <<= 3
                                a2 += t0
                                t0 = mem16[a2]
                                acc_r += t0
                                t0 = mem16[a2 + 2]
                                acc_g += t0
                                t0 = mem16[a2 + 4]
                                acc_b += t0
                                t0 = mem16[a2 + 6]
                                acc_a += t0
                                idx_r += 1
                            end

                            // Slide x = 0 .. dw - 1
                            idx_r = 0
                            a3 = mem64[stack + frame.dw]
                            a4 = mem64[stack + frame.half]
                            while idx_r <u a3 do
                                a2 = mem64[stack + frame.scratch]
                                t0 := idx_r
                                t0 <<= 3
                                a2 += t0

                                t0 := acc_r
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2] = t0

                                t0 := acc_g
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 2] = t0

                                t0 := acc_b
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 4] = t0

                                t0 := acc_a
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 6] = t0

                                // Subtract max(0, x - rad)
                                t0 = mem64[stack + frame.rad]
                                if idx_r >u t0 then
                                    t1 := idx_r
                                    t1 -= t0
                                else
                                    t1 = 0
                                end
                                a2 := a1
                                t1 <<= 3
                                a2 += t1
                                t0 = mem16[a2]
                                acc_r -= t0
                                t0 = mem16[a2 + 2]
                                acc_g -= t0
                                t0 = mem16[a2 + 4]
                                acc_b -= t0
                                t0 = mem16[a2 + 6]
                                acc_a -= t0

                                // Add min(last_x, x + rad + 1)
                                t0 = mem64[stack + frame.rad]
                                t1 := idx_r
                                t1 += t0
                                t1 += 1
                                t0 = mem64[stack + frame.last_x]
                                if t1 >u t0 then
                                    t1 := t0
                                end
                                a2 := a1
                                t1 <<= 3
                                a2 += t1
                                t0 = mem16[a2]
                                acc_r += t0
                                t0 = mem16[a2 + 2]
                                acc_g += t0
                                t0 = mem16[a2 + 4]
                                acc_b += t0
                                t0 = mem16[a2 + 6]
                                acc_a += t0

                                idx_r += 1
                            end

                            // Copy scratch_row back to row_ptr (u64 per texel)
                            idx_r = 0
                            a2 = mem64[stack + frame.scratch]
                            while idx_r <u a3 do
                                t0 = mem64[a2 + idx_r * 8]
                                mem64[a1 + idx_r * 8] = t0
                                idx_r += 1
                            end

                            t0 = mem64[stack + frame.outer]
                            t0 += 1
                            mem64[stack + frame.outer] = t0
                            t1 = mem64[stack + frame.dh]
                        end
                    end

                    // ---- Vertical pass (skip if dh == 1) ----
                    t0 = mem64[stack + frame.dh]
                    if t0 >u 1 then
                        t0 = 0
                        mem64[stack + frame.outer] = t0
                        t1 = mem64[stack + frame.dw]
                        while t0 <u t1 do
                            a1 = mem64[stack + frame.buf]
                            t0 <<= 3
                            a1 += t0

                            // Seed with (rad + 1) copies of col[0]
                            a3 = mem64[stack + frame.rad]
                            a3 += 1
                            acc_r = mem16[a1]
                            acc_r *= a3
                            acc_g = mem16[a1 + 2]
                            acc_g *= a3
                            acc_b = mem16[a1 + 4]
                            acc_b *= a3
                            acc_a = mem16[a1 + 6]
                            acc_a *= a3

                            // Add bottom side k = 1 .. rad (clamped to last_y)
                            idx_r = 1
                            a3 = mem64[stack + frame.rad]
                            while idx_r <=u a3 do
                                t0 := idx_r
                                t1 = mem64[stack + frame.last_y]
                                if t0 >u t1 then
                                    t0 := t1
                                end
                                t1 = mem64[stack + frame.row_b]
                                t0 *= t1
                                a2 := a1
                                a2 += t0
                                t0 = mem16[a2]
                                acc_r += t0
                                t0 = mem16[a2 + 2]
                                acc_g += t0
                                t0 = mem16[a2 + 4]
                                acc_b += t0
                                t0 = mem16[a2 + 6]
                                acc_a += t0
                                idx_r += 1
                            end

                            // Slide y = 0 .. dh - 1
                            idx_r = 0
                            a3 = mem64[stack + frame.dh]
                            a4 = mem64[stack + frame.half]
                            while idx_r <u a3 do
                                a2 = mem64[stack + frame.scratch]
                                t0 := idx_r
                                t0 <<= 3
                                a2 += t0

                                t0 := acc_r
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2] = t0

                                t0 := acc_g
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 2] = t0

                                t0 := acc_b
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 4] = t0

                                t0 := acc_a
                                t0 *= recip_r
                                t0 += a4
                                t0 >>= 32
                                mem16[a2 + 6] = t0

                                // Subtract max(0, y - rad)
                                t0 = mem64[stack + frame.rad]
                                if idx_r >u t0 then
                                    t1 := idx_r
                                    t1 -= t0
                                else
                                    t1 = 0
                                end
                                t0 = mem64[stack + frame.row_b]
                                t1 *= t0
                                a2 := a1
                                a2 += t1
                                t0 = mem16[a2]
                                acc_r -= t0
                                t0 = mem16[a2 + 2]
                                acc_g -= t0
                                t0 = mem16[a2 + 4]
                                acc_b -= t0
                                t0 = mem16[a2 + 6]
                                acc_a -= t0

                                // Add min(last_y, y + rad + 1)
                                t0 = mem64[stack + frame.rad]
                                t1 := idx_r
                                t1 += t0
                                t1 += 1
                                t0 = mem64[stack + frame.last_y]
                                if t1 >u t0 then
                                    t1 := t0
                                end
                                t0 = mem64[stack + frame.row_b]
                                t1 *= t0
                                a2 := a1
                                a2 += t1
                                t0 = mem16[a2]
                                acc_r += t0
                                t0 = mem16[a2 + 2]
                                acc_g += t0
                                t0 = mem16[a2 + 4]
                                acc_b += t0
                                t0 = mem16[a2 + 6]
                                acc_a += t0

                                idx_r += 1
                            end

                            // Copy scratch_row back to col_ptr (u64 per texel)
                            idx_r = 0
                            a2 = mem64[stack + frame.scratch]
                            t1 = mem64[stack + frame.row_b]
                            while idx_r <u a3 do
                                t0 = mem64[a2 + idx_r * 8]
                                mem64[a1] = t0
                                a1 += t1
                                idx_r += 1
                            end

                            t0 = mem64[stack + frame.outer]
                            t0 += 1
                            mem64[stack + frame.outer] = t0
                            t1 = mem64[stack + frame.dw]
                        end
                    end
                end

                t0 = mem64[stack + frame.pass_i]
                t0 += 1
                mem64[stack + frame.pass_i] = t0
            end
        end
        ret
    end

// blur_lin12_grade(arg0=buf:*u16, arg1=dw, arg2=dh, arg3=sat_q8, arg4=bri_q8)
// In-place W3C Filter Effects Level 2 saturate + brightness in 12-bit BT.709 linear light u16[4].
// Preserves alpha u16[3] and clamps graded RGB to [0 .. min(A, 4095)] for premultiplied safety.
blur_lin12_grade:
    do
        let buf_in @ abi.arg0, dw_in @ abi.arg1, dh_in @ abi.arg2
        let sat_in @ abi.arg3, bri_in @ abi.arg4
        let b_val @ abi.arg0, a_max @ abi.arg1
        let t0 @ abi.t0, t1 @ abi.t1

        if buf_in == 0 then
            ret
        end
        dw_in:32  := dw_in:32
        dh_in:32  := dh_in:32
        sat_in:32 := sat_in:32
        bri_in:32 := bri_in:32
        if dw_in == 0 then
            ret
        end
        if dh_in == 0 then
            ret
        end
        if sat_in == 256 then
            if bri_in == 256 then
                ret
            end
        end

        frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let ptr @ abi.s0, end_p @ abi.s1
            let sat_r @ abi.s2, bri_r @ abi.s3
            let r_val @ abi.s4, g_val @ abi.s5

            ptr := buf_in
            end_p := dw_in
            end_p *= dh_in
            end_p <<= 3
            end_p += buf_in
            sat_r := sat_in
            bri_r := bri_in

            while ptr <u end_p do
                r_val = mem16[ptr]
                g_val = mem16[ptr + 2]
                b_val = mem16[ptr + 4]
                a_max = mem16[ptr + 6]
                if a_max >u 4095 then
                    a_max = 4095
                end

                // W3C CSS Filter Effects §9 saturate in BT.709 linear light
                if sat_r ~= 256 then
                    // y = (54 * r + 183 * g + 19 * b + 128) >> 8
                    t0 = 54
                    t0 *= r_val
                    t1 = 183
                    t1 *= g_val
                    t0 += t1
                    t1 = 19
                    t1 *= b_val
                    t0 += t1
                    t0 += 128
                    t0 >>= 8

                    r_val -= t0
                    r_val *= sat_r
                    r_val += 128
                    r_val >>>= 8
                    r_val += t0

                    g_val -= t0
                    g_val *= sat_r
                    g_val += 128
                    g_val >>>= 8
                    g_val += t0

                    b_val -= t0
                    b_val *= sat_r
                    b_val += 128
                    b_val >>>= 8
                    b_val += t0
                end

                // W3C CSS Filter Effects brightness in linear light
                if bri_r ~= 256 then
                    r_val *= bri_r
                    r_val += 128
                    r_val >>>= 8

                    g_val *= bri_r
                    g_val += 128
                    g_val >>>= 8

                    b_val *= bri_r
                    b_val += 128
                    b_val >>>= 8
                end

                // Clamp RGB to [0 .. a_max], preserving alpha u16[3]
                if r_val <s 0 then
                    r_val = 0
                elseif r_val >s a_max then
                    r_val := a_max
                end
                if g_val <s 0 then
                    g_val = 0
                elseif g_val >s a_max then
                    g_val := a_max
                end
                if b_val <s 0 then
                    b_val = 0
                elseif b_val >s a_max then
                    b_val := a_max
                end

                mem16[ptr]     = r_val
                mem16[ptr + 2] = g_val
                mem16[ptr + 4] = b_val
                ptr += 8
            end
        end
        ret
    end

// blur_upsample_lin12(arg0=surf:*blit.BlitSurface, arg1=spec:*const BlurUpsampleSpec)
// Half-texel bilinear linear12 -> sRGB upsample with analytic SDF rounded-corner AA clipping.
blur_upsample_lin12:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end
        t0 = mem64[surf_in + blit.BlitSurface.pixels]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.width]
        if t0 == 0 then
            ret
        end
        t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
        if t1 <u t0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.height]
        if t0 == 0 then
            ret
        end
        t0 = mem64[spec_in + BlurUpsampleSpec.src_lin12]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurUpsampleSpec.dw]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurUpsampleSpec.dh]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurUpsampleSpec.box_w]
        t0 <<= 32
        t0 >>>= 32
        if t0 <=s 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurUpsampleSpec.box_h]
        t0 <<= 32
        t0 >>>= 32
        if t0 <=s 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride_b: u64, src: u64, dw: u64, dh: u64, src_row_b: u64, shift_d: u64, d_val: u64, two_d: u64, mask_2d: u64, inv_2d: u64, half_4d2: u64, inv_4d2: u64, opaque: u64, box_x0: i64, box_y0: i64, box_w: i64, box_h: i64, cx0: i64, cy0: i64, cx1: i64, cy1: i64, r_tl: u64, r_tr: u64, r_br: u64, r_bl: u64, y_cur: i64, dst_row: u64, src_r0: u64, src_r1: u64, wy0: u64, wy1: u64, left_r: u64, left_dy2: u64, right_r: u64, right_dy2: u64, x_cur: i64, cov_u8: u64, c_r: u64, c_g: u64, c_b: u64, c_a: u64), align 16
            let l2s_r @ abi.s0, wt00 @ abi.s1, wt01 @ abi.s2, wt10 @ abi.s3, wt11 @ abi.s4, lx_r @ abi.s5

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            t0 <<= 2
            mem64[stack + frame.stride_b] = t0

            t0 = mem64[spec_in + BlurUpsampleSpec.src_lin12]
            mem64[stack + frame.src] = t0
            t0:32 = mem32[spec_in + BlurUpsampleSpec.dw]
            mem64[stack + frame.dw] = t0
            t0 <<= 3
            mem64[stack + frame.src_row_b] = t0
            t0:32 = mem32[spec_in + BlurUpsampleSpec.dh]
            mem64[stack + frame.dh] = t0

            t0:32 = mem32[spec_in + BlurUpsampleSpec.flags]
            t0 &= BLUR_FLAG_OPAQUE
            mem64[stack + frame.opaque] = t0

            t0:32 = mem32[spec_in + BlurUpsampleSpec.shift_d]
            if t0 >u 5 then
                t0 = 5
            end
            mem64[stack + frame.shift_d] = t0

            t0:32 = mem32[spec_in + BlurUpsampleSpec.r_tl]
            mem64[stack + frame.r_tl] = t0
            t0:32 = mem32[spec_in + BlurUpsampleSpec.r_tr]
            mem64[stack + frame.r_tr] = t0
            t0:32 = mem32[spec_in + BlurUpsampleSpec.r_br]
            mem64[stack + frame.r_br] = t0
            t0:32 = mem32[spec_in + BlurUpsampleSpec.r_bl]
            mem64[stack + frame.r_bl] = t0

            t0:32 = mem32[spec_in + BlurUpsampleSpec.box_x0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.box_x0] = t0
            t1:32 = mem32[spec_in + BlurUpsampleSpec.box_w]
            t1 <<= 32
            t1 >>>= 32
            mem64[stack + frame.box_w] = t1

            // cx0 = max(0, clip_x0, box_x0); cx1 = min(sw, clip_x1, box_x0 + box_w)
            a2 := t0
            a3:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            a3 <<= 32
            a3 >>>= 32
            if a3 >s a2 then
                a2 := a3
            end
            if a2 <s 0 then
                a2 = 0
            end
            mem64[stack + frame.cx0] = a2

            a2 := t0
            a2 += t1
            a3:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            a3 <<= 32
            a3 >>>= 32
            if a3 <s a2 then
                a2 := a3
            end
            a3:32 = mem32[surf_in + blit.BlitSurface.width]
            if a3 <s a2 then
                a2 := a3
            end
            mem64[stack + frame.cx1] = a2

            t0:32 = mem32[spec_in + BlurUpsampleSpec.box_y0]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.box_y0] = t0
            t1:32 = mem32[spec_in + BlurUpsampleSpec.box_h]
            t1 <<= 32
            t1 >>>= 32
            mem64[stack + frame.box_h] = t1

            // cy0 = max(0, clip_y0, box_y0); cy1 = min(sh, clip_y1, box_y0 + box_h)
            a2 := t0
            a3:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            a3 <<= 32
            a3 >>>= 32
            if a3 >s a2 then
                a2 := a3
            end
            if a2 <s 0 then
                a2 = 0
            end
            mem64[stack + frame.cy0] = a2

            a2 := t0
            a2 += t1
            a3:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            a3 <<= 32
            a3 >>>= 32
            if a3 <s a2 then
                a2 := a3
            end
            a3:32 = mem32[surf_in + blit.BlitSurface.height]
            if a3 <s a2 then
                a2 := a3
            end
            mem64[stack + frame.cy1] = a2

            // Early exit if clipped empty
            a4 = mem64[stack + frame.cx0]
            a5 = mem64[stack + frame.cx1]
            t0 = mem64[stack + frame.cy0]
            t1 = mem64[stack + frame.cy1]
            if a4 <s a5 then
                if t0 <s t1 then
                    // Precompute shift_d / D / bilinear fixed-point constants
                    wt00 = mem64[stack + frame.shift_d]

                    a0 = 1
                    a1 := wt00
                    invoke math.shift_left_var_64
                    mem64[stack + frame.d_val] = res
                    wt01 := res

                    t0 := wt01
                    t0 <<= 1
                    mem64[stack + frame.two_d] = t0
                    t0 -= 1
                    mem64[stack + frame.mask_2d] = t0

                    // inv_2d = 1 << (32 - (shift_d + 1))
                    a1 = 31
                    a1 -= wt00
                    a0 = 1
                    invoke math.shift_left_var_64
                    mem64[stack + frame.inv_2d] = res

                    // half_4d2 = 2 * D * D; inv_4d2 = 1 << (32 - (2 * shift_d + 2))
                    t0 := wt01
                    t0 *= wt01
                    t0 <<= 1
                    mem64[stack + frame.half_4d2] = t0

                    a1 = 30
                    t0 := wt00
                    t0 <<= 1
                    a1 -= t0
                    a0 = 1
                    invoke math.shift_left_var_64
                    mem64[stack + frame.inv_4d2] = res

                    // CSS proportional corner-radius clamping against UNCLIPPED box_w x box_h
                    wt00 = mem64[stack + frame.box_w]
                    wt01 = mem64[stack + frame.box_h]
                    t1 := wt00
                    if wt01 <u t1 then
                        t1 := wt01
                    end

                    t0 = mem64[stack + frame.r_tl]
                    if t0 >u t1 then
                        t0 := t1
                        mem64[stack + frame.r_tl] = t0
                    end

                    t0 = mem64[stack + frame.r_tr]
                    if t0 >u t1 then
                        t0 := t1
                        mem64[stack + frame.r_tr] = t0
                    end

                    t0 = mem64[stack + frame.r_br]
                    if t0 >u t1 then
                        t0 := t1
                        mem64[stack + frame.r_br] = t0
                    end

                    t0 = mem64[stack + frame.r_bl]
                    if t0 >u t1 then
                        t0 := t1
                        mem64[stack + frame.r_bl] = t0
                    end

                    // f_q16 = min(65536, box_w/(r_tl+r_tr), box_w/(r_bl+r_br), box_h/(r_tl+r_bl), box_h/(r_tr+r_br))
                    movi @wt10, 65536
                    t0 = mem64[stack + frame.r_tl]
                    t1 = mem64[stack + frame.r_tr]
                    t0 += t1
                    if t0 >u wt00 then
                        a0 := wt00
                        a0 <<= 16
                        a1 := t0
                        invoke math.divide_unsigned_64
                        if res <u wt10 then
                            wt10 := res
                        end
                    end

                    t0 = mem64[stack + frame.r_bl]
                    t1 = mem64[stack + frame.r_br]
                    t0 += t1
                    if t0 >u wt00 then
                        a0 := wt00
                        a0 <<= 16
                        a1 := t0
                        invoke math.divide_unsigned_64
                        if res <u wt10 then
                            wt10 := res
                        end
                    end

                    t0 = mem64[stack + frame.r_tl]
                    t1 = mem64[stack + frame.r_bl]
                    t0 += t1
                    if t0 >u wt01 then
                        a0 := wt01
                        a0 <<= 16
                        a1 := t0
                        invoke math.divide_unsigned_64
                        if res <u wt10 then
                            wt10 := res
                        end
                    end

                    t0 = mem64[stack + frame.r_tr]
                    t1 = mem64[stack + frame.r_br]
                    t0 += t1
                    if t0 >u wt01 then
                        a0 := wt01
                        a0 <<= 16
                        a1 := t0
                        invoke math.divide_unsigned_64
                        if res <u wt10 then
                            wt10 := res
                        end
                    end

                    movi @t1, 65536
                    if wt10 <u t1 then
                        t0 = mem64[stack + frame.r_tl]
                        t0 *= wt10
                        t0 >>= 16
                        mem64[stack + frame.r_tl] = t0
                        t0 = mem64[stack + frame.r_tr]
                        t0 *= wt10
                        t0 >>= 16
                        mem64[stack + frame.r_tr] = t0
                        t0 = mem64[stack + frame.r_br]
                        t0 *= wt10
                        t0 >>= 16
                        mem64[stack + frame.r_br] = t0
                        t0 = mem64[stack + frame.r_bl]
                        t0 *= wt10
                        t0 >>= 16
                        mem64[stack + frame.r_bl] = t0
                    end

                    invoke color.linear_lut_ptrs
                    l2s_r := res1

                    // ---- Row loop y = cy0 .. cy1 - 1 ----
                    t0 = mem64[stack + frame.cy0]
                    mem64[stack + frame.y_cur] = t0
                    t1 = mem64[stack + frame.cy1]
                    while t0 <s t1 do
                        // dst_row = pixels + y * stride_b
                        a2 = mem64[stack + frame.stride_b]
                        a2 *= t0
                        a3 = mem64[stack + frame.pixels]
                        a2 += a3
                        mem64[stack + frame.dst_row] = a2

                        // ly = y - box_y0 (unclipped box-local y)
                        a2 := t0
                        a3 = mem64[stack + frame.box_y0]
                        a2 -= a3

                        // Per-row corner zone parameters (0 when outside corner rows)
                        a4 = 0
                        a5 = 0
                        t0 = mem64[stack + frame.r_tl]
                        if a2 <u t0 then
                            a4 := t0
                            a5 := t0
                            a5 <<= 1
                            t1 := a2
                            t1 <<= 1
                            t1 += 1
                            a5 -= t1
                        else
                            t0 = mem64[stack + frame.r_bl]
                            t1 = mem64[stack + frame.box_h]
                            t1 -= t0
                            if a2 >=u t1 then
                                a4 := t0
                                a5 := a2
                                a5 <<= 1
                                a5 += 1
                                t1 <<= 1
                                a5 -= t1
                            end
                        end
                        mem64[stack + frame.left_r] = a4
                        mem64[stack + frame.left_dy2] = a5

                        a4 = 0
                        a5 = 0
                        t0 = mem64[stack + frame.r_tr]
                        if a2 <u t0 then
                            a4 := t0
                            a5 := t0
                            a5 <<= 1
                            t1 := a2
                            t1 <<= 1
                            t1 += 1
                            a5 -= t1
                        else
                            t0 = mem64[stack + frame.r_br]
                            t1 = mem64[stack + frame.box_h]
                            t1 -= t0
                            if a2 >=u t1 then
                                a4 := t0
                                a5 := a2
                                a5 <<= 1
                                a5 += 1
                                t1 <<= 1
                                a5 -= t1
                            end
                        end
                        mem64[stack + frame.right_r] = a4
                        mem64[stack + frame.right_dy2] = a5

                        // Vertical coarse source row pointers + weights
                        t0 = mem64[stack + frame.shift_d]
                        if t0 == 0 then
                            t1 = mem64[stack + frame.dh]
                            t1 -= 1
                            if a2 >u t1 then
                                a2 := t1
                            end
                            t0 = mem64[stack + frame.src_row_b]
                            a2 *= t0
                            t0 = mem64[stack + frame.src]
                            a2 += t0
                            mem64[stack + frame.src_r0] = a2
                            mem64[stack + frame.src_r1] = a2
                        else
                            // sy = 2 * ly + 1 - D (signed)
                            t0 := a2
                            t0 <<= 1
                            t0 += 1
                            t1 = mem64[stack + frame.d_val]
                            t0 -= t1
                            if t0 <s 0 then
                                a3 = 0
                                a4 = 0
                            else
                                a3 := t0
                                t1 = mem64[stack + frame.inv_2d]
                                a3 *= t1
                                a3 >>= 32
                                a4 := t0
                                t1 = mem64[stack + frame.mask_2d]
                                a4 &= t1
                            end
                            t1 = mem64[stack + frame.dh]
                            t1 -= 1
                            if a3 >=u t1 then
                                a3 := t1
                                a5 := t1
                                a4 = 0
                            else
                                a5 := a3
                                a5 += 1
                            end
                            t0 = mem64[stack + frame.src_row_b]
                            a3 *= t0
                            a5 *= t0
                            t1 = mem64[stack + frame.src]
                            a3 += t1
                            a5 += t1
                            mem64[stack + frame.src_r0] = a3
                            mem64[stack + frame.src_r1] = a5
                            mem64[stack + frame.wy1] = a4
                            t0 = mem64[stack + frame.two_d]
                            t0 -= a4
                            mem64[stack + frame.wy0] = t0
                        end

                        // ---- Fast path for flat interior opaque bilinear rows (left_r == 0, right_r == 0, shift_d > 0, opaque != 0) ----
                        a4 = 0
                        t0 = mem64[stack + frame.opaque]
                        if t0 ~= 0 then
                            t0 = mem64[stack + frame.shift_d]
                            if t0 ~= 0 then
                                t0 = mem64[stack + frame.left_r]
                                t1 = mem64[stack + frame.right_r]
                                t0 |= t1
                                if t0 == 0 then
                                    a4 = 1
                                end
                            end
                        end

                        if a4 ~= 0 then
                            // Keep dst_ptr in wt11, lx_r = cx0 - box_x0, end in stack frame.cx1
                            a0 = mem64[stack + frame.cx0]
                            a1 = mem64[stack + frame.cx1]
                            lx_r := a0
                            t0 = mem64[stack + frame.box_x0]
                            lx_r -= t0
                            wt11 = mem64[stack + frame.dst_row]
                            t0 := a0
                            t0 <<= 2
                            wt11 += t0
                            // count = cx1 - cx0
                            a1 -= a0
                            mem64[stack + frame.x_cur] = a1

                            while a1 >u 0 do
                                // sx = 2 * lx + 1 - D
                                t0 := lx_r
                                t0 <<= 1
                                t0 += 1
                                t1 = mem64[stack + frame.d_val]
                                t0 -= t1
                                if t0 <s 0 then
                                    a2 = 0
                                    a4 = 0
                                else
                                    a2 := t0
                                    t1 = mem64[stack + frame.inv_2d]
                                    a2 *= t1
                                    a2 >>= 32
                                    a4 := t0
                                    t1 = mem64[stack + frame.mask_2d]
                                    a4 &= t1
                                end
                                t1 = mem64[stack + frame.dw]
                                t1 -= 1
                                if a2 >=u t1 then
                                    a2 := t1
                                    a3 := t1
                                    a4 = 0
                                else
                                    a3 := a2
                                    a3 += 1
                                end

                                a5 = mem64[stack + frame.two_d]
                                a5 -= a4
                                t0 = mem64[stack + frame.wy0]
                                t1 = mem64[stack + frame.wy1]
                                wt00 := a5
                                wt00 *= t0
                                wt01 := a4
                                wt01 *= t0
                                wt10 := a5
                                wt10 *= t1
                                a4 *= t1
                                // a4 = w11, wt00 = w00, wt01 = w01, wt10 = w10

                                a2 <<= 3
                                a3 <<= 3
                                a5 = mem64[stack + frame.src_r0]
                                a0 = mem64[stack + frame.src_r1]

                                // Pack 0xFF000000 | (R<<16) | (G<<8) | B directly in frame.c_r (or register)
                                // R (+0)
                                t0 = mem16[a5 + a2]
                                t0 *= wt00
                                t1 = mem16[a5 + a3]
                                t1 *= wt01
                                t0 += t1
                                t1 = mem16[a0 + a2]
                                t1 *= wt10
                                t0 += t1
                                t1 = mem16[a0 + a3]
                                t1 *= a4
                                t0 += t1
                                t1 = mem64[stack + frame.half_4d2]
                                t0 += t1
                                t1 = mem64[stack + frame.inv_4d2]
                                t0 *= t1
                                t0 >>= 32
                                t0 = mem8[l2s_r + t0]
                                t0 <<= 16
                                movi @t1, 0xFF000000
                                t0 |= t1
                                mem64[stack + frame.c_r] = t0

                                // G (+2)
                                a5 += 2
                                a0 += 2
                                t0 = mem16[a5 + a2]
                                t0 *= wt00
                                t1 = mem16[a5 + a3]
                                t1 *= wt01
                                t0 += t1
                                t1 = mem16[a0 + a2]
                                t1 *= wt10
                                t0 += t1
                                t1 = mem16[a0 + a3]
                                t1 *= a4
                                t0 += t1
                                t1 = mem64[stack + frame.half_4d2]
                                t0 += t1
                                t1 = mem64[stack + frame.inv_4d2]
                                t0 *= t1
                                t0 >>= 32
                                t0 = mem8[l2s_r + t0]
                                t0 <<= 8
                                t1 = mem64[stack + frame.c_r]
                                t1 |= t0
                                mem64[stack + frame.c_r] = t1

                                // B (+4)
                                a5 += 2
                                a0 += 2
                                t0 = mem16[a5 + a2]
                                t0 *= wt00
                                t1 = mem16[a5 + a3]
                                t1 *= wt01
                                t0 += t1
                                t1 = mem16[a0 + a2]
                                t1 *= wt10
                                t0 += t1
                                t1 = mem16[a0 + a3]
                                t1 *= a4
                                t0 += t1
                                t1 = mem64[stack + frame.half_4d2]
                                t0 += t1
                                t1 = mem64[stack + frame.inv_4d2]
                                t0 *= t1
                                t0 >>= 32
                                t0 = mem8[l2s_r + t0]
                                t1 = mem64[stack + frame.c_r]
                                t1 |= t0
                                mem32[wt11] = t1:32

                                wt11 += 4
                                lx_r += 1
                                a1 = mem64[stack + frame.x_cur]
                                a1 -= 1
                                mem64[stack + frame.x_cur] = a1
                            end
                        else
                        // ---- General column loop x = cx0 .. cx1 - 1 (corners / translucent / D == 1) ----
                        a0 = mem64[stack + frame.cx0]
                        mem64[stack + frame.x_cur] = a0
                        a1 = mem64[stack + frame.cx1]
                        while a0 <s a1 do
                            lx_r := a0
                            t0 = mem64[stack + frame.box_x0]
                            lx_r -= t0

                            // Check analytic SDF rounded corner (0 work on flat interior!)
                            t0 = 255
                            mem64[stack + frame.cov_u8] = t0
                            a2 = mem64[stack + frame.left_r]
                            if lx_r <u a2 then
                                // Left corner box: dx2 = 2*r - (2*lx + 1), dy2 = left_dy2
                                a3 := a2
                                a3 <<= 1
                                t0 := lx_r
                                t0 <<= 1
                                t0 += 1
                                a3 -= t0
                                a4 = mem64[stack + frame.left_dy2]
                                a3 *= a3
                                a4 *= a4
                                a3 += a4

                                t0 := a2
                                t0 <<= 1
                                t1 := t0
                                t1 += 1
                                t1 *= t1
                                if a3 >=u t1 then
                                    t0 = 0
                                    mem64[stack + frame.cov_u8] = t0
                                else
                                    t1 := t0
                                    t1 -= 1
                                    t1 *= t1
                                    if a3 >u t1 then
                                        // 1px annulus: cov_u8 = ((2*r + 1) << 7) - isqrt_64(d2 << 14)
                                        wt00 := t0
                                        wt00 += 1
                                        wt00 <<= 7
                                        a0 := a3
                                        a0 <<= 14
                                        invoke math.isqrt_64
                                        if res >=u wt00 then
                                            t0 = 0
                                        else
                                            t0 := wt00
                                            t0 -= res
                                            if t0 >u 255 then
                                                t0 = 255
                                            end
                                        end
                                        mem64[stack + frame.cov_u8] = t0
                                    end
                                end
                            else
                                a2 = mem64[stack + frame.right_r]
                                if a2 ~= 0 then
                                    t0 = mem64[stack + frame.box_w]
                                    t0 -= a2
                                    if lx_r >=u t0 then
                                        // Right corner box: dx2 = (2*lx + 1) - 2*(box_w - r), dy2 = right_dy2
                                        a3 := lx_r
                                        a3 <<= 1
                                        a3 += 1
                                        t0 <<= 1
                                        a3 -= t0
                                        a4 = mem64[stack + frame.right_dy2]
                                        a3 *= a3
                                        a4 *= a4
                                        a3 += a4

                                        t0 := a2
                                        t0 <<= 1
                                        t1 := t0
                                        t1 += 1
                                        t1 *= t1
                                        if a3 >=u t1 then
                                            t0 = 0
                                            mem64[stack + frame.cov_u8] = t0
                                        else
                                            t1 := t0
                                            t1 -= 1
                                            t1 *= t1
                                            if a3 >u t1 then
                                                wt00 := t0
                                                wt00 += 1
                                                wt00 <<= 7
                                                a0 := a3
                                                a0 <<= 14
                                                invoke math.isqrt_64
                                                if res >=u wt00 then
                                                    t0 = 0
                                                else
                                                    t0 := wt00
                                                    t0 -= res
                                                    if t0 >u 255 then
                                                        t0 = 255
                                                    end
                                                end
                                                mem64[stack + frame.cov_u8] = t0
                                            end
                                        end
                                    end
                                end
                            end

                            t0 = mem64[stack + frame.cov_u8]
                            if t0 ~= 0 then
                                // Sample linear12 (r, g, b, a)
                                t0 = mem64[stack + frame.shift_d]
                                if t0 == 0 then
                                    // Direct 1:1 read (skip bilinear math)
                                    a2 := lx_r
                                    t1 = mem64[stack + frame.dw]
                                    t1 -= 1
                                    if a2 >u t1 then
                                        a2 := t1
                                    end
                                    a3 = mem64[stack + frame.src_r0]
                                    a2 <<= 3
                                    a3 += a2
                                    t0 = mem16[a3]
                                    mem64[stack + frame.c_r] = t0
                                    t0 = mem16[a3 + 2]
                                    mem64[stack + frame.c_g] = t0
                                    t0 = mem16[a3 + 4]
                                    mem64[stack + frame.c_b] = t0
                                    t0 = mem16[a3 + 6]
                                    mem64[stack + frame.c_a] = t0
                                else
                                    // Half-texel bilinear: sx = 2*lx + 1 - D (signed)
                                    t0 := lx_r
                                    t0 <<= 1
                                    t0 += 1
                                    t1 = mem64[stack + frame.d_val]
                                    t0 -= t1
                                    if t0 <s 0 then
                                        a2 = 0
                                        a4 = 0
                                    else
                                        a2 := t0
                                        t1 = mem64[stack + frame.inv_2d]
                                        a2 *= t1
                                        a2 >>= 32
                                        a4 := t0
                                        t1 = mem64[stack + frame.mask_2d]
                                        a4 &= t1
                                    end
                                    t1 = mem64[stack + frame.dw]
                                    t1 -= 1
                                    if a2 >=u t1 then
                                        a2 := t1
                                        a3 := t1
                                        a4 = 0
                                    else
                                        a3 := a2
                                        a3 += 1
                                    end

                                    // Bilinear weights: wt00=wx0*wy0, wt01=wx1*wy0, wt10=wx0*wy1, wt11=wx1*wy1
                                    a5 = mem64[stack + frame.two_d]
                                    a5 -= a4
                                    t0 = mem64[stack + frame.wy0]
                                    t1 = mem64[stack + frame.wy1]
                                    wt00 := a5
                                    wt00 *= t0
                                    wt01 := a4
                                    wt01 *= t0
                                    wt10 := a5
                                    wt10 *= t1
                                    wt11 := a4
                                    wt11 *= t1

                                    a2 <<= 3
                                    a3 <<= 3
                                    a4 = mem64[stack + frame.src_r0]
                                    a5 = mem64[stack + frame.src_r1]

                                    // R (a4 = src_r0 + 0, a5 = src_r1 + 0)
                                    t0 = mem16[a4 + a2]
                                    t0 *= wt00
                                    t1 = mem16[a4 + a3]
                                    t1 *= wt01
                                    t0 += t1
                                    t1 = mem16[a5 + a2]
                                    t1 *= wt10
                                    t0 += t1
                                    t1 = mem16[a5 + a3]
                                    t1 *= wt11
                                    t0 += t1
                                    t1 = mem64[stack + frame.half_4d2]
                                    t0 += t1
                                    t1 = mem64[stack + frame.inv_4d2]
                                    t0 *= t1
                                    t0 >>= 32
                                    mem64[stack + frame.c_r] = t0

                                    // G (+2)
                                    a4 += 2
                                    a5 += 2
                                    t0 = mem16[a4 + a2]
                                    t0 *= wt00
                                    t1 = mem16[a4 + a3]
                                    t1 *= wt01
                                    t0 += t1
                                    t1 = mem16[a5 + a2]
                                    t1 *= wt10
                                    t0 += t1
                                    t1 = mem16[a5 + a3]
                                    t1 *= wt11
                                    t0 += t1
                                    t1 = mem64[stack + frame.half_4d2]
                                    t0 += t1
                                    t1 = mem64[stack + frame.inv_4d2]
                                    t0 *= t1
                                    t0 >>= 32
                                    mem64[stack + frame.c_g] = t0

                                    // B (+4)
                                    a4 += 2
                                    a5 += 2
                                    t0 = mem16[a4 + a2]
                                    t0 *= wt00
                                    t1 = mem16[a4 + a3]
                                    t1 *= wt01
                                    t0 += t1
                                    t1 = mem16[a5 + a2]
                                    t1 *= wt10
                                    t0 += t1
                                    t1 = mem16[a5 + a3]
                                    t1 *= wt11
                                    t0 += t1
                                    t1 = mem64[stack + frame.half_4d2]
                                    t0 += t1
                                    t1 = mem64[stack + frame.inv_4d2]
                                    t0 *= t1
                                    t0 >>= 32
                                    mem64[stack + frame.c_b] = t0

                                    // A (+6, only needed if translucent)
                                    t0 = mem64[stack + frame.opaque]
                                    if t0 == 0 then
                                        a4 += 2
                                        a5 += 2
                                        t0 = mem16[a4 + a2]
                                        t0 *= wt00
                                        t1 = mem16[a4 + a3]
                                        t1 *= wt01
                                        t0 += t1
                                        t1 = mem16[a5 + a2]
                                        t1 *= wt10
                                        t0 += t1
                                        t1 = mem16[a5 + a3]
                                        t1 *= wt11
                                        t0 += t1
                                        t1 = mem64[stack + frame.half_4d2]
                                        t0 += t1
                                        t1 = mem64[stack + frame.inv_4d2]
                                        t0 *= t1
                                        t0 >>= 32
                                        mem64[stack + frame.c_a] = t0
                                    end
                                end

                                // Encode linear12 -> sRGB ARGB8888 (3 l2s lookups, 0 s2l lookups)
                                t0 = mem64[stack + frame.opaque]
                                if t0 ~= 0 then
                                    movi @a2, 0xFF000000
                                    t0 = mem64[stack + frame.c_b]
                                    t1 = mem8[l2s_r + t0]
                                    a2 |= t1
                                    t0 = mem64[stack + frame.c_g]
                                    t1 = mem8[l2s_r + t0]
                                    t1 <<= 8
                                    a2 |= t1
                                    t0 = mem64[stack + frame.c_r]
                                    t1 = mem8[l2s_r + t0]
                                    t1 <<= 16
                                    a2 |= t1
                                else
                                    // Translucent unpremultiply with strict c_plin <= a_12 clamp (zero dark moats / wrap)
                                    wt00 = mem64[stack + frame.c_a]
                                    if wt00 == 0 then
                                        a2 = 0
                                    else
                                        // inv_a = ((4095 << 16) + (a_12 >> 1)) / a_12
                                        movi @a0, 268369920
                                        t0 := wt00
                                        t0 >>= 1
                                        a0 += t0
                                        a1 := wt00
                                        invoke math.divide_unsigned_32
                                        wt01 := res

                                        // a_out = (a_12 * 255 + 2048) / 4095
                                        t0 := wt00
                                        t1 = 255
                                        t0 *= t1
                                        t0 += 2048
                                        t1 := t0
                                        t1 >>= 12
                                        t0 += t1
                                        t0 >>= 12
                                        if t0 >u 255 then
                                            t0 = 255
                                        end
                                        a2 := t0
                                        a2 <<= 24

                                        movi @wt10, 32768

                                        t0 = mem64[stack + frame.c_b]
                                        if t0 >u wt00 then
                                            t0 := wt00
                                        end
                                        t0 *= wt01
                                        t0 += wt10
                                        t0 >>= 16
                                        if t0 >u 4095 then
                                            t0 = 4095
                                        end
                                        t1 = mem8[l2s_r + t0]
                                        a2 |= t1

                                        t0 = mem64[stack + frame.c_g]
                                        if t0 >u wt00 then
                                            t0 := wt00
                                        end
                                        t0 *= wt01
                                        t0 += wt10
                                        t0 >>= 16
                                        if t0 >u 4095 then
                                            t0 = 4095
                                        end
                                        t1 = mem8[l2s_r + t0]
                                        t1 <<= 8
                                        a2 |= t1

                                        t0 = mem64[stack + frame.c_r]
                                        if t0 >u wt00 then
                                            t0 := wt00
                                        end
                                        t0 *= wt01
                                        t0 += wt10
                                        t0 >>= 16
                                        if t0 >u 4095 then
                                            t0 = 4095
                                        end
                                        t1 = mem8[l2s_r + t0]
                                        t1 <<= 16
                                        a2 |= t1
                                    end
                                end

                                // Write directly or AA-blend on 1px rounded corner annulus
                                a3 = mem64[stack + frame.dst_row]
                                a4 = mem64[stack + frame.x_cur]
                                t0 = mem64[stack + frame.cov_u8]
                                if t0 <u 255 then
                                    a0:32 = mem32[a3 + a4 * 4]
                                    a1 := a2
                                    a2 := t0
                                    invoke color.blend_linear_over
                                    a3 = mem64[stack + frame.dst_row]
                                    a4 = mem64[stack + frame.x_cur]
                                    mem32[a3 + a4 * 4] = res:32
                                else
                                    mem32[a3 + a4 * 4] = a2:32
                                end
                            end

                            a0 = mem64[stack + frame.x_cur]
                            a0 += 1
                            mem64[stack + frame.x_cur] = a0
                            a1 = mem64[stack + frame.cx1]
                        end
                        end

                        t0 = mem64[stack + frame.y_cur]
                        t0 += 1
                        mem64[stack + frame.y_cur] = t0
                        t1 = mem64[stack + frame.cy1]
                    end
                end
            end
        end
        ret
    end

// blur_gaussian_css_rect(arg0=surf:*blit.BlitSurface, arg1=spec:*const BlurGaussRectSpec)
// Orchestrates plan -> downsample -> 3-pass linear12 blur -> bilinear upsample + SDF rounded-corner AA.
// Single-pass fast path when scratch_bytes >= (dw*dh + max(dw,dh))*8; automatic shift_d bump + 2D tiled fallback otherwise.
blur_gaussian_css_rect:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end
        t0 = mem64[surf_in + blit.BlitSurface.pixels]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.width]
        if t0 == 0 then
            ret
        end
        t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
        if t1 <u t0 then
            ret
        end
        t0:32 = mem32[surf_in + blit.BlitSurface.height]
        if t0 == 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurGaussRectSpec.box_w]
        t0 <<= 32
        t0 >>>= 32
        if t0 <=s 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurGaussRectSpec.box_h]
        t0 <<= 32
        t0 >>>= 32
        if t0 <=s 0 then
            ret
        end
        t0:32 = mem32[spec_in + BlurGaussRectSpec.sigma_px]
        if t0 == 0 then
            ret
        end
        t0 = mem64[spec_in + BlurGaussRectSpec.scratch_ptr]
        if t0 == 0 then
            ret
        end
        t0 = mem64[spec_in + BlurGaussRectSpec.scratch_bytes]
        if t0 <u 16 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(plan: BlurPyramidPlan, ds: BlurDownsampleSpec, us: BlurUpsampleSpec, tile_surf: blit.BlitSurface, src_x0: i64, src_y0: i64, src_w: u64, src_h: u64, d_val: u64, halo: u64, tile_cw: u64, tile_ch: u64, ty: u64, tx: u64, tw_cur: u64, th_cur: u64, hl: u64, ht: u64, tw_h: u64, th_h: u64), align 16
            let surf_p @ abi.s0, spec_p @ abi.s1, scr_p @ abi.s2, scr_b @ abi.s3
            let sig_r @ abi.s4, rad_pk @ abi.s5

            surf_p := surf_in
            spec_p := spec_in
            scr_p = mem64[spec_p + BlurGaussRectSpec.scratch_ptr]
            scr_b = mem64[spec_p + BlurGaussRectSpec.scratch_bytes]
            sig_r:32 = mem32[spec_p + BlurGaussRectSpec.sigma_px]

            // Resolve source rect (defaults to box_* when src_w == 0)
            t0:32 = mem32[spec_p + BlurGaussRectSpec.src_w]
            t1:32 = mem32[spec_p + BlurGaussRectSpec.src_h]
            if t0 ~= 0 then
                if t1 ~= 0 then
                    mem64[stack + frame.src_w] = t0
                    mem64[stack + frame.src_h] = t1
                    t0:32 = mem32[spec_p + BlurGaussRectSpec.src_x0]
                    t0 <<= 32
                    t0 >>>= 32
                    mem64[stack + frame.src_x0] = t0
                    t0:32 = mem32[spec_p + BlurGaussRectSpec.src_y0]
                    t0 <<= 32
                    t0 >>>= 32
                    mem64[stack + frame.src_y0] = t0
                else
                    t0 = 0
                end
            end
            if t0 == 0 then
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_x0]
                t0 <<= 32
                t0 >>>= 32
                mem64[stack + frame.src_x0] = t0
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_y0]
                t0 <<= 32
                t0 >>>= 32
                mem64[stack + frame.src_y0] = t0
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_w]
                mem64[stack + frame.src_w] = t0
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_h]
                mem64[stack + frame.src_h] = t0
            end

            // Step 1: Plan pyramid
            a0 = mem64[stack + frame.src_w]
            a1 = mem64[stack + frame.src_h]
            a2 := sig_r
            addr_stack @a3, frame.plan
            invoke blur_plan_pyramid

            // Pack radii from plan
            addr_stack @a2, frame.plan
            rad_pk:32 = mem32[a2 + BlurPyramidPlan.r1]
            t0:32 = mem32[a2 + BlurPyramidPlan.r2]
            t0 <<= 8
            rad_pk |= t0
            t0:32 = mem32[a2 + BlurPyramidPlan.r3]
            t0 <<= 16
            rad_pk |= t0

            // Step 2: Check need = (dw * dh + max(dw, dh)) * 8; bump shift_d up to 5 if needed
            a3 = 1
            while a3 ~= 0 do
                addr_stack @a2, frame.plan
                t0:32 = mem32[a2 + BlurPyramidPlan.dw]
                t1:32 = mem32[a2 + BlurPyramidPlan.dh]
                a0 := t0
                a0 *= t1
                if t0 <u t1 then
                    t0 := t1
                end
                a0 += t0
                a0 <<= 3

                if a0 <=u scr_b then
                    a3 = 0
                else
                    t0:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                    if t0 >=u 5 then
                        a3 = 0
                    else
                        t0 += 1
                        mem32[a2 + BlurPyramidPlan.shift_d] = t0:32
                        // Recompute dw, dh and radii for bumped shift_d
                        a0 = 1
                        a1 := t0
                        invoke math.shift_left_var_64
                        a4 := res
                        a4 -= 1

                        addr_stack @a2, frame.plan
                        t1:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                        a0 = mem64[stack + frame.src_w]
                        a0 += a4
                        a1 := t1
                        invoke math.shift_arith_right_var_64
                        addr_stack @a2, frame.plan
                        mem32[a2 + BlurPyramidPlan.dw] = res:32

                        t1:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                        a0 = mem64[stack + frame.src_h]
                        a0 += a4
                        a1 := t1
                        invoke math.shift_arith_right_var_64
                        addr_stack @a2, frame.plan
                        mem32[a2 + BlurPyramidPlan.dh] = res:32

                        a0 := sig_r
                        a1:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                        invoke _blur_solve_radii
                        rad_pk := res
                        addr_stack @a2, frame.plan
                        t0 := rad_pk
                        t0 &= 0xFF
                        mem32[a2 + BlurPyramidPlan.r1] = t0:32
                        t0 := rad_pk
                        t0 >>= 8
                        t0 &= 0xFF
                        mem32[a2 + BlurPyramidPlan.r2] = t0:32
                        t0 := rad_pk
                        t0 >>= 16
                        t0 &= 0xFF
                        mem32[a2 + BlurPyramidPlan.r3] = t0:32
                        a3 = 1
                    end
                end
            end

            // Re-evaluate final need vs scr_b
            addr_stack @a2, frame.plan
            t0:32 = mem32[a2 + BlurPyramidPlan.dw]
            t1:32 = mem32[a2 + BlurPyramidPlan.dh]
            a0 := t0
            a0 *= t1
            if t0 <u t1 then
                t0 := t1
            end
            a0 += t0
            a0 <<= 3

            if a0 <=u scr_b then
                // ---- Step 3A: Single-pass fast path (downsample -> 3-pass blur -> upsample) ----
                addr_stack @a1, frame.ds
                mem64[a1 + BlurDownsampleSpec.dst_lin12] = scr_p
                t0 = mem64[stack + frame.src_x0]
                mem32[a1 + BlurDownsampleSpec.box_x0] = t0:32
                t0 = mem64[stack + frame.src_y0]
                mem32[a1 + BlurDownsampleSpec.box_y0] = t0:32
                t0 = mem64[stack + frame.src_w]
                mem32[a1 + BlurDownsampleSpec.box_w] = t0:32
                t0 = mem64[stack + frame.src_h]
                mem32[a1 + BlurDownsampleSpec.box_h] = t0:32
                addr_stack @a2, frame.plan
                t0:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                mem32[a1 + BlurDownsampleSpec.shift_d] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                mem32[a1 + BlurDownsampleSpec.flags] = t0:32

                a0 := surf_p
                invoke blur_downsample_lin12

                // 3-pass separable blur in coarse linear12 space
                addr_stack @a2, frame.plan
                a1:32 = mem32[a2 + BlurPyramidPlan.dw]
                a2:32 = mem32[a2 + BlurPyramidPlan.dh]
                t0 := a1
                t0 *= a2
                t0 <<= 3
                a4 := scr_p
                a4 += t0
                a0 := scr_p
                a3 := rad_pk
                invoke blur_lin12_3pass

                // Optional W3C linear-light saturate + brightness color grading
                t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                t1 := t0
                t1 &= BLUR_FLAG_HAS_GRADE
                if t1 ~= 0 then
                    a3 := t0
                    a3 >>= BLUR_SAT_SHIFT
                    a3 &= BLUR_SAT_MASK
                    a4 := t0
                    a4 >>= BLUR_BRI_SHIFT
                    a4 &= BLUR_BRI_MASK
                    addr_stack @a2, frame.plan
                    a1:32 = mem32[a2 + BlurPyramidPlan.dw]
                    a2:32 = mem32[a2 + BlurPyramidPlan.dh]
                    a0 := scr_p
                    invoke blur_lin12_grade
                end

                // Bilinear upsample + analytic SDF rounded-corner AA clipped to surf.clip_*
                addr_stack @a1, frame.us
                mem64[a1 + BlurUpsampleSpec.src_lin12] = scr_p
                addr_stack @a2, frame.plan
                t0:32 = mem32[a2 + BlurPyramidPlan.dw]
                mem32[a1 + BlurUpsampleSpec.dw] = t0:32
                t0:32 = mem32[a2 + BlurPyramidPlan.dh]
                mem32[a1 + BlurUpsampleSpec.dh] = t0:32
                t0:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                mem32[a1 + BlurUpsampleSpec.shift_d] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                mem32[a1 + BlurUpsampleSpec.flags] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_x0]
                mem32[a1 + BlurUpsampleSpec.box_x0] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_y0]
                mem32[a1 + BlurUpsampleSpec.box_y0] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_w]
                mem32[a1 + BlurUpsampleSpec.box_w] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.box_h]
                mem32[a1 + BlurUpsampleSpec.box_h] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.r_tl]
                mem32[a1 + BlurUpsampleSpec.r_tl] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.r_tr]
                mem32[a1 + BlurUpsampleSpec.r_tr] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.r_br]
                mem32[a1 + BlurUpsampleSpec.r_br] = t0:32
                t0:32 = mem32[spec_p + BlurGaussRectSpec.r_bl]
                mem32[a1 + BlurUpsampleSpec.r_bl] = t0:32

                a0 := surf_p
                invoke blur_upsample_lin12
            else
                // ---- Step 3B: Zero-cap 2D tiled fallback (tiny scratch on giant rect) ----
                addr_stack @a2, frame.plan
                a1:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                a0 = 1
                invoke math.shift_left_var_64
                mem64[stack + frame.d_val] = res

                // halo = r1 + r2 + r3 + 1
                addr_stack @a2, frame.plan
                t0:32 = mem32[a2 + BlurPyramidPlan.r1]
                t1:32 = mem32[a2 + BlurPyramidPlan.r2]
                t0 += t1
                t1:32 = mem32[a2 + BlurPyramidPlan.r3]
                t0 += t1
                t0 += 1
                mem64[stack + frame.halo] = t0

                // Find largest square side such that side*side + side <= (scr_b >> 3)
                a0 := scr_b
                a0 >>= 3
                a4 := a0
                invoke math.isqrt_64
                a1 := res
                while a1 >u 1 do
                    t1 := a1
                    t1 *= a1
                    t1 += a1
                    if t1 <=u a4 then
                        goto .side_found
                    else
                        a1 -= 1
                    end
                end
            .side_found:
                if a1 == 0 then
                    a1 = 1
                end

                // tile_cw = tile_ch = max(1, side - 2*halo), clamping halo if needed
                t0 = mem64[stack + frame.halo]
                t1 := t0
                t1 <<= 1
                if a1 >u t1 then
                    a2 := a1
                    a2 -= t1
                    mem64[stack + frame.halo] = t0
                    mem64[stack + frame.tile_cw] = a2
                    mem64[stack + frame.tile_ch] = a2
                else
                    t0 := a1
                    if t0 >u 1 then
                        t0 -= 1
                        t0 >>= 1
                    else
                        t0 = 0
                    end
                    mem64[stack + frame.halo] = t0
                    t1 = 1
                    mem64[stack + frame.tile_cw] = t1
                    mem64[stack + frame.tile_ch] = t1
                end

                // Copy BlitSurface header into local tile_surf for per-tile clip intersection
                addr_stack @a1, frame.tile_surf
                t0 = mem64[surf_p + blit.BlitSurface.pixels]
                mem64[a1 + blit.BlitSurface.pixels] = t0
                t0:32 = mem32[surf_p + blit.BlitSurface.width]
                mem32[a1 + blit.BlitSurface.width] = t0:32
                t0:32 = mem32[surf_p + blit.BlitSurface.height]
                mem32[a1 + blit.BlitSurface.height] = t0:32
                t0:32 = mem32[surf_p + blit.BlitSurface.stride_px]
                mem32[a1 + blit.BlitSurface.stride_px] = t0:32

                // Iterate coarse tiles (ty, tx) over [0..dh) x [0..dw)
                t0 = 0
                mem64[stack + frame.ty] = t0
                addr_stack @a2, frame.plan
                t1:32 = mem32[a2 + BlurPyramidPlan.dh]
                while t0 <u t1 do
                    // th_cur = min(tile_ch, dh - ty)
                    a0 := t1
                    a0 -= t0
                    a1 = mem64[stack + frame.tile_ch]
                    if a0 >u a1 then
                        a0 := a1
                    end
                    mem64[stack + frame.th_cur] = a0

                    // ht = min(halo, ty); hb = min(halo, dh - (ty + th_cur))
                    a1 = mem64[stack + frame.halo]
                    if t0 <u a1 then
                        a2 := t0
                    else
                        a2 := a1
                    end
                    mem64[stack + frame.ht] = a2
                    a3 := t1
                    a3 -= t0
                    a3 -= a0
                    if a3 >u a1 then
                        a3 := a1
                    end
                    a0 += a2
                    a0 += a3
                    mem64[stack + frame.th_h] = a0

                    t0 = 0
                    mem64[stack + frame.tx] = t0
                    addr_stack @a2, frame.plan
                    t1:32 = mem32[a2 + BlurPyramidPlan.dw]
                    while t0 <u t1 do
                        // tw_cur = min(tile_cw, dw - tx)
                        a0 := t1
                        a0 -= t0
                        a1 = mem64[stack + frame.tile_cw]
                        if a0 >u a1 then
                            a0 := a1
                        end
                        mem64[stack + frame.tw_cur] = a0

                        // hl = min(halo, tx); hr = min(halo, dw - (tx + tw_cur))
                        a1 = mem64[stack + frame.halo]
                        if t0 <u a1 then
                            a2 := t0
                        else
                            a2 := a1
                        end
                        mem64[stack + frame.hl] = a2
                        a3 := t1
                        a3 -= t0
                        a3 -= a0
                        if a3 >u a1 then
                            a3 := a1
                        end
                        a0 += a2
                        a0 += a3
                        mem64[stack + frame.tw_h] = a0

                        // Downsample halo-expanded tile into scr_p
                        addr_stack @a1, frame.ds
                        mem64[a1 + BlurDownsampleSpec.dst_lin12] = scr_p
                        a4 = mem64[stack + frame.d_val]
                        t0 = mem64[stack + frame.tx]
                        t1 = mem64[stack + frame.hl]
                        t0 -= t1
                        t0 *= a4
                        t1 = mem64[stack + frame.src_x0]
                        t0 += t1
                        mem32[a1 + BlurDownsampleSpec.box_x0] = t0:32

                        t0 = mem64[stack + frame.ty]
                        t1 = mem64[stack + frame.ht]
                        t0 -= t1
                        t0 *= a4
                        t1 = mem64[stack + frame.src_y0]
                        t0 += t1
                        mem32[a1 + BlurDownsampleSpec.box_y0] = t0:32

                        t0 = mem64[stack + frame.tw_h]
                        t0 *= a4
                        mem32[a1 + BlurDownsampleSpec.box_w] = t0:32
                        t0 = mem64[stack + frame.th_h]
                        t0 *= a4
                        mem32[a1 + BlurDownsampleSpec.box_h] = t0:32
                        addr_stack @a2, frame.plan
                        t0:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                        mem32[a1 + BlurDownsampleSpec.shift_d] = t0:32
                        t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                        mem32[a1 + BlurDownsampleSpec.flags] = t0:32

                        a0 := surf_p
                        invoke blur_downsample_lin12

                        // 3-pass blur on (tw_h x th_h)
                        a1 = mem64[stack + frame.tw_h]
                        a2 = mem64[stack + frame.th_h]
                        t0 := a1
                        t0 *= a2
                        t0 <<= 3
                        a4 := scr_p
                        a4 += t0
                        a0 := scr_p
                        a3 := rad_pk
                        invoke blur_lin12_3pass

                        // Compact inner (tw_cur x th_cur) from offset (ht, hl) to front of scr_p
                        a0 = 0
                        a1 = mem64[stack + frame.th_cur]
                        while a0 <u a1 do
                            t0 = mem64[stack + frame.ht]
                            t0 += a0
                            t1 = mem64[stack + frame.tw_h]
                            t0 *= t1
                            t1 = mem64[stack + frame.hl]
                            t0 += t1
                            t0 <<= 3
                            a2 := scr_p
                            a2 += t0

                            t0 := a0
                            t1 = mem64[stack + frame.tw_cur]
                            t0 *= t1
                            t0 <<= 3
                            a3 := scr_p
                            a3 += t0

                            a4 = 0
                            while a4 <u t1 do
                                t0 = mem64[a2 + a4 * 8]
                                mem64[a3 + a4 * 8] = t0
                                a4 += 1
                            end
                            a0 += 1
                        end

                        // Optional W3C linear-light saturate + brightness color grading on compacted tile
                        t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                        t1 := t0
                        t1 &= BLUR_FLAG_HAS_GRADE
                        if t1 ~= 0 then
                            a3 := t0
                            a3 >>= BLUR_SAT_SHIFT
                            a3 &= BLUR_SAT_MASK
                            a4 := t0
                            a4 >>= BLUR_BRI_SHIFT
                            a4 &= BLUR_BRI_MASK
                            a0 := scr_p
                            a1 = mem64[stack + frame.tw_cur]
                            a2 = mem64[stack + frame.th_cur]
                            invoke blur_lin12_grade
                        end

                        // Intersect tile_surf.clip_* with original surf.clip_* and [box_x0..box_x1, box_y0..box_y1)
                        addr_stack @a1, frame.tile_surf
                        t0:32 = mem32[surf_p + blit.BlitSurface.clip_x0]
                        t0 <<= 32
                        t0 >>>= 32
                        t1:32 = mem32[spec_p + BlurGaussRectSpec.box_x0]
                        t1 <<= 32
                        t1 >>>= 32
                        if t1 >s t0 then
                            t0 := t1
                        end
                        mem32[a1 + blit.BlitSurface.clip_x0] = t0:32

                        t0:32 = mem32[surf_p + blit.BlitSurface.clip_x1]
                        t0 <<= 32
                        t0 >>>= 32
                        a2:32 = mem32[spec_p + BlurGaussRectSpec.box_w]
                        a2 <<= 32
                        a2 >>>= 32
                        t1 += a2
                        if t1 <s t0 then
                            t0 := t1
                        end
                        mem32[a1 + blit.BlitSurface.clip_x1] = t0:32

                        t0:32 = mem32[surf_p + blit.BlitSurface.clip_y0]
                        t0 <<= 32
                        t0 >>>= 32
                        t1:32 = mem32[spec_p + BlurGaussRectSpec.box_y0]
                        t1 <<= 32
                        t1 >>>= 32
                        if t1 >s t0 then
                            t0 := t1
                        end
                        mem32[a1 + blit.BlitSurface.clip_y0] = t0:32

                        t0:32 = mem32[surf_p + blit.BlitSurface.clip_y1]
                        t0 <<= 32
                        t0 >>>= 32
                        a2:32 = mem32[spec_p + BlurGaussRectSpec.box_h]
                        a2 <<= 32
                        a2 >>>= 32
                        t1 += a2
                        if t1 <s t0 then
                            t0 := t1
                        end
                        mem32[a1 + blit.BlitSurface.clip_y1] = t0:32

                        // Upsample compacted tile
                        addr_stack @a1, frame.us
                        mem64[a1 + BlurUpsampleSpec.src_lin12] = scr_p
                        t0 = mem64[stack + frame.tw_cur]
                        mem32[a1 + BlurUpsampleSpec.dw] = t0:32
                        t0 = mem64[stack + frame.th_cur]
                        mem32[a1 + BlurUpsampleSpec.dh] = t0:32
                        addr_stack @a2, frame.plan
                        t0:32 = mem32[a2 + BlurPyramidPlan.shift_d]
                        mem32[a1 + BlurUpsampleSpec.shift_d] = t0:32
                        t0:32 = mem32[spec_p + BlurGaussRectSpec.flags]
                        mem32[a1 + BlurUpsampleSpec.flags] = t0:32

                        a4 = mem64[stack + frame.d_val]
                        t0 = mem64[stack + frame.tx]
                        t0 *= a4
                        t1:32 = mem32[spec_p + BlurGaussRectSpec.box_x0]
                        t1 <<= 32
                        t1 >>>= 32
                        t0 += t1
                        mem32[a1 + BlurUpsampleSpec.box_x0] = t0:32

                        t0 = mem64[stack + frame.ty]
                        t0 *= a4
                        t1:32 = mem32[spec_p + BlurGaussRectSpec.box_y0]
                        t1 <<= 32
                        t1 >>>= 32
                        t0 += t1
                        mem32[a1 + BlurUpsampleSpec.box_y0] = t0:32

                        t0 = mem64[stack + frame.tw_cur]
                        t0 *= a4
                        mem32[a1 + BlurUpsampleSpec.box_w] = t0:32
                        t0 = mem64[stack + frame.th_cur]
                        t0 *= a4
                        mem32[a1 + BlurUpsampleSpec.box_h] = t0:32

                        // Corner radii only on tiles touching the outer box corners
                        t0 = 0
                        mem32[a1 + BlurUpsampleSpec.r_tl] = t0:32
                        mem32[a1 + BlurUpsampleSpec.r_tr] = t0:32
                        mem32[a1 + BlurUpsampleSpec.r_br] = t0:32
                        mem32[a1 + BlurUpsampleSpec.r_bl] = t0:32

                        addr_stack @a0, frame.tile_surf
                        invoke blur_upsample_lin12

                        t0 = mem64[stack + frame.tx]
                        t1 = mem64[stack + frame.tile_cw]
                        t0 += t1
                        mem64[stack + frame.tx] = t0
                        addr_stack @a2, frame.plan
                        t1:32 = mem32[a2 + BlurPyramidPlan.dw]
                    end

                    t0 = mem64[stack + frame.ty]
                    t1 = mem64[stack + frame.tile_ch]
                    t0 += t1
                    mem64[stack + frame.ty] = t0
                    addr_stack @a2, frame.plan
                    t1:32 = mem32[a2 + BlurPyramidPlan.dh]
                end
            end
        end
        ret
    end

end
