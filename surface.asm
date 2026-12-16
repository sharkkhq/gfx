// user/lib/gfx/surface.asm — Clipped 2D Surface Primitives, 16x AA SDF Rounded Boxes & Retina Blitter
// Dependencies: std/gfx/blit.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm
// Zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import, 100% PIC (`sysv_x64` + `aapcs64`).
// Reuses `blit.BlitSurface` and `blit.*` directly with zero duplication.
// Regions: text

import "std/gfx/blit.asm" as blit
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color

// ============================================================================
// Constants & Caller-Owned Structs
// ============================================================================

BLIT_FLAG_PREMUL       = 1
BLIT_FLAG_BILINEAR     = 2
BLIT_FLAG_GLOBAL_ALPHA = 4
BLIT_ALPHA_SHIFT       = 8
BLIT_ALPHA_MASK        = 0xFF00

BORDER_SIDE_TOP    = 1
BORDER_SIDE_RIGHT  = 2
BORDER_SIDE_BOTTOM = 4
BORDER_SIDE_LEFT   = 8
BORDER_SIDE_ALL    = 15

// Optional inner-bevel flags OR'd into CornerBoxSpec.border_sides_mask (upper bits, ABI-compatible)
BOX_FLAG_OUTSET_BEVEL = 16  // Pantheon 4-sided specular highlight (top=100%, bottom=67%, sides=25%)
BOX_FLAG_INSET_RIM    = 32  // Pantheon recessed inner perimeter shadow (top=100%, sides/bottom=50%)
BOX_BEVEL_WIDTH_SHIFT = 6   // bits 6..9: explicit inner bevel thickness in px (0 = auto clamp(b_w, 1, 2))
BOX_BEVEL_WIDTH_MASK  = 0x3C0

// Phosphor-Bold 16x SSAA traffic-light glyph kinds (draw_traffic_light_glyph)
TRAFFIC_GLYPH_CLOSE    = 0  // bold × (two perpendicular 45° rounded-cap capsules)
TRAFFIC_GLYPH_MINIMIZE = 1  // bold − (horizontal rounded-cap capsule)
TRAFFIC_GLYPH_MAXIMIZE = 2  // bold + (perpendicular horizontal + vertical rounded-cap capsules)
TRAFFIC_GLYPH_RESTORE  = 3  // bold rounded hollow square

// Rounded / bordered box specification (40 bytes, align 4)
struct RoundedBoxSpec, layout=c
    x:               i32    // +0   box left coordinate
    y:               i32    // +4   box top coordinate
    width:           i32    // +8   box width in pixels
    height:          i32    // +12  box height in pixels
    radius_px:       i32    // +16  outer corner radius in pixels
    _pad:            i32    // +20  reserved (0)
    fill_top:        u32    // +24  straight ARGB8888 top gradient stop
    fill_bottom:     u32    // +28  straight ARGB8888 bottom gradient stop
    border_color:    u32    // +32  straight ARGB8888 1px outer border (0 = none)
    highlight_color: u32    // +36  straight ARGB8888 1px inner top highlight (0 = none)
end

assert RoundedBoxSpec.SIZE            == 40
assert RoundedBoxSpec.ALIGN           == 4
assert RoundedBoxSpec.x               == 0
assert RoundedBoxSpec.y               == 4
assert RoundedBoxSpec.width           == 8
assert RoundedBoxSpec.height          == 12
assert RoundedBoxSpec.radius_px       == 16
assert RoundedBoxSpec._pad            == 20
assert RoundedBoxSpec.fill_top        == 24
assert RoundedBoxSpec.fill_bottom     == 28
assert RoundedBoxSpec.border_color    == 32
assert RoundedBoxSpec.highlight_color == 36

// Extended per-corner rounded & multi-pixel bordered box specification (56 bytes, align 4)
struct CornerBoxSpec, layout=c
    x:                    i32    // +0   box left coordinate
    y:                    i32    // +4   box top coordinate
    width:                i32    // +8   box width in pixels
    height:               i32    // +12  box height in pixels
    radius_tl:            i32    // +16  top-left outer corner radius in pixels
    radius_tr:            i32    // +20  top-right outer corner radius in pixels
    radius_br:            i32    // +24  bottom-right outer corner radius in pixels
    radius_bl:            i32    // +28  bottom-left outer corner radius in pixels
    fill_top_argb:        u32    // +32  straight ARGB8888 top gradient stop
    fill_bottom_argb:     u32    // +36  straight ARGB8888 bottom gradient stop
    border_argb:          u32    // +40  straight ARGB8888 outer border color (0 = none)
    border_width_px:      u32    // +44  outer border width in pixels (0 = no border)
    border_sides_mask:    u32    // +48  bit0=top, bit1=right, bit2=bottom, bit3=left (0 or 0xF = all 4)
    inner_highlight_argb: u32    // +52  straight ARGB8888 1px inner top highlight/shadow (0 = none)
end

assert CornerBoxSpec.SIZE                 == 56
assert CornerBoxSpec.ALIGN                == 4
assert CornerBoxSpec.x                    == 0
assert CornerBoxSpec.y                    == 4
assert CornerBoxSpec.width                == 8
assert CornerBoxSpec.height               == 12
assert CornerBoxSpec.radius_tl            == 16
assert CornerBoxSpec.radius_tr            == 20
assert CornerBoxSpec.radius_br            == 24
assert CornerBoxSpec.radius_bl            == 28
assert CornerBoxSpec.fill_top_argb        == 32
assert CornerBoxSpec.fill_bottom_argb     == 36
assert CornerBoxSpec.border_argb          == 40
assert CornerBoxSpec.border_width_px      == 44
assert CornerBoxSpec.border_sides_mask    == 48
assert CornerBoxSpec.inner_highlight_argb == 52

// Destination-anchored Retina / CSD blit specification (48 bytes, align 8)
struct RetinaBlitSpec, layout=c
    src_pixels:    u64      // +0   *const u32 source pixel buffer
    src_width:     u32      // +8   source width in pixels
    src_height:    u32      // +12  source height in pixels
    src_stride_px: u32      // +16  source row stride in pixels (>= src_width)
    dst_x:         i32      // +20  destination left coordinate
    dst_y:         i32      // +24  destination top coordinate
    dst_width:     i32      // +28  destination width in pixels
    dst_height:    i32      // +32  destination height in pixels
    corner_radius: i32      // +36  optional destination AA rounded corner radius (0 = square)
    flags:         u32      // +40  BLIT_FLAG_PREMUL (1) | BLIT_FLAG_BILINEAR (2) | BLIT_FLAG_GLOBAL_ALPHA (4) | (alpha_u8 << 8)
    _pad:          u32      // +44  explicit tail padding
end

assert RetinaBlitSpec.SIZE          == 48
assert RetinaBlitSpec.ALIGN         == 8
assert RetinaBlitSpec.src_pixels    == 0
assert RetinaBlitSpec.src_width     == 8
assert RetinaBlitSpec.src_height    == 12
assert RetinaBlitSpec.src_stride_px == 16
assert RetinaBlitSpec.dst_x         == 20
assert RetinaBlitSpec.dst_y         == 24
assert RetinaBlitSpec.dst_width     == 28
assert RetinaBlitSpec.dst_height    == 32
assert RetinaBlitSpec.corner_radius == 36
assert RetinaBlitSpec.flags         == 40

// Linear-light XRGB8888 rectangle crossfade specification (48 bytes, align 8)
struct CrossfadeRectSpec, layout=c
    prev_pixels:   u64      // +0   *const u32 previous full-screen XRGB8888 buffer
    next_pixels:   u64      // +8   *const u32 next full-screen XRGB8888 buffer
    src_stride_px: u32      // +16  pixel stride of prev/next buffers
    x:             i32      // +20  rect left (in both dst and src)
    y:             i32      // +24  rect top
    width:         i32      // +28  rect width
    height:        i32      // +32  rect height
    alpha_u8:      u32      // +36  0 = pure prev, 255 = pure next
    _pad:          u64      // +40  0
end

assert CrossfadeRectSpec.SIZE          == 48
assert CrossfadeRectSpec.ALIGN         == 8
assert CrossfadeRectSpec.prev_pixels   == 0
assert CrossfadeRectSpec.next_pixels   == 8
assert CrossfadeRectSpec.src_stride_px == 16
assert CrossfadeRectSpec.x             == 20
assert CrossfadeRectSpec.y             == 24
assert CrossfadeRectSpec.width         == 28
assert CrossfadeRectSpec.height        == 32
assert CrossfadeRectSpec.alpha_u8      == 36
assert CrossfadeRectSpec._pad          == 40

// Analytic rounded-corner interior clipping specification (40 bytes, align 8)
struct CornerClipSpec, layout=c
    x:          i32     // +0  inner clip rect left (px)
    y:          i32     // +4  inner clip rect top (px)
    width:      i32     // +8  inner clip rect width (px)
    height:     i32     // +12 inner clip rect height (px)
    radius_tl:  u32     // +16 inner top-left corner radius (px)
    radius_tr:  u32     // +20 inner top-right corner radius (px)
    radius_br:  u32     // +24 inner bottom-right corner radius (px)
    radius_bl:  u32     // +28 inner bottom-left corner radius (px)
    buf:        u64     // +32 caller-owned *u32 scratch buffer
end

assert CornerClipSpec.SIZE      == 40
assert CornerClipSpec.ALIGN     == 8
assert CornerClipSpec.x         == 0
assert CornerClipSpec.y         == 4
assert CornerClipSpec.width     == 8
assert CornerClipSpec.height    == 12
assert CornerClipSpec.radius_tl == 16
assert CornerClipSpec.radius_tr == 20
assert CornerClipSpec.radius_br == 24
assert CornerClipSpec.radius_bl == 28
assert CornerClipSpec.buf       == 32

// Forward-slanted multi-stripe ribbon specification (60 bytes, align 4)
struct AngledStripesSpec, layout=c
    x:            i32      // +0   inner box left (px)
    y:            i32      // +4   inner box top (px)
    width:        i32      // +8   inner box width (px)
    height:       i32      // +12  inner box height (px)
    ribbon_w:     i32      // +16  width of right-edge stripe ribbon at vertical center (px)
    radius_tr:    i32      // +20  inner top-right corner radius (px)
    radius_br:    i32      // +24  inner bottom-right corner radius (px)
    sep_argb:     u32      // +28  optional 1px leading diagonal separator ARGB (0 = none)
    count:        u32      // +32  number of stripes (1..5)
    alpha_u8:     u32      // +36  global opacity 0..255 (0 = no-op, 255 = full)
    colors:       u32[5]   // +40..+59  left-to-right stripe ARGB colors
end

assert AngledStripesSpec.SIZE      == 60
assert AngledStripesSpec.ALIGN     == 4
assert AngledStripesSpec.x         == 0
assert AngledStripesSpec.y         == 4
assert AngledStripesSpec.width     == 8
assert AngledStripesSpec.height    == 12
assert AngledStripesSpec.ribbon_w  == 16
assert AngledStripesSpec.radius_tr == 20
assert AngledStripesSpec.radius_br == 24
assert AngledStripesSpec.sep_argb  == 28
assert AngledStripesSpec.count     == 32
assert AngledStripesSpec.alpha_u8  == 36
assert AngledStripesSpec.colors    == 40

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

// Internal: 4x4 SSAA concentric corner coverage for pixel (lx, ly) in [0, r) x [0, r)
// Returns (outer_hits: 0..16, inner_hits: 0..16)
contract _corner_hits16
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 112
    stack_net 0
end

// draw_bordered_box_ex(surf: *blit.BlitSurface, spec: *const CornerBoxSpec)
// hydro: function draw_bordered_box_ex(surf: *blit.BlitSurface, spec: *const CornerBoxSpec)
contract draw_bordered_box_ex
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 400
    stack_net 0
end

// Internal shared adapter for draw_rounded_box / draw_bordered_box -> draw_bordered_box_ex
contract _draw_box_impl
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 480
    stack_net 0
end

// draw_rounded_box(surf: *blit.BlitSurface, spec: *const RoundedBoxSpec)
// hydro: function draw_rounded_box(surf: *blit.BlitSurface, spec: *const RoundedBoxSpec)
contract draw_rounded_box
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 480
    stack_net 0
end

// draw_bordered_box(surf: *blit.BlitSurface, spec: *const RoundedBoxSpec)
// hydro: function draw_bordered_box(surf: *blit.BlitSurface, spec: *const RoundedBoxSpec)
contract draw_bordered_box
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 480
    stack_net 0
end

// draw_line_segment(surf: *BlitSurface, x0_q4: i32, y0_q4: i32, x1_q4: i32, y1_q4: i32, thickness_q4: i32, argb: u32)
// 7-argument C-ABI routine: argb passed in w6 (aapcs64) or [rsp+8] (sysv_x64).
// Note: omitted from Hydro FFI annotations because Hydro caps imported functions at 6 parameters.
contract draw_line_segment
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

// blit_retina(surf: *blit.BlitSurface, spec: *const RetinaBlitSpec)
// hydro: function blit_retina(surf: *blit.BlitSurface, spec: *const RetinaBlitSpec)
contract blit_retina
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

// crossfade_xrgb_rect(dst: *blit.BlitSurface, spec: *const CrossfadeRectSpec)
// hydro: function crossfade_xrgb_rect(dst: *blit.BlitSurface, spec: *const CrossfadeRectSpec)
contract crossfade_xrgb_rect
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

// draw_traffic_light_glyph(surf: *blit.BlitSurface, dx: i32, dy: i32, dot_px: i32, kind: u32, glyph_argb: u32)
// hydro: function draw_traffic_light_glyph(surf: *blit.BlitSurface, dx: i32, dy: i32, dot_px: i32, kind: u32, glyph_argb: u32)
contract draw_traffic_light_glyph
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

// corner_clip_bytes(spec: *const CornerClipSpec) -> bytes: u64
// hydro: function corner_clip_bytes(spec: *const CornerClipSpec): u64
contract corner_clip_bytes
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// corner_clip_save(surf: *const blit.BlitSurface, spec: *const CornerClipSpec)
// hydro: function corner_clip_save(surf: *const blit.BlitSurface, spec: *const CornerClipSpec)
contract corner_clip_save
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

// corner_clip_restore(surf: *blit.BlitSurface, spec: *const CornerClipSpec)
// hydro: function corner_clip_restore(surf: *blit.BlitSurface, spec: *const CornerClipSpec)
contract corner_clip_restore
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 384
    stack_net 0
end

// draw_angled_stripes(surf: *blit.BlitSurface, spec: *const AngledStripesSpec)
// hydro: function draw_angled_stripes(surf: *blit.BlitSurface, spec: *const AngledStripesSpec)
contract draw_angled_stripes
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// _corner_hits16(arg0=lx, arg1=ly, arg2=radius, arg3=inner_r) -> (ret0=outer_hits, ret1=inner_hits)
// Evaluates 16 subpixel centers at (8*lx + 2*sx + 1, 8*ly + 2*sy + 1) against concentric circles
// centered at (8*radius, 8*radius) with radii (8*radius) and (8*inner_r).
_corner_hits16:
    do
        let lx @ abi.arg0, ly @ abi.arg1, rad @ abi.arg2, in_r @ abi.arg3
        let out_h @ abi.ret0, in_h @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(r8: u64, r2_out: u64, r2_in: u64, has_in: u64, base_x8: u64, base_y8: u64), align 16
            let sy @ abi.s0, sx @ abi.s1, oh @ abi.s2, ih @ abi.s3, dy2 @ abi.s4, cur_x8 @ abi.s5

            // r8 = 8 * rad; r2_out = r8^2
            t0 := rad
            t0 <<= 3
            mem64[stack + frame.r8] = t0
            t1 := t0
            t1 *= t0
            mem64[stack + frame.r2_out] = t1

            if in_r >s 0 then
                t0 := in_r
                t0 <<= 3
                t0 *= t0
                mem64[stack + frame.r2_in] = t0
                t1 = 1
                mem64[stack + frame.has_in] = t1
            else
                t0 = 0
                mem64[stack + frame.r2_in] = t0
                mem64[stack + frame.has_in] = t0
            end

            t0 := lx
            t0 <<= 3
            t0 += 1
            mem64[stack + frame.base_x8] = t0

            t0 := ly
            t0 <<= 3
            t0 += 1
            mem64[stack + frame.base_y8] = t0

            oh = 0
            ih = 0
            sy = 0
            while sy <u 4 do
                // dy8 = r8 - (base_y8 + 2*sy)
                t0 = mem64[stack + frame.base_y8]
                t1 := sy
                t1 <<= 1
                t0 += t1
                t1 = mem64[stack + frame.r8]
                t1 -= t0
                dy2 := t1
                dy2 *= t1

                cur_x8 = mem64[stack + frame.base_x8]
                sx = 0
                while sx <u 4 do
                    t1 = mem64[stack + frame.r8]
                    t1 -= cur_x8
                    t1 *= t1
                    t1 += dy2
                    t0 = mem64[stack + frame.r2_out]
                    if t1 <=u t0 then
                        oh += 1
                        t0 = mem64[stack + frame.has_in]
                        if t0 ~= 0 then
                            t0 = mem64[stack + frame.r2_in]
                            if t1 <=u t0 then
                                ih += 1
                            end
                        end
                    end
                    cur_x8 += 2
                    sx += 1
                end
                sy += 1
            end

            out_h := oh
            in_h := ih
        end
        ret
    end

