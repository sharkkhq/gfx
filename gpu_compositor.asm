// user/lib/gfx/gpu_compositor.asm — Emerald Option A+ Portable GPU Compositor Shaders
// Zero-Byte-On-Import, Dual-Arch Portable (`sysv_x64` + `aapcs64`), Multi-Target AOT Fat-Emitted.
//
// 6 Portable `shader compute` kernels (`local=(16, 16, 1)`, `BUF_MAX <= 4`, `vregs <= 30`):
//   1. `sh_wallpaper`        — Opaque copy or 12-bit linear-light crossfade (exact IEC 61966-2-1 ALU)
//   2. `sh_box_shadow`       — Fused analytic rounded-rect SDF elevation shadow ((t^3+t^4)/2) + box/border
//   3. `sh_blit_surface`     — 1:1 & bilinear Retina scaled quad blit with SDF AA corners + premul/alpha
//   4. `sh_blur_h`           — Pass 1 horizontal 12-bit linear-light box blur
//   5. `sh_blur_v_masked`    — Pass 2 vertical 12-bit linear-light box blur + analytic SDF corner mask
//   6. `sh_present_epilogue` — Night Light 12-bit linear G/B attenuation + scanout streaming copy
//
// All 6 kernels are AOT fat-emitted inside `region rodata` for all 5 GPU targets:
//   `amd_rdna2`, `amd_rdna3`, `spirv10`, `intel_xe`, `adreno_a7xx` (zero runtime shader compiler).

// ============================================================================
// Constants & 64-Byte POD GPU Parameter Structs (1:1 Storage Buffer Layout)
// ============================================================================

GPU_BLIT_FLAG_PREMUL   = 1
GPU_BLIT_FLAG_BILINEAR = 2

// 1. sh_wallpaper params (64 bytes, align 4)
struct WallpaperParams, layout=c
    rx:         u32         // +0   damage rect left
    ry:         u32         // +4   damage rect top
    rw:         u32         // +8   damage rect width
    rh:         u32         // +12  damage rect height
    dst_stride: u32         // +16  dst row stride in pixels
    wp_stride:  u32         // +20  wp / prev_wp row stride in pixels
    fade_u8:    u32         // +24  255 = pure copy, 0..254 = linear-light crossfade
    _pad0:      u32         // +28
    _pad1:      u32[8]      // +32..63
end
assert WallpaperParams.SIZE       == 64
assert WallpaperParams.ALIGN      == 4
assert WallpaperParams.rx         == 0
assert WallpaperParams.ry         == 4
assert WallpaperParams.rw         == 8
assert WallpaperParams.rh         == 12
assert WallpaperParams.dst_stride == 16
assert WallpaperParams.wp_stride  == 20
assert WallpaperParams.fade_u8    == 24

// 2. sh_box_shadow params (64 bytes, align 4)
struct BoxShadowParams, layout=c
    rx:          i32        // +0   damage rect left
    ry:          i32        // +4   damage rect top
    rw:          u32        // +8   damage rect width
    rh:          u32        // +12  damage rect height
    dst_stride:  u32        // +16  dst row stride in pixels
    box_x:       i32        // +20  caster/box left
    box_y:       i32        // +24  caster/box top
    box_w:       i32        // +28  caster/box width
    box_h:       i32        // +32  caster/box height
    radius:      i32        // +36  outer corner radius in pixels
    offset_x:    i32        // +40  shadow horizontal offset
    offset_y:    i32        // +44  shadow vertical offset
    spread:      i32        // +48  shadow spread radius in pixels (0 = no soft shadow)
    shadow_argb: u32        // +52  0xAARRGGBB (AA = peak shadow alpha, 0 = disabled)
    fill_argb:   u32        // +56  0xAARRGGBB straight box fill (AA = 0 = disabled)
    border_argb: u32        // +60  0xAARRGGBB straight 1px hairline border (AA = 0 = disabled)
end
assert BoxShadowParams.SIZE        == 64
assert BoxShadowParams.ALIGN       == 4
assert BoxShadowParams.rx          == 0
assert BoxShadowParams.ry          == 4
assert BoxShadowParams.rw          == 8
assert BoxShadowParams.rh          == 12
assert BoxShadowParams.dst_stride  == 16
assert BoxShadowParams.box_x       == 20
assert BoxShadowParams.box_y       == 24
assert BoxShadowParams.box_w       == 28
assert BoxShadowParams.box_h       == 32
assert BoxShadowParams.radius      == 36
assert BoxShadowParams.offset_x    == 40
assert BoxShadowParams.offset_y    == 44
assert BoxShadowParams.spread      == 48
assert BoxShadowParams.shadow_argb == 52
assert BoxShadowParams.fill_argb   == 56
assert BoxShadowParams.border_argb == 60

// 3. sh_blit_surface params (64 bytes, align 4)
struct BlitSurfaceParams, layout=c
    rx:         i32         // +0   clipped damage rect left
    ry:         i32         // +4   clipped damage rect top
    rw:         u32         // +8   clipped damage rect width
    rh:         u32         // +12  clipped damage rect height
    dst_stride: u32         // +16  dst row stride in pixels
    src_w:      u32         // +20  source surface width
    src_h:      u32         // +24  source surface height
    src_stride: u32         // +28  source row stride in pixels
    dst_x:      i32         // +32  quad destination left
    dst_y:      i32         // +36  quad destination top
    dst_w:      u32         // +40  quad destination width
    dst_h:      u32         // +44  quad destination height
    radius:     i32         // +48  rounded corner radius in dst pixels (0 = square)
    alpha_u8:   u32         // +52  global alpha (0..255)
    flags:      u32         // +56  GPU_BLIT_FLAG_PREMUL (1) | GPU_BLIT_FLAG_BILINEAR (2)
    _pad0:      u32         // +60
end
assert BlitSurfaceParams.SIZE       == 64
assert BlitSurfaceParams.ALIGN      == 4
assert BlitSurfaceParams.rx         == 0
assert BlitSurfaceParams.ry         == 4
assert BlitSurfaceParams.rw         == 8
assert BlitSurfaceParams.rh         == 12
assert BlitSurfaceParams.dst_stride == 16
assert BlitSurfaceParams.src_w      == 20
assert BlitSurfaceParams.src_h      == 24
assert BlitSurfaceParams.src_stride == 28
assert BlitSurfaceParams.dst_x      == 32
assert BlitSurfaceParams.dst_y      == 36
assert BlitSurfaceParams.dst_w      == 40
assert BlitSurfaceParams.dst_h      == 44
assert BlitSurfaceParams.radius     == 48
assert BlitSurfaceParams.alpha_u8   == 52
assert BlitSurfaceParams.flags      == 56

// 4. sh_blur_h & sh_blur_v_masked params (64 bytes, align 4)
struct BlurParams, layout=c
    rx:            i32      // +0   blur region left in src/dst
    ry:            i32      // +4   blur region top in src/dst
    rw:            u32      // +8   blur region width
    rh:            u32      // +12  blur region height
    src_stride:    u32      // +16  src/dst full surface stride in pixels
    tmp_stride:    u32      // +20  tmp intermediate buffer stride in pixels (>= rw)
    radius:        u32      // +24  box blur radius r (kernel width = 2*r + 1)
    corner_radius: i32      // +28  Pass 2 analytic SDF rounded-corner radius (0 = full rect)
    _pad0:         u32[8]   // +32..63
