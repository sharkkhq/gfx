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

// draw_elevation_shadow(surf: *blit.BlitSurface, spec: *const ShadowSpec)
// Multi-layer elementary-style soft rounded drop shadow clipped to surf.clip_*, skipping opaque caster interior.
// hydro: function draw_elevation_shadow(surf: *blit.BlitSurface, spec: *const ShadowSpec)
contract draw_elevation_shadow
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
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

// draw_elevation_shadow(arg0=surf:*BlitSurface, arg1=spec:*ShadowSpec)
// Multi-layer elementary-style soft rounded drop shadow clipped strictly to surf.clip_*,
// masking out the entire caster rounded rectangle (O(1) scanline skip + exact corner arc test)
// so translucent glass surfaces never suffer dark edge bleed or lighter-center artifacts.
draw_elevation_shadow:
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

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(surf: u64, cy: u64, pixels: u64, stride: u64, bx: u64, by: u64, bw: u64, bh: u64, rad: u64, rad2: u64, max_d: u64, inv_max_d: u64, peak_a: u64, bx1: u64, cy1: u64, iy0: u64, iy1: u64, skip_x0: u64, skip_x1: u64, skip_y0: u64, skip_y1: u64, x0: u64, rad2_sq: u64, ciy0: u64, y1: u64, py: u64, ciy1: u64, dst_ptr: u64, cqy: u64, row_s0: u64, row_s1: u64), align 16
            let px @ abi.s0, x1_r @ abi.s1, ix0_r @ abi.s2, ix1_r @ abi.s3, qy_r @ abi.s4, qx @ abi.s5

            mem64[stack + frame.surf] = surf_in
            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .ret
            end
            mem64[stack + frame.pixels] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            mem64[stack + frame.stride] = t0

            // Load & validate ShadowSpec (keep spec pointer in ix0_r during setup)
            ix0_r := spec_in
            t0:32 = mem32[ix0_r + ShadowSpec.width]
            t0 <<= 32
            t0 >>>= 32
            if t0 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bw] = t0

            t1:32 = mem32[ix0_r + ShadowSpec.height]
            t1 <<= 32
            t1 >>>= 32
            if t1 <=s 0 then
                goto .ret
            end
            mem64[stack + frame.bh] = t1

            a0:32 = mem32[ix0_r + ShadowSpec.spread]
            a0 <<= 32
            a0 >>>= 32
            if a0 <=s 0 then
                goto .ret
            end
            a1 := a0
            a1 <<= 1                // max_d = 2 * spread (half-pixel units)
            mem64[stack + frame.max_d] = a1

            a2:32 = mem32[ix0_r + ShadowSpec.alpha]
            if a2 == 0 then
                goto .ret
            end
            if a2 >u 255 then
                a2 = 255
            end
            mem64[stack + frame.peak_a] = a2

            // Clamp corner_radius to [0, min(bw, bh) / 2]
            a2:32 = mem32[ix0_r + ShadowSpec.corner_radius]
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

            // Caster origin (bx, cy), bounds [bx, bx1) x [cy, cy1), and inner skip box [bx+r, bx+bw-r) x [cy+r, cy+bh-r)
            t0:32 = mem32[ix0_r + ShadowSpec.x]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.bx] = t0

            t1 := t0
            t1 += a2
            mem64[stack + frame.skip_x0] = t1
            t1 := t0
            a0 = mem64[stack + frame.bw]
            t1 += a0
            mem64[stack + frame.bx1] = t1
            t1 -= a2
            mem64[stack + frame.skip_x1] = t1

            t0:32 = mem32[ix0_r + ShadowSpec.y]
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
            a0:32 = mem32[ix0_r + ShadowSpec.offset_y]
            a0 <<= 32
            a0 >>>= 32
            t0 += a0
            mem64[stack + frame.by] = t0

            // Shadow & caster core arc-center X in 2x half-pixel coordinates
            ix0_r = mem64[stack + frame.bx]
            ix0_r += a2
            ix0_r <<= 1

            ix1_r = mem64[stack + frame.bx1]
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

            // Precompute fixed-point scale inv_max_d = ((255 << 16) + (max_d >> 1)) / max_d
            movi @a0, 16711680      // 255 << 16
            a1 = mem64[stack + frame.max_d]
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            mem64[stack + frame.inv_max_d] = res

            // Clipped outer shadow bounding box: [bx - spread, bx + bw + spread) x [by - spread, by + bh + spread)
            px = mem64[stack + frame.surf]
            a0 = mem64[stack + frame.max_d]
            a0 >>= 1                // spread

            t0 = mem64[stack + frame.bx]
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

            t0 = mem64[stack + frame.bx1]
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

                // Precompute O(1) horizontal caster interior skip span [row_s0, row_s1) for scanline py:
                // - Middle band [skip_y0, skip_y1): skip full caster width [bx, bx1)
                // - Corner bands [cy, skip_y0) U [skip_y1, cy1): skip straight interior [skip_x0, skip_x1)
                // - Outside [cy, cy1): no skip (row_s0 = x1_r, row_s1 = x1_r)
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
                    end
                else
                    a0 := x1_r
                    a1 := x1_r
                end
                mem64[stack + frame.row_s0] = a0
                mem64[stack + frame.row_s1] = a1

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
                    // O(1) interior skip check for this scanline
                    t0 = mem64[stack + frame.row_s0]
                    t1 = mem64[stack + frame.row_s1]
                    if t0 <s t1 then
                        if px >=s t0 then
                            if px <s t1 then
                                // Jump px directly to min(row_s1, x1_r)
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

                    // Compute horizontal core distance qx at pixel center px2 = 2*px + 1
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

                    // Exact caster rounded-corner cutout: never paint shadow inside the caster rounded rect!
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.cy]
                    if t0 >=s t1 then
                        t1 = mem64[stack + frame.cy1]
                        if t0 <s t1 then
                            t0 = mem64[stack + frame.bx]
                            if px >=s t0 then
                                t0 = mem64[stack + frame.bx1]
                                if px <s t0 then
                                    a0 := qx
                                    a0 *= qx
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

                    // Exact Euclidean distance to core rect (0 sqrt on straight edges!)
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
                    if t0 <u t1 then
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

                        // Smooth dual-layer elementary falloff: profile = ((t^2 >> 8) + ((t^2 >> 8) * t >> 8)) >> 1
                        t0 := t1
                        t0 *= t1
                        t0 >>= 8            // ambient quadratic layer (0..254)
                        a0 := t0
                        a0 *= t1
                        a0 >>= 8            // tight umbra cubic layer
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

                        if t0 ~= 0 then
                            a1 = mem64[stack + frame.dst_ptr]
                            a0:32 = mem32[a1]
                            a1 = 0              // black shadow RGB (#000000)
                            a2 := t0
                            invoke color.blend_straight_over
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

end