// draw_bordered_box_ex(surf: *BlitSurface, spec: *CornerBoxSpec)
// 16x SSAA per-corner rounded box with vertical linear-light gradient, multi-pixel concentric
// outer border with per-side mask, and optional 1px inner top specular/shadow highlight.
draw_bordered_box_ex:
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

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, dst_ptr: u64, bx: i64, by: i64, stride: u32, x0: u32, y1: u32, py: u32, ry: u32, rx: u32, r_tl: u32, r_tr: u32, r_br: u32, r_bl: u32, fill_top: u32, fill_bot: u32, border_c: u32, mask: u32, hi_c: u32, hi_row: u32, row_fill: u32, row_hi_pre: u32, row_is_opaque: u32, out_h: u32, in_h: u32, c_sides: u32, has_border: u32, box_flags: u32, hi_bot_row: u32, hi_left_col: u32, hi_right_col: u32, hi_bot_c: u32, hi_side_c: u32, border_is_opaque: u32, bevel_px: u32, hi_row_end: u32, hi_left_end: u32, row_hi_bot_pre: u32, row_hi_side_pre: u32, mid_y_start: u32, mid_y_end: u32, left_b_end: u32, right_b_start: u32, bot_b_start: u32, c_bdr: u32), align 16
            let px @ abi.s0, x1_r @ abi.s1, bw_r @ abi.s2, bh_r @ abi.s3, cur_px @ abi.s4, b_w @ abi.s5

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem32[stack + frame.stride] = t0:32

            // Load spec coordinates and dimensions (sign-extend i32)
            t0:32 = mem32[spec_in + CornerBoxSpec.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx] = t0

            t0:32 = mem32[spec_in + CornerBoxSpec.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.by] = t0

            bw_r:32 = mem32[spec_in + CornerBoxSpec.width]
            bw_r <<= 32
            bw_r >>>= 32
            if bw_r <=s 0 then
                goto .ret
            end

            bh_r:32 = mem32[spec_in + CornerBoxSpec.height]
            bh_r <<= 32
            bh_r >>>= 32
            if bh_r <=s 0 then
                goto .ret
            end

            // Load per-corner radii (clamp negatives to 0)
            t0:32 = mem32[spec_in + CornerBoxSpec.radius_tl]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem32[stack + frame.r_tl] = t0:32

            t0:32 = mem32[spec_in + CornerBoxSpec.radius_tr]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem32[stack + frame.r_tr] = t0:32

            t0:32 = mem32[spec_in + CornerBoxSpec.radius_br]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem32[stack + frame.r_br] = t0:32

            t0:32 = mem32[spec_in + CornerBoxSpec.radius_bl]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            mem32[stack + frame.r_bl] = t0:32

            // Load colors, border width, and side mask BEFORE clamping (which calls divide_unsigned_64)
            t0:32 = mem32[spec_in + CornerBoxSpec.fill_top_argb]
            mem32[stack + frame.fill_top] = t0:32
            t0:32 = mem32[spec_in + CornerBoxSpec.fill_bottom_argb]
            mem32[stack + frame.fill_bot] = t0:32
            t0:32 = mem32[spec_in + CornerBoxSpec.border_argb]
            mem32[stack + frame.border_c] = t0:32

            b_w:32 = mem32[spec_in + CornerBoxSpec.border_width_px]
            t1 := bw_r
            if bh_r >u t1 then
                t1 := bh_r
            end
            if b_w >u t1 then
                b_w := t1
            end

            t1 = 0
            if t0 ~= 0 then
                if b_w ~= 0 then
                    t1 = 1
                end
            end
            mem32[stack + frame.has_border] = t1:32
            if t1 == 0 then
                b_w = 0
                mem32[stack + frame.border_is_opaque] = t1:32
            else
                t0 >>= 24
                t0 &= 0xFF
                if t0 == 255 then
                    t0 = 1
                else
                    t0 = 0
                end
                mem32[stack + frame.border_is_opaque] = t0:32
            end

            t0:32 = mem32[spec_in + CornerBoxSpec.border_sides_mask]
            t1 := t0
            t1 &= (BOX_FLAG_OUTSET_BEVEL | BOX_FLAG_INSET_RIM)
            mem32[stack + frame.box_flags] = t1:32

            // Extract Retina inner bevel thickness from bits 6..9 (0 = auto clamp(b_w, 1, 2))
            t1 := t0
            t1 >>= BOX_BEVEL_WIDTH_SHIFT
            t1 &= 0xF
            if t1 == 0 then
                if b_w >=u 2 then
                    t1 = 2
                else
                    t1 = 1
                end
            end
            mem32[stack + frame.bevel_px] = t1:32

            t0 &= BORDER_SIDE_ALL
            if t0 == 0 then
                t0 = BORDER_SIDE_ALL
            end
            mem32[stack + frame.mask] = t0:32

            t1:32 = mem32[spec_in + CornerBoxSpec.inner_highlight_argb]
            mem32[stack + frame.hi_c] = t1:32

            // Intersect [bx, bx+bw) x [by, by+bh) with surf clip bounds clamped to [0..width/height]
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.bx]
            if t1 >s t0 then
                t0 := t1
            end
            mem32[stack + frame.x0] = t0:32

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[surf_in + blit.BlitSurface.width]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.bx]
            t1 += bw_r
            if t1 <s t0 then
                t0 := t1
            end
            x1_r := t0

            t0:32 = mem32[stack + frame.x0]
            if t0 >=s x1_r then
                goto .ret
            end

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.by]
            if t1 >s t0 then
                t0 := t1
            end
            mem32[stack + frame.py] = t0:32

            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[surf_in + blit.BlitSurface.height]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.by]
            t1 += bh_r
            if t1 <s t0 then
                t0 := t1
            end
            mem32[stack + frame.y1] = t0:32

            t1:32 = mem32[stack + frame.py]
            if t1 >=s t0 then
                goto .ret
            end

            // Precompute straight border edge bounds & inner top highlight range [hi_row, hi_row_end)
            t0:32 = mem32[stack + frame.mask]
            t1:32 = mem32[stack + frame.hi_c]
            a0 := t0
            a0 &= BORDER_SIDE_TOP
            if b_w ~= 0 then
                if a0 ~= 0 then
                    a1 := b_w
                else
                    a1 = 0
                end
            else
                a1 = 0
            end
            mem32[stack + frame.hi_row] = a1:32
            a3:32 = mem32[stack + frame.bevel_px]
            a1 += a3
            mem32[stack + frame.hi_row_end] = a1:32

            // Straight border edges for zero-corner middle-row fast path
            a0 := t0
            a0 &= BORDER_SIDE_BOTTOM
            if b_w ~= 0 then
                if a0 ~= 0 then
                    if bh_r >u b_w then
                        a1 := bh_r
                        a1 -= b_w
                    else
                        a1 = 0
                    end
                else
                    a1 := bh_r
                end
            else
                a1 := bh_r
            end
            mem32[stack + frame.bot_b_start] = a1:32

            a0 := t0
            a0 &= BORDER_SIDE_LEFT
            if b_w ~= 0 then
                if a0 ~= 0 then
                    a1 := b_w
                else
                    a1 = 0
                end
            else
                a1 = 0
            end
            mem32[stack + frame.left_b_end] = a1:32

            a0 := t0
            a0 &= BORDER_SIDE_RIGHT
            if b_w ~= 0 then
                if a0 ~= 0 then
                    if bw_r >u b_w then
                        a1 := bw_r
                        a1 -= b_w
                    else
                        a1 = 0
                    end
                else
                    a1 := bw_r
                end
            else
                a1 := bw_r
            end
            mem32[stack + frame.right_b_start] = a1:32

            // Optional 4-sided inner bevel / recessed rim geometry (Retina bevel_px thick) & scaled side/bottom colors
            a2 = 0
            mem32[stack + frame.hi_bot_c] = a2:32
            mem32[stack + frame.hi_side_c] = a2:32
            movi @a0, 0xFFFFFFFF
            mem32[stack + frame.hi_bot_row] = a0:32
            mem32[stack + frame.hi_left_col] = a0:32
            mem32[stack + frame.hi_left_end] = a2:32
            mem32[stack + frame.hi_right_col] = a0:32
            a2:32 = mem32[stack + frame.box_flags]
            if a2 ~= 0 then
                if t1 ~= 0 then
                    // min_dim = 2 * b_w + bevel_px (tiny-box underflow/overlap guard)
                    a3:32 = mem32[stack + frame.bevel_px]
                    cur_px := b_w
                    cur_px <<= 1
                    cur_px += a3

                    // Bottom inner bevel band [bh - b_w - bevel_px, bh - b_w) when bottom border active, else disabled
                    a1 := t0
                    a1 &= BORDER_SIDE_BOTTOM
                    if b_w ~= 0 then
                        if a1 ~= 0 then
                            if bh_r >=u cur_px then
                                a0 := bh_r
                                a0 -= b_w
                                a0 -= a3
                            else
                                movi @a0, 0xFFFFFFFF
                            end
                        else
                            movi @a0, 0xFFFFFFFF
                        end
                    else
                        if bh_r >=u a3 then
                            a0 := bh_r
                            a0 -= a3
                        else
                            movi @a0, 0xFFFFFFFF
                        end
                    end
                    mem32[stack + frame.hi_bot_row] = a0:32

                    // Left inner bevel band [b_w, b_w + bevel_px) when left border active, else disabled
                    a1 := t0
                    a1 &= BORDER_SIDE_LEFT
                    if b_w ~= 0 then
                        if a1 ~= 0 then
                            if bw_r >=u cur_px then
                                a0 := b_w
                                a1 := b_w
                                a1 += a3
                            else
                                movi @a0, 0xFFFFFFFF
                                a1 = 0
                            end
                        else
                            movi @a0, 0xFFFFFFFF
                            a1 = 0
                        end
                    else
                        if bw_r >=u a3 then
                            a0 = 0
                            a1 := a3
                        else
                            movi @a0, 0xFFFFFFFF
                            a1 = 0
                        end
                    end
                    mem32[stack + frame.hi_left_col] = a0:32
                    mem32[stack + frame.hi_left_end] = a1:32

                    // Right inner bevel band [bw - b_w - bevel_px, bw - b_w) when right border active, else disabled
                    a1 := t0
                    a1 &= BORDER_SIDE_RIGHT
                    if b_w ~= 0 then
                        if a1 ~= 0 then
                            if bw_r >=u cur_px then
                                a0 := bw_r
                                a0 -= b_w
                                a0 -= a3
                            else
                                movi @a0, 0xFFFFFFFF
                            end
                        else
                            movi @a0, 0xFFFFFFFF
                        end
                    else
                        if bw_r >=u a3 then
                            a0 := bw_r
                            a0 -= a3
                        else
                            movi @a0, 0xFFFFFFFF
                        end
                    end
                    mem32[stack + frame.hi_right_col] = a0:32

                    // Scale hi_c alpha into hi_bot_c and hi_side_c preserving RGB
                    a0 := t1
                    a0 >>= 24
                    a0 &= 0xFF
                    a1 := t1
                    movi @a3, 0x00FFFFFF
                    a1 &= a3

                    a3 := a2
                    a3 &= BOX_FLAG_OUTSET_BEVEL
                    if a3 ~= 0 then
                        // Pantheon outset-highlight("full"): bottom = 67% (~170/256), sides = 25% (>>2)
                        cur_px := a0
                        a3 = 170
                        cur_px *= a3
                        cur_px >>= 8
                        if cur_px ~= 0 then
                            cur_px <<= 24
                            cur_px |= a1
                        end
                        mem32[stack + frame.hi_bot_c] = cur_px:32

                        cur_px := a0
                        cur_px >>= 2
                        if cur_px ~= 0 then
                            cur_px <<= 24
                            cur_px |= a1
                        end
                        mem32[stack + frame.hi_side_c] = cur_px:32
                    else
                        // Pantheon inset-shadow(): bottom & sides = 50% (>>1) of top recess alpha
                        cur_px := a0
                        cur_px >>= 1
                        if cur_px ~= 0 then
                            cur_px <<= 24
                            cur_px |= a1
                        end
                        mem32[stack + frame.hi_bot_c] = cur_px:32
                        mem32[stack + frame.hi_side_c] = cur_px:32
                    end
                end
            end

            // Proportionally clamp adjacent corner radii so all 4 corner zones are strictly disjoint:
            //   r_tl + r_tr <= bw, r_bl + r_br <= bw, r_tl + r_bl <= bh, r_tr + r_br <= bh
            t0:32 = mem32[stack + frame.r_tl]
            t1:32 = mem32[stack + frame.r_tr]
            cur_px := t0
            cur_px += t1
            if cur_px >u bw_r then
                a0 := t0
                a0 *= bw_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_tl] = res:32
                a0:32 = mem32[stack + frame.r_tr]
                a0 *= bw_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_tr] = res:32
            end

            t0:32 = mem32[stack + frame.r_bl]
            t1:32 = mem32[stack + frame.r_br]
            cur_px := t0
            cur_px += t1
            if cur_px >u bw_r then
                a0 := t0
                a0 *= bw_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_bl] = res:32
                a0:32 = mem32[stack + frame.r_br]
                a0 *= bw_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_br] = res:32
            end

            t0:32 = mem32[stack + frame.r_tl]
            t1:32 = mem32[stack + frame.r_bl]
            cur_px := t0
            cur_px += t1
            if cur_px >u bh_r then
                a0 := t0
                a0 *= bh_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_tl] = res:32
                a0:32 = mem32[stack + frame.r_bl]
                a0 *= bh_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_bl] = res:32
            end

            t0:32 = mem32[stack + frame.r_tr]
            t1:32 = mem32[stack + frame.r_br]
            cur_px := t0
            cur_px += t1
            if cur_px >u bh_r then
                a0 := t0
                a0 *= bh_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_tr] = res:32
                a0:32 = mem32[stack + frame.r_br]
                a0 *= bh_r
                a1 := cur_px
                invoke math.divide_unsigned_64
                mem32[stack + frame.r_br] = res:32
            end

            // Precompute zero-corner middle-row band [mid_y_start, mid_y_end)
            t0:32 = mem32[stack + frame.r_tl]
            t1:32 = mem32[stack + frame.r_tr]
            if t1 >u t0 then
                t0 := t1
            end
            mem32[stack + frame.mid_y_start] = t0:32

            t0:32 = mem32[stack + frame.r_bl]
            t1:32 = mem32[stack + frame.r_br]
            if t1 >u t0 then
                t0 := t1
            end
            a0 := bh_r
            a0 -= t0
            mem32[stack + frame.mid_y_end] = a0:32

            // Scanline loop: py from y0 to y1 - 1
            t1:32 = mem32[stack + frame.py]
            t0:32 = mem32[stack + frame.y1]
            while t1 <u t0 do
                // ry = py - by (guaranteed in [0, bh))
                t0 = mem64[stack + frame.by]
                t1 -= t0
                mem32[stack + frame.ry] = t1:32

                // Compute vertical gradient color for this row once
                a0:32 = mem32[stack + frame.fill_top]
                a1:32 = mem32[stack + frame.fill_bot]
                if a0 == a1 then
                    mem32[stack + frame.row_fill] = a0:32
                elseif bh_r <=u 1 then
                    mem32[stack + frame.row_fill] = a0:32
                else
                    // t_u16 = (ry * 65535 + ((bh - 1) >> 1)) / (bh - 1)
                    movi @a0, 65535
                    a0 *= t1
                    a1 := bh_r
                    a1 -= 1
                    t0 := a1
                    t0 >>= 1
                    a0 += t0
                    invoke math.divide_unsigned_64
                    a2 := res
                    a0:32 = mem32[stack + frame.fill_top]
                    a1:32 = mem32[stack + frame.fill_bot]
                    invoke color.lerp_linear_rgb
                    mem32[stack + frame.row_fill] = res:32
                end

                // Track whether row_fill is fully opaque (alpha == 0xFF)
                t0:32 = mem32[stack + frame.row_fill]
                t0 >>= 24
                t0 &= 0xFF
                if t0 == 255 then
                    t1 = 1
                else
                    t1 = 0
                end
                mem32[stack + frame.row_is_opaque] = t1:32

                // Precompute opaque row bevel pixels once per row (top, bottom, or sides)
                if t1 ~= 0 then
                    t0:32 = mem32[stack + frame.hi_c]
                    if t0 ~= 0 then
                        a3:32 = mem32[stack + frame.ry]
                        a0:32 = mem32[stack + frame.hi_row]
                        a1:32 = mem32[stack + frame.hi_row_end]
                        if a3 >=u a0 then
                            if a3 <u a1 then
                                a0:32 = mem32[stack + frame.row_fill]
                                a1 := t0
                                a2 = 255
                                invoke color.blend_linear_over
                                mem32[stack + frame.row_hi_pre] = res:32
                                goto .row_pre_done
                            end
                        end
                        a0:32 = mem32[stack + frame.box_flags]
                        if a0 ~= 0 then
                            a1:32 = mem32[stack + frame.hi_bot_row]
                            if a3 >=u a1 then
                                a1:32 = mem32[stack + frame.hi_bot_c]
                                if a1 ~= 0 then
                                    a0:32 = mem32[stack + frame.row_fill]
                                    a2 = 255
                                    invoke color.blend_linear_over
                                    mem32[stack + frame.row_hi_bot_pre] = res:32
                                end
                            else
                                a1:32 = mem32[stack + frame.hi_side_c]
                                if a1 ~= 0 then
                                    a0:32 = mem32[stack + frame.row_fill]
                                    a2 = 255
                                    invoke color.blend_linear_over
                                    mem32[stack + frame.row_hi_side_pre] = res:32
                                end
                            end
                        end
                    .row_pre_done:
                    end
                end

                // Compute base pixel pointer for (x0, py)
                t0:32 = mem32[stack + frame.py]
                t1:32 = mem32[stack + frame.stride]
                t0 *= t1
                px:32 = mem32[stack + frame.x0]
                t0 += px
                t0 <<= 2
                t1 = mem64[stack + frame.pixels]
                t1 += t0
                mem64[stack + frame.dst_ptr] = t1

                // Fast zero-corner middle-row path: ry in [mid_y_start, mid_y_end)
                t0:32 = mem32[stack + frame.ry]
                a0:32 = mem32[stack + frame.mid_y_start]
                a1:32 = mem32[stack + frame.mid_y_end]
                if t0 >=u a0 then
                    if t0 <u a1 then
                        // Check full horizontal border row (e.g., sharp-corner box top/bottom border)
                        a2 = 0
                        a0:32 = mem32[stack + frame.hi_row]
                        if t0 <u a0 then
                            a2 = 1
                        end
                        a0:32 = mem32[stack + frame.bot_b_start]
                        if t0 >=u a0 then
                            a2 = 1
                        end
                        if a2 ~= 0 then
                            a0:32 = mem32[stack + frame.border_is_opaque]
                            if a0 ~= 0 then
                                a1:32 = mem32[stack + frame.border_c]
                                t1 = mem64[stack + frame.dst_ptr]
                                while px <u x1_r do
                                    mem32[t1] = a1:32
                                    t1 += 4
                                    px += 1
                                end
                            else
                                while px <u x1_r do
                                    t1 = mem64[stack + frame.dst_ptr]
                                    a0:32 = mem32[t1]
                                    a1:32 = mem32[stack + frame.border_c]
                                    a2 = 255
                                    invoke color.blend_linear_over
                                    t1 = mem64[stack + frame.dst_ptr]
                                    mem32[t1] = res:32
                                    t1 += 4
                                    mem64[stack + frame.dst_ptr] = t1
                                    px += 1
                                end
                            end
                            goto .row_done
                        end

                        // Classify row bevel state once:
                        //   in_h local = row_mode (0=normal/sides, 1=top bevel, 2=bot bevel)
                        //   out_h local = use_side_bevel (1 iff row_mode==0 && hi_c!=0 && box_flags!=0 && hi_side_c!=0)
                        a2 = 0
                        a3 = 0
                        a0:32 = mem32[stack + frame.hi_c]
                        if a0 ~= 0 then
                            a0:32 = mem32[stack + frame.hi_row]
                            a1:32 = mem32[stack + frame.hi_row_end]
                            if t0 >=u a0 then
                                if t0 <u a1 then
                                    a2 = 1
                                end
                            end
                            if a2 == 0 then
                                a0:32 = mem32[stack + frame.box_flags]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.hi_bot_row]
                                    if t0 >=u a1 then
                                        a1:32 = mem32[stack + frame.hi_bot_c]
                                        if a1 ~= 0 then
                                            a2 = 2
                                        end
                                    else
                                        a1:32 = mem32[stack + frame.hi_side_c]
                                        if a1 ~= 0 then
                                            a3 = 1
                                        end
                                    end
                                end
                            end
                        end
                        mem32[stack + frame.in_h] = a2:32
                        mem32[stack + frame.out_h] = a3:32

                        t0:32 = mem32[stack + frame.row_is_opaque]
                        if t0 ~= 0 then
                            // Opaque interior middle row: cur_px holds precomputed row interior pixel
                            if a2 == 1 then
                                cur_px:32 = mem32[stack + frame.row_hi_pre]
                            elseif a2 == 2 then
                                cur_px:32 = mem32[stack + frame.row_hi_bot_pre]
                            else
                                cur_px:32 = mem32[stack + frame.row_fill]
                            end

                            // Split row into [left border] [64-bit solid interior] [right border]
                            // 1. Left border span: [px, min(x1_r, bx + left_b_end))
                            a2 = mem64[stack + frame.bx]
                            a0:32 = mem32[stack + frame.left_b_end]
                            a2 += a0
                            if a2 >s x1_r then
                                a2 := x1_r
                            end
                            if px <s a2 then
                                a0:32 = mem32[stack + frame.border_is_opaque]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.border_c]
                                    t0 = mem64[stack + frame.dst_ptr]
                                    while px <s a2 do
                                        mem32[t0] = a1:32
                                        t0 += 4
                                        px += 1
                                    end
                                    mem64[stack + frame.dst_ptr] = t0
                                else
                                    mem32[stack + frame.rx] = a2:32
                                    while px <s a2 do
                                        t0 = mem64[stack + frame.dst_ptr]
                                        a0:32 = mem32[t0]
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        t0 = mem64[stack + frame.dst_ptr]
                                        mem32[t0] = res:32
                                        t0 += 4
                                        mem64[stack + frame.dst_ptr] = t0
                                        px += 1
                                        a2:32 = mem32[stack + frame.rx]
                                    end
                                end
                            end

                            // 2. Interior span: [px, min(x1_r, bx + right_b_start))
                            a2 = mem64[stack + frame.bx]
                            a0:32 = mem32[stack + frame.right_b_start]
                            a2 += a0
                            if a2 >s x1_r then
                                a2 := x1_r
                            end
                            if px <s a2 then
                                // Build 64-bit packed pixel pair once: fill64 = (cur_px << 32) | cur_px
                                a1 := cur_px
                                a1 <<= 32
                                a1 |= cur_px
                                t0 = mem64[stack + frame.dst_ptr]

                                a0:32 = mem32[stack + frame.out_h]
                                if a0 == 0 then
                                    // Pure solid interior span: 64-bit qword fill (2 pixels/iter)
                                    t1 := a2
                                    t1 -= px
                                    while t1 >=u 2 do
                                        mem64[t0] = a1
                                        t0 += 8
                                        t1 -= 2
                                    end
                                    if t1 ~= 0 then
                                        mem32[t0] = cur_px:32
                                        t0 += 4
                                    end
                                    px := a2
                                else
                                    // Side-bevel interior: [left bevel] [64-bit center] [right bevel]
                                    a3:32 = mem32[stack + frame.row_hi_side_pre]

                                    t1 = mem64[stack + frame.bx]
                                    a0:32 = mem32[stack + frame.hi_left_end]
                                    t1 += a0
                                    if t1 >s a2 then
                                        t1 := a2
                                    end
                                    while px <s t1 do
                                        mem32[t0] = a3:32
                                        t0 += 4
                                        px += 1
                                    end

                                    t1 = mem64[stack + frame.bx]
                                    a0:32 = mem32[stack + frame.hi_right_col]
                                    t1 += a0
                                    if t1 >s a2 then
                                        t1 := a2
                                    end
                                    if px <s t1 then
                                        a0 := t1
                                        a0 -= px
                                        while a0 >=u 2 do
                                            mem64[t0] = a1
                                            t0 += 8
                                            a0 -= 2
                                        end
                                        if a0 ~= 0 then
                                            mem32[t0] = cur_px:32
                                            t0 += 4
                                        end
                                        px := t1
                                    end

                                    while px <s a2 do
                                        mem32[t0] = a3:32
                                        t0 += 4
                                        px += 1
                                    end
                                end
                                mem64[stack + frame.dst_ptr] = t0
                            end

                            // 3. Right border span: [px, x1_r)
                            if px <s x1_r then
                                a0:32 = mem32[stack + frame.border_is_opaque]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.border_c]
                                    t0 = mem64[stack + frame.dst_ptr]
                                    while px <s x1_r do
                                        mem32[t0] = a1:32
                                        t0 += 4
                                        px += 1
                                    end
                                    mem64[stack + frame.dst_ptr] = t0
                                else
                                    while px <s x1_r do
                                        t0 = mem64[stack + frame.dst_ptr]
                                        a0:32 = mem32[t0]
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        t0 = mem64[stack + frame.dst_ptr]
                                        mem32[t0] = res:32
                                        t0 += 4
                                        mem64[stack + frame.dst_ptr] = t0
                                        px += 1
                                    end
                                end
                            end
                        else
                            // Non-opaque interior middle row: split into [left border] [interior span] [right border]
                            // 1. Left border span: [px, min(x1_r, bx + left_b_end))
                            a2 = mem64[stack + frame.bx]
                            a0:32 = mem32[stack + frame.left_b_end]
                            a2 += a0
                            if a2 >s x1_r then
                                a2 := x1_r
                            end
                            if px <s a2 then
                                a0:32 = mem32[stack + frame.border_is_opaque]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.border_c]
                                    t0 = mem64[stack + frame.dst_ptr]
                                    while px <s a2 do
                                        mem32[t0] = a1:32
                                        t0 += 4
                                        px += 1
                                    end
                                    mem64[stack + frame.dst_ptr] = t0
                                else
                                    mem32[stack + frame.rx] = a2:32
                                    while px <s a2 do
                                        t0 = mem64[stack + frame.dst_ptr]
                                        a0:32 = mem32[t0]
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        t0 = mem64[stack + frame.dst_ptr]
                                        mem32[t0] = res:32
                                        t0 += 4
                                        mem64[stack + frame.dst_ptr] = t0
                                        px += 1
                                        a2:32 = mem32[stack + frame.rx]
                                    end
                                end
                            end

                            // 2. Interior span: [px, min(x1_r, bx + right_b_start))
                            a2 = mem64[stack + frame.bx]
                            a0:32 = mem32[stack + frame.right_b_start]
                            a2 += a0
                            if a2 >s x1_r then
                                a2 := x1_r
                            end
                            if px <s a2 then
                                a0:32 = mem32[stack + frame.in_h]
                                a1:32 = mem32[stack + frame.out_h]
                                a0 |= a1
                                if a0 == 0 then
                                    // Non-bevel middle row: check fill_alpha (0 = hollow O(1) skip, 1..254 = inline linear-light blend)
                                    t0:32 = mem32[stack + frame.row_fill]
                                    a1 := t0
                                    a1 >>= 24
                                    a1 &= 0xFF
                                    if a1 == 0 then
                                        // Hollow border-only fast path: O(1) skip across interior span
                                        t1 := a2
                                        t1 -= px
                                        t1 <<= 2
                                        t0 = mem64[stack + frame.dst_ptr]
                                        t0 += t1
                                        mem64[stack + frame.dst_ptr] = t0
                                        px := a2
                                    else
                                        // Translucent solid span fast path (1..254): precompute row constants once, inline linear-light blend
                                        mem32[stack + frame.rx] = a2:32
                                        invoke color.linear_lut_ptrs
                                        a4 := res
                                        a5 := res1

                                        t0:32 = mem32[stack + frame.row_fill]
                                        a0 := t0
                                        a0 >>= 24
                                        a0 &= 0xFF
                                        cur_px = 255
                                        cur_px -= a0

                                        a1 := t0
                                        a1 &= 0xFF
                                        a1 = mem16[a4 + a1 * 2]
                                        a1 *= a0
                                        mem32[stack + frame.row_hi_pre] = a1:32

                                        a1 := t0
                                        a1 >>= 8
                                        a1 &= 0xFF
                                        a1 = mem16[a4 + a1 * 2]
                                        a1 *= a0
                                        mem32[stack + frame.row_hi_bot_pre] = a1:32

                                        a1 := t0
                                        a1 >>= 16
                                        a1 &= 0xFF
                                        a1 = mem16[a4 + a1 * 2]
                                        a1 *= a0
                                        mem32[stack + frame.row_hi_side_pre] = a1:32

                                        a2 = mem64[stack + frame.dst_ptr]
                                        t0:32 = mem32[stack + frame.rx]
                                        while px <s t0 do
                                            a0:32 = mem32[a2]
                                            movi @t0, 0xFF000000
                                            if a0 >=u t0 then
                                                // Opaque destination (da == 255): inline 12-bit linear-light source-over
                                                a3 := t0

                                                // Blue
                                                a1 := a0
                                                a1 &= 0xFF
                                                t1 = mem16[a4 + a1 * 2]
                                                t1 *= cur_px
                                                t0:32 = mem32[stack + frame.row_hi_pre]
                                                t0 += t1
                                                t0 += 128
                                                t1 := t0
                                                t1 >>= 8
                                                t0 += t1
                                                t0 >>= 8
                                                if t0 >u 4095 then
                                                    t0 = 4095
                                                end
                                                t1 = mem8[a5 + t0]
                                                a3 |= t1

                                                // Green
                                                a1 := a0
                                                a1 >>= 8
                                                a1 &= 0xFF
                                                t1 = mem16[a4 + a1 * 2]
                                                t1 *= cur_px
                                                t0:32 = mem32[stack + frame.row_hi_bot_pre]
                                                t0 += t1
                                                t0 += 128
                                                t1 := t0
                                                t1 >>= 8
                                                t0 += t1
                                                t0 >>= 8
                                                if t0 >u 4095 then
                                                    t0 = 4095
                                                end
                                                t1 = mem8[a5 + t0]
                                                t1 <<= 8
                                                a3 |= t1

                                                // Red
                                                a1 := a0
                                                a1 >>= 16
                                                a1 &= 0xFF
                                                t1 = mem16[a4 + a1 * 2]
                                                t1 *= cur_px
                                                t0:32 = mem32[stack + frame.row_hi_side_pre]
                                                t0 += t1
                                                t0 += 128
                                                t1 := t0
                                                t1 >>= 8
                                                t0 += t1
                                                t0 >>= 8
                                                if t0 >u 4095 then
                                                    t0 = 4095
                                                end
                                                t1 = mem8[a5 + t0]
                                                t1 <<= 16
                                                a3 |= t1

                                                mem32[a2] = a3:32
                                                a2 += 4
                                                px += 1
                                            else
                                                // Non-opaque destination (da < 255): exact fallback to color.blend_linear_over
                                                mem64[stack + frame.dst_ptr] = a2
                                                a1:32 = mem32[stack + frame.row_fill]
                                                a2 = 255
                                                invoke color.blend_linear_over
                                                t0 = mem64[stack + frame.dst_ptr]
                                                mem32[t0] = res:32
                                                t0 += 4
                                                mem64[stack + frame.dst_ptr] = t0
                                                px += 1
                                                invoke color.linear_lut_ptrs
                                                a4 := res
                                                a5 := res1
                                                a2 = mem64[stack + frame.dst_ptr]
                                            end
                                            t0:32 = mem32[stack + frame.rx]
                                        end
                                        mem64[stack + frame.dst_ptr] = a2
                                    end
                                else
                                    // 1px bevel row (in_h != 0 || out_h != 0): keep exact color.blend_linear_over associativity
                                    mem32[stack + frame.c_sides] = a2:32
                                    while px <s a2 do
                                        t0 = mem64[stack + frame.bx]
                                        t1 := px
                                        t1 -= t0
                                        mem32[stack + frame.rx] = t1:32

                                        t0 = mem64[stack + frame.dst_ptr]
                                        a0:32 = mem32[t0]
                                        a1:32 = mem32[stack + frame.row_fill]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        cur_px := res
                                        a0:32 = mem32[stack + frame.in_h]
                                        if a0 == 1 then
                                            a0 := cur_px
                                            a1:32 = mem32[stack + frame.hi_c]
                                            a2 = 255
                                            invoke color.blend_linear_over
                                            cur_px := res
                                        elseif a0 == 2 then
                                            a0 := cur_px
                                            a1:32 = mem32[stack + frame.hi_bot_c]
                                            a2 = 255
                                            invoke color.blend_linear_over
                                            cur_px := res
                                        else
                                            a0:32 = mem32[stack + frame.out_h]
                                            if a0 ~= 0 then
                                                t1:32 = mem32[stack + frame.rx]
                                                a2 = 0
                                                a0:32 = mem32[stack + frame.hi_left_col]
                                                a1:32 = mem32[stack + frame.hi_left_end]
                                                if t1 >=u a0 then
                                                    if t1 <u a1 then
                                                        a2 = 1
                                                    end
                                                end
                                                a0:32 = mem32[stack + frame.hi_right_col]
                                                if t1 >=u a0 then
                                                    a2 = 1
                                                end
                                                if a2 ~= 0 then
                                                    a0 := cur_px
                                                    a1:32 = mem32[stack + frame.hi_side_c]
                                                    a2 = 255
                                                    invoke color.blend_linear_over
                                                    cur_px := res
                                                end
                                            end
                                        end
                                        t0 = mem64[stack + frame.dst_ptr]
                                        mem32[t0] = cur_px:32
                                        t0 += 4
                                        mem64[stack + frame.dst_ptr] = t0
                                        px += 1
                                        a2:32 = mem32[stack + frame.c_sides]
                                    end
                                end
                            end

                            // 3. Right border span: [px, x1_r)
                            if px <s x1_r then
                                a0:32 = mem32[stack + frame.border_is_opaque]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.border_c]
                                    t0 = mem64[stack + frame.dst_ptr]
                                    while px <s x1_r do
                                        mem32[t0] = a1:32
                                        t0 += 4
                                        px += 1
                                    end
                                    mem64[stack + frame.dst_ptr] = t0
                                else
                                    while px <s x1_r do
                                        t0 = mem64[stack + frame.dst_ptr]
                                        a0:32 = mem32[t0]
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        t0 = mem64[stack + frame.dst_ptr]
                                        mem32[t0] = res:32
                                        t0 += 4
                                        mem64[stack + frame.dst_ptr] = t0
                                        px += 1
                                    end
                                end
                            end
                        end
                        goto .row_done
                    end
                end

                while px <u x1_r do
                    // rx = px - bx (guaranteed in [0, bw))
                    t0 = mem64[stack + frame.bx]
                    t1 := px
                    t1 -= t0
                    mem32[stack + frame.rx] = t1:32

                    // Classify pixel into one of the 4 disjoint per-corner zones (or interior/edge)
                    // Sets: a2 = rad (>0 if corner), a0 = lx, a1 = ly, c_sides = adjacent side bits
                    t0:32 = mem32[stack + frame.ry]
                    a2 = 0
                    a0 = 0
                    a1 = 0

                    // Check TL: rx < r_tl && ry < r_tl
                    a3:32 = mem32[stack + frame.r_tl]
                    if a3 ~= 0 then
                        if t1 <u a3 then
                            if t0 <u a3 then
                                a2 := a3
                                a0 := t1
                                a1 := t0
                                a3 = BORDER_SIDE_TOP | BORDER_SIDE_LEFT
                                mem32[stack + frame.c_sides] = a3:32
                                goto .corner_done
                            end
                        end
                    end

                    // Check TR: rx >= bw - r_tr && ry < r_tr
                    a3:32 = mem32[stack + frame.r_tr]
                    if a3 ~= 0 then
                        if t0 <u a3 then
                            cur_px := bw_r
                            cur_px -= a3
                            if t1 >=u cur_px then
                                a2 := a3
                                a0 := bw_r
                                a0 -= 1
                                a0 -= t1
                                a1 := t0
                                a3 = BORDER_SIDE_TOP | BORDER_SIDE_RIGHT
                                mem32[stack + frame.c_sides] = a3:32
                                goto .corner_done
                            end
                        end
                    end

                    // Check BL: rx < r_bl && ry >= bh - r_bl
                    a3:32 = mem32[stack + frame.r_bl]
                    if a3 ~= 0 then
                        if t1 <u a3 then
                            cur_px := bh_r
                            cur_px -= a3
                            if t0 >=u cur_px then
                                a2 := a3
                                a0 := t1
                                a1 := bh_r
                                a1 -= 1
                                a1 -= t0
                                a3 = BORDER_SIDE_BOTTOM | BORDER_SIDE_LEFT
                                mem32[stack + frame.c_sides] = a3:32
                                goto .corner_done
                            end
                        end
                    end

                    // Check BR: rx >= bw - r_br && ry >= bh - r_br
                    a3:32 = mem32[stack + frame.r_br]
                    if a3 ~= 0 then
                        cur_px := bw_r
                        cur_px -= a3
                        if t1 >=u cur_px then
                            cur_px := bh_r
                            cur_px -= a3
                            if t0 >=u cur_px then
                                a2 := a3
                                a0 := bw_r
                                a0 -= 1
                                a0 -= t1
                                a1 := bh_r
                                a1 -= 1
                                a1 -= t0
                                a3 = BORDER_SIDE_BOTTOM | BORDER_SIDE_RIGHT
                                mem32[stack + frame.c_sides] = a3:32
                            end
                        end
                    end

                .corner_done:
                    if a2 ~= 0 then
                        // Corner pixel: (a0=lx, a1=ly, a2=rad)
                        if b_w == 0 then
                            a3 = 0
                            invoke _corner_hits16
                            mem32[stack + frame.out_h] = res:32
                            mem32[stack + frame.in_h] = res:32
                        else
                            t0:32 = mem32[stack + frame.mask]
                            t1:32 = mem32[stack + frame.c_sides]
                            cur_px := t0
                            cur_px &= t1
                            if cur_px == t1 then
                                // Both adjacent sides enabled -> concentric inner circle of radius max(0, rad - b_w)
                                a3 := a2
                                a3 -= b_w
                                if a3 <s 0 then
                                    a3 = 0
                                end
                                invoke _corner_hits16
                                mem32[stack + frame.out_h] = res:32
                                mem32[stack + frame.in_h] = res1:32
                            elseif cur_px == 0 then
                                // Neither adjacent side enabled
                                a3 = 0
                                invoke _corner_hits16
                                mem32[stack + frame.out_h] = res:32
                                mem32[stack + frame.in_h] = res:32
                            else
                                // Only one adjacent side enabled: outer AA arc clipped by single straight edge inset
                                // Save lx/ly check in cur_px (1 = inside border strip, 0 = interior) before call
                                t0 := cur_px
                                t1 = BORDER_SIDE_TOP | BORDER_SIDE_BOTTOM
                                t0 &= t1
                                if t0 ~= 0 then
                                    // Horizontal side enabled -> border when ly < b_w
                                    if a1 <u b_w then
                                        cur_px = 1
                                    else
                                        cur_px = 0
                                    end
                                else
                                    // Vertical side enabled -> border when lx < b_w
                                    if a0 <u b_w then
                                        cur_px = 1
                                    else
                                        cur_px = 0
                                    end
                                end
                                a3 = 0
                                invoke _corner_hits16
                                mem32[stack + frame.out_h] = res:32
                                if cur_px ~= 0 then
                                    t0 = 0
                                    mem32[stack + frame.in_h] = t0:32
                                else
                                    mem32[stack + frame.in_h] = res:32
                                end
                            end

                            // Tiny-box safety: if an enabled OPPOSITE side overlaps this corner pixel, mark border
                            t0:32 = mem32[stack + frame.has_border]
                            if t0 ~= 0 then
                                t0:32 = mem32[stack + frame.in_h]
                                if t0 ~= 0 then
                                    t0:32 = mem32[stack + frame.mask]
                                    t1:32 = mem32[stack + frame.c_sides]
                                    t1 ~= BORDER_SIDE_ALL
                                    t0 &= t1            // opp_mask = mask & ~c_sides
                                    if t0 ~= 0 then
                                        a1 = 0
                                        t1 := t0
                                        t1 &= BORDER_SIDE_TOP
                                        if t1 ~= 0 then
                                            a0:32 = mem32[stack + frame.ry]
                                            if a0 <u b_w then
                                                a1 = 1
                                            end
                                        end
                                        t1 := t0
                                        t1 &= BORDER_SIDE_BOTTOM
                                        if t1 ~= 0 then
                                            a0:32 = mem32[stack + frame.ry]
                                            a2 := bh_r
                                            a2 -= b_w
                                            if a0 >=s a2 then
                                                a1 = 1
                                            end
                                        end
                                        t1 := t0
                                        t1 &= BORDER_SIDE_LEFT
                                        if t1 ~= 0 then
                                            a0:32 = mem32[stack + frame.rx]
                                            if a0 <u b_w then
                                                a1 = 1
                                            end
                                        end
                                        t1 := t0
                                        t1 &= BORDER_SIDE_RIGHT
                                        if t1 ~= 0 then
                                            a0:32 = mem32[stack + frame.rx]
                                            a2 := bw_r
                                            a2 -= b_w
                                            if a0 >=s a2 then
                                                a1 = 1
                                            end
                                        end
                                        if a1 ~= 0 then
                                            t0 = 0
                                            mem32[stack + frame.in_h] = t0:32
                                        end
                                    end
                                end
                            end
                        end
                    else
                        // Non-corner pixel: outer_hits = 16; inner_hits = 0 on any enabled border edge else 16
                        t0 = 16
                        mem32[stack + frame.out_h] = t0:32
                        if b_w == 0 then
                            mem32[stack + frame.in_h] = t0:32
                        else
                            a1 = 0
                            a0:32 = mem32[stack + frame.mask]
                            t1:32 = mem32[stack + frame.rx]

                            a2 := a0
                            a2 &= BORDER_SIDE_LEFT
                            if a2 ~= 0 then
                                if t1 <u b_w then
                                    a1 = 1
                                end
                            end

                            a2 := a0
                            a2 &= BORDER_SIDE_RIGHT
                            if a2 ~= 0 then
                                t0 := bw_r
                                t0 -= b_w
                                if t1 >=s t0 then
                                    a1 = 1
                                end
                            end

                            t1:32 = mem32[stack + frame.ry]
                            a2 := a0
                            a2 &= BORDER_SIDE_TOP
                            if a2 ~= 0 then
                                if t1 <u b_w then
                                    a1 = 1
                                end
                            end

                            a2 := a0
                            a2 &= BORDER_SIDE_BOTTOM
                            if a2 ~= 0 then
                                t0 := bh_r
                                t0 -= b_w
                                if t1 >=s t0 then
                                    a1 = 1
                                end
                            end

                            if a1 ~= 0 then
                                t0 = 0
                                mem32[stack + frame.in_h] = t0:32
                            else
                                t0 = 16
                                mem32[stack + frame.in_h] = t0:32
                            end
                        end
                    end

                    // Composite this pixel based on out_h and in_h
                    t0:32 = mem32[stack + frame.out_h]
                    if t0 ~= 0 then
                        t1:32 = mem32[stack + frame.in_h]
                        if t0 == 16 then
                            // Fast path A: pure opaque border (out_h == 16 && in_h == 0 && border_is_opaque != 0)
                            if t1 == 0 then
                                a0:32 = mem32[stack + frame.border_is_opaque]
                                if a0 ~= 0 then
                                    a1:32 = mem32[stack + frame.border_c]
                                    t1 = mem64[stack + frame.dst_ptr]
                                    mem32[t1] = a1:32
                                    goto .next_px
                                end
                            end

                            // Fast path B: full interior (out_h == 16 && (in_h == 16 || !has_border)) and opaque row_fill
                            a0:32 = mem32[stack + frame.has_border]
                            if t1 == 16 then
                                a0 = 0
                            end
                            if a0 == 0 then
                                a0:32 = mem32[stack + frame.row_is_opaque]
                                if a0 ~= 0 then
                                    a0:32 = mem32[stack + frame.row_fill]
                                    a2:32 = mem32[stack + frame.hi_c]
                                    if a2 ~= 0 then
                                        if t1 == 16 then
                                            a1:32 = mem32[stack + frame.ry]
                                            a2:32 = mem32[stack + frame.hi_row]
                                            a3:32 = mem32[stack + frame.hi_row_end]
                                            if a1 >=u a2 then
                                                if a1 <u a3 then
                                                    a0:32 = mem32[stack + frame.row_hi_pre]
                                                    goto .fast_write
                                                end
                                            end
                                            a2:32 = mem32[stack + frame.box_flags]
                                            if a2 ~= 0 then
                                                a2:32 = mem32[stack + frame.hi_bot_row]
                                                if a1 >=u a2 then
                                                    a2:32 = mem32[stack + frame.hi_bot_c]
                                                    if a2 ~= 0 then
                                                        a0:32 = mem32[stack + frame.row_hi_bot_pre]
                                                    end
                                                else
                                                    a2:32 = mem32[stack + frame.hi_side_c]
                                                    if a2 ~= 0 then
                                                        a1:32 = mem32[stack + frame.rx]
                                                        a2:32 = mem32[stack + frame.hi_left_col]
                                                        a3:32 = mem32[stack + frame.hi_left_end]
                                                        if a1 >=u a2 then
                                                            if a1 <u a3 then
                                                                a0:32 = mem32[stack + frame.row_hi_side_pre]
                                                                goto .fast_write
                                                            end
                                                        end
                                                        a2:32 = mem32[stack + frame.hi_right_col]
                                                        if a1 >=u a2 then
                                                            a0:32 = mem32[stack + frame.row_hi_side_pre]
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                .fast_write:
                                    t1 = mem64[stack + frame.dst_ptr]
                                    mem32[t1] = a0:32
                                    goto .next_px
                                end
                            end
                        end

                    .general_px:
                        // General compositing path (12-bit linear-light + Pantheon background-clip: padding-box):
                        // 1. Load destination pixel
                        t1 = mem64[stack + frame.dst_ptr]
                        cur_px:32 = mem32[t1]

                        // 2. Padding-box fill & border compositing:
                        //    Border pixels composite directly against dst (never over the widget's bright fill).
                        a3:32 = mem32[stack + frame.has_border]
                        t0:32 = mem32[stack + frame.out_h]
                        t1:32 = mem32[stack + frame.in_h]
                        if a3 ~= 0 then
                            if t0 >u t1 then
                                if t1 == 0 then
                                    // Pure border / outer AA edge: blend border_c directly over dst with cov(out_h)
                                    a2 := t0
                                    a2 <<= 8
                                    a2 -= t0
                                    a2 += 8
                                    a2 >>= 4
                                    a0 := cur_px
                                    a1:32 = mem32[stack + frame.border_c]
                                    invoke color.blend_linear_over
                                    cur_px := res
                                elseif t0 == 16 then
                                    // Inner-corner AA straddle (out_h == 16, 0 < in_h < 16): exact disjoint 16x SSAA mix
                                    // of (16 - in_h)/16 * over(dst, border_c) + (in_h/16) * over(dst, row_fill).
                                    a1:32 = mem32[stack + frame.row_fill]
                                    t0 := a1
                                    t0 >>= 24
                                    if t0 == 0 then
                                        // Transparent fill (border-only rings, window outlines, focus rings):
                                        // exact inner-arc AA = border_c over dst at cov(16 - in_h).
                                        t0 = 16
                                        t0 -= t1
                                        a2 := t0
                                        a2 <<= 8
                                        a2 -= t0
                                        a2 += 8
                                        a2 >>= 4
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.border_c]
                                        invoke color.blend_linear_over
                                        cur_px := res
                                    elseif t0 == 255 then
                                        // Opaque fill fast path: over(over(dst, border_c, 255), row_fill, cov(in_h))
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        a0 := res
                                        t1:32 = mem32[stack + frame.in_h]
                                        a2 := t1
                                        a2 <<= 8
                                        a2 -= t1
                                        a2 += 8
                                        a2 >>= 4
                                        a1:32 = mem32[stack + frame.row_fill]
                                        invoke color.blend_linear_over
                                        cur_px := res
                                    else
                                        // Semi-transparent fill: exact disjoint linear-light mix of over(dst, border_c)
                                        // and over(dst, row_fill) weighted by in_h/16.
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        mem32[stack + frame.c_bdr] = res:32
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.row_fill]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        a1 := res
                                        a0:32 = mem32[stack + frame.c_bdr]
                                        t1:32 = mem32[stack + frame.in_h]
                                        a2 := t1
                                        a2 <<= 16
                                        a2 -= t1
                                        a2 += 8
                                        a2 >>= 4
                                        invoke color.lerp_linear_rgb
                                        cur_px := res
                                    end
                                else
                                    // Tiny-radius straddle (0 < in_h < out_h < 16): exact 3-way disjoint 16x SSAA mix
                                    // ((16 - out_h)*dst + (out_h - in_h)*over(dst, border) + in_h*over(dst, fill)) / 16
                                    a1:32 = mem32[stack + frame.row_fill]
                                    a3 := a1
                                    a3 >>= 24
                                    if a3 == 0 then
                                        // Transparent fill: only border band covers (out_h - in_h)/16
                                        t0 -= t1
                                        a2 := t0
                                        a2 <<= 8
                                        a2 -= t0
                                        a2 += 8
                                        a2 >>= 4
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.border_c]
                                        invoke color.blend_linear_over
                                        cur_px := res
                                    else
                                        a0 := cur_px
                                        a1:32 = mem32[stack + frame.border_c]
                                        a2 = 255
                                        invoke color.blend_linear_over
                                        mem32[stack + frame.c_bdr] = res:32
                                        a1:32 = mem32[stack + frame.row_fill]
                                        t0 := a1
                                        t0 >>= 24
                                        if t0 == 255 then
                                            res := a1
                                        else
                                            a0 := cur_px
                                            a2 = 255
                                            invoke color.blend_linear_over
                                        end
                                        // Compute t_in = round(in_h * 65535 / out_h)
                                        a3 := res
                                        t1:32 = mem32[stack + frame.in_h]
                                        a0 := t1
                                        a0 <<= 16
                                        a0 -= t1
                                        a1:32 = mem32[stack + frame.out_h]
                                        t0 := a1
                                        t0 >>= 1
                                        a0 += t0
                                        invoke math.divide_unsigned_32
                                        a2 := res
                                        a0:32 = mem32[stack + frame.c_bdr]
                                        a1 := a3
                                        invoke color.lerp_linear_rgb
                                        // Mix dst and c_cov by out_h / 16
                                        a1 := res
                                        a0 := cur_px
                                        t0:32 = mem32[stack + frame.out_h]
                                        a2 := t0
                                        a2 <<= 16
                                        a2 -= t0
                                        a2 += 8
                                        a2 >>= 4
                                        invoke color.lerp_linear_rgb
                                        cur_px := res
                                    end
                                end
                                goto .do_highlight
                            end
                        end

                        // Pure interior or borderless AA pixel: blend row_fill over dst with cov(out_h)
                        a2 := t0
                        a2 <<= 8
                        a2 -= t0
                        a2 += 8
                        a2 >>= 4
                        a0 := cur_px
                        a1:32 = mem32[stack + frame.row_fill]
                        invoke color.blend_linear_over
                        cur_px := res

                    .do_highlight:
                        // 3. Optional inner highlight / 4-sided specular bevel / recessed inset rim (interior only)
                        a1:32 = mem32[stack + frame.hi_c]
                        if a1 ~= 0 then
                            t0:32 = mem32[stack + frame.in_h]
                            if t0 ~= 0 then
                                a2 := t0
                                a2 <<= 8
                                a2 -= t0
                                a2 += 8
                                a2 >>= 4
                                t0:32 = mem32[stack + frame.ry]
                                t1:32 = mem32[stack + frame.hi_row]
                                a3:32 = mem32[stack + frame.hi_row_end]
                                if t0 >=u t1 then
                                    if t0 <u a3 then
                                        a0 := cur_px
                                        invoke color.blend_linear_over
                                        cur_px := res
                                        goto .hl_done
                                    end
                                end
                                t1:32 = mem32[stack + frame.box_flags]
                                if t1 ~= 0 then
                                    t1:32 = mem32[stack + frame.hi_bot_row]
                                    if t0 >=u t1 then
                                        a1:32 = mem32[stack + frame.hi_bot_c]
                                        if a1 ~= 0 then
                                            a0 := cur_px
                                            invoke color.blend_linear_over
                                            cur_px := res
                                        end
                                    else
                                        t0:32 = mem32[stack + frame.rx]
                                        t1:32 = mem32[stack + frame.hi_left_col]
                                        a3:32 = mem32[stack + frame.hi_left_end]
                                        if t0 >=u t1 then
                                            if t0 <u a3 then
                                                a1:32 = mem32[stack + frame.hi_side_c]
                                                if a1 ~= 0 then
                                                    a0 := cur_px
                                                    invoke color.blend_linear_over
                                                    cur_px := res
                                                end
                                                goto .hl_done
                                            end
                                        end
                                        t1:32 = mem32[stack + frame.hi_right_col]
                                        if t0 >=u t1 then
                                            a1:32 = mem32[stack + frame.hi_side_c]
                                            if a1 ~= 0 then
                                                a0 := cur_px
                                                invoke color.blend_linear_over
                                                cur_px := res
                                            end
                                        end
                                    end
                                end
                            .hl_done:
                            end
                        end

                        t1 = mem64[stack + frame.dst_ptr]
                        mem32[t1] = cur_px:32
                    end

                .next_px:
                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    px += 1
                end

            .row_done:
                t1:32 = mem32[stack + frame.py]
                t1 += 1
                mem32[stack + frame.py] = t1:32
                t0:32 = mem32[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

// _draw_box_impl(arg0=surf, arg1=spec, arg2=include_decor)
// Backward-compatible adapter mapping RoundedBoxSpec -> CornerBoxSpec with zero duplication.
_draw_box_impl:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1, decor_in @ abi.arg2
        let a1 @ abi.arg1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, locals(ex: u8[CornerBoxSpec.SIZE]), align 16
            addr_stack @t1, frame.ex

            t0:32 = mem32[spec_in + RoundedBoxSpec.x]
            mem32[t1 + CornerBoxSpec.x] = t0:32
            t0:32 = mem32[spec_in + RoundedBoxSpec.y]
            mem32[t1 + CornerBoxSpec.y] = t0:32
            t0:32 = mem32[spec_in + RoundedBoxSpec.width]
            mem32[t1 + CornerBoxSpec.width] = t0:32
            t0:32 = mem32[spec_in + RoundedBoxSpec.height]
            mem32[t1 + CornerBoxSpec.height] = t0:32

            t0:32 = mem32[spec_in + RoundedBoxSpec.radius_px]
            mem32[t1 + CornerBoxSpec.radius_tl] = t0:32
            mem32[t1 + CornerBoxSpec.radius_tr] = t0:32
            mem32[t1 + CornerBoxSpec.radius_br] = t0:32
            mem32[t1 + CornerBoxSpec.radius_bl] = t0:32

            t0:32 = mem32[spec_in + RoundedBoxSpec.fill_top]
            mem32[t1 + CornerBoxSpec.fill_top_argb] = t0:32
            t0:32 = mem32[spec_in + RoundedBoxSpec.fill_bottom]
            mem32[t1 + CornerBoxSpec.fill_bottom_argb] = t0:32

            if decor_in ~= 0 then
                t0:32 = mem32[spec_in + RoundedBoxSpec.border_color]
                mem32[t1 + CornerBoxSpec.border_argb] = t0:32
                t0 = 1
                mem32[t1 + CornerBoxSpec.border_width_px] = t0:32
                t0 = BORDER_SIDE_ALL
                mem32[t1 + CornerBoxSpec.border_sides_mask] = t0:32
                t0:32 = mem32[spec_in + RoundedBoxSpec.highlight_color]
                mem32[t1 + CornerBoxSpec.inner_highlight_argb] = t0:32
            else
                t0 = 0
                mem32[t1 + CornerBoxSpec.border_argb] = t0:32
                mem32[t1 + CornerBoxSpec.border_width_px] = t0:32
                mem32[t1 + CornerBoxSpec.border_sides_mask] = t0:32
                mem32[t1 + CornerBoxSpec.inner_highlight_argb] = t0:32
            end

            a1 := t1
            invoke draw_bordered_box_ex
        end
        ret
    end

// draw_rounded_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
draw_rounded_box:
    do
        let decor @ abi.arg2
        decor = 0
        tail_invoke _draw_box_impl
    end

// draw_bordered_box(surf: *BlitSurface, spec: *RoundedBoxSpec)
draw_bordered_box:
    do
        let decor @ abi.arg2
        decor = 1
        tail_invoke _draw_box_impl
    end

// draw_line_segment(surf: *BlitSurface, x0_q4: i32, y0_q4: i32, x1_q4: i32, y1_q4: i32, thickness_q4: i32, argb: u32)
// 16x (4x4) subpixel-AA capsule line segment in Q5 coordinates (1 px = 32 units).
draw_line_segment:
    do
        let surf_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2
        let x1_in @ abi.arg3, y1_in @ abi.arg4, th_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Read 7th ABI argument (argb: u32) BEFORE frame modifies stack pointer
        if_arch aarch64
            mov @t0:32, w6
        elseif_arch x86
            mov @t0:32, dword [rsp + 8]
        end

        if surf_in == 0 then
            ret
        end

        // Sign-extend i32 args
        th_in <<= 32
        th_in >>>= 32
        if th_in <=s 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride: u64, ax5: u64, ay5: u64, bx5: u64, by5: u64, dx: u64, dy: u64, len2: u64, r2: u64, r2_len2: u64, col: u64, min_x: u64, max_x: u64, min_y: u64, max_y: u64, py: u64, px: u64, dst_ptr: u64, sx: u64, sy: u64, hits: u64), align 16
            let apx @ abi.s0, apy @ abi.s1, dx_r @ abi.s2, dy_r @ abi.s3, len2_r @ abi.s4, r2_r @ abi.s5

            mem64[stack + frame.col] = t0
            t1 = mem64[surf_in + blit.BlitSurface.pixels]
            if t1 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t1
            t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.stride] = t1

            // Sign-extend Q4 endpoints to i64 and convert to Q5 (* 2) so radius r5 == thickness_q4 exactly
            x0_in <<= 32
            x0_in >>>= 32
            y0_in <<= 32
            y0_in >>>= 32
            x1_in <<= 32
            x1_in >>>= 32
            y1_in <<= 32
            y1_in >>>= 32

            t0 := x0_in
            t0 <<= 1
            mem64[stack + frame.ax5] = t0
            t0 := y0_in
            t0 <<= 1
            mem64[stack + frame.ay5] = t0
            t0 := x1_in
            t0 <<= 1
            mem64[stack + frame.bx5] = t0
            t0 := y1_in
            t0 <<= 1
            mem64[stack + frame.by5] = t0

            dx_r := x1_in
            dx_r -= x0_in
            dx_r <<= 1
            mem64[stack + frame.dx] = dx_r

            dy_r := y1_in
            dy_r -= y0_in
            dy_r <<= 1
            mem64[stack + frame.dy] = dy_r

            t0 := dx_r
            t0 *= t0
            t1 := dy_r
            t1 *= t1
            len2_r := t0
            len2_r += t1
            mem64[stack + frame.len2] = len2_r

            r2_r := th_in
            r2_r *= th_in
            mem64[stack + frame.r2] = r2_r

            t0 := r2_r
            t0 *= len2_r
            mem64[stack + frame.r2_len2] = t0

            // Compute conservative clipped pixel bounding box from Q5 endpoints +/- th_in
            // min_x = (min(ax5, bx5) - th_in) >>> 5
            t0 = mem64[stack + frame.ax5]
            t1 = mem64[stack + frame.bx5]
            if t1 <s t0 then
                t0 := t1
            end
            t0 -= th_in
            t0 >>>= 5
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.min_x] = t0

            // max_x = ((max(ax5, bx5) + th_in + 31) >>> 5) + 1
            t0 = mem64[stack + frame.ax5]
            t1 = mem64[stack + frame.bx5]
            if t1 >s t0 then
                t0 := t1
            end
            t0 += th_in
            t0 += 31
            t0 >>>= 5
            t0 += 1
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.max_x] = t0
            t1 = mem64[stack + frame.min_x]
            if t1 >=s t0 then
                goto .ret
            end

            // min_y = (min(ay5, by5) - th_in) >>> 5
            t0 = mem64[stack + frame.ay5]
            t1 = mem64[stack + frame.by5]
            if t1 <s t0 then
                t0 := t1
            end
            t0 -= th_in
            t0 >>>= 5
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.min_y] = t0

            // max_y = ((max(ay5, by5) + th_in + 31) >>> 5) + 1
            t0 = mem64[stack + frame.ay5]
            t1 = mem64[stack + frame.by5]
            if t1 >s t0 then
                t0 := t1
            end
            t0 += th_in
            t0 += 31
            t0 >>>= 5
            t0 += 1
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            a2:32 = mem32[surf_in + blit.BlitSurface.height]
            if t1 >s a2 then
                t1 := a2
            end
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.max_y] = t0
            t1 = mem64[stack + frame.min_y]
            if t1 >=s t0 then
                goto .ret
            end

            // Rasterize pixels in [min_x, max_x) x [min_y, max_y)
            mem64[stack + frame.py] = t1
            while t1 <s t0 do
                // dst_ptr = pixels + (py * stride + min_x) * 4
                t0 = mem64[stack + frame.stride]
                t0 *= t1
                a0 = mem64[stack + frame.min_x]
                t0 += a0
                t0 <<= 2
                t1 = mem64[stack + frame.pixels]
                t1 += t0
                mem64[stack + frame.dst_ptr] = t1

                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.max_x]
                while a0 <s a1 do
                    t0 = 0
                    mem64[stack + frame.hits] = t0
                    mem64[stack + frame.sy] = t0
                    while t0 <u 4 do
                        // apy = (32*py + 8*sy + 4) - ay5
                        apy = mem64[stack + frame.py]
                        apy <<= 5
                        t1 := t0
                        t1 <<= 3
                        apy += t1
                        apy += 4
                        t1 = mem64[stack + frame.ay5]
                        apy -= t1

                        t0 = 0
                        mem64[stack + frame.sx] = t0
                        while t0 <u 4 do
                            // apx = (32*px + 8*sx + 4) - ax5
                            apx = mem64[stack + frame.px]
                            apx <<= 5
                            t1 := t0
                            t1 <<= 3
                            apx += t1
                            apx += 4
                            t1 = mem64[stack + frame.ax5]
                            apx -= t1

                            if len2_r == 0 then
                                t0 := apx
                                t0 *= t0
                                t1 := apy
                                t1 *= t1
                                t0 += t1
                                if t0 <=u r2_r then
                                    t1 = mem64[stack + frame.hits]
                                    t1 += 1
                                    mem64[stack + frame.hits] = t1
                                end
                            else
                                // dot = apx * dx + apy * dy
                                t0 := apx
                                t0 *= dx_r
                                t1 := apy
                                t1 *= dy_r
                                t0 += t1
                                if t0 <=s 0 then
                                    // Closest to endpoint A
                                    t0 := apx
                                    t0 *= t0
                                    t1 := apy
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u r2_r then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                elseif t0 >=s len2_r then
                                    // Closest to endpoint B: bp = ap - ab
                                    t0 := apx
                                    t0 -= dx_r
                                    t0 *= t0
                                    t1 := apy
                                    t1 -= dy_r
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u r2_r then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                else
                                    // Perpendicular distance: cross^2 <= r2 * len2
                                    t0 := apx
                                    t0 *= dy_r
                                    t1 := apy
                                    t1 *= dx_r
                                    t0 -= t1
                                    t0 *= t0
                                    t1 = mem64[stack + frame.r2_len2]
                                    if t0 <=u t1 then
                                        t1 = mem64[stack + frame.hits]
                                        t1 += 1
                                        mem64[stack + frame.hits] = t1
                                    end
                                end
                            end

                            t0 = mem64[stack + frame.sx]
                            t0 += 1
                            mem64[stack + frame.sx] = t0
                        end

                        t0 = mem64[stack + frame.sy]
                        t0 += 1
                        mem64[stack + frame.sy] = t0
                    end

                    t0 = mem64[stack + frame.hits]
                    if t0 ~= 0 then
                        // cov = (hits * 255 + 8) >> 4
                        a2 := t0
                        a2 <<= 8
                        a2 -= t0
                        a2 += 8
                        a2 >>= 4
                        t1 = mem64[stack + frame.dst_ptr]
                        a0:32 = mem32[t1]
                        a1 = mem64[stack + frame.col]
                        invoke color.blend_linear_over
                        t1 = mem64[stack + frame.dst_ptr]
                        mem32[t1] = res:32
                    end

                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.max_x]
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.max_y]
            end
        .ret:
        end
        ret
    end