end
assert BlurParams.SIZE          == 64
assert BlurParams.ALIGN         == 4
assert BlurParams.rx            == 0
assert BlurParams.ry            == 4
assert BlurParams.rw            == 8
assert BlurParams.rh            == 12
assert BlurParams.src_stride    == 16
assert BlurParams.tmp_stride    == 20
assert BlurParams.radius        == 24
assert BlurParams.corner_radius == 28

// 5. sh_present_epilogue params (64 bytes, align 4)
struct PresentParams, layout=c
    rx:             u32     // +0   damage rect left
    ry:             u32     // +4   damage rect top
    rw:             u32     // +8   damage rect width
    rh:             u32     // +12  damage rect height
    comp_stride:    u32     // +16  comp_buf row stride in pixels
    scan_stride:    u32     // +20  scanout_buf row stride in pixels
    g_scale_f32:    u32     // +24  IEEE-754 f32 linear green attenuation scale
    b_scale_f32:    u32     // +28  IEEE-754 f32 linear blue attenuation scale
    night_light_on: u32     // +32  0 = pure copy, 1 = linear G/B attenuation
    _pad0:          u32[7]  // +36..63
end
assert PresentParams.SIZE           == 64
assert PresentParams.ALIGN          == 4
assert PresentParams.rx             == 0
assert PresentParams.ry             == 4
assert PresentParams.rw             == 8
assert PresentParams.rh             == 12
assert PresentParams.comp_stride    == 16
assert PresentParams.scan_stride    == 20
assert PresentParams.g_scale_f32    == 24
assert PresentParams.b_scale_f32    == 28
assert PresentParams.night_light_on == 32

// ============================================================================
// Kernel 1: sh_wallpaper (v0..v27, local=(16,16,1), 4 buffers)
// Copy (fade_u8 >= 255) or 12-bit linear-light crossfade (fade_u8 < 255)
// ============================================================================
shader compute sh_wallpaper, local=(16, 16, 1)
    buffer wp      @ 0
    buffer prev_wp @ 1
    buffer dst     @ 2
    buffer params  @ 3

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            v2 = 0
            v5 = load32 params[v2]  // rx
            v2 = 4
            v6 = load32 params[v2]  // ry
            v5 = v5 + v0            // px
            v6 = v6 + v1            // py

            v2 = 20
            v7 = load32 params[v2]  // wp_stride
            v8 = v6 * v7
            v8 = v8 + v5
            v8 = v8 << 2            // wp_off

            v2 = 16
            v7 = load32 params[v2]  // dst_stride
            v9 = v6 * v7
            v9 = v9 + v5
            v9 = v9 << 2            // dst_off

            v2 = 24
            v10 = load32 params[v2] // fade_u8
            v11 = 255
            if u32 v10 >= v11 then
                v12 = load32 wp[v8]
                store32 dst[v9], v12
            else
                v12 = load32 prev_wp[v8]
                v13 = load32 wp[v8]

                v14 = u32_to_f32(v10)
                v15 = 0.00392156862745098 // 1.0 / 255.0
                v14 = fmul(v14, v15)    // t
                v15 = 1.0
                v15 = fsub(v15, v14)    // inv_t = 1 - t

                // Output channels in v20(B), v21(G), v22(R), v23(A)
                // Channel 0 (Blue)
                v16 = unpack_unorm4x8(v12, 0)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v26 = sel(v18, v19, v24) // lin0

                v16 = unpack_unorm4x8(v13, 0)
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v27 = sel(v18, v19, v24) // lin1

                v26 = fmul(v26, v15)
                v26 = fma(v27, v14, v26)
                v26 = fsat(v26)
                v17 = 0.0031308
                v18 = cmp f32 v26 <= v17
                v19 = 12.92
                v19 = fmul(v26, v19)
                v25 = 0.0000001
                v24 = fmax(v26, v25)
                v24 = flog2(v24)
                v25 = 0.4166666667
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v25 = 1.055
                v27 = -0.055
                v24 = fma(v24, v25, v27)
                v20 = sel(v18, v19, v24)
                v20 = fsat(v20)

                // Channel 1 (Green)
                v16 = unpack_unorm4x8(v12, 1)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v26 = sel(v18, v19, v24)

                v16 = unpack_unorm4x8(v13, 1)
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v27 = sel(v18, v19, v24)

                v26 = fmul(v26, v15)
                v26 = fma(v27, v14, v26)
                v26 = fsat(v26)
                v17 = 0.0031308
                v18 = cmp f32 v26 <= v17
                v19 = 12.92
                v19 = fmul(v26, v19)
                v25 = 0.0000001
                v24 = fmax(v26, v25)
                v24 = flog2(v24)
                v25 = 0.4166666667
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v25 = 1.055
                v27 = -0.055
                v24 = fma(v24, v25, v27)
                v21 = sel(v18, v19, v24)
                v21 = fsat(v21)

                // Channel 2 (Red)
                v16 = unpack_unorm4x8(v12, 2)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v26 = sel(v18, v19, v24)

                v16 = unpack_unorm4x8(v13, 2)
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v27 = sel(v18, v19, v24)

                v26 = fmul(v26, v15)
                v26 = fma(v27, v14, v26)
                v26 = fsat(v26)
                v17 = 0.0031308
                v18 = cmp f32 v26 <= v17
                v19 = 12.92
                v19 = fmul(v26, v19)
                v25 = 0.0000001
                v24 = fmax(v26, v25)
                v24 = flog2(v24)
                v25 = 0.4166666667
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v25 = 1.055
                v27 = -0.055
                v24 = fma(v24, v25, v27)
                v22 = sel(v18, v19, v24)
                v22 = fsat(v22)

                v23 = 1.0
                v12 = pack_unorm4x8(v20)
                store32 dst[v9], v12
            end
        end
    end
    end_shader
end