// blit_retina(surf: *BlitSurface, spec: *RetinaBlitSpec)
// Destination-anchored Retina/CSD blitter delegating 1:1 and unrounded scaled paths to std/gfx/blit.asm,
// and handling arbitrary Q16.16 scaling + premul/opaque + optional 16x AA rounded corner clipping.
blit_retina:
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

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(src_surf: u8[40], op_buf: u8[32], surf: u64, dst_pix: u64, dst_str: u64, src_pix: u64, src_w: u64, src_h: u64, src_str: u64, dx: u64, dy: u64, dw: u64, dh: u64, rad: u64, flags: u64, g_alpha: u64, x0: u64, y0: u64, x1: u64, y1: u64, py: u64, px: u64, dst_ptr: u64, sy_q16: u64, sx_q16: u64, step_x: u64, step_y: u64, u_max: u64, v_max: u64, sample: u64, row0_ptr: u64, row1_ptr: u64, wy0: u64, row_ly: u64), align 16
            let c00 @ abi.s0, c10 @ abi.s1, c01 @ abi.s2, c11 @ abi.s3, fx @ abi.s4, fy @ abi.s5

            mem64[stack + frame.surf] = surf_in
            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.dst_pix] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.dst_str] = t0

            // Load & validate RetinaBlitSpec
            t0 = mem64[spec_in + RetinaBlitSpec.src_pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_pix] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.src_width]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_w] = t0

            t1:32 = mem32[spec_in + RetinaBlitSpec.src_height]
            if t1 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_h] = t1

            a4:32 = mem32[spec_in + RetinaBlitSpec.src_stride_px]
            if a4 <u t0 then
                goto .ret
            end
            mem64[stack + frame.src_str] = a4

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dx] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.dy] = t0

            t0:32 = mem32[spec_in + RetinaBlitSpec.dst_width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.dw] = t0

            t1:32 = mem32[spec_in + RetinaBlitSpec.dst_height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.dh] = t1

            a2:32 = mem32[spec_in + RetinaBlitSpec.corner_radius]
            a2 <<= 32
            a2 >>>= 32
            if a2 <s 0 then
                a2 = 0
            end
            // Clamp corner_radius <= min(dw, dh) / 2
            a3 := t0
            if t1 <s a3 then
                a3 := t1
            end
            a3 >>= 1
            if a2 >s a3 then
                a2 := a3
            end
            mem64[stack + frame.rad] = a2

            t0:32 = mem32[spec_in + RetinaBlitSpec.flags]
            mem64[stack + frame.flags] = t0

            // Extract optional global alpha modulation (0 = early out, 255 = full opacity fast paths)
            t1 := t0
            t1 &= BLIT_FLAG_GLOBAL_ALPHA
            if t1 ~= 0 then
                t0 >>= BLIT_ALPHA_SHIFT
                t0 &= 0xFF
                if t0 == 0 then
                    goto .ret
                end
            else
                t0 = 255
            end
            mem64[stack + frame.g_alpha] = t0

            // Initialize stack-local BlitSurface for source so we can delegate to std/gfx/blit.asm
            addr_stack @a0, frame.src_surf
            a1 = mem64[stack + frame.src_pix]
            a2 = mem64[stack + frame.src_w]
            a3 = mem64[stack + frame.src_h]
            a4 = mem64[stack + frame.src_str]
            invoke blit.surface_init
            if res ~= 0 then
                goto .ret
            end

            // Check 1:1 and unrounded scaled fast delegation paths (only when g_alpha == 255)
            t0 = mem64[stack + frame.g_alpha]
            if t0 == 255 then
                // Check 1:1 fast delegation paths (zero duplication of std/gfx/blit.asm!)
                t0 = mem64[stack + frame.src_w]
                t1 = mem64[stack + frame.dw]
                if t0 == t1 then
                    t0 = mem64[stack + frame.src_h]
                    t1 = mem64[stack + frame.dh]
                    if t0 == t1 then
                        t0 = mem64[stack + frame.rad]
                        t1 = mem64[stack + frame.flags]
                        t1 &= BLIT_FLAG_PREMUL
                        if t0 == 0 then
                            addr_stack @a2, frame.op_buf
                            t0 = 0
                            mem32[a2 + blit.BlitCopyOp.sx] = t0:32
                            mem32[a2 + blit.BlitCopyOp.sy] = t0:32
                            t0 = mem64[stack + frame.dx]
                            mem32[a2 + blit.BlitCopyOp.dx] = t0:32
                            t0 = mem64[stack + frame.dy]
                            mem32[a2 + blit.BlitCopyOp.dy] = t0:32
                            t0 = mem64[stack + frame.dw]
                            mem32[a2 + blit.BlitCopyOp.w] = t0:32
                            t0 = mem64[stack + frame.dh]
                            mem32[a2 + blit.BlitCopyOp.h] = t0:32
                            a0 = mem64[stack + frame.surf]
                            addr_stack @a1, frame.src_surf
                            if t1 ~= 0 then
                                invoke blit.copy_premul
                            else
                                invoke blit.copy_opaque
                            end
                            goto .ret
                        elseif t1 ~= 0 then
                            addr_stack @a2, frame.op_buf
                            t1 = 0
                            mem32[a2 + blit.BlitCopyOp.sx] = t1:32
                            mem32[a2 + blit.BlitCopyOp.sy] = t1:32
                            t1 = mem64[stack + frame.dx]
                            mem32[a2 + blit.BlitCopyOp.dx] = t1:32
                            t1 = mem64[stack + frame.dy]
                            mem32[a2 + blit.BlitCopyOp.dy] = t1:32
                            t1 = mem64[stack + frame.dw]
                            mem32[a2 + blit.BlitCopyOp.w] = t1:32
                            t1 = mem64[stack + frame.dh]
                            mem32[a2 + blit.BlitCopyOp.h] = t1:32
                            mem32[a2 + blit.BlitRoundOp.radius_px] = t0:32
                            t0 = blit.MODE_PREMUL
                            mem32[a2 + blit.BlitRoundOp.mode] = t0:32
                            a0 = mem64[stack + frame.surf]
                            addr_stack @a1, frame.src_surf
                            invoke blit.copy_rounded
                            goto .ret
                        end
                        // 1:1 opaque with rad > 0 falls through to clipped linear-light rounded fast path
                    end
                end

                // Check unrounded scaled fast delegation paths to std/gfx/blit.asm
                t0 = mem64[stack + frame.rad]
                if t0 == 0 then
                    t0 = mem64[stack + frame.flags]
                    t1 := t0
                    t1 &= BLIT_FLAG_BILINEAR
                    a3 := t0
                    a3 &= BLIT_FLAG_PREMUL
                    if t1 == 0 then
                        if a3 == 0 then
                            // Nearest + opaque -> delegate to blit.scale_nearest
                            addr_stack @a2, frame.op_buf
                            t0 = 0
                            mem32[a2 + blit.BlitScaleOp.sx] = t0:32
                            mem32[a2 + blit.BlitScaleOp.sy] = t0:32
                            t0 = mem64[stack + frame.src_w]
                            mem32[a2 + blit.BlitScaleOp.sw] = t0:32
                            t0 = mem64[stack + frame.src_h]
                            mem32[a2 + blit.BlitScaleOp.sh] = t0:32
                            t0 = mem64[stack + frame.dx]
                            mem32[a2 + blit.BlitScaleOp.dx] = t0:32
                            t0 = mem64[stack + frame.dy]
                            mem32[a2 + blit.BlitScaleOp.dy] = t0:32
                            t0 = mem64[stack + frame.dw]
                            mem32[a2 + blit.BlitScaleOp.dw] = t0:32
                            t0 = mem64[stack + frame.dh]
                            mem32[a2 + blit.BlitScaleOp.dh] = t0:32
                            a0 = mem64[stack + frame.surf]
                            addr_stack @a1, frame.src_surf
                            invoke blit.scale_nearest
                            goto .ret
                        end
                    else
                        if a3 ~= 0 then
                            // Bilinear + premul -> delegate to blit.scale_bilinear
                            addr_stack @a2, frame.op_buf
                            t0 = 0
                            mem32[a2 + blit.BlitScaleOp.sx] = t0:32
                            mem32[a2 + blit.BlitScaleOp.sy] = t0:32
                            t0 = mem64[stack + frame.src_w]
                            mem32[a2 + blit.BlitScaleOp.sw] = t0:32
                            t0 = mem64[stack + frame.src_h]
                            mem32[a2 + blit.BlitScaleOp.sh] = t0:32
                            t0 = mem64[stack + frame.dx]
                            mem32[a2 + blit.BlitScaleOp.dx] = t0:32
                            t0 = mem64[stack + frame.dy]
                            mem32[a2 + blit.BlitScaleOp.dy] = t0:32
                            t0 = mem64[stack + frame.dw]
                            mem32[a2 + blit.BlitScaleOp.dw] = t0:32
                            t0 = mem64[stack + frame.dh]
                            mem32[a2 + blit.BlitScaleOp.dh] = t0:32
                            a0 = mem64[stack + frame.surf]
                            addr_stack @a1, frame.src_surf
                            invoke blit.scale_bilinear
                            goto .ret
                        end
                    end
                end
            end

            // General Q16.16 destination-anchored scaled path (supports arbitrary scaling + premul/opaque + bilinear/nearest + AA rounded corners)
            a0 = mem64[stack + frame.surf]
            t0:32 = mem32[a0 + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.dx]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.x0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_x1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.width]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.dx]
            a1 = mem64[stack + frame.dw]
            t1 += a1
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.x1] = t0
            t1 = mem64[stack + frame.x0]
            if t1 >=s t0 then
                goto .ret
            end

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 = mem64[stack + frame.dy]
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.y0] = t0

            t0:32 = mem32[a0 + blit.BlitSurface.clip_y1]
            t0 <<= 32
            t0 >>>= 32
            t1:32 = mem32[a0 + blit.BlitSurface.height]
            if t0 >s t1 then
                t0 := t1
            end
            t1 = mem64[stack + frame.dy]
            a1 = mem64[stack + frame.dh]
            t1 += a1
            if t1 <s t0 then
                t0 := t1
            end
            mem64[stack + frame.y1] = t0
            t1 = mem64[stack + frame.y0]
            if t1 >=s t0 then
                goto .ret
            end

            // Fast 1:1 opaque rounded-corner path with true 12-bit linear-light AA corners
            // (only when g_alpha == 255; eliminates sRGB dark fringe without overhead on interior spans).
            t0 = mem64[stack + frame.g_alpha]
            if t0 == 255 then
            t0 = mem64[stack + frame.src_w]
            t1 = mem64[stack + frame.dw]
            if t0 == t1 then
                t0 = mem64[stack + frame.src_h]
                t1 = mem64[stack + frame.dh]
                if t0 == t1 then
                    t0 = mem64[stack + frame.flags]
                    t0 &= BLIT_FLAG_PREMUL
                    if t0 == 0 then
                        // Register map (all callee-saved across _corner_hits16 / blend_linear_over):
                        //   c00=dst_ptr, c10=src_ptr, c01=px, c11=x1, fx=rad, fy=ly
                        fx = mem64[stack + frame.rad]
                        t0 = mem64[stack + frame.dw]
                        t0 -= fx
                        mem64[stack + frame.u_max] = t0         // dw - rad
                        t0 = mem64[stack + frame.dh]
                        t0 -= fx
                        mem64[stack + frame.v_max] = t0         // dh - rad
                        c11 = mem64[stack + frame.x1]

                        t1 = mem64[stack + frame.y0]
                        mem64[stack + frame.py] = t1
                        t0 = mem64[stack + frame.y1]
                        while t1 <s t0 do
                            // dst_ptr = dst_pix + (py * dst_str + x0) * 4
                            a0 = mem64[stack + frame.dst_str]
                            a0 *= t1
                            c01 = mem64[stack + frame.x0]
                            a0 += c01
                            a0 <<= 2
                            c00 = mem64[stack + frame.dst_pix]
                            c00 += a0

                            // ry = py - dy; src_ptr = src_pix + (ry * src_str + (x0 - dx)) * 4
                            a1 = mem64[stack + frame.dy]
                            t1 -= a1
                            a0 = mem64[stack + frame.src_str]
                            a0 *= t1
                            a2 := c01
                            a1 = mem64[stack + frame.dx]
                            a2 -= a1
                            a0 += a2
                            a0 <<= 2
                            c10 = mem64[stack + frame.src_pix]
                            c10 += a0

                            // Middle row (rad <= ry < dh - rad): 64-bit qword opaque copy, zero corner checks
                            a2 = mem64[stack + frame.v_max]
                            if t1 >=s fx then
                                if t1 <s a2 then
                                    movi @a3, 0xFF000000FF000000
                                    a2 := c11
                                    a2 -= c01
                                    while a2 >=u 2 do
                                        a0 = mem64[c10]
                                        a0 |= a3
                                        mem64[c00] = a0
                                        c10 += 8
                                        c00 += 8
                                        a2 -= 2
                                    end
                                    if a2 ~= 0 then
                                        a0:32 = mem32[c10]
                                        a0 |= a3
                                        mem32[c00] = a0:32
                                    end
                                    goto .r11_next_y
                                end
                            end

                            // Corner row: ly = ry (top) or dh - 1 - ry (bottom)
                            if t1 <s fx then
                                fy := t1
                            else
                                fy = mem64[stack + frame.dh]
                                fy -= 1
                                fy -= t1
                            end

                            while c01 <s c11 do
                                a0 := c01
                                t0 = mem64[stack + frame.dx]
                                a0 -= t0                        // rx
                                if a0 <s fx then
                                    a1 := fy
                                    a2 := fx
                                    a3 = 0
                                    invoke _corner_hits16
                                    if res == 16 then
                                        a0:32 = mem32[c10]
                                        movi @t0, 0xFF000000
                                        a0 |= t0
                                        mem32[c00] = a0:32
                                    elseif res ~= 0 then
                                        a2 := res
                                        a2 <<= 8
                                        a2 -= res
                                        a2 += 8
                                        a2 >>= 4
                                        a0:32 = mem32[c00]
                                        a1:32 = mem32[c10]
                                        movi @t0, 0xFF000000
                                        a1 |= t0
                                        invoke color.blend_linear_over
                                        mem32[c00] = res:32
                                    end
                                else
                                    t0 = mem64[stack + frame.u_max]
                                    if a0 >=s t0 then
                                        a1 = mem64[stack + frame.dw]
                                        a1 -= 1
                                        a1 -= a0
                                        a0 := a1                // lx = dw - 1 - rx
                                        a1 := fy
                                        a2 := fx
                                        a3 = 0
                                        invoke _corner_hits16
                                        if res == 16 then
                                            a0:32 = mem32[c10]
                                            movi @t0, 0xFF000000
                                            a0 |= t0
                                            mem32[c00] = a0:32
                                        elseif res ~= 0 then
                                            a2 := res
                                            a2 <<= 8
                                            a2 -= res
                                            a2 += 8
                                            a2 >>= 4
                                            a0:32 = mem32[c00]
                                            a1:32 = mem32[c10]
                                            movi @t0, 0xFF000000
                                            a1 |= t0
                                            invoke color.blend_linear_over
                                            mem32[c00] = res:32
                                        end
                                    else
                                        // Straight interior segment of top/bottom row: direct copy
                                        a0:32 = mem32[c10]
                                        movi @t0, 0xFF000000
                                        a0 |= t0
                                        mem32[c00] = a0:32
                                    end
                                end
                                c10 += 4
                                c00 += 4
                                c01 += 1
                            end

                        .r11_next_y:
                            t1 = mem64[stack + frame.py]
                            t1 += 1
                            mem64[stack + frame.py] = t1
                            t0 = mem64[stack + frame.y1]
                        end
                        goto .ret
                    end
                end
            end
            else
                // Fast 1:1 global-alpha linear-light path (g_alpha in 1..254, src == dst dims, !PREMUL)
                t0 = mem64[stack + frame.src_w]
                t1 = mem64[stack + frame.dw]
                if t0 == t1 then
                    t0 = mem64[stack + frame.src_h]
                    t1 = mem64[stack + frame.dh]
                    if t0 == t1 then
                        t0 = mem64[stack + frame.flags]
                        t0 &= BLIT_FLAG_PREMUL
                        if t0 == 0 then
                            // Fetch linear-light LUT pointers ONCE into callee-saved fx=s2l, fy=l2s
                            invoke color.linear_lut_ptrs
                            fx := res
                            fy := res1

                            a0 = mem64[stack + frame.rad]
                            t0 = mem64[stack + frame.dw]
                            t0 -= a0
                            mem64[stack + frame.u_max] = t0         // dw - rad
                            t0 = mem64[stack + frame.dh]
                            t0 -= a0
                            mem64[stack + frame.v_max] = t0         // dh - rad
                            c11 = mem64[stack + frame.x1]

                            t1 = mem64[stack + frame.y0]
                            mem64[stack + frame.py] = t1
                            t0 = mem64[stack + frame.y1]
                            while t1 <s t0 do
                                // dst_ptr = dst_pix + (py * dst_str + x0) * 4
                                a0 = mem64[stack + frame.dst_str]
                                a0 *= t1
                                c01 = mem64[stack + frame.x0]
                                a0 += c01
                                a0 <<= 2
                                c00 = mem64[stack + frame.dst_pix]
                                c00 += a0

                                // ry = py - dy; src_ptr = src_pix + (ry * src_str + (x0 - dx)) * 4
                                a1 = mem64[stack + frame.dy]
                                t1 -= a1
                                a0 = mem64[stack + frame.src_str]
                                a0 *= t1
                                a2 := c01
                                a1 = mem64[stack + frame.dx]
                                a2 -= a1
                                a0 += a2
                                a0 <<= 2
                                c10 = mem64[stack + frame.src_pix]
                                c10 += a0

                                // Check if straight row (rad == 0 OR rad <= ry < dh - rad)
                                a0 = mem64[stack + frame.rad]
                                a1 = 0
                                if a0 == 0 then
                                    a1 = 1
                                elseif t1 >=s a0 then
                                    a2 = mem64[stack + frame.v_max]
                                    if t1 <s a2 then
                                        a1 = 1
                                    end
                                end

                                if a1 ~= 0 then
                                    // Tight straight-row inline 12-bit linear-light global-alpha blend
                                    a2 = mem64[stack + frame.g_alpha]
                                    a3 = 255
                                    a3 -= a2
                                    while c01 <s c11 do
                                        a0:32 = mem32[c00]
                                        a1:32 = mem32[c10]
                                        t0 := a0
                                        t0 >>= 24
                                        if t0 == 255 then
                                            movi @a4, 0xFF000000

                                            // Blue
                                            t0 := a1
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            a4 |= t1

                                            // Green
                                            t0 := a1
                                            t0 >>= 8
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 >>= 8
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            t1 <<= 8
                                            a4 |= t1

                                            // Red
                                            t0 := a1
                                            t0 >>= 16
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 >>= 16
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            t1 <<= 16
                                            a4 |= t1

                                            mem32[c00] = a4:32
                                        else
                                            movi @t0, 0xFF000000
                                            a1 |= t0
                                            invoke color.blend_linear_over
                                            mem32[c00] = res:32
                                            a2 = mem64[stack + frame.g_alpha]
                                            a3 = 255
                                            a3 -= a2
                                        end
                                        c10 += 4
                                        c00 += 4
                                        c01 += 1
                                    end
                                else
                                    // Corner row (rad > 0): ly stored in frame.sy_q16
                                    if t1 <s a0 then
                                        mem64[stack + frame.sy_q16] = t1
                                    else
                                        a1 = mem64[stack + frame.dh]
                                        a1 -= 1
                                        a1 -= t1
                                        mem64[stack + frame.sy_q16] = a1
                                    end

                                    while c01 <s c11 do
                                        a0 := c01
                                        t0 = mem64[stack + frame.dx]
                                        a0 -= t0                    // rx
                                        a2 = mem64[stack + frame.rad]
                                        if a0 <s a2 then
                                            a1 = mem64[stack + frame.sy_q16]
                                            a3 = 0
                                            invoke _corner_hits16
                                            if res == 0 then
                                                goto .ga11_next_x
                                            end
                                            if res == 16 then
                                                a2 = mem64[stack + frame.g_alpha]
                                            else
                                                a2 := res
                                                a2 <<= 8
                                                a2 -= res
                                                a2 += 8
                                                a2 >>= 4
                                                t0 = mem64[stack + frame.g_alpha]
                                                a2 *= t0
                                                a2 += 128
                                                t1 := a2
                                                t1 >>= 8
                                                a2 += t1
                                                a2 >>= 8
                                                if a2 == 0 then
                                                    goto .ga11_next_x
                                                end
                                            end
                                        else
                                            t0 = mem64[stack + frame.u_max]
                                            if a0 >=s t0 then
                                                a1 = mem64[stack + frame.dw]
                                                a1 -= 1
                                                a1 -= a0
                                                a0 := a1
                                                a1 = mem64[stack + frame.sy_q16]
                                                a3 = 0
                                                invoke _corner_hits16
                                                if res == 0 then
                                                    goto .ga11_next_x
                                                end
                                                if res == 16 then
                                                    a2 = mem64[stack + frame.g_alpha]
                                                else
                                                    a2 := res
                                                    a2 <<= 8
                                                    a2 -= res
                                                    a2 += 8
                                                    a2 >>= 4
                                                    t0 = mem64[stack + frame.g_alpha]
                                                    a2 *= t0
                                                    a2 += 128
                                                    t1 := a2
                                                    t1 >>= 8
                                                    a2 += t1
                                                    a2 >>= 8
                                                    if a2 == 0 then
                                                        goto .ga11_next_x
                                                    end
                                                end
                                            else
                                                a2 = mem64[stack + frame.g_alpha]
                                            end
                                        end

                                        // Blend with effective alpha a2 (1..254)
                                        a0:32 = mem32[c00]
                                        a1:32 = mem32[c10]
                                        t0 := a0
                                        t0 >>= 24
                                        if t0 == 255 then
                                            a3 = 255
                                            a3 -= a2
                                            movi @a4, 0xFF000000

                                            t0 := a1
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            a4 |= t1

                                            t0 := a1
                                            t0 >>= 8
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 >>= 8
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            t1 <<= 8
                                            a4 |= t1

                                            t0 := a1
                                            t0 >>= 16
                                            t0 &= 0xFF
                                            t1 := a0
                                            t1 >>= 16
                                            t1 &= 0xFF
                                            t0 = mem16[fx + t0 * 2]
                                            t1 = mem16[fx + t1 * 2]
                                            t0 *= a2
                                            t1 *= a3
                                            t0 += t1
                                            t0 += 128
                                            t1 := t0
                                            t1 >>= 8
                                            t0 += t1
                                            t0 >>= 8
                                            if t0 >u 4095 then
                                                t0 = 4095
                                            end
                                            t1 = mem8[fy + t0]
                                            t1 <<= 16
                                            a4 |= t1

                                            mem32[c00] = a4:32
                                        else
                                            movi @t0, 0xFF000000
                                            a1 |= t0
                                            invoke color.blend_linear_over
                                            mem32[c00] = res:32
                                        end

                                    .ga11_next_x:
                                        c10 += 4
                                        c00 += 4
                                        c01 += 1
                                    end
                                end

                                t1 = mem64[stack + frame.py]
                                t1 += 1
                                mem64[stack + frame.py] = t1
                                t0 = mem64[stack + frame.y1]
                            end
                            goto .ret
                        end
                    end
                end
            end

            // step_x = (src_w << 16) / dw, step_y = (src_h << 16) / dh
            a0 = mem64[stack + frame.src_w]
            a0 <<= 16
            a1 = mem64[stack + frame.dw]
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_x] = res

            a0 = mem64[stack + frame.src_h]
            a0 <<= 16
            a1 = mem64[stack + frame.dh]
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_y] = res

            t0 = mem64[stack + frame.src_w]
            t0 -= 1
            t0 <<= 16
            mem64[stack + frame.u_max] = t0

            t0 = mem64[stack + frame.src_h]
            t0 -= 1
            t0 <<= 16
            mem64[stack + frame.v_max] = t0

            // Scanline loop (hoisted Y sampling, incremental u_q16, corner-row splitting, 64-bit 2-lane SWAR bilinear)
            t1 = mem64[stack + frame.y0]
            mem64[stack + frame.py] = t1
            t0 = mem64[stack + frame.y1]
            while t1 <s t0 do
                // Compute destination row start pointer
                t0 = mem64[stack + frame.dst_str]
                t0 *= t1
                a0 = mem64[stack + frame.x0]
                t0 += a0
                t0 <<= 2
                a1 = mem64[stack + frame.dst_pix]
                a1 += t0
                mem64[stack + frame.dst_ptr] = a1

                // ry = py - dy
                t0 = mem64[stack + frame.dy]
                t1 -= t0

                // Classify corner row ONCE per scanline: row_ly = -1 on middle rows (bypasses corner SDF completely)
                a2 = -1
                a3 = mem64[stack + frame.rad]
                if a3 >s 0 then
                    if t1 <s a3 then
                        a2 := t1
                    else
                        a4 = mem64[stack + frame.dh]
                        a4 -= a3
                        if t1 >=s a4 then
                            a2 = mem64[stack + frame.dh]
                            a2 -= 1
                            a2 -= t1
                        end
                    end
                end
                mem64[stack + frame.row_ly] = a2

                // Hoist Y sampling: v_q16 = ry * step_y + (step_y >> 1)
                a2 = mem64[stack + frame.step_y]
                t1 *= a2
                a2 >>= 1
                t1 += a2
                mem64[stack + frame.sy_q16] = t1

                a3 = mem64[stack + frame.flags]
                a3 &= BLIT_FLAG_BILINEAR
                if a3 == 0 then
                    // Nearest Y row pointer
                    t1 >>= 16
                    a1 = mem64[stack + frame.src_h]
                    a1 -= 1
                    if t1 >u a1 then
                        t1 := a1
                    end
                    a2 = mem64[stack + frame.src_str]
                    t1 *= a2
                    t1 <<= 2
                    a2 = mem64[stack + frame.src_pix]
                    a2 += t1
                    mem64[stack + frame.row0_ptr] = a2
                else
                    // Bilinear Y weights (fy, wy0 = 256 - fy) and row0_ptr / row1_ptr
                    movi @a1, 32768
                    if t1 <=u a1 then
                        t1 = 0
                    else
                        t1 -= a1
                    end
                    a1 = mem64[stack + frame.v_max]
                    if t1 >u a1 then
                        t1 := a1
                    end
                    fy := t1
                    fy >>= 8
                    fy &= 0xFF
                    a1 = 256
                    a1 -= fy
                    mem64[stack + frame.wy0] = a1

                    t1 >>= 16                       // sy0
                    a1 := t1
                    a1 += 1
                    a2 = mem64[stack + frame.src_h]
                    a2 -= 1
                    if a1 >u a2 then
                        a1 := a2                    // sy1
                    end
                    a2 = mem64[stack + frame.src_str]
                    t1 *= a2
                    t1 <<= 2
                    a1 *= a2
                    a1 <<= 2
                    a2 = mem64[stack + frame.src_pix]
                    t1 += a2
                    a1 += a2
                    mem64[stack + frame.row0_ptr] = t1
                    mem64[stack + frame.row1_ptr] = a1
                end

                // Initialize incremental u_q16 = (x0 - dx) * step_x + (step_x >> 1) once per scanline
                t0 := a0
                t1 = mem64[stack + frame.dx]
                t0 -= t1
                a2 = mem64[stack + frame.step_x]
                t0 *= a2
                a2 >>= 1
                t0 += a2
                mem64[stack + frame.sx_q16] = t0

                mem64[stack + frame.px] = a0
                a1 = mem64[stack + frame.x1]
                while a0 <s a1 do
                    // Optional rounded corner coverage (0..255): bypassed completely on middle rows (row_ly < 0)
                    a3 = 255
                    a1 = mem64[stack + frame.row_ly]
                    if a1 >=s 0 then
                        t0 = mem64[stack + frame.rad]
                        t1 = mem64[stack + frame.dx]
                        a0 -= t1                    // rx = px - dx
                        a4 = 0
                        if a0 <s t0 then
                            a4 = 1
                            // lx already in a0
                        else
                            a2 = mem64[stack + frame.dw]
                            a2 -= t0
                            if a0 >=s a2 then
                                a4 = 1
                                a2 = mem64[stack + frame.dw]
                                a2 -= 1
                                a2 -= a0
                                a0 := a2
                            end
                        end
                        if a4 ~= 0 then
                            // a0 = lx, a1 = row_ly, a2 = rad, a3 = 0
                            a2 := t0
                            a3 = 0
                            invoke _corner_hits16
                            if res == 0 then
                                goto .next_x
                            end
                            a3 := res
                            a3 <<= 8
                            a3 -= res
                            a3 += 8
                            a3 >>= 4
                        end
                    end

                    mem64[stack + frame.sample] = a3        // hold corner cov (1..255)
                    t0 = mem64[stack + frame.sx_q16]

                    t1 = mem64[stack + frame.flags]
                    t1 &= BLIT_FLAG_BILINEAR
                    if t1 == 0 then
                        // Nearest sample using hoisted row0_ptr
                        t0 >>= 16
                        a0 = mem64[stack + frame.src_w]
                        a0 -= 1
                        if t0 >u a0 then
                            t0 := a0
                        end
                        a2 = mem64[stack + frame.row0_ptr]
                        c00:32 = mem32[a2 + t0 * 4]
                        t0 = mem64[stack + frame.flags]
                        t0 &= BLIT_FLAG_PREMUL
                        if t0 ~= 0 then
                            movi @t1, 0x01000000
                            if c00 <u t1 then
                                goto .next_x
                            end
                        end
                    else
                        // Bilinear sample using hoisted row0_ptr/row1_ptr/fy/wy0 and 64-bit 2-lane SWAR
                        movi @a0, 32768
                        if t0 <=u a0 then
                            t0 = 0
                        else
                            t0 -= a0
                        end
                        a1 = mem64[stack + frame.u_max]
                        if t0 >u a1 then
                            t0 := a1
                        end
                        fx := t0
                        fx >>= 8
                        fx &= 0xFF
                        a2 := t0
                        a2 >>= 16                   // sx0
                        a3 := a2
                        a3 += 1
                        t1 = mem64[stack + frame.src_w]
                        t1 -= 1
                        if a3 >u t1 then
                            a3 := t1                // sx1
                        end

                        a0 = mem64[stack + frame.row0_ptr]
                        c00:32 = mem32[a0 + a2 * 4]
                        c10:32 = mem32[a0 + a3 * 4]
                        a1 = mem64[stack + frame.row1_ptr]
                        c01:32 = mem32[a1 + a2 * 4]
                        c11:32 = mem32[a1 + a3 * 4]

                        // Early-out transparent quads under BLIT_FLAG_PREMUL
                        a0 := c00
                        a0 |= c10
                        a0 |= c01
                        a0 |= c11
                        t0 = mem64[stack + frame.flags]
                        t0 &= BLIT_FLAG_PREMUL
                        if t0 ~= 0 then
                            movi @t1, 0x01000000
                            if a0 <u t1 then
                                goto .next_x
                            end
                        end

                        // Compute and4 to detect all-opaque quads (and4 >= 0xFF000000)
                        a5 := c00
                        a5 &= c10
                        a5 &= c01
                        a5 &= c11

                        // wx0 = 256 - fx
                        a4 = 256
                        a4 -= fx

                        // 64-bit 2-lane SWAR bilinear for (B at bit 0, R at bit 32)
                        a0 := c00
                        a0 >>= 16
                        a0 &= 0xFF
                        a0 <<= 32
                        t0 := c00
                        t0 &= 0xFF
                        a0 |= t0

                        a1 := c10
                        a1 >>= 16
                        a1 &= 0xFF
                        a1 <<= 32
                        t0 := c10
                        t0 &= 0xFF
                        a1 |= t0

                        a0 *= a4
                        a1 *= fx
                        a0 += a1

                        a2 := c01
                        a2 >>= 16
                        a2 &= 0xFF
                        a2 <<= 32
                        t0 := c01
                        t0 &= 0xFF
                        a2 |= t0

                        a3 := c11
                        a3 >>= 16
                        a3 &= 0xFF
                        a3 <<= 32
                        t0 := c11
                        t0 &= 0xFF
                        a3 |= t0

                        a2 *= a4
                        a3 *= fx
                        a2 += a3

                        t0 = mem64[stack + frame.wy0]
                        a0 *= t0
                        a2 *= fy
                        a0 += a2
                        movi @t1, 0x0000800000008000
                        a0 += t1

                        // Unpack out_rb = (out_r << 16) | out_b into a3
                        a3 := a0
                        a3 >>= 16
                        a3 &= 0xFF
                        a0 >>= 48
                        a0 &= 0xFF
                        a0 <<= 16
                        a3 |= a0

                        movi @t0, 0xFF000000
                        if a5 >=u t0 then
                            // All 4 opaque: skip A interpolation (out_a = 0xFF000000), scalar G bilinear
                            a0 := c00
                            a0 >>= 8
                            a0 &= 0xFF
                            a0 *= a4
                            a1 := c10
                            a1 >>= 8
                            a1 &= 0xFF
                            a1 *= fx
                            a0 += a1

                            a2 := c01
                            a2 >>= 8
                            a2 &= 0xFF
                            a2 *= a4
                            a1 := c11
                            a1 >>= 8
                            a1 &= 0xFF
                            a1 *= fx
                            a2 += a1

                            t1 = mem64[stack + frame.wy0]
                            a0 *= t1
                            a2 *= fy
                            a0 += a2
                            movi @t1, 32768
                            a0 += t1
                            a0 >>= 16
                            a0 &= 0xFF
                            a0 <<= 8
                            a3 |= a0
                            a3 |= t0
                            c00 := a3
                        else
                            // 64-bit 2-lane SWAR bilinear for (G at bit 0, A at bit 32)
                            a0 := c00
                            a0 >>= 24
                            a0 <<= 32
                            t0 := c00
                            t0 >>= 8
                            t0 &= 0xFF
                            a0 |= t0

                            a1 := c10
                            a1 >>= 24
                            a1 <<= 32
                            t0 := c10
                            t0 >>= 8
                            t0 &= 0xFF
                            a1 |= t0

                            a0 *= a4
                            a1 *= fx
                            a0 += a1

                            a2 := c01
                            a2 >>= 24
                            a2 <<= 32
                            t0 := c01
                            t0 >>= 8
                            t0 &= 0xFF
                            a2 |= t0

                            a5 := c11
                            a5 >>= 24
                            a5 <<= 32
                            t0 := c11
                            t0 >>= 8
                            t0 &= 0xFF
                            a5 |= t0

                            a2 *= a4
                            a5 *= fx
                            a2 += a5

                            t0 = mem64[stack + frame.wy0]
                            a0 *= t0
                            a2 *= fy
                            a0 += a2
                            movi @t1, 0x0000800000008000
                            a0 += t1

                            t0 := a0
                            t0 >>= 16
                            t0 &= 0xFF
                            t0 <<= 8
                            a3 |= t0
                            a0 >>= 48
                            a0 &= 0xFF
                            a0 <<= 24
                            a3 |= a0
                            c00 := a3
                        end
                    end

                    // Composite c00 onto destination with saved corner coverage * global alpha
                    a2 = mem64[stack + frame.sample]    // corner cov (1..255)
                    t0 = mem64[stack + frame.g_alpha]   // global alpha (1..255)
                    if t0 <u 255 then
                        if a2 == 255 then
                            a2 := t0
                        else
                            a2 *= t0
                            a2 += 128
                            t1 := a2
                            t1 >>= 8
                            a2 += t1
                            a2 >>= 8
                            if a2 == 0 then
                                goto .next_x
                            end
                        end
                    end
                    t0 = mem64[stack + frame.flags]
                    t0 &= BLIT_FLAG_PREMUL
                    if t0 == 0 then
                        // Force opaque alpha on source
                        movi @t1, 0xFF000000
                        c00 |= t1
                        if a2 == 255 then
                            t1 = mem64[stack + frame.dst_ptr]
                            mem32[t1] = c00:32
                        else
                            t1 = mem64[stack + frame.dst_ptr]
                            a0:32 = mem32[t1]
                            a1 := c00
                            invoke color.blend_linear_over
                            t1 = mem64[stack + frame.dst_ptr]
                            mem32[t1] = res:32
                        end
                    else
                        // Premultiplied source: fast direct write when opaque & cov==255 & g_alpha==255
                        if a2 == 255 then
                            movi @t1, 0xFF000000
                            if c00 >=u t1 then
                                t1 = mem64[stack + frame.dst_ptr]
                                mem32[t1] = c00:32
                            else
                                t1 = mem64[stack + frame.dst_ptr]
                                a0:32 = mem32[t1]
                                a1 := c00
                                invoke blit.blend_over
                                t1 = mem64[stack + frame.dst_ptr]
                                mem32[t1] = res:32
                            end
                        else
                            // Scale c00's 4 channels by a2 (/255)
                            c10 = 0
                            t0 = 0
                            while t0 <=u 24 do
                                a0 := c00
                                if t0 == 8 then
                                    a0 >>= 8
                                elseif t0 == 16 then
                                    a0 >>= 16
                                elseif t0 == 24 then
                                    a0 >>= 24
                                end
                                a0 &= 0xFF
                                a0 *= a2
                                a0 += 128
                                t1 := a0
                                t1 >>= 8
                                a0 += t1
                                a0 >>= 8
                                if t0 == 8 then
                                    a0 <<= 8
                                elseif t0 == 16 then
                                    a0 <<= 16
                                elseif t0 == 24 then
                                    a0 <<= 24
                                end
                                c10 |= a0
                                t0 += 8
                            end
                            t1 = mem64[stack + frame.dst_ptr]
                            a0:32 = mem32[t1]
                            a1 := c10
                            invoke blit.blend_over
                            t1 = mem64[stack + frame.dst_ptr]
                            mem32[t1] = res:32
                        end
                    end

                .next_x:
                    t0 = mem64[stack + frame.sx_q16]
                    t1 = mem64[stack + frame.step_x]
                    t0 += t1
                    mem64[stack + frame.sx_q16] = t0
                    t1 = mem64[stack + frame.dst_ptr]
                    t1 += 4
                    mem64[stack + frame.dst_ptr] = t1
                    a0 = mem64[stack + frame.px]
                    a0 += 1
                    mem64[stack + frame.px] = a0
                    a1 = mem64[stack + frame.x1]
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

// crossfade_xrgb_rect(dst: *blit.BlitSurface, spec: *const CrossfadeRectSpec)
// Clipped linear-light crossfade between two full-screen XRGB8888 buffers (0=prev, 255=next).
// Uses color.linear_lut_ptrs directly in registers with zero per-pixel calls and skips identical pixels.
crossfade_xrgb_rect:
    do
        let dst_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if dst_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(dst_pix: u64, prev_pix: u64, next_pix: u64, dst_str: u64, src_str: u64, x0: u64, w_px: u64, py: u64, y1: u64, alpha: u64), align 16
            let dst_ptr @ abi.s0, prev_ptr @ abi.s1, next_ptr @ abi.s2
            let s2l @ abi.s3, l2s @ abi.s4, rem_x @ abi.s5

            t0 = mem64[dst_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.dst_pix] = t0

            t0:32 = mem32[dst_in + blit.BlitSurface.stride_px]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.dst_str] = t0

            t0 = mem64[spec_in + CrossfadeRectSpec.prev_pixels]
            mem64[stack + frame.prev_pix] = t0
            t0 = mem64[spec_in + CrossfadeRectSpec.next_pixels]
            mem64[stack + frame.next_pix] = t0

            t0:32 = mem32[spec_in + CrossfadeRectSpec.src_stride_px]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.src_str] = t0

            t0:32 = mem32[spec_in + CrossfadeRectSpec.alpha_u8]
            mem64[stack + frame.alpha] = t0

            // Load & validate rect dimensions (sign-extend i32)
            a4:32 = mem32[spec_in + CrossfadeRectSpec.width]
            a4 <<= 32
            a4 >>>= 32
            if a4 <=s 0 then
                goto .ret
            end

            a5:32 = mem32[spec_in + CrossfadeRectSpec.height]
            a5 <<= 32
            a5 >>>= 32
            if a5 <=s 0 then
                goto .ret
            end

            a2:32 = mem32[spec_in + CrossfadeRectSpec.x]
            a2 <<= 32
            a2 >>>= 32

            a3:32 = mem32[spec_in + CrossfadeRectSpec.y]
            a3 <<= 32
            a3 >>>= 32

            // Clip X: [max(0, clip_x0, rx), min(width, clip_x1, rx + rw))
            t0:32 = mem32[dst_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if a2 >s t0 then
                t0 := a2
            end
            mem64[stack + frame.x0] = t0

            t1:32 = mem32[dst_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            rem_x:32 = mem32[dst_in + blit.BlitSurface.width]
            if t1 >s rem_x then
                t1 := rem_x
            end
            a2 += a4
            if a2 <s t1 then
                t1 := a2
            end
            if t0 >=s t1 then
                goto .ret
            end
            t1 -= t0
            mem64[stack + frame.w_px] = t1

            // Clip Y: [max(0, clip_y0, ry), min(height, clip_y1, ry + rh))
            t0:32 = mem32[dst_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if a3 >s t0 then
                t0 := a3
            end
            mem64[stack + frame.py] = t0

            t1:32 = mem32[dst_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            rem_x:32 = mem32[dst_in + blit.BlitSurface.height]
            if t1 >s rem_x then
                t1 := rem_x
            end
            a3 += a5
            if a3 <s t1 then
                t1 := a3
            end
            if t0 >=s t1 then
                goto .ret
            end
            mem64[stack + frame.y1] = t1

            // Fast paths: alpha == 0 (copy prev) or alpha >= 255 (copy next)
            t0 = mem64[stack + frame.alpha]
            if t0 == 0 then
                a2 = mem64[stack + frame.prev_pix]
                if a2 == 0 then
                    goto .ret
                end
                goto .copy_fast
            end
            if t0 >=u 255 then
                a2 = mem64[stack + frame.next_pix]
                if a2 == 0 then
                    goto .ret
                end
                goto .copy_fast
            end

            // General path (1 <= alpha <= 254): require both prev and next buffers
            t0 = mem64[stack + frame.prev_pix]
            if t0 == 0 then
                goto .ret
            end
            t0 = mem64[stack + frame.next_pix]
            if t0 == 0 then
                goto .ret
            end

            // Fetch 12-bit linear LUT pointers once (zero per-pixel calls)
            invoke color.linear_lut_ptrs
            s2l := res
            l2s := res1

            // t_u16 = (alpha << 8) | alpha (= alpha * 257), inv_t = 65535 - t_u16
            t0 = mem64[stack + frame.alpha]
            a4 := t0
            a4 <<= 8
            a4 |= t0
            movi @a5, 65535
            a5 -= a4
            movi @a3, 0xFF000000

            t1 = mem64[stack + frame.py]
            t0 = mem64[stack + frame.y1]
            while t1 <s t0 do
                // Compute row start pointers once per row (preserving a3, a4, a5, s2l, l2s)
                t0 = mem64[stack + frame.dst_str]
                t0 *= t1
                a0 = mem64[stack + frame.x0]
                t0 += a0
                t0 <<= 2
                dst_ptr = mem64[stack + frame.dst_pix]
                dst_ptr += t0

                t0 = mem64[stack + frame.src_str]
                t0 *= t1
                t0 += a0
                t0 <<= 2
                prev_ptr = mem64[stack + frame.prev_pix]
                prev_ptr += t0
                next_ptr = mem64[stack + frame.next_pix]
                next_ptr += t0

                rem_x = mem64[stack + frame.w_px]
                while rem_x ~= 0 do
                    a0:32 = mem32[prev_ptr]
                    a1:32 = mem32[next_ptr]
                    a0 |= a3
                    a1 |= a3
                    if a0 == a1 then
                        mem32[dst_ptr] = a0:32
                    else
                        a2 := a3

                        // Blue channel (bits 0..7)
                        t0 := a0
                        t0 &= 0xFF
                        t1 := a1
                        t1 &= 0xFF
                        t0 = mem16[s2l + t0 * 2]
                        t1 = mem16[s2l + t1 * 2]
                        t0 *= a5
                        t1 *= a4
                        t0 += t1
                        movi @t1, 32768
                        t0 += t1
                        t1 := t0
                        t1 >>= 16
                        t0 += t1
                        t0 >>= 16
                        if t0 >u 4095 then
                            t0 = 4095
                        end
                        t1 = mem8[l2s + t0]
                        a2 |= t1

                        // Green channel (bits 8..15)
                        t0 := a0
                        t0 >>= 8
                        t0 &= 0xFF
                        t1 := a1
                        t1 >>= 8
                        t1 &= 0xFF
                        t0 = mem16[s2l + t0 * 2]
                        t1 = mem16[s2l + t1 * 2]
                        t0 *= a5
                        t1 *= a4
                        t0 += t1
                        movi @t1, 32768
                        t0 += t1
                        t1 := t0
                        t1 >>= 16
                        t0 += t1
                        t0 >>= 16
                        if t0 >u 4095 then
                            t0 = 4095
                        end
                        t1 = mem8[l2s + t0]
                        t1 <<= 8
                        a2 |= t1

                        // Red channel (bits 16..23)
                        t0 := a0
                        t0 >>= 16
                        t0 &= 0xFF
                        t1 := a1
                        t1 >>= 16
                        t1 &= 0xFF
                        t0 = mem16[s2l + t0 * 2]
                        t1 = mem16[s2l + t1 * 2]
                        t0 *= a5
                        t1 *= a4
                        t0 += t1
                        movi @t1, 32768
                        t0 += t1
                        t1 := t0
                        t1 >>= 16
                        t0 += t1
                        t0 >>= 16
                        if t0 >u 4095 then
                            t0 = 4095
                        end
                        t1 = mem8[l2s + t0]
                        t1 <<= 16
                        a2 |= t1

                        mem32[dst_ptr] = a2:32
                    end
                    dst_ptr += 4
                    prev_ptr += 4
                    next_ptr += 4
                    rem_x -= 1
                end

                t1 = mem64[stack + frame.py]
                t1 += 1
                mem64[stack + frame.py] = t1
                t0 = mem64[stack + frame.y1]
            end
            goto .ret

        .copy_fast:
            // Fast copy from a2 (prev_pix or next_pix) into dst with opaque alpha
            movi @a3, 0xFF000000
            t1 = mem64[stack + frame.py]
            t0 = mem64[stack + frame.y1]
            while t1 <s t0 do
                t0 = mem64[stack + frame.dst_str]
                t0 *= t1
                a0 = mem64[stack + frame.x0]
                t0 += a0
                t0 <<= 2
                dst_ptr = mem64[stack + frame.dst_pix]
                dst_ptr += t0

                t0 = mem64[stack + frame.src_str]
                t0 *= t1
                t0 += a0
                t0 <<= 2
                prev_ptr := a2
                prev_ptr += t0

                rem_x = mem64[stack + frame.w_px]
                while rem_x ~= 0 do
                    a0:32 = mem32[prev_ptr]
                    a0 |= a3
                    mem32[dst_ptr] = a0:32
                    prev_ptr += 4
                    dst_ptr += 4
                    rem_x -= 1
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

// draw_traffic_light_glyph(surf: *blit.BlitSurface, dx: i32, dy: i32, dot_px: i32, kind: u32, glyph_argb: u32)
// Phosphor-Bold 16x supersampled (4x4 stratified SSAA) rounded-cap capsule SDF glyph renderer in Q4 integer math.
// Guarantees 0.000px centering error at all even & odd dot diameters, clipped to surf clip bounds and strictly
// inside the 1px outer rim ([1 .. dot_px - 2]), composited in 12-bit linear light via color.blend_linear_over.
draw_traffic_light_glyph:
    do
        let surf_in @ abi.arg0, dx_in @ abi.arg1, dy_in @ abi.arg2
        let dot_in @ abi.arg3, kind_in @ abi.arg4, argb_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end

        // Sign-extend dot_px and guard dot_px >= 6
        dot_in <<= 32
        dot_in >>>= 32
        if dot_in <s 6 then
            ret
        end

        // Zero-extend kind and guard kind in 0..3
        kind_in:32 := kind_in:32
        if kind_in >u TRAFFIC_GLYPH_RESTORE then
            ret
        end

        // Guard glyph_alpha != 0
        t0 := argb_in
        t0 >>= 24
        t0 &= 0xFF
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride: u64, dx: i64, dy: i64, dot_px: i64, cx_q4: i64, x0: i64, y0: i64, y1: i64, sy: i64, uy_base: i64, glyph_alpha: u64, rgb: u64, rs_q4: i64), align 16
            let dst_ptr @ abi.s0, sx @ abi.s1, x1_r @ abi.s2
            let kind_r @ abi.s3, param1 @ abi.s4, param2 @ abi.s5

            mem64[stack + frame.glyph_alpha] = t0
            movi @t1, 0x00FFFFFF
            t0 := argb_in
            t0 &= t1
            mem64[stack + frame.rgb] = t0

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.stride] = t0

            // Sign-extend dx, dy and persist dot_px, kind, cx_q4 = dot_px * 8
            dx_in <<= 32
            dx_in >>>= 32
            mem64[stack + frame.dx] = dx_in

            dy_in <<= 32
            dy_in >>>= 32
            mem64[stack + frame.dy] = dy_in

            mem64[stack + frame.dot_px] = dot_in
            kind_r := kind_in

            t0 := dot_in
            t0 <<= 3
            mem64[stack + frame.cx_q4] = t0

            // Clip X to [max(0, clip_x0, dx + 1), min(width, clip_x1, dx + dot_px - 1))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 := dx_in
            t1 += 1
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.x0] = t0

            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            x1_r:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 >s x1_r then
                t1 := x1_r
            end
            x1_r := dx_in
            x1_r += dot_in
            x1_r -= 1
            if x1_r <s t1 then
                t1 := x1_r
            end
            if t0 >=s t1 then
                goto .ret
            end
            x1_r := t1

            // Clip Y to [max(0, clip_y0, dy + 1), min(height, clip_y1, dy + dot_px - 1))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            t1 := dy_in
            t1 += 1
            if t1 >s t0 then
                t0 := t1
            end
            mem64[stack + frame.y0] = t0

            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            param1:32 = mem32[surf_in + blit.BlitSurface.height]
            if t1 >s param1 then
                t1 := param1
            end
            param1 := dy_in
            param1 += dot_in
            param1 -= 1
            if param1 <s t1 then
                t1 := param1
            end
            if t0 >=s t1 then
                goto .ret
            end
            mem64[stack + frame.y1] = t1

            // Precompute Phosphor-Bold Q4 geometry parameters once for the glyph:
            //   Kind 0 (Close):    param1 = lim = 2 * ((dot_px * 29) / 10),  param2 = r4_2 = (2 * r_q4)^2
            //   Kind 1 (Minimize): param1 = L_q4 = (dot_px * 35) / 10,       param2 = r2   = r_q4^2
            //   Kind 2 (Maximize): param1 = L_q4 = (dot_px * 34) / 10,       param2 = r2   = r_q4^2
            //   Kind 3 (Restore):  param1 = B_q4 = dot_px * 3,               param2 = rs2  = rs_q4^2, frame.rs_q4 = rs_q4
            if kind_r == TRAFFIC_GLYPH_RESTORE then
                t0 = mem64[stack + frame.dot_px]
                param1 := t0
                t1 = 3
                param1 *= t1
                a0 := t0
                t1 = 105
                a0 *= t1
                a1 = 100
                invoke math.divide_unsigned_64
                if res <u 10 then
                    res = 10
                end
                mem64[stack + frame.rs_q4] = res
                param2 := res
                param2 *= res
            else
                t0 = 0
                mem64[stack + frame.rs_q4] = t0
                // r_q4 = max(12, (dot_px * 135) / 100)
                a0 = mem64[stack + frame.dot_px]
                t1 = 135
                a0 *= t1
                a1 = 100
                invoke math.divide_unsigned_64
                if res <u 12 then
                    res = 12
                end
                param2 := res
                param2 *= res

                a0 = mem64[stack + frame.dot_px]
                if kind_r == TRAFFIC_GLYPH_CLOSE then
                    param2 <<= 2
                    t1 = 29
                    a0 *= t1
                    a1 = 10
                    invoke math.divide_unsigned_64
                    param1 := res
                    param1 <<= 1
                elseif kind_r == TRAFFIC_GLYPH_MINIMIZE then
                    t1 = 35
                    a0 *= t1
                    a1 = 10
                    invoke math.divide_unsigned_64
                    param1 := res
                else
                    // TRAFFIC_GLYPH_MAXIMIZE
                    t1 = 34
                    a0 *= t1
                    a1 = 10
                    invoke math.divide_unsigned_64
                    param1 := res
                end
            end

            // Scanline loop over clipped [y0 .. y1)
            t0 = mem64[stack + frame.y0]
            mem64[stack + frame.sy] = t0
            t1 = mem64[stack + frame.y1]
            while t0 <s t1 do
                // Compute row start pointer: pixels + (sy * stride + x0) * 4
                a0 = mem64[stack + frame.stride]
                a0 *= t0
                sx = mem64[stack + frame.x0]
                a0 += sx
                a0 <<= 2
                dst_ptr = mem64[stack + frame.pixels]
                dst_ptr += a0

                // uy_base = (sy - dy) * 16 + 2 - cy_q4
                a1 = mem64[stack + frame.dy]
                t0 -= a1
                t0 <<= 4
                t0 += 2
                a1 = mem64[stack + frame.cx_q4]
                t0 -= a1
                mem64[stack + frame.uy_base] = t0

                // Pixel loop over clipped [x0 .. x1)
                while sx <s x1_r do
                    // ux_base = (sx - dx) * 16 + 2 - cx_q4
                    a4 := sx
                    t0 = mem64[stack + frame.dx]
                    a4 -= t0
                    a4 <<= 4
                    a4 += 2
                    t0 = mem64[stack + frame.cx_q4]
                    a4 -= t0

                    a3 = mem64[stack + frame.uy_base]
                    a0 = 0          // hits in 0..16
                    a1 = 4          // 4 subpixel rows (oy in {2, 6, 10, 14})
                    while a1 ~= 0 do
                        a2 = 4      // 4 subpixel cols (ox in {2, 6, 10, 14})
                        while a2 ~= 0 do
                            if kind_r == TRAFFIC_GLYPH_CLOSE then
                                // Diag 1: t1 = clamp(ux + uy, -lim, lim); e1 = (2*ux - t1, 2*uy - t1)
                                a5 := a4
                                a5 += a3
                                t0 = 0
                                t0 -= param1
                                if a5 <s t0 then
                                    a5 := t0
                                elseif a5 >s param1 then
                                    a5 := param1
                                end
                                t0 := a4
                                t0 <<= 1
                                t0 -= a5
                                t0 *= t0
                                t1 := a3
                                t1 <<= 1
                                t1 -= a5
                                t1 *= t1
                                t0 += t1
                                if t0 <=u param2 then
                                    a0 += 1
                                else
                                    // Diag 2: t2 = clamp(ux - uy, -lim, lim); e2 = (2*ux - t2, 2*uy + t2)
                                    a5 := a4
                                    a5 -= a3
                                    t0 = 0
                                    t0 -= param1
                                    if a5 <s t0 then
                                        a5 := t0
                                    elseif a5 >s param1 then
                                        a5 := param1
                                    end
                                    t0 := a4
                                    t0 <<= 1
                                    t0 -= a5
                                    t0 *= t0
                                    t1 := a3
                                    t1 <<= 1
                                    t1 += a5
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u param2 then
                                        a0 += 1
                                    end
                                end
                            elseif kind_r == TRAFFIC_GLYPH_MINIMIZE then
                                // Horizontal rounded-cap capsule: max(0, |ux| - L)^2 + uy^2 <= r^2
                                t0 := a4
                                if t0 <s 0 then
                                    t0 = 0
                                    t0 -= a4
                                end
                                t0 -= param1
                                if t0 <s 0 then
                                    t0 = 0
                                end
                                t0 *= t0
                                t1 := a3
                                t1 *= t1
                                t0 += t1
                                if t0 <=u param2 then
                                    a0 += 1
                                end
                            elseif kind_r == TRAFFIC_GLYPH_MAXIMIZE then
                                // Union of horizontal & vertical rounded-cap capsules
                                t0 := a4
                                if t0 <s 0 then
                                    t0 = 0
                                    t0 -= a4
                                end
                                t0 -= param1
                                if t0 <s 0 then
                                    t0 = 0
                                end
                                t0 *= t0
                                t1 := a3
                                t1 *= t1
                                t0 += t1
                                if t0 <=u param2 then
                                    a0 += 1
                                else
                                    t0 := a3
                                    if t0 <s 0 then
                                        t0 = 0
                                        t0 -= a3
                                    end
                                    t0 -= param1
                                    if t0 <s 0 then
                                        t0 = 0
                                    end
                                    t0 *= t0
                                    t1 := a4
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u param2 then
                                        a0 += 1
                                    end
                                end
                            else
                                // TRAFFIC_GLYPH_RESTORE: rounded hollow square
                                t0 := a4
                                if t0 <s 0 then
                                    t0 = 0
                                    t0 -= a4
                                end
                                t0 -= param1    // qx = |ux| - B_q4
                                t1 := a3
                                if t1 <s 0 then
                                    t1 = 0
                                    t1 -= a3
                                end
                                t1 -= param1    // qy = |uy| - B_q4

                                a5 = 0
                                if t0 >s 0 then
                                    if t1 >s 0 then
                                        a5 = 1
                                    end
                                end
                                if a5 ~= 0 then
                                    t0 *= t0
                                    t1 *= t1
                                    t0 += t1
                                    if t0 <=u param2 then
                                        a0 += 1
                                    end
                                else
                                    if t1 >s t0 then
                                        t0 := t1
                                    end
                                    if t0 <s 0 then
                                        t1 = 0
                                        t1 -= t0
                                        t0 := t1
                                    end
                                    a5 = mem64[stack + frame.rs_q4]
                                    if t0 <=s a5 then
                                        a0 += 1
                                    end
                                end
                            end

                            a4 += 4
                            a2 -= 1
                        end
                        a4 -= 16
                        a3 += 4
                        a1 -= 1
                    end

                    if a0 ~= 0 then
                        // a_eff = clamp((glyph_alpha * hits + 8) >> 4, 0, 255)
                        t0 = mem64[stack + frame.glyph_alpha]
                        t0 *= a0
                        t0 += 8
                        t0 >>= 4
                        if t0 >u 255 then
                            t0 = 255
                        end
                        if t0 ~= 0 then
                            t0 <<= 24
                            a1 = mem64[stack + frame.rgb]
                            a1 |= t0
                            a0:32 = mem32[dst_ptr]
                            a2 = 255
                            invoke color.blend_linear_over
                            mem32[dst_ptr] = res:32
                        end
                    end

                    dst_ptr += 4
                    sx += 1
                end

                t0 = mem64[stack + frame.sy]
                t0 += 1
                mem64[stack + frame.sy] = t0
                t1 = mem64[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

// ============================================================================
// Analytic Rounded-Corner Interior Clipping Engine
// ============================================================================

// corner_clip_bytes(spec: *const CornerClipSpec) -> bytes: u64
// Computes the exact scratch-buffer size in bytes needed by corner_clip_save/restore.
corner_clip_bytes:
    do
        let spec_in @ abi.arg0, max_r @ abi.arg1, sum @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            res = 0
            ret
        end

        t0:32 = mem32[spec_in + CornerClipSpec.width]
        t0 <<= 32
        t0 >>>= 32
        if t0 <=s 0 then
            res = 0
            ret
        end

        t1:32 = mem32[spec_in + CornerClipSpec.height]
        t1 <<= 32
        t1 >>>= 32
        if t1 <=s 0 then
            res = 0
            ret
        end

        max_r := t0
        if t1 <s max_r then
            max_r := t1
        end
        max_r >>= 1
        movi @t0, 65535
        if max_r >u t0 then
            max_r := t0
        end

        sum = 0

        t0:32 = mem32[spec_in + CornerClipSpec.radius_tl]
        if t0 >u max_r then
            t0 := max_r
        end
        t0 *= t0
        sum += t0

        t0:32 = mem32[spec_in + CornerClipSpec.radius_tr]
        if t0 >u max_r then
            t0 := max_r
        end
        t0 *= t0
        sum += t0

        t0:32 = mem32[spec_in + CornerClipSpec.radius_br]
        if t0 >u max_r then
            t0 := max_r
        end
        t0 *= t0
        sum += t0

        t0:32 = mem32[spec_in + CornerClipSpec.radius_bl]
        if t0 >u max_r then
            t0 := max_r
        end
        t0 *= t0
        sum += t0

        res := sum
        res <<= 2
        ret
    end

// corner_clip_save(surf: *const blit.BlitSurface, spec: *const CornerClipSpec)
// Saves the 4 corner patches (TL, TR, BR, BL) from surf into caller-owned spec.buf.
corner_clip_save:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, sw: u64, sh: u64, stride: u64, rx: i64, ry: i64, rw: i64, rh: i64, ox: i64, oy: i64, r_tl: u32, r_tr: u32, r_br: u32, r_bl: u32, corner: u32), align 16
            let buf_ptr @ abi.s0, lx @ abi.s1, ly @ abi.s2
            let r_cur @ abi.s3, row_ptr @ abi.s4, py @ abi.s5

            buf_ptr = mem64[spec_in + CornerClipSpec.buf]
            if buf_ptr == 0 then
                goto .ret
            end

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.width]
            mem64[stack + frame.sw] = t0
            t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            if t1 <u t0 then
                goto .ret
            end
            mem64[stack + frame.stride] = t1

            t0:32 = mem32[surf_in + blit.BlitSurface.height]
            mem64[stack + frame.sh] = t0

            // Load & validate rect dimensions (sign-extend i32)
            t0:32 = mem32[spec_in + CornerClipSpec.width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.rw] = t0

            t1:32 = mem32[spec_in + CornerClipSpec.height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.rh] = t1

            // max_r = min(min(rw, rh) >> 1, 65535)
            if t1 <s t0 then
                t0 := t1
            end
            t0 >>= 1
            movi @t1, 65535
            if t0 >u t1 then
                t0 := t1
            end

            // Clamp all 4 corner radii
            t1:32 = mem32[spec_in + CornerClipSpec.radius_tl]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_tl] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_tr]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_tr] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_br]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_br] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_bl]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_bl] = t1:32

            // Load rect origin (sign-extend i32)
            t0:32 = mem32[spec_in + CornerClipSpec.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.rx] = t0

            t0:32 = mem32[spec_in + CornerClipSpec.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.ry] = t0

            // Iterate corners 0=TL, 1=TR, 2=BR, 3=BL
            t0 = 0
            mem32[stack + frame.corner] = t0:32
            while t0 <u 4 do
                if t0 == 0 then
                    r_cur:32 = mem32[stack + frame.r_tl]
                    t1 = mem64[stack + frame.rx]
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    mem64[stack + frame.oy] = t1
                elseif t0 == 1 then
                    r_cur:32 = mem32[stack + frame.r_tr]
                    t1 = mem64[stack + frame.rx]
                    t0 = mem64[stack + frame.rw]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    mem64[stack + frame.oy] = t1
                elseif t0 == 2 then
                    r_cur:32 = mem32[stack + frame.r_br]
                    t1 = mem64[stack + frame.rx]
                    t0 = mem64[stack + frame.rw]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    t0 = mem64[stack + frame.rh]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.oy] = t1
                else
                    r_cur:32 = mem32[stack + frame.r_bl]
                    t1 = mem64[stack + frame.rx]
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    t0 = mem64[stack + frame.rh]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.oy] = t1
                end

                if r_cur >u 0 then
                    ly = 0
                    while ly <u r_cur do
                        py = mem64[stack + frame.oy]
                        py += ly
                        t0 = mem64[stack + frame.sh]
                        if py <u t0 then
                            row_ptr = mem64[stack + frame.stride]
                            row_ptr *= py
                            row_ptr <<= 2
                            t0 = mem64[stack + frame.pixels]
                            row_ptr += t0

                            lx = 0
                            while lx <u r_cur do
                                t0 = mem64[stack + frame.ox]
                                t0 += lx
                                t1 = mem64[stack + frame.sw]
                                if t0 <u t1 then
                                    t0 <<= 2
                                    t0 += row_ptr
                                    t1:32 = mem32[t0]
                                else
                                    t1 = 0
                                end
                                mem32[buf_ptr] = t1:32
                                buf_ptr += 4
                                lx += 1
                            end
                        else
                            t1 = 0
                            lx = 0
                            while lx <u r_cur do
                                mem32[buf_ptr] = t1:32
                                buf_ptr += 4
                                lx += 1
                            end
                        end
                        ly += 1
                    end
                end

                t0:32 = mem32[stack + frame.corner]
                t0 += 1
                mem32[stack + frame.corner] = t0:32
            end
        .ret:
        end
        ret
    end