// ============================================================================
// Kernel 2: sh_box_shadow (v0..v29, local=(16,16,1), 2 buffers)
// Fused analytic rounded-rect SDF elevation shadow ((t^3+t^4)/2) +
// rounded filled/translucent box + optional 1px hairline border.
// ============================================================================
shader compute sh_box_shadow, local=(16, 16, 1)
    buffer dst    @ 0
    buffer params @ 1

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            v2 = 0
            v5 = load32 params[v2]  // rx (i32)
            v2 = 4
            v6 = load32 params[v2]  // ry (i32)
            v5 = v5 + v0            // px (i32)
            v6 = v6 + v1            // py (i32)

            v2 = 16
            v7 = load32 params[v2]  // dst_stride
            v8 = v6 * v7
            v8 = v8 + v5
            v8 = v8 << 2            // dst_off (live throughout)

            // Pixel center (px + 0.5, py + 0.5)
            v9  = s32_to_f32(v5)
            v10 = 0.5
            v9  = fadd(v9, v10)     // pxf
            v11 = s32_to_f32(v6)
            v11 = fadd(v11, v10)    // pyf

            // Load box geometry: cx, cy, hx, hy, r
            v2  = 20
            v12 = load32 params[v2]
            v12 = s32_to_f32(v12)   // box_x
            v2  = 24
            v13 = load32 params[v2]
            v13 = s32_to_f32(v13)   // box_y
            v2  = 28
            v14 = load32 params[v2]
            v14 = s32_to_f32(v14)   // box_w
            v2  = 32
            v15 = load32 params[v2]
            v15 = s32_to_f32(v15)   // box_h
            v2  = 36
            v16 = load32 params[v2]
            v16 = s32_to_f32(v16)   // radius

            v14 = fmul(v14, v10)    // half_w
            v15 = fmul(v15, v10)    // half_h
            v12 = fadd(v12, v14)    // cx
            v13 = fadd(v13, v15)    // cy
            v17 = fmin(v14, v15)
            v16 = fmin(v16, v17)    // clamped r
            v17 = 0.0
            v16 = fmax(v16, v17)
            v14 = fsub(v14, v16)    // hx = half_w - r
            v15 = fsub(v15, v16)    // hy = half_h - r

            // Caster SDF d_caster (v18): <0 inside, >0 outside
            v18 = fsub(v9, v12)
            v18 = fabs(v18)
            v18 = fsub(v18, v14)
            v18 = fmax(v18, v17)
            v19 = fsub(v11, v13)
            v19 = fabs(v19)
            v19 = fsub(v19, v15)
            v19 = fmax(v19, v17)
            v24 = fmul(v18, v18)
            v24 = fma(v19, v19, v24)
            v24 = fsqrt(v24)
            v18 = fsub(v24, v16)    // d_caster

            // Load dst pixel once
            v7  = load32 dst[v8]
            v29 = 0                 // dirty flag

            // ---- Stage A: Elevation Shadow (outside caster: d_caster > 0) ----
            v2  = 52
            v25 = load32 params[v2] // shadow_argb
            v26 = unpack_unorm4x8(v25, 3) // peak_alpha
            v2  = 48
            v27 = load32 params[v2]
            v27 = s32_to_f32(v27)   // spread
            if f32 v18 > v17 then
                if f32 v26 > v17 then
                    if f32 v27 > v17 then
                        v2  = 40
                        v28 = load32 params[v2]
                        v28 = s32_to_f32(v28) // offset_x
                        v24 = fsub(v9, v28)
                        v24 = fsub(v24, v12)
                        v24 = fabs(v24)
                        v24 = fsub(v24, v14)
                        v24 = fmax(v24, v17)

                        v2  = 44
                        v28 = load32 params[v2]
                        v28 = s32_to_f32(v28) // offset_y
                        v19 = fsub(v11, v28)
                        v19 = fsub(v19, v13)
                        v19 = fabs(v19)
                        v19 = fsub(v19, v15)
                        v19 = fmax(v19, v17)

                        v24 = fmul(v24, v24)
                        v24 = fma(v19, v19, v24)
                        v24 = fsqrt(v24)
                        v24 = fsub(v24, v16)
                        v24 = fmax(v24, v17) // d_out

                        if f32 v24 < v27 then
                            // t = sat(1 - d_out / spread)
                            v28 = frcp(v27)
                            v24 = fmul(v24, v28)
                            v19 = 1.0
                            v24 = fsub(v19, v24)
                            v24 = fsat(v24)
                            // profile = 0.5 * (t^3 + t^4)
                            v28 = fmul(v24, v24)    // t^2
                            v28 = fmul(v28, v24)    // t^3
                            v24 = fmul(v28, v24)    // t^4
                            v28 = fadd(v28, v24)
                            v28 = fmul(v28, v10)    // 0.5 * (t^3 + t^4)
                            v28 = fmul(v28, v26)    // sa
                            if f32 v28 > v17 then
                                v29 = 1
                                v19 = 1.0
                                v26 = fsub(v19, v28) // inv_sa

                                // Blue
                                v19 = unpack_unorm4x8(v7, 0)
                                v24 = 0.04045
                                v27 = cmp f32 v19 <= v24
                                v24 = 0.0773993808
                                v24 = fmul(v19, v24)
                                v20 = 0.9478672986
                                v21 = 0.0521327014
                                v20 = fma(v19, v20, v21)
                                v21 = 0.000001
                                v20 = fmax(v20, v21)
                                v20 = flog2(v20)
                                v21 = 2.4
                                v20 = fmul(v20, v21)
                                v20 = fexp2(v20)
                                v20 = sel(v27, v24, v20)
                                v19 = unpack_unorm4x8(v25, 0)
                                v24 = fmul(v19, v19)
                                v20 = fmul(v20, v26)
                                v20 = fma(v24, v28, v20)

                                // Green
                                v19 = unpack_unorm4x8(v7, 1)
                                v24 = 0.04045
                                v27 = cmp f32 v19 <= v24
                                v24 = 0.0773993808
                                v24 = fmul(v19, v24)
                                v21 = 0.9478672986
                                v22 = 0.0521327014
                                v21 = fma(v19, v21, v22)
                                v22 = 0.000001
                                v21 = fmax(v21, v22)
                                v21 = flog2(v21)
                                v22 = 2.4
                                v21 = fmul(v21, v22)
                                v21 = fexp2(v21)
                                v21 = sel(v27, v24, v21)
                                v19 = unpack_unorm4x8(v25, 1)
                                v24 = fmul(v19, v19)
                                v21 = fmul(v21, v26)
                                v21 = fma(v24, v28, v21)

                                // Red
                                v19 = unpack_unorm4x8(v7, 2)
                                v24 = 0.04045
                                v27 = cmp f32 v19 <= v24
                                v24 = 0.0773993808
                                v24 = fmul(v19, v24)
                                v22 = 0.9478672986
                                v23 = 0.0521327014
                                v22 = fma(v19, v22, v23)
                                v23 = 0.000001
                                v22 = fmax(v22, v23)
                                v22 = flog2(v22)
                                v23 = 2.4
                                v22 = fmul(v22, v23)
                                v22 = fexp2(v22)
                                v22 = sel(v27, v24, v22)
                                v19 = unpack_unorm4x8(v25, 2)
                                v24 = fmul(v19, v19)
                                v22 = fmul(v22, v26)
                                v22 = fma(v24, v28, v22)
                            end
                        end
                    end
                end
            end

            // ---- Stage B: Rounded Filled/Translucent Box + 1px Hairline Border ----
            v2  = 56
            v25 = load32 params[v2] // fill_argb
            v2  = 60
            v26 = load32 params[v2] // border_argb
            v27 = unpack_unorm4x8(v25, 3) // fill_a
            v28 = unpack_unorm4x8(v26, 3) // border_a
            v19 = fsub(v10, v18)
            v19 = fsat(v19)         // cov_outer = sat(0.5 - d_caster)
            if f32 v19 > v17 then
                v24 = fadd(v27, v28)
                if f32 v24 > v17 then
                    v3 = 0
                    if u32 v29 == v3 then
                        v29 = 1
                        // Decode dst B
                        v12 = unpack_unorm4x8(v7, 0)
                        v13 = 0.04045
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v20 = 0.9478672986
                        v21 = 0.0521327014
                        v20 = fma(v12, v20, v21)
                        v21 = 0.000001
                        v20 = fmax(v20, v21)
                        v20 = flog2(v20)
                        v21 = 2.4
                        v20 = fmul(v20, v21)
                        v20 = fexp2(v20)
                        v20 = sel(v14, v15, v20)

                        // Decode dst G
                        v12 = unpack_unorm4x8(v7, 1)
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v21 = 0.9478672986
                        v22 = 0.0521327014
                        v21 = fma(v12, v21, v22)
                        v22 = 0.000001
                        v21 = fmax(v21, v22)
                        v21 = flog2(v21)
                        v22 = 2.4
                        v21 = fmul(v21, v22)
                        v21 = fexp2(v21)
                        v21 = sel(v14, v15, v21)

                        // Decode dst R
                        v12 = unpack_unorm4x8(v7, 2)
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v22 = 0.9478672986
                        v23 = 0.0521327014
                        v22 = fma(v12, v22, v23)
                        v23 = 0.000001
                        v22 = fmax(v22, v23)
                        v22 = flog2(v22)
                        v23 = 2.4
                        v22 = fmul(v22, v23)
                        v22 = fexp2(v22)
                        v22 = sel(v14, v15, v22)
                    end

                    // Blend fill_argb with eff_a = fill_a * cov_outer in linear-light
                    if f32 v27 > v17 then
                        v27 = fmul(v27, v19)    // eff_a
                        v16 = 1.0
                        v16 = fsub(v16, v27)    // inv_a
                        v13 = 0.04045

                        // Fill B
                        v12 = unpack_unorm4x8(v25, 0)
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v23 = 0.9478672986
                        v24 = 0.0521327014
                        v23 = fma(v12, v23, v24)
                        v24 = 0.000001
                        v23 = fmax(v23, v24)
                        v23 = flog2(v23)
                        v24 = 2.4
                        v23 = fmul(v23, v24)
                        v23 = fexp2(v23)
                        v23 = sel(v14, v15, v23)
                        v20 = fmul(v20, v16)
                        v20 = fma(v23, v27, v20)

                        // Fill G
                        v12 = unpack_unorm4x8(v25, 1)
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v23 = 0.9478672986
                        v24 = 0.0521327014
                        v23 = fma(v12, v23, v24)
                        v24 = 0.000001
                        v23 = fmax(v23, v24)
                        v23 = flog2(v23)
                        v24 = 2.4
                        v23 = fmul(v23, v24)
                        v23 = fexp2(v23)
                        v23 = sel(v14, v15, v23)
                        v21 = fmul(v21, v16)
                        v21 = fma(v23, v27, v21)

                        // Fill R
                        v12 = unpack_unorm4x8(v25, 2)
                        v14 = cmp f32 v12 <= v13
                        v15 = 0.0773993808
                        v15 = fmul(v12, v15)
                        v23 = 0.9478672986
                        v24 = 0.0521327014
                        v23 = fma(v12, v23, v24)
                        v24 = 0.000001
                        v23 = fmax(v23, v24)
                        v23 = flog2(v23)
                        v24 = 2.4
                        v23 = fmul(v23, v24)
                        v23 = fexp2(v23)
                        v23 = sel(v14, v15, v23)
                        v22 = fmul(v22, v16)
                        v22 = fma(v23, v27, v22)
                    end

                    // Optional 1px hairline border ring
                    if f32 v28 > v17 then
                        v12 = -0.5
                        v12 = fsub(v12, v18)
                        v12 = fsat(v12)
                        v12 = fsub(v19, v12)
                        v12 = fsat(v12)
                        v28 = fmul(v28, v12)
                        if f32 v28 > v17 then
                            v16 = 1.0
                            v16 = fsub(v16, v28)
                            v13 = 0.04045

                            v12 = unpack_unorm4x8(v26, 0)
                            v14 = cmp f32 v12 <= v13
                            v15 = 0.0773993808
                            v15 = fmul(v12, v15)
                            v23 = 0.9478672986
                            v24 = 0.0521327014
                            v23 = fma(v12, v23, v24)
                            v24 = 0.000001
                            v23 = fmax(v23, v24)
                            v23 = flog2(v23)
                            v24 = 2.4
                            v23 = fmul(v23, v24)
                            v23 = fexp2(v23)
                            v23 = sel(v14, v15, v23)
                            v20 = fmul(v20, v16)
                            v20 = fma(v23, v28, v20)

                            v12 = unpack_unorm4x8(v26, 1)
                            v14 = cmp f32 v12 <= v13
                            v15 = 0.0773993808
                            v15 = fmul(v12, v15)
                            v23 = 0.9478672986
                            v24 = 0.0521327014
                            v23 = fma(v12, v23, v24)
                            v24 = 0.000001
                            v23 = fmax(v23, v24)
                            v23 = flog2(v23)
                            v24 = 2.4
                            v23 = fmul(v23, v24)
                            v23 = fexp2(v23)
                            v23 = sel(v14, v15, v23)
                            v21 = fmul(v21, v16)
                            v21 = fma(v23, v28, v21)

                            v12 = unpack_unorm4x8(v26, 2)
                            v14 = cmp f32 v12 <= v13
                            v15 = 0.0773993808
                            v15 = fmul(v12, v15)
                            v23 = 0.9478672986
                            v24 = 0.0521327014
                            v23 = fma(v12, v23, v24)
                            v24 = 0.000001
                            v23 = fmax(v23, v24)
                            v23 = flog2(v23)
                            v24 = 2.4
                            v23 = fmul(v23, v24)
                            v23 = fexp2(v23)
                            v23 = sel(v14, v15, v23)
                            v22 = fmul(v22, v16)
                            v22 = fma(v23, v28, v22)
                        end
                    end
                end
            end

            // Encode linear v20..v22 -> sRGB and writeback if dirty
            v3 = 0
            if u32 v29 > v3 then
                v13 = 0.0031308
                v15 = 12.92
                v24 = 0.0000001
                v25 = 0.4166666667
                v26 = 1.055
                v27 = -0.055

                v20 = fsat(v20)
                v14 = cmp f32 v20 <= v13
                v12 = fmul(v20, v15)
                v28 = fmax(v20, v24)
                v28 = flog2(v28)
                v28 = fmul(v28, v25)
                v28 = fexp2(v28)
                v28 = fma(v28, v26, v27)
                v20 = sel(v14, v12, v28)
                v20 = fsat(v20)

                v21 = fsat(v21)
                v14 = cmp f32 v21 <= v13
                v12 = fmul(v21, v15)
                v28 = fmax(v21, v24)
                v28 = flog2(v28)
                v28 = fmul(v28, v25)
                v28 = fexp2(v28)
                v28 = fma(v28, v26, v27)
                v21 = sel(v14, v12, v28)
                v21 = fsat(v21)

                v22 = fsat(v22)
                v14 = cmp f32 v22 <= v13
                v12 = fmul(v22, v15)
                v28 = fmax(v22, v24)
                v28 = flog2(v28)
                v28 = fmul(v28, v25)
                v28 = fexp2(v28)
                v28 = fma(v28, v26, v27)
                v22 = sel(v14, v12, v28)
                v22 = fsat(v22)

                v23 = 1.0
                v7  = pack_unorm4x8(v20)
                store32 dst[v8], v7
            end
        end
    end
    end_shader
end

// ============================================================================
// Kernel 3: sh_blit_surface (v0..v29, local=(16,16,1), 3 buffers)
// 1:1 and bilinear Retina scaled quad blit with analytic SDF AA rounded
// corners + premultiplied alpha-over + global alpha (`alpha_u8`).
// ============================================================================
shader compute sh_blit_surface, local=(16, 16, 1)
    buffer src_surf @ 0
    buffer dst      @ 1
    buffer params   @ 2

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            v2 = 0
            v5 = load32 params[v2]  // rx (i32)
            v2 = 4
            v6 = load32 params[v2]  // ry (i32)
            v5 = v5 + v0            // px
            v6 = v6 + v1            // py

            v2  = 32
            v7  = load32 params[v2] // dst_x
            v2  = 36
            v8  = load32 params[v2] // dst_y
            v9  = v5 - v7           // lx = px - dst_x
            v10 = v6 - v8           // ly = py - dst_y

            v2  = 40
            v11 = load32 params[v2] // dst_w
            v2  = 44
            v12 = load32 params[v2] // dst_h

            v13 = 0
            if s32 v9 >= v13 then
                if s32 v10 >= v13 then
                    if u32 v9 < v11 then
                        if u32 v10 < v12 then
                            // Compute analytic SDF rounded-corner coverage in v19 (1.0 if radius==0)
                            v19 = 1.0
                            v2  = 48
                            v14 = load32 params[v2] // radius
                            if s32 v14 > v13 then
                                v15 = 0.5
                                v16 = u32_to_f32(v11)
                                v16 = fmul(v16, v15) // half_w
                                v17 = u32_to_f32(v12)
                                v17 = fmul(v17, v15) // half_h
                                v18 = s32_to_f32(v14)
                                v24 = fmin(v16, v17)
                                v18 = fmin(v18, v24) // r
                                v24 = fsub(v16, v18) // hx
                                v25 = fsub(v17, v18) // hy
                                v26 = s32_to_f32(v9)
                                v26 = fadd(v26, v15)
                                v26 = fsub(v26, v16)
                                v26 = fabs(v26)
                                v26 = fsub(v26, v24)
                                v28 = 0.0
                                v26 = fmax(v26, v28)
                                v27 = s32_to_f32(v10)
                                v27 = fadd(v27, v15)
                                v27 = fsub(v27, v17)
                                v27 = fabs(v27)
                                v27 = fsub(v27, v25)
                                v27 = fmax(v27, v28)
                                v26 = fmul(v26, v26)
                                v26 = fma(v27, v27, v26)
                                v26 = fsqrt(v26)
                                v26 = fsub(v26, v18)
                                v19 = fsub(v15, v26)
                                v19 = fsat(v19)
                            end

                            // Multiply by global alpha_u8 / 255.0
                            v2  = 52
                            v14 = load32 params[v2]
                            v14 = u32_to_f32(v14)
                            v15 = 0.00392156862745098
                            v14 = fmul(v14, v15)
                            v19 = fmul(v19, v14) // eff_cov

                            v15 = 0.0
                            if f32 v19 > v15 then
                                // Destination byte offset in v8
                                v2 = 16
                                v7 = load32 params[v2] // dst_stride
                                v8 = v6 * v7
                                v8 = v8 + v5
                                v8 = v8 << 2

                                // Load src_w (v14), src_h (v16), src_stride (v17), flags (v18)
                                v2  = 20
                                v14 = load32 params[v2]
                                v2  = 24
                                v16 = load32 params[v2]
                                v2  = 28
                                v17 = load32 params[v2]
                                v2  = 56
                                v18 = load32 params[v2]

                                // Check 1:1 fast path (src_w == dst_w && src_h == dst_h)
                                v24 = 0
                                if u32 v14 == v11 then
                                    if u32 v16 == v12 then
                                        v24 = 1
                                    end
                                end

                                v25 = 1
                                if u32 v24 == v25 then
                                    // Exact 1:1 sample
                                    v26 = v10 * v17
                                    v26 = v26 + v9
                                    v26 = v26 << 2
                                    v27 = load32 src_surf[v26]
                                    v20 = unpack_unorm4x8(v27, 0) // B
                                    v21 = unpack_unorm4x8(v27, 1) // G
                                    v22 = unpack_unorm4x8(v27, 2) // R
                                    v23 = unpack_unorm4x8(v27, 3) // A
                                else
                                    // Scaled sampling: u = (lx + 0.5) * src_w / dst_w - 0.5
                                    v24 = 0.5
                                    v25 = s32_to_f32(v9)
                                    v25 = fadd(v25, v24)
                                    v27 = u32_to_f32(v14)
                                    v28 = u32_to_f32(v11)
                                    v28 = frcp(v28)
                                    v27 = fmul(v27, v28)
                                    v25 = fmul(v25, v27)
                                    v25 = fsub(v25, v24) // u

                                    v26 = s32_to_f32(v10)
                                    v26 = fadd(v26, v24)
                                    v27 = u32_to_f32(v16)
                                    v28 = u32_to_f32(v12)
                                    v28 = frcp(v28)
                                    v27 = fmul(v27, v28)
                                    v26 = fmul(v26, v27)
                                    v26 = fsub(v26, v24) // v

                                    v24 = 0.0
                                    v28 = v14 - 1        // max_sx = src_w - 1
                                    v27 = u32_to_f32(v28)
                                    v25 = fmax(v25, v24)
                                    v25 = fmin(v25, v27)
                                    v29 = v16 - 1        // max_sy = src_h - 1
                                    v27 = u32_to_f32(v29)
                                    v26 = fmax(v26, v24)
                                    v26 = fmin(v26, v27)

                                    v27 = v18 & 2 // GPU_BLIT_FLAG_BILINEAR
                                    if u32 v27 == v13 then
                                        // Nearest neighbor
                                        v24 = 0.5
                                        v25 = fadd(v25, v24)
                                        v25 = f32_to_u32(v25)
                                        v26 = fadd(v26, v24)
                                        v26 = f32_to_u32(v26)
                                        v25 = min_u32(v25, v28)
                                        v26 = min_u32(v26, v29)
                                        v26 = v26 * v17
                                        v26 = v26 + v25
                                        v26 = v26 << 2
                                        v27 = load32 src_surf[v26]
                                        v20 = unpack_unorm4x8(v27, 0)
                                        v21 = unpack_unorm4x8(v27, 1)
                                        v22 = unpack_unorm4x8(v27, 2)
                                        v23 = unpack_unorm4x8(v27, 3)
                                    else
                                        // Bilinear 4-tap filter
                                        v5  = ffloor(v25)        // x0f
                                        v6  = ffloor(v26)        // y0f
                                        v7  = fsub(v25, v5)      // fx
                                        v11 = fsub(v26, v6)      // fy
                                        v9  = f32_to_u32(v5)     // x0
                                        v10 = f32_to_u32(v6)     // y0
                                        v12 = v9 + 1
                                        v12 = min_u32(v12, v28)  // x1
                                        v15 = v10 + 1
                                        v15 = min_u32(v15, v29)  // y1

                                        v24 = v10 * v17
                                        v25 = v24 + v9
                                        v25 = v25 << 2
                                        v5  = load32 src_surf[v25] // c00
                                        v25 = v24 + v12
                                        v25 = v25 << 2
                                        v6  = load32 src_surf[v25] // c10
                                        v24 = v15 * v17
                                        v25 = v24 + v9
                                        v25 = v25 << 2
                                        v9  = load32 src_surf[v25] // c01
                                        v25 = v24 + v12
                                        v25 = v25 << 2
                                        v10 = load32 src_surf[v25] // c11

                                        v12 = 1.0
                                        v14 = fsub(v12, v7)  // 1 - fx
                                        v16 = fsub(v12, v11) // 1 - fy

                                        // B
                                        v24 = unpack_unorm4x8(v5, 0)
                                        v24 = fmul(v24, v14)
                                        v25 = unpack_unorm4x8(v6, 0)
                                        v24 = fma(v25, v7, v24)
                                        v25 = unpack_unorm4x8(v9, 0)
                                        v25 = fmul(v25, v14)
                                        v26 = unpack_unorm4x8(v10, 0)
                                        v25 = fma(v26, v7, v25)
                                        v20 = fmul(v24, v16)
                                        v20 = fma(v25, v11, v20)

                                        // G
                                        v24 = unpack_unorm4x8(v5, 1)
                                        v24 = fmul(v24, v14)
                                        v25 = unpack_unorm4x8(v6, 1)
                                        v24 = fma(v25, v7, v24)
                                        v25 = unpack_unorm4x8(v9, 1)
                                        v25 = fmul(v25, v14)
                                        v26 = unpack_unorm4x8(v10, 1)
                                        v25 = fma(v26, v7, v25)
                                        v21 = fmul(v24, v16)
                                        v21 = fma(v25, v11, v21)

                                        // R
                                        v24 = unpack_unorm4x8(v5, 2)
                                        v24 = fmul(v24, v14)
                                        v25 = unpack_unorm4x8(v6, 2)
                                        v24 = fma(v25, v7, v24)
                                        v25 = unpack_unorm4x8(v9, 2)
                                        v25 = fmul(v25, v14)
                                        v26 = unpack_unorm4x8(v10, 2)
                                        v25 = fma(v26, v7, v25)
                                        v22 = fmul(v24, v16)
                                        v22 = fma(v25, v11, v22)

                                        // A
                                        v24 = unpack_unorm4x8(v5, 3)
                                        v24 = fmul(v24, v14)
                                        v25 = unpack_unorm4x8(v6, 3)
                                        v24 = fma(v25, v7, v24)
                                        v25 = unpack_unorm4x8(v9, 3)
                                        v25 = fmul(v25, v14)
                                        v26 = unpack_unorm4x8(v10, 3)
                                        v25 = fma(v26, v7, v25)
                                        v23 = fmul(v24, v16)
                                        v23 = fma(v25, v11, v23)
                                    end
                                end

                                // Composite onto dst[v8]
                                v24 = v18 & 1 // GPU_BLIT_FLAG_PREMUL
                                if u32 v24 == v13 then
                                    v23 = 1.0
                                end
                                // Scale premul source by eff_cov (v19)
                                v20 = fmul(v20, v19)
                                v21 = fmul(v21, v19)
                                v22 = fmul(v22, v19)
                                v23 = fmul(v23, v19)

                                v25 = 0.998
                                if f32 v23 >= v25 then
                                    v23 = 1.0
                                    v27 = pack_unorm4x8(v20)
                                    store32 dst[v8], v27
                                else
                                    v26 = load32 dst[v8]
                                    v27 = 1.0
                                    v27 = fsub(v27, v23) // inv_sa = 1 - sa
                                    v28 = unpack_unorm4x8(v26, 0)
                                    v20 = fma(v28, v27, v20)
                                    v20 = fsat(v20)
                                    v28 = unpack_unorm4x8(v26, 1)
                                    v21 = fma(v28, v27, v21)
                                    v21 = fsat(v21)
                                    v28 = unpack_unorm4x8(v26, 2)
                                    v22 = fma(v28, v27, v22)
                                    v22 = fsat(v22)
                                    v28 = unpack_unorm4x8(v26, 3)
                                    v23 = fma(v28, v27, v23)
                                    v23 = fsat(v23)
                                    v27 = pack_unorm4x8(v20)
                                    store32 dst[v8], v27
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    end_shader
end