// corner_clip_restore(surf: *blit.BlitSurface, spec: *const CornerClipSpec)
// Restores exterior corner pixels and blends the 1px analytic SDF AA annulus in 12-bit linear light.
corner_clip_restore:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride: u64, row_ptr: u64, cx0: i64, cx1: i64, cy0: i64, cy1: i64, rx: i64, ry: i64, rw: i64, rh: i64, ox: i64, oy: i64, r2: u64, r_q8: i64, in_thresh: u64, out_thresh: u64, dy2_sq: u64, r_tl: u32, r_tr: u32, r_br: u32, r_bl: u32, corner: u32, flip_x: u32, flip_y: u32), align 16
            let buf_ptr @ abi.s0, lx @ abi.s1, ly @ abi.s2
            let r_cur @ abi.s3, dst_ptr @ abi.s4, saved_px @ abi.s5

            buf_ptr = mem64[spec_in + CornerClipSpec.buf]
            if buf_ptr == 0 then
                goto .ret
            end

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.width]
            t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            if t1 <u t0 then
                goto .ret
            end
            mem64[stack + frame.stride] = t1

            // Effective horizontal clip [max(0, clip_x0), min(width, clip_x1))
            a2:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            a2 <<= 32
            a2 >>>= 32
            if a2 <s 0 then
                a2 = 0
            end
            mem64[stack + frame.cx0] = a2

            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            if t1 >s t0 then
                t1 := t0
            end
            if a2 >=s t1 then
                goto .ret
            end
            mem64[stack + frame.cx1] = t1

            // Effective vertical clip [max(0, clip_y0), min(height, clip_y1))
            t0:32 = mem32[surf_in + blit.BlitSurface.height]
            a2:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            a2 <<= 32
            a2 >>>= 32
            if a2 <s 0 then
                a2 = 0
            end
            mem64[stack + frame.cy0] = a2

            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            if t1 >s t0 then
                t1 := t0
            end
            if a2 >=s t1 then
                goto .ret
            end
            mem64[stack + frame.cy1] = t1

            // Load & validate rect dimensions (sign-extend i32)
            t0:32 = mem32[spec_in + CornerClipSpec.width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.rw] = t0

            t1:32 = mem32[spec_in + CornerClipSpec.height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.rh] = t1

            // max_r = min(min(rw, rh) >> 1, 65535)
            if t1 <s t0 then
                t0 := t1
            end
            t0 >>= 1
            movi @t1, 65535
            if t0 >u t1 then
                t0 := t1
            end

            // Clamp all 4 corner radii
            t1:32 = mem32[spec_in + CornerClipSpec.radius_tl]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_tl] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_tr]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_tr] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_br]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_br] = t1:32

            t1:32 = mem32[spec_in + CornerClipSpec.radius_bl]
            if t1 >u t0 then
                t1 := t0
            end
            mem32[stack + frame.r_bl] = t1:32

            // Load rect origin (sign-extend i32)
            t0:32 = mem32[spec_in + CornerClipSpec.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.rx] = t0

            t0:32 = mem32[spec_in + CornerClipSpec.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.ry] = t0

            // Iterate corners 0=TL, 1=TR, 2=BR, 3=BL
            t0 = 0
            mem32[stack + frame.corner] = t0:32
            while t0 <u 4 do
                if t0 == 0 then
                    r_cur:32 = mem32[stack + frame.r_tl]
                    t1 = mem64[stack + frame.rx]
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    mem64[stack + frame.oy] = t1
                    t1 = 1
                    mem32[stack + frame.flip_x] = t1:32
                    mem32[stack + frame.flip_y] = t1:32
                elseif t0 == 1 then
                    r_cur:32 = mem32[stack + frame.r_tr]
                    t1 = mem64[stack + frame.rx]
                    t0 = mem64[stack + frame.rw]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    mem64[stack + frame.oy] = t1
                    t1 = 0
                    mem32[stack + frame.flip_x] = t1:32
                    t1 = 1
                    mem32[stack + frame.flip_y] = t1:32
                elseif t0 == 2 then
                    r_cur:32 = mem32[stack + frame.r_br]
                    t1 = mem64[stack + frame.rx]
                    t0 = mem64[stack + frame.rw]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    t0 = mem64[stack + frame.rh]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.oy] = t1
                    t1 = 0
                    mem32[stack + frame.flip_x] = t1:32
                    mem32[stack + frame.flip_y] = t1:32
                else
                    r_cur:32 = mem32[stack + frame.r_bl]
                    t1 = mem64[stack + frame.rx]
                    mem64[stack + frame.ox] = t1
                    t1 = mem64[stack + frame.ry]
                    t0 = mem64[stack + frame.rh]
                    t1 += t0
                    t1 -= r_cur
                    mem64[stack + frame.oy] = t1
                    t1 = 1
                    mem32[stack + frame.flip_x] = t1:32
                    t1 = 0
                    mem32[stack + frame.flip_y] = t1:32
                end

                if r_cur >u 0 then
                    // Precompute r2 = 2*r, in_thresh = (r2 - 1)^2, out_thresh = (r2 + 1)^2, r_q8 = r << 8
                    t0 := r_cur
                    t0 <<= 1
                    mem64[stack + frame.r2] = t0

                    t1 := t0
                    t1 -= 1
                    t1 *= t1
                    mem64[stack + frame.in_thresh] = t1

                    t1 := t0
                    t1 += 1
                    t1 *= t1
                    mem64[stack + frame.out_thresh] = t1

                    t0 := r_cur
                    t0 <<= 8
                    mem64[stack + frame.r_q8] = t0

                    ly = 0
                    while ly <u r_cur do
                        t0 = mem64[stack + frame.oy]
                        t0 += ly
                        t1 = mem64[stack + frame.cy0]
                        if t0 <s t1 then
                            t1 := r_cur
                            t1 <<= 2
                            buf_ptr += t1
                        else
                            t1 = mem64[stack + frame.cy1]
                            if t0 >=s t1 then
                                t1 := r_cur
                                t1 <<= 2
                                buf_ptr += t1
                            else
                                // Row pointer = pixels + (py * stride) * 4
                                t1 = mem64[stack + frame.stride]
                                t0 *= t1
                                t0 <<= 2
                                t1 = mem64[stack + frame.pixels]
                                t0 += t1
                                mem64[stack + frame.row_ptr] = t0

                                // dy2 = flip_y ? (r2 - (2*ly + 1)) : (2*ly + 1); dy2_sq = dy2 * dy2
                                t0 := ly
                                t0 <<= 1
                                t0 += 1
                                t1:32 = mem32[stack + frame.flip_y]
                                if t1 ~= 0 then
                                    t1 = mem64[stack + frame.r2]
                                    t1 -= t0
                                    t0 := t1
                                end
                                t0 *= t0
                                mem64[stack + frame.dy2_sq] = t0

                                lx = 0
                                while lx <u r_cur do
                                    saved_px:32 = mem32[buf_ptr]
                                    buf_ptr += 4

                                    t0 = mem64[stack + frame.ox]
                                    t0 += lx
                                    t1 = mem64[stack + frame.cx0]
                                    if t0 >=s t1 then
                                        t1 = mem64[stack + frame.cx1]
                                        if t0 <s t1 then
                                            // dx2 = flip_x ? (r2 - (2*lx + 1)) : (2*lx + 1)
                                            a0 := lx
                                            a0 <<= 1
                                            a0 += 1
                                            a1:32 = mem32[stack + frame.flip_x]
                                            if a1 ~= 0 then
                                                a2 = mem64[stack + frame.r2]
                                                a2 -= a0
                                                a0 := a2
                                            end
                                            a0 *= a0
                                            a1 = mem64[stack + frame.dy2_sq]
                                            a0 += a1

                                            // Fast path: strictly inside (d2_sq <= in_thresh) -> leave untouched
                                            a1 = mem64[stack + frame.in_thresh]
                                            if a0 >u a1 then
                                                // dst_ptr = row_ptr + (px << 2)
                                                dst_ptr := t0
                                                dst_ptr <<= 2
                                                t1 = mem64[stack + frame.row_ptr]
                                                dst_ptr += t1

                                                // Fast path: strictly outside (d2_sq >= out_thresh) -> restore saved_px
                                                a1 = mem64[stack + frame.out_thresh]
                                                if a0 >=u a1 then
                                                    mem32[dst_ptr] = saved_px:32
                                                else
                                                    // Analytic 1px AA annulus: dist_q8 = isqrt_64(d2_sq << 14)
                                                    a0 <<= 14
                                                    invoke math.isqrt_64
                                                    t0 = mem64[stack + frame.r_q8]
                                                    t0 += 128
                                                    t0 -= res
                                                    if t0 <=s 0 then
                                                        mem32[dst_ptr] = saved_px:32
                                                    elseif t0 <s 255 then
                                                        a0 := saved_px
                                                        a1:32 = mem32[dst_ptr]
                                                        a2 := t0
                                                        a2 <<= 8
                                                        a2 += t0
                                                        invoke color.lerp_linear_rgb
                                                        mem32[dst_ptr] = res:32
                                                    end
                                                end
                                            end
                                        end
                                    end

                                    lx += 1
                                end
                            end
                        end
                        ly += 1
                    end
                end

                t0:32 = mem32[stack + frame.corner]
                t0 += 1
                mem32[stack + frame.corner] = t0:32
            end
        .ret:
        end
        ret
    end