// ============================================================================
// Kernel 4: sh_blur_h (v0..v27, local=(16,16,1), 3 buffers)
// Pass 1 horizontal 12-bit linear-light box blur: src -> tmp
// ============================================================================
shader compute sh_blur_h, local=(16, 16, 1)
    buffer src    @ 0
    buffer tmp    @ 1
    buffer params @ 2

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            v2 = 0
            v5 = load32 params[v2]  // rx (i32)
            v2 = 4
            v6 = load32 params[v2]  // ry (i32)
            v2 = 16
            v7 = load32 params[v2]  // src_stride
            v2 = 24
            v8 = load32 params[v2]  // radius (u32)

            v9 = v6 + v1            // py = ry + ly
            v9 = v9 * v7            // py * src_stride

            v10 = 0
            v11 = v3 - 1            // max_lx = rw - 1
            v12 = v10 - v8          // k = -radius (signed)
            v13 = v8                // +radius

            // Accumulators in v20(B), v21(G), v22(R)
            v20 = 0.0
            v21 = 0.0
            v22 = 0.0

            while s32 v12 <= v13 do
                v14 = v0 + v12
                v14 = max_s32(v14, v10)
                v14 = min_s32(v14, v11)
                v14 = v14 + v5      // px = rx + clamp(lx + k, 0, rw - 1)
                v14 = v9 + v14
                v14 = v14 << 2
                v15 = load32 src[v14]

                // Decode B, G, R to linear and accumulate
                v16 = unpack_unorm4x8(v15, 0)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v24 = sel(v18, v19, v24)
                v20 = fadd(v20, v24)

                v16 = unpack_unorm4x8(v15, 1)
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v24 = sel(v18, v19, v24)
                v21 = fadd(v21, v24)

                v16 = unpack_unorm4x8(v15, 2)
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v24 = sel(v18, v19, v24)
                v22 = fadd(v22, v24)

                v12 = v12 + 1
            end

            // Normalize by 1 / (2*radius + 1) and encode linear -> sRGB
            v14 = v8 << 1
            v14 = v14 + 1
            v15 = u32_to_f32(v14)
            v15 = frcp(v15)
            v20 = fmul(v20, v15)
            v20 = fsat(v20)
            v21 = fmul(v21, v15)
            v21 = fsat(v21)
            v22 = fmul(v22, v15)
            v22 = fsat(v22)

            v17 = 0.0031308
            v19 = 12.92
            v25 = 0.0000001
            v26 = 0.4166666667
            v27 = 1.055
            v16 = -0.055

            v18 = cmp f32 v20 <= v17
            v24 = fmax(v20, v25)
            v24 = flog2(v24)
            v24 = fmul(v24, v26)
            v24 = fexp2(v24)
            v24 = fma(v24, v27, v16)
            v15 = fmul(v20, v19)
            v20 = sel(v18, v15, v24)
            v20 = fsat(v20)

            v18 = cmp f32 v21 <= v17
            v24 = fmax(v21, v25)
            v24 = flog2(v24)
            v24 = fmul(v24, v26)
            v24 = fexp2(v24)
            v24 = fma(v24, v27, v16)
            v15 = fmul(v21, v19)
            v21 = sel(v18, v15, v24)
            v21 = fsat(v21)

            v18 = cmp f32 v22 <= v17
            v24 = fmax(v22, v25)
            v24 = flog2(v24)
            v24 = fmul(v24, v26)
            v24 = fexp2(v24)
            v24 = fma(v24, v27, v16)
            v15 = fmul(v22, v19)
            v22 = sel(v18, v15, v24)
            v22 = fsat(v22)

            v23 = 1.0
            v15 = pack_unorm4x8(v20)

            v2  = 20
            v7  = load32 params[v2]  // tmp_stride
            v14 = v1 * v7
            v14 = v14 + v0
            v14 = v14 << 2
            store32 tmp[v14], v15
        end
    end
    end_shader
end

// ============================================================================
// Kernel 5: sh_blur_v_masked (v0..v29, local=(16,16,1), 3 buffers)
// Pass 2 vertical 12-bit linear-light box blur + analytic SDF rounded-corner
// mask directly on writeback (no corner_save_buf!).
// ============================================================================
shader compute sh_blur_v_masked, local=(16, 16, 1)
    buffer tmp    @ 0
    buffer dst    @ 1
    buffer params @ 2

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            // Compute analytic SDF rounded-corner mask in v28 (1.0 if corner_radius <= 0)
            v28 = 1.0
            v2  = 28
            v5  = load32 params[v2] // corner_radius (i32)
            v6  = 0
            if s32 v5 > v6 then
                v7  = 0.5
                v8  = u32_to_f32(v3)
                v8  = fmul(v8, v7)  // half_w
                v9  = u32_to_f32(v4)
                v9  = fmul(v9, v7)  // half_h
                v10 = s32_to_f32(v5)
                v11 = fmin(v8, v9)
                v10 = fmin(v10, v11) // r
                v11 = fsub(v8, v10)  // hx
                v12 = fsub(v9, v10)  // hy
                v13 = u32_to_f32(v0)
                v13 = fadd(v13, v7)
                v13 = fsub(v13, v8)
                v13 = fabs(v13)
                v13 = fsub(v13, v11)
                v15 = 0.0
                v13 = fmax(v13, v15)
                v14 = u32_to_f32(v1)
                v14 = fadd(v14, v7)
                v14 = fsub(v14, v9)
                v14 = fabs(v14)
                v14 = fsub(v14, v12)
                v14 = fmax(v14, v15)
                v13 = fmul(v13, v13)
                v13 = fma(v14, v14, v13)
                v13 = fsqrt(v13)
                v13 = fsub(v13, v10)
                v28 = fsub(v7, v13)
                v28 = fsat(v28)
            end

            v15 = 0.0
            if f32 v28 > v15 then
                v2 = 20
                v7 = load32 params[v2]  // tmp_stride
                v2 = 24
                v8 = load32 params[v2]  // radius

                v10 = 0
                v11 = v4 - 1            // max_ly = rh - 1
                v12 = v10 - v8          // k = -radius
                v13 = v8                // +radius

                v20 = 0.0
                v21 = 0.0
                v22 = 0.0

                while s32 v12 <= v13 do
                    v14 = v1 + v12
                    v14 = max_s32(v14, v10)
                    v14 = min_s32(v14, v11)
                    v14 = v14 * v7
                    v14 = v14 + v0
                    v14 = v14 << 2
                    v15 = load32 tmp[v14]

                    v16 = unpack_unorm4x8(v15, 0)
                    v17 = 0.04045
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v20 = fadd(v20, v24)

                    v16 = unpack_unorm4x8(v15, 1)
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v21 = fadd(v21, v24)

                    v16 = unpack_unorm4x8(v15, 2)
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v22 = fadd(v22, v24)

                    v12 = v12 + 1
                end

                v14 = v8 << 1
                v14 = v14 + 1
                v15 = u32_to_f32(v14)
                v15 = frcp(v15)
                v20 = fmul(v20, v15)
                v20 = fsat(v20)
                v21 = fmul(v21, v15)
                v21 = fsat(v21)
                v22 = fmul(v22, v15)
                v22 = fsat(v22)

                // Destination byte offset
                v2 = 0
                v5 = load32 params[v2]  // rx
                v2 = 4
                v6 = load32 params[v2]  // ry
                v2 = 16
                v7 = load32 params[v2]  // src_stride
                v9 = v6 + v1
                v9 = v9 * v7
                v5 = v5 + v0
                v9 = v9 + v5
                v9 = v9 << 2

                // If on AA rounded-corner edge (cov < 1.0), blend with original dst in linear-light
                v29 = 0.999
                if f32 v28 < v29 then
                    v15 = load32 dst[v9]
                    v19 = 1.0
                    v29 = fsub(v19, v28) // inv_cov
                    v17 = 0.04045

                    v16 = unpack_unorm4x8(v15, 0)
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v20 = fmul(v20, v28)
                    v20 = fma(v24, v29, v20)

                    v16 = unpack_unorm4x8(v15, 1)
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v21 = fmul(v21, v28)
                    v21 = fma(v24, v29, v21)

                    v16 = unpack_unorm4x8(v15, 2)
                    v18 = cmp f32 v16 <= v17
                    v19 = 0.0773993808
                    v19 = fmul(v16, v19)
                    v24 = 0.9478672986
                    v25 = 0.0521327014
                    v24 = fma(v16, v24, v25)
                    v25 = 0.000001
                    v24 = fmax(v24, v25)
                    v24 = flog2(v24)
                    v25 = 2.4
                    v24 = fmul(v24, v25)
                    v24 = fexp2(v24)
                    v24 = sel(v18, v19, v24)
                    v22 = fmul(v22, v28)
                    v22 = fma(v24, v29, v22)
                end

                // Encode linear -> sRGB
                v17 = 0.0031308
                v19 = 12.92
                v25 = 0.0000001
                v26 = 0.4166666667
                v27 = 1.055
                v16 = -0.055

                v18 = cmp f32 v20 <= v17
                v24 = fmax(v20, v25)
                v24 = flog2(v24)
                v24 = fmul(v24, v26)
                v24 = fexp2(v24)
                v24 = fma(v24, v27, v16)
                v15 = fmul(v20, v19)
                v20 = sel(v18, v15, v24)
                v20 = fsat(v20)

                v18 = cmp f32 v21 <= v17
                v24 = fmax(v21, v25)
                v24 = flog2(v24)
                v24 = fmul(v24, v26)
                v24 = fexp2(v24)
                v24 = fma(v24, v27, v16)
                v15 = fmul(v21, v19)
                v21 = sel(v18, v15, v24)
                v21 = fsat(v21)

                v18 = cmp f32 v22 <= v17
                v24 = fmax(v22, v25)
                v24 = flog2(v24)
                v24 = fmul(v24, v26)
                v24 = fexp2(v24)
                v24 = fma(v24, v27, v16)
                v15 = fmul(v22, v19)
                v22 = sel(v18, v15, v24)
                v22 = fsat(v22)

                v23 = 1.0
                v15 = pack_unorm4x8(v20)
                store32 dst[v9], v15
            end
        end
    end
    end_shader