// ============================================================================
// Forward-Slanted Multi-Stripe Ribbon (draw_angled_stripes)
// ============================================================================

// draw_angled_stripes(surf: *blit.BlitSurface, spec: *const AngledStripesSpec)
// Renders a forward-leaning (~18.6 deg, '/' italic) multi-stripe ribbon along the
// right edge of a box with analytic 1px linear-light AA on the leading diagonal,
// internal stripe boundaries, TR/BR circular corners, and optional 1px diagonal separator.
draw_angled_stripes:
    do
        let surf_in @ abi.arg0, spec_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if surf_in == 0 then
            ret
        end
        if spec_in == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pixels: u64, stride: u64, bx: i64, by: i64, bw: i64, bh: i64, x0: i64, y1: i64, py: i64, base_lead_q8: i64, lead_q8: i64, sw_q8: u64, tr_in: u64, tr_out: u64, tr_x_start: i64, br_in: u64, br_out: u64, br_x_start: i64, br_y_start: i64, row_dy2_sq: u64, r_tr: u32, tr_rq8: u32, r_br: u32, br_rq8: u32, row_corner: u32, count: u32, alpha_u8: u32, sep_argb: u32, colors: u32[5]), align 16
            let px @ abi.s0, x1_r @ abi.s1, dst_ptr @ abi.s2
            let rel_r @ abi.s3, ccov_r @ abi.s4, aux_r @ abi.s5

            // Validate surface buffer & stride
            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0

            t0:32 = mem32[surf_in + blit.BlitSurface.width]
            t1:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            if t1 <u t0 then
                goto .ret
            end
            mem64[stack + frame.stride] = t1

            // Snapshot & validate count (1..5) and alpha_u8 (1..255)
            t0:32 = mem32[spec_in + AngledStripesSpec.count]
            if t0 == 0 then
                goto .ret
            end
            if t0 >u 5 then
                t0 = 5
            end
            mem32[stack + frame.count] = t0:32

            t0:32 = mem32[spec_in + AngledStripesSpec.alpha_u8]
            if t0 == 0 then
                goto .ret
            end
            if t0 >u 255 then
                t0 = 255
            end
            mem32[stack + frame.alpha_u8] = t0:32

            // Snapshot sep_argb (zero out if alpha == 0)
            t0:32 = mem32[spec_in + AngledStripesSpec.sep_argb]
            t1 := t0
            t1 >>= 24
            t1 &= 0xFF
            if t1 == 0 then
                t0 = 0
            end
            mem32[stack + frame.sep_argb] = t0:32

            // Snapshot colors[0..4] (TOCTOU-safe)
            addr_stack @a2, frame.colors
            t0:32 = mem32[spec_in + AngledStripesSpec.colors]
            mem32[a2] = t0:32
            t0:32 = mem32[spec_in + AngledStripesSpec.colors + 4]
            mem32[a2 + 4] = t0:32
            t0:32 = mem32[spec_in + AngledStripesSpec.colors + 8]
            mem32[a2 + 8] = t0:32
            t0:32 = mem32[spec_in + AngledStripesSpec.colors + 12]
            mem32[a2 + 12] = t0:32
            t0:32 = mem32[spec_in + AngledStripesSpec.colors + 16]
            mem32[a2 + 16] = t0:32

            // Load & validate signed dimensions
            a2:32 = mem32[spec_in + AngledStripesSpec.width]
            a2 <<= 32
            a2 >>>= 32
            if a2 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bw] = a2

            a3:32 = mem32[spec_in + AngledStripesSpec.height]
            a3 <<= 32
            a3 >>>= 32
            if a3 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bh] = a3

            a4:32 = mem32[spec_in + AngledStripesSpec.ribbon_w]
            a4 <<= 32
            a4 >>>= 32
            if a4 <=s 0 then
                goto .ret
            end
            if a4 >s a2 then
                a4 := a2
            end

            // base_lead_q8 = (width - ribbon_w) << 8
            t0 := a2
            t0 -= a4
            t0 <<= 8
            mem64[stack + frame.base_lead_q8] = t0

            // Clamp radius_tr & radius_br to [0, min(width, height) >> 1] (cap 65535)
            t0 := a2
            if a3 <s t0 then
                t0 := a3
            end
            t0 >>= 1
            movi @t1, 65535
            if t0 >u t1 then
                t0 := t1
            end

            t1:32 = mem32[spec_in + AngledStripesSpec.radius_tr]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t1 := t0
            end
            mem32[stack + frame.r_tr] = t1:32

            t1:32 = mem32[spec_in + AngledStripesSpec.radius_br]
            t1 <<= 32
            t1 >>>= 32
            if t1 <s 0 then
                t1 = 0
            end
            if t1 >s t0 then
                t1 := t0
            end
            mem32[stack + frame.r_br] = t1:32

            // Load box origin (bx, by)
            a5:32 = mem32[spec_in + AngledStripesSpec.x]
            a5 <<= 32
            a5 >>>= 32
            mem64[stack + frame.bx] = a5

            t0:32 = mem32[spec_in + AngledStripesSpec.y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.by] = t0

            // Clip [bx, bx+bw) against surface bounds [0, surf.width) and surf.clip_x0..clip_x1
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if a5 >s t0 then
                t0 := a5
            end
            mem64[stack + frame.x0] = t0

            t1:32 = mem32[surf_in + blit.BlitSurface.width]
            x1_r:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            x1_r <<= 32
            x1_r >>>= 32
            if x1_r >s t1 then
                x1_r := t1
            end
            t1 := a5
            t1 += a2
            if t1 <s x1_r then
                x1_r := t1
            end
            if t0 >=s x1_r then
                goto .ret
            end

            // Clip [by, by+bh) against surface bounds [0, surf.height) and surf.clip_y0..clip_y1
            a5 = mem64[stack + frame.by]
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if a5 >s t0 then
                t0 := a5
            end
            mem64[stack + frame.py] = t0

            t1:32 = mem32[surf_in + blit.BlitSurface.height]
            a2:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            a2 <<= 32
            a2 >>>= 32
            if a2 >s t1 then
                a2 := t1
            end
            t1 := a5
            t1 += a3
            if t1 <s a2 then
                a2 := t1
            end
            if t0 >=s a2 then
                goto .ret
            end
            mem64[stack + frame.y1] = a2

            // Precompute per-stripe step sw_q8 = (ribbon_w << 8) / count (one divide before row loop)
            a0 := a4
            a0 <<= 8
            a1:32 = mem32[stack + frame.count]
            invoke math.divide_unsigned_32
            if res == 0 then
                res = 1
            end
            mem64[stack + frame.sw_q8] = res

            // Precompute TR circular SDF constants
            t0:32 = mem32[stack + frame.r_tr]
            if t0 ~= 0 then
                t1 := t0
                t1 <<= 8
                mem32[stack + frame.tr_rq8] = t1:32

                t1 = mem64[stack + frame.bw]
                t1 -= t0
                mem64[stack + frame.tr_x_start] = t1

                t0 <<= 1
                t1 := t0
                t1 -= 1
                t1 *= t1
                mem64[stack + frame.tr_in] = t1

                t1 := t0
                t1 += 1
                t1 *= t1
                mem64[stack + frame.tr_out] = t1
            end

            // Precompute BR circular SDF constants
            t0:32 = mem32[stack + frame.r_br]
            if t0 ~= 0 then
                t1 := t0
                t1 <<= 8
                mem32[stack + frame.br_rq8] = t1:32

                t1 = mem64[stack + frame.bw]
                t1 -= t0
                mem64[stack + frame.br_x_start] = t1

                t1 = mem64[stack + frame.bh]
                t1 -= t0
                mem64[stack + frame.br_y_start] = t1

                t0 <<= 1
                t1 := t0
                t1 -= 1
                t1 *= t1
                mem64[stack + frame.br_in] = t1

                t1 := t0
                t1 += 1
                t1 *= t1
                mem64[stack + frame.br_out] = t1
            end

            // Scanline loop: py in [y0, y1)
            t0 = mem64[stack + frame.py]
            t1 = mem64[stack + frame.y1]
            while t0 <s t1 do
                // ly = py - by
                a2 := t0
                a3 = mem64[stack + frame.by]
                a2 -= a3

                // lead_q8 = base_lead_q8 + ((bh - 1 - 2 * ly) * 43)
                a0 = mem64[stack + frame.bh]
                a0 -= 1
                a1 := a2
                a1 <<= 1
                a0 -= a1
                movi @a1, 43
                a0 *= a1
                a1 = mem64[stack + frame.base_lead_q8]
                a0 += a1
                mem64[stack + frame.lead_q8] = a0

                // row_x0 = max(x0, bx + (lead_q8 >>> 8) - 2)
                px := a0
                px >>>= 8
                a1 = mem64[stack + frame.bx]
                px += a1
                px -= 2
                a1 = mem64[stack + frame.x0]
                if px <s a1 then
                    px := a1
                end

                if px <s x1_r then
                    // Classify corner zone for this scanline (0=none, 1=TR, 2=BR)
                    a4 = 0
                    a0:32 = mem32[stack + frame.r_tr]
                    if a0 ~= 0 then
                        if a2 <s a0 then
                            a4 = 1
                            // dy2 = 2 * r_tr - (2 * ly + 1)
                            a0 <<= 1
                            a1 := a2
                            a1 <<= 1
                            a1 += 1
                            a0 -= a1
                            a0 *= a0
                            mem64[stack + frame.row_dy2_sq] = a0
                        end
                    end
                    if a4 == 0 then
                        a0:32 = mem32[stack + frame.r_br]
                        if a0 ~= 0 then
                            a1 = mem64[stack + frame.br_y_start]
                            if a2 >=s a1 then
                                a4 = 2
                                // dy2 = 2 * (ly - br_y_start) + 1
                                a0 := a2
                                a0 -= a1
                                a0 <<= 1
                                a0 += 1
                                a0 *= a0
                                mem64[stack + frame.row_dy2_sq] = a0
                            end
                        end
                    end
                    mem32[stack + frame.row_corner] = a4:32

                    // dst_ptr = pixels + (py * stride + px) * 4
                    dst_ptr = mem64[stack + frame.stride]
                    dst_ptr *= t0
                    dst_ptr += px
                    dst_ptr <<= 2
                    a0 = mem64[stack + frame.pixels]
                    dst_ptr += a0

                    // Pixel loop: px in [row_x0, x1_r)
                    while px <s x1_r do
                        // aux_r = lx = px - bx
                        aux_r := px
                        t0 = mem64[stack + frame.bx]
                        aux_r -= t0

                        // rel_r = ((lx << 8) + 128) - lead_q8
                        rel_r := aux_r
                        rel_r <<= 8
                        rel_r += 128
                        t0 = mem64[stack + frame.lead_q8]
                        rel_r -= t0

                        // Early skip before leading edge (or separator halo)
                        t0:32 = mem32[stack + frame.sep_argb]
                        if t0 == 0 then
                            movi @t1, -128
                        else
                            movi @t1, -192
                        end
                        if rel_r >s t1 then
                            // Compute TR / BR circular SDF corner coverage in 0..256
                            ccov_r = 256
                            t0:32 = mem32[stack + frame.row_corner]
                            if t0 == 1 then
                                t1 = mem64[stack + frame.tr_x_start]
                                if aux_r >=s t1 then
                                    a0 := aux_r
                                    a0 -= t1
                                    a0 <<= 1
                                    a0 += 1
                                    a0 *= a0
                                    a1 = mem64[stack + frame.row_dy2_sq]
                                    a0 += a1
                                    a1 = mem64[stack + frame.tr_out]
                                    if a0 >=u a1 then
                                        ccov_r = 0
                                    else
                                        a1 = mem64[stack + frame.tr_in]
                                        if a0 >u a1 then
                                            a0 <<= 14
                                            invoke math.isqrt_64
                                            t0:32 = mem32[stack + frame.tr_rq8]
                                            t0 += 128
                                            t0 -= res
                                            if t0 <=s 0 then
                                                ccov_r = 0
                                            elseif t0 >=s 256 then
                                                ccov_r = 256
                                            else
                                                ccov_r := t0
                                            end
                                        end
                                    end
                                end
                            elseif t0 == 2 then
                                t1 = mem64[stack + frame.br_x_start]
                                if aux_r >=s t1 then
                                    a0 := aux_r
                                    a0 -= t1
                                    a0 <<= 1
                                    a0 += 1
                                    a0 *= a0
                                    a1 = mem64[stack + frame.row_dy2_sq]
                                    a0 += a1
                                    a1 = mem64[stack + frame.br_out]
                                    if a0 >=u a1 then
                                        ccov_r = 0
                                    else
                                        a1 = mem64[stack + frame.br_in]
                                        if a0 >u a1 then
                                            a0 <<= 14
                                            invoke math.isqrt_64
                                            t0:32 = mem32[stack + frame.br_rq8]
                                            t0 += 128
                                            t0 -= res
                                            if t0 <=s 0 then
                                                ccov_r = 0
                                            elseif t0 >=s 256 then
                                                ccov_r = 256
                                            else
                                                ccov_r := t0
                                            end
                                        end
                                    end
                                end
                            end

                            if ccov_r ~= 0 then
                                // 1. Stripe body fill (when rel_q8 > -128)
                                movi @t1, -128
                                if rel_r >s t1 then
                                    // edge_cov = clamp(rel_q8 + 128, 0, 256)
                                    a2 := rel_r
                                    a2 += 128
                                    if a2 >s 256 then
                                        a2 = 256
                                    end
                                    // cov = (edge_cov * corner_cov) >> 8, clamped to 255
                                    a2 *= ccov_r
                                    a2 >>= 8
                                    if a2 >u 255 then
                                        a2 = 255
                                    end
                                    // Apply global alpha_u8 if < 255
                                    t0:32 = mem32[stack + frame.alpha_u8]
                                    if t0 <u 255 then
                                        a2 *= t0
                                        a2 += 128
                                        t1 := a2
                                        t1 >>= 8
                                        a2 += t1
                                        a2 >>= 8
                                    end

                                    if a2 ~= 0 then
                                        // Save final coverage in aux_r (preserved across lerp_linear_rgb)
                                        aux_r := a2

                                        // Find stripe index si (0..count-1) & local_q8 (zero division)
                                        a3 = 0
                                        a4 = 0
                                        if rel_r >s 0 then
                                            a4 := rel_r
                                            a5:32 = mem32[stack + frame.count]
                                            a5 -= 1
                                            t0 = mem64[stack + frame.sw_q8]
                                            while a3 <u a5 do
                                                if a4 <u t0 then
                                                    break
                                                end
                                                a4 -= t0
                                                a3 += 1
                                            end
                                        end

                                        // Load colors[si] and apply 1px linear AA across internal stripe boundaries
                                        addr_stack @t0, frame.colors
                                        t1 := a3
                                        t1 <<= 2
                                        t0 += t1
                                        a1:32 = mem32[t0]

                                        if a3 >u 0 then
                                            if a4 <u 128 then
                                                // Blend colors[si - 1] -> colors[si] by t = local_q8 + 128
                                                a0:32 = mem32[t0 - 4]
                                                a2 := a4
                                                a2 += 128
                                                t1 := a2
                                                a2 <<= 8
                                                a2 |= t1
                                                invoke color.lerp_linear_rgb
                                                a1:32 := res:32
                                                goto .stripe_col_ready
                                            end
                                        end
                                        a5:32 = mem32[stack + frame.count]
                                        a5 -= 1
                                        if a3 <u a5 then
                                            a5 = mem64[stack + frame.sw_q8]
                                            if a4 <u a5 then
                                                a5 -= a4
                                                if a5 <u 128 then
                                                    // Blend colors[si] -> colors[si + 1] by t = 128 - (sw_q8 - local_q8)
                                                    a0:32 := a1:32
                                                    a1:32 = mem32[t0 + 4]
                                                    a2 = 128
                                                    a2 -= a5
                                                    t1 := a2
                                                    a2 <<= 8
                                                    a2 |= t1
                                                    invoke color.lerp_linear_rgb
                                                    a1:32 := res:32
                                                end
                                            end
                                        end
                                    .stripe_col_ready:

                                        // Blend stripe color over dst in 12-bit linear light
                                        a0:32 = mem32[dst_ptr]
                                        a2 := aux_r
                                        invoke color.blend_linear_over
                                        mem32[dst_ptr] = res:32
                                    end
                                end

                                // 2. Optional 1px leading diagonal separator hairline (rel_q8 in (-192, +192))
                                a1:32 = mem32[stack + frame.sep_argb]
                                if a1 ~= 0 then
                                    movi @t0, -192
                                    if rel_r >s t0 then
                                        if rel_r <s 192 then
                                            // abs_rel = |rel_r|
                                            t0 := rel_r
                                            if t0 <s 0 then
                                                t1 = 0
                                                t1 -= t0
                                                t0 := t1
                                            end
                                            // sep_cov = (192 - abs_rel) * 256 / 192 ~= ((192 - abs_rel) * 1365 + 512) >> 10
                                            a2 = 192
                                            a2 -= t0
                                            movi @t0, 1365
                                            a2 *= t0
                                            a2 += 512
                                            a2 >>= 10
                                            a2 *= ccov_r
                                            a2 >>= 8
                                            if a2 >u 255 then
                                                a2 = 255
                                            end
                                            t0:32 = mem32[stack + frame.alpha_u8]
                                            if t0 <u 255 then
                                                a2 *= t0
                                                a2 += 128
                                                t1 := a2
                                                t1 >>= 8
                                                a2 += t1
                                                a2 >>= 8
                                            end
                                            if a2 ~= 0 then
                                                a0:32 = mem32[dst_ptr]
                                                invoke color.blend_linear_over
                                                mem32[dst_ptr] = res:32
                                            end
                                        end
                                    end
                                end
                            end
                        end

                        dst_ptr += 4
                        px += 1
                    end
                end

                t0 = mem64[stack + frame.py]
                t0 += 1
                mem64[stack + frame.py] = t0
                t1 = mem64[stack + frame.y1]
            end
        .ret:
        end
        ret
    end

end