end

// ============================================================================
// Kernel 6: sh_present_epilogue (v0..v27, local=(16,16,1), 3 buffers)
// Night Light 12-bit linear G/B attenuation + streaming copy to scanout_buf
// ============================================================================
shader compute sh_present_epilogue, local=(16, 16, 1)
    buffer comp_buf    @ 0
    buffer scanout_buf @ 1
    buffer params      @ 2

    v0 = global_id.x
    v1 = global_id.y

    v2 = 8
    v3 = load32 params[v2]          // rw
    v2 = 12
    v4 = load32 params[v2]          // rh
    if u32 v0 < v3 then
        if u32 v1 < v4 then
            v2 = 0
            v5 = load32 params[v2]  // rx
            v2 = 4
            v6 = load32 params[v2]  // ry
            v5 = v5 + v0            // px
            v6 = v6 + v1            // py

            v2 = 16
            v7 = load32 params[v2]  // comp_stride
            v8 = v6 * v7
            v8 = v8 + v5
            v8 = v8 << 2

            v2 = 20
            v7 = load32 params[v2]  // scan_stride
            v9 = v6 * v7
            v9 = v9 + v5
            v9 = v9 << 2

            v10 = load32 comp_buf[v8]
            v2  = 32
            v11 = load32 params[v2] // night_light_on
            v12 = 0
            if u32 v11 == v12 then
                store32 scanout_buf[v9], v10
            else
                v2  = 24
                v13 = load32 params[v2] // g_scale (f32)
                v2  = 28
                v14 = load32 params[v2] // b_scale (f32)

                // Blue: linear * b_scale -> sRGB
                v16 = unpack_unorm4x8(v10, 0)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v20 = sel(v18, v19, v24)
                v20 = fmul(v20, v14)
                v20 = fsat(v20)

                v17 = 0.0031308
                v18 = cmp f32 v20 <= v17
                v19 = 12.92
                v19 = fmul(v20, v19)
                v25 = 0.0000001
                v24 = fmax(v20, v25)
                v24 = flog2(v24)
                v26 = 0.4166666667
                v24 = fmul(v24, v26)
                v24 = fexp2(v24)
                v27 = 1.055
                v15 = -0.055
                v24 = fma(v24, v27, v15)
                v20 = sel(v18, v19, v24)
                v20 = fsat(v20)

                // Green: linear * g_scale -> sRGB
                v16 = unpack_unorm4x8(v10, 1)
                v17 = 0.04045
                v18 = cmp f32 v16 <= v17
                v19 = 0.0773993808
                v19 = fmul(v16, v19)
                v24 = 0.9478672986
                v25 = 0.0521327014
                v24 = fma(v16, v24, v25)
                v25 = 0.000001
                v24 = fmax(v24, v25)
                v24 = flog2(v24)
                v25 = 2.4
                v24 = fmul(v24, v25)
                v24 = fexp2(v24)
                v21 = sel(v18, v19, v24)
                v21 = fmul(v21, v13)
                v21 = fsat(v21)

                v17 = 0.0031308
                v18 = cmp f32 v21 <= v17
                v19 = 12.92
                v19 = fmul(v21, v19)
                v25 = 0.0000001
                v24 = fmax(v21, v25)
                v24 = flog2(v24)
                v26 = 0.4166666667
                v24 = fmul(v24, v26)
                v24 = fexp2(v24)
                v27 = 1.055
                v15 = -0.055
                v24 = fma(v24, v27, v15)
                v21 = sel(v18, v19, v24)
                v21 = fsat(v21)

                // Red & Alpha pass through unchanged
                v22 = unpack_unorm4x8(v10, 2)
                v23 = 1.0

                v10 = pack_unorm4x8(v20)
                store32 scanout_buf[v9], v10
            end
        end
    end
    end_shader
end

// ============================================================================
// Multi-Target AOT Fat Shader Blobs (Zero-Byte-On-Import; `region rodata`)
// All 6 kernels x 5 GPU targets = 30 precompiled machine-code / SPIR-V blobs
// ============================================================================
region rodata, align=256

    // ---- Target 1: AMD RDNA 2 (GFX10.3, RX 6700 XT / Navi 2x) ----
    rdna2_wallpaper:
        emit sh_wallpaper as amd_rdna2
    rdna2_box_shadow:
        emit sh_box_shadow as amd_rdna2
    rdna2_blit_surface:
        emit sh_blit_surface as amd_rdna2
    rdna2_blur_h:
        emit sh_blur_h as amd_rdna2
    rdna2_blur_v_masked:
        emit sh_blur_v_masked as amd_rdna2
    rdna2_present_epilogue:
        emit sh_present_epilogue as amd_rdna2

    // ---- Target 2: AMD RDNA 3 (GFX11, RX 7000 / Radeon 780M) ----
    rdna3_wallpaper:
        emit sh_wallpaper as amd_rdna3
    rdna3_box_shadow:
        emit sh_box_shadow as amd_rdna3
    rdna3_blit_surface:
        emit sh_blit_surface as amd_rdna3
    rdna3_blur_h:
        emit sh_blur_h as amd_rdna3
    rdna3_blur_v_masked:
        emit sh_blur_v_masked as amd_rdna3
    rdna3_present_epilogue:
        emit sh_present_epilogue as amd_rdna3

    // ---- Target 3: Khronos SPIR-V 1.0 (Vulkan 1.0+) ----
    align 4
    spirv_wallpaper:
        emit sh_wallpaper as spirv10
    align 4
    spirv_box_shadow:
        emit sh_box_shadow as spirv10
    align 4
    spirv_blit_surface:
        emit sh_blit_surface as spirv10
    align 4
    spirv_blur_h:
        emit sh_blur_h as spirv10
    align 4
    spirv_blur_v_masked:
        emit sh_blur_v_masked as spirv10
    align 4
    spirv_present_epilogue:
        emit sh_present_epilogue as spirv10

    // ---- Target 4: Intel Gen12 / Xe EU ----
    align 64
    xe_wallpaper:
        emit sh_wallpaper as intel_xe
    align 64
    xe_box_shadow:
        emit sh_box_shadow as intel_xe
    align 64
    xe_blit_surface:
        emit sh_blit_surface as intel_xe
    align 64
    xe_blur_h:
        emit sh_blur_h as intel_xe
    align 64
    xe_blur_v_masked:
        emit sh_blur_v_masked as intel_xe
    align 64
    xe_present_epilogue:
        emit sh_present_epilogue as intel_xe

    // ---- Target 5: Qualcomm Adreno A7xx (ir3) ----
    align 128
    adreno_wallpaper:
        emit sh_wallpaper as adreno_a7xx
    align 128
    adreno_box_shadow:
        emit sh_box_shadow as adreno_a7xx
    align 128
    adreno_blit_surface:
        emit sh_blit_surface as adreno_a7xx
    align 128
    adreno_blur_h:
        emit sh_blur_h as adreno_a7xx
    align 128
    adreno_blur_v_masked:
        emit sh_blur_v_masked as adreno_a7xx
    align 128
    adreno_present_epilogue:
        emit sh_present_epilogue as adreno_a7xx

end
