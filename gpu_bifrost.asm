// user/lib/gfx/gpu_bifrost.asm — Portable Bare-Metal Bifrost GPU Compositor Module
// Zero hidden globals, zero heap allocations, 0 bytes emitted on import, dual-arch (`sysv_x64` + `aapcs64`).
//
// Bridges Ruby's graphics stack to Sapphire's `std/bifrost/` portable GPU framework:
//   - Auto-probes best hardware GPU via `std/bifrost/auto.asm` + `std/bifrost/transport.asm`
//     (AMD RDNA2/3, Intel Xe, NVIDIA, Adreno, Metal) with deterministic multi-core SIMD CPU
//     fallback (`BackendKind.CPU` / `driver_cpu.asm`).
//   - Embeds compact portable `ShaderIr` blobs for Ruby's core compositor kernels and lowers
//     them once on-device via `std/bifrost/shader_lower.asm` — ONE kernel runs on AMD RDNA,
//     Intel Xe, Adreno, AND multi-core SIMD CPU!
//   - Provides contract-proven, bounds-checked compute dispatch wrappers for:
//       1. Solid / vertical-gradient SDF AA rounded rectangle + 1px border (`bf_dispatch_rounded_rect`)
//       2. Linear-light / premul / alpha composite & Retina blit (`bf_dispatch_blit_surface`)
//       3. Night Light 12-bit linear G/B attenuation & scanout copy (`bf_dispatch_night_light`)
//
// Regions:
//   - `rodata` : compact portable ShaderIr blobs (`ir_rounded_rect`, `ir_blit_surface`, `ir_present_epilogue`)
//   - `text`   : device open/close, on-device ShaderIr pipeline compilation, and compute dispatch helpers

import "std/bifrost/types.asm" as bt
import "std/bifrost/core.asm" as bcore
import "std/bifrost/bifrost.asm" as bf
import "std/bifrost/auto.asm" as bfa
import "std/bifrost/shader_lower.asm" as shl
import "user/lib/gfx/gpu_compositor.asm" as gc

// ============================================================================
// Constants & Caller-Owned POD Structs (layout=c, statically asserted)
// ============================================================================

RECT_FLAG_LINEAR_BLEND = 1
SCRATCH_LOWER_BYTES    = 8192
MIN_DEVICE_MEM_BYTES   = 49152
MAX_DISPATCH_DIM       = 65536

// 1. sh_rounded_rect params (64 bytes, align 4 — storage buffer layout)
struct RoundedRectParams, layout=c
    rx:          i32       // +0   damage rect left
    ry:          i32       // +4   damage rect top
    rw:          u32       // +8   damage rect width
    rh:          u32       // +12  damage rect height
    dst_stride:  u32       // +16  dst row stride in pixels
    box_x:       i32       // +20  box left coordinate
    box_y:       i32       // +24  box top coordinate
    box_w:       i32       // +28  box width in pixels
    box_h:       i32       // +32  box height in pixels
    radius:      i32       // +36  outer corner radius in pixels
    fill_top:    u32       // +40  straight ARGB8888 top gradient stop
    fill_bottom: u32       // +44  straight ARGB8888 bottom gradient stop
    border_argb: u32       // +48  straight ARGB8888 1px outer border (0 = none)
    flags:       u32       // +52  RECT_FLAG_LINEAR_BLEND (1) = 12-bit linear-light blend
    _pad0:       u32[2]    // +56..63
end
assert RoundedRectParams.SIZE        == 64
assert RoundedRectParams.ALIGN       == 4
assert RoundedRectParams.rx          == 0
assert RoundedRectParams.rw          == 8
assert RoundedRectParams.dst_stride  == 16
assert RoundedRectParams.box_x       == 20
assert RoundedRectParams.radius      == 36
assert RoundedRectParams.fill_top    == 40
assert RoundedRectParams.fill_bottom == 44
assert RoundedRectParams.border_argb == 48
assert RoundedRectParams.flags       == 52

// 2. Generic 2D compositor compute dispatch descriptor (48 bytes, align 8)
struct LayerDispatch, layout=c
    buf0_va: u64           // +0   primary buffer GPU VA
    buf1_va: u64           // +8   secondary buffer GPU VA
    buf2_va: u64           // +16  tertiary buffer GPU VA (0 if unused)
    buf3_va: u64           // +24  quaternary buffer GPU VA (0 if unused)
    rw:      u32           // +32  damage rect width in pixels (0 -> safe no-op)
    rh:      u32           // +36  damage rect height in pixels (0 -> safe no-op)
    flags:   u32           // +40  reserved (0)
    _pad0:   u32           // +44
end
assert LayerDispatch.SIZE    == 48
assert LayerDispatch.ALIGN   == 8
assert LayerDispatch.buf0_va == 0
assert LayerDispatch.buf1_va == 8
assert LayerDispatch.buf2_va == 16
assert LayerDispatch.rw      == 32
assert LayerDispatch.rh      == 36

// 3. Caller-owned Bifrost Compositor context (208 bytes, zero hidden globals)
struct Compositor, layout=c
    dev:          bt.Device  // +0..95    (96B) active Bifrost device
    caps:         bt.Caps    // +96..159  (64B) hardware/CPU capabilities
    pipe_rect:    bt.Handle  // +160..167 (8B)  sh_rounded_rect compute pipeline
    pipe_blit:    bt.Handle  // +168..175 (8B)  sh_blit_surface compute pipeline
    pipe_present: bt.Handle  // +176..183 (8B)  sh_present_epilogue compute pipeline
    scratch_ptr:  u64        // +184..191 (8B)  tail scratch for on-device ShaderIr lowering
    backend_kind: u32        // +192      active bt.BackendKind.*
    is_hardware:  u32        // +196      1 = hardware GPU, 0 = CPU/SIM fallback
    ready:        u32        // +200      1 = device open & all 3 pipelines compiled
    _pad0:        u32        // +204
end
assert Compositor.SIZE         == 208
assert Compositor.caps         == 96
assert Compositor.pipe_rect    == 160
assert Compositor.pipe_blit    == 168
assert Compositor.pipe_present == 176
assert Compositor.scratch_ptr  == 184
assert Compositor.backend_kind == 192
assert Compositor.is_hardware  == 196
assert Compositor.ready        == 200

// ============================================================================
// Portable Compute Shader: sh_rounded_rect (v0..v27, local=(16,16,1), 2 buffers)
// Solid or vertical-gradient rounded rectangle with analytic SDF AA corners,
// optional 1px hairline border, and sRGB or 12-bit linear-light source-over.
// ============================================================================
shader compute sh_rounded_rect, local=(16, 16, 1)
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
            v5 = v5 + v0            // px
            v6 = v6 + v1            // py

            v2 = 20
            v7 = load32 params[v2]  // box_x
            v2 = 24
            v8 = load32 params[v2]  // box_y
            v9  = v5 - v7           // lx = px - box_x
            v10 = v6 - v8           // ly = py - box_y

            v2  = 28
            v11 = load32 params[v2] // box_w
            v2  = 32
            v12 = load32 params[v2] // box_h

            v13 = 0
            // Guard negative px/py against u32 byte-offset wraparound on unclipped rects
            if s32 v5 >= v13 then
                if s32 v6 >= v13 then
                    if s32 v9 >= v13 then
                        if s32 v10 >= v13 then
                            if s32 v9 < v11 then
                                if s32 v10 < v12 then
                            // Analytic rounded-box SDF distance in v18
                            v15 = 0.5
                            v16 = s32_to_f32(v11)
                            v16 = fmul(v16, v15)    // half_w
                            v17 = s32_to_f32(v12)
                            v17 = fmul(v17, v15)    // half_h

                            v2  = 36
                            v14 = load32 params[v2] // radius
                            v18 = s32_to_f32(v14)
                            v19 = 0.0
                            v18 = fmax(v18, v19)
                            v24 = fmin(v16, v17)
                            v18 = fmin(v18, v24)    // r = clamp(radius, 0, min(half_w, half_h))

                            v24 = fsub(v16, v18)    // hx = half_w - r
                            v25 = fsub(v17, v18)    // hy = half_h - r

                            v26 = s32_to_f32(v9)
                            v26 = fadd(v26, v15)
                            v26 = fsub(v26, v16)
                            v26 = fabs(v26)
                            v26 = fsub(v26, v24)    // qx

                            v27 = s32_to_f32(v10)
                            v27 = fadd(v27, v15)
                            v27 = fsub(v27, v17)
                            v27 = fabs(v27)
                            v27 = fsub(v27, v25)    // qy

                            v24 = fmax(v26, v19)
                            v25 = fmax(v27, v19)
                            v24 = fmul(v24, v24)
                            v24 = fma(v25, v25, v24)
                            v24 = fsqrt(v24)        // len(max(q, 0))

                            v25 = fmax(v26, v27)
                            v25 = fmin(v25, v19)    // min(max(qx, qy), 0)
                            v24 = fadd(v24, v25)
                            v18 = fsub(v24, v18)    // sdf = len(max(q,0)) + min(max(qx,qy),0) - r

                            v19 = fsub(v15, v18)
                            v19 = fsat(v19)         // outer coverage in [0, 1]

                            v15 = 0.0
                            if f32 v19 > v15 then
                                // Vertical gradient factor t in v14
                                v14 = 0.0
                                v24 = 1
                                if s32 v12 > v24 then
                                    v25 = v12 - v24
                                    v26 = s32_to_f32(v10)
                                    v27 = s32_to_f32(v25)
                                    v27 = frcp(v27)
                                    v14 = fmul(v26, v27)
                                    v14 = fsat(v14)
                                end
                                v15 = 1.0
                                v15 = fsub(v15, v14) // inv_t = 1 - t

                                // Unpack fill_top & fill_bottom (BGRA in memory = 0xAARRGGBB)
                                v2  = 40
                                v24 = load32 params[v2] // fill_top
                                v2  = 44
                                v25 = load32 params[v2] // fill_bottom
                                v2  = 52
                                v27 = load32 params[v2] // flags
                                v27 = v27 & 1           // RECT_FLAG_LINEAR_BLEND

                                if u32 v27 == v13 then
                                    // Fast sRGB vertical gradient
                                    v20 = unpack_unorm4x8(v24, 0)
                                    v26 = unpack_unorm4x8(v25, 0)
                                    v20 = fmul(v20, v15)
                                    v20 = fma(v26, v14, v20) // src B

                                    v21 = unpack_unorm4x8(v24, 1)
                                    v26 = unpack_unorm4x8(v25, 1)
                                    v21 = fmul(v21, v15)
                                    v21 = fma(v26, v14, v21) // src G

                                    v22 = unpack_unorm4x8(v24, 2)
                                    v26 = unpack_unorm4x8(v25, 2)
                                    v22 = fmul(v22, v15)
                                    v22 = fma(v26, v14, v22) // src R

                                    v23 = unpack_unorm4x8(v24, 3)
                                    v26 = unpack_unorm4x8(v25, 3)
                                    v23 = fmul(v23, v15)
                                    v23 = fma(v26, v14, v23) // src A
                                else
                                    // 12-bit IEC 61966-2-1 linear-light vertical gradient (matches color.lerp_linear_rgb)
                                    // Blue
                                    v16 = unpack_unorm4x8(v24, 0)
                                    v17 = 0.04045
                                    v26 = cmp f32 v16 <= v17
                                    v20 = 0.0773993808
                                    v20 = fmul(v16, v20)
                                    v21 = 0.9478672986
                                    v22 = 0.0521327014
                                    v21 = fma(v16, v21, v22)
                                    v22 = 0.000001
                                    v21 = fmax(v21, v22)
                                    v21 = flog2(v21)
                                    v22 = 2.4
                                    v21 = fmul(v21, v22)
                                    v21 = fexp2(v21)
                                    v20 = sel(v26, v20, v21)

                                    v16 = unpack_unorm4x8(v25, 0)
                                    v26 = cmp f32 v16 <= v17
                                    v21 = 0.0773993808
                                    v21 = fmul(v16, v21)
                                    v22 = 0.9478672986
                                    v23 = 0.0521327014
                                    v22 = fma(v16, v22, v23)
                                    v23 = 0.000001
                                    v22 = fmax(v22, v23)
                                    v22 = flog2(v22)
                                    v23 = 2.4
                                    v22 = fmul(v22, v23)
                                    v22 = fexp2(v22)
                                    v21 = sel(v26, v21, v22)
                                    v20 = fmul(v20, v15)
                                    v20 = fma(v21, v14, v20)

                                    // Encode B linear -> sRGB
                                    v17 = 0.0031308
                                    v26 = cmp f32 v20 <= v17
                                    v21 = 12.92
                                    v21 = fmul(v20, v21)
                                    v22 = 0.0000001
                                    v22 = fmax(v20, v22)
                                    v22 = flog2(v22)
                                    v23 = 0.4166666667
                                    v22 = fmul(v22, v23)
                                    v22 = fexp2(v22)
                                    v23 = 1.055
                                    v16 = -0.055
                                    v22 = fma(v22, v23, v16)
                                    v20 = sel(v26, v21, v22)
                                    v20 = fsat(v20)

                                    // Green
                                    v16 = unpack_unorm4x8(v24, 1)
                                    v17 = 0.04045
                                    v26 = cmp f32 v16 <= v17
                                    v21 = 0.0773993808
                                    v21 = fmul(v16, v21)
                                    v22 = 0.9478672986
                                    v23 = 0.0521327014
                                    v22 = fma(v16, v22, v23)
                                    v23 = 0.000001
                                    v22 = fmax(v22, v23)
                                    v22 = flog2(v22)
                                    v23 = 2.4
                                    v22 = fmul(v22, v23)
                                    v22 = fexp2(v22)
                                    v21 = sel(v26, v21, v22)

                                    v16 = unpack_unorm4x8(v25, 1)
                                    v26 = cmp f32 v16 <= v17
                                    v22 = 0.0773993808
                                    v22 = fmul(v16, v22)
                                    v23 = 0.9478672986
                                    v27 = 0.0521327014
                                    v23 = fma(v16, v23, v27)
                                    v27 = 0.000001
                                    v23 = fmax(v23, v27)
                                    v23 = flog2(v23)
                                    v27 = 2.4
                                    v23 = fmul(v23, v27)
                                    v23 = fexp2(v23)
                                    v22 = sel(v26, v22, v23)
                                    v21 = fmul(v21, v15)
                                    v21 = fma(v22, v14, v21)

                                    v17 = 0.0031308
                                    v26 = cmp f32 v21 <= v17
                                    v22 = 12.92
                                    v22 = fmul(v21, v22)
                                    v23 = 0.0000001
                                    v23 = fmax(v21, v23)
                                    v23 = flog2(v23)
                                    v27 = 0.4166666667
                                    v23 = fmul(v23, v27)
                                    v23 = fexp2(v23)
                                    v27 = 1.055
                                    v16 = -0.055
                                    v23 = fma(v23, v27, v16)
                                    v21 = sel(v26, v22, v23)
                                    v21 = fsat(v21)

                                    // Red
                                    v16 = unpack_unorm4x8(v24, 2)
                                    v17 = 0.04045
                                    v26 = cmp f32 v16 <= v17
                                    v22 = 0.0773993808
                                    v22 = fmul(v16, v22)
                                    v23 = 0.9478672986
                                    v27 = 0.0521327014
                                    v23 = fma(v16, v23, v27)
                                    v27 = 0.000001
                                    v23 = fmax(v23, v27)
                                    v23 = flog2(v23)
                                    v27 = 2.4
                                    v23 = fmul(v23, v27)
                                    v23 = fexp2(v23)
                                    v22 = sel(v26, v22, v23)

                                    v16 = unpack_unorm4x8(v25, 2)
                                    v26 = cmp f32 v16 <= v17
                                    v23 = 0.0773993808
                                    v23 = fmul(v16, v23)
                                    v27 = 0.9478672986
                                    v17 = 0.0521327014
                                    v27 = fma(v16, v27, v17)
                                    v17 = 0.000001
                                    v27 = fmax(v27, v17)
                                    v27 = flog2(v27)
                                    v17 = 2.4
                                    v27 = fmul(v27, v17)
                                    v27 = fexp2(v27)
                                    v23 = sel(v26, v23, v27)
                                    v22 = fmul(v22, v15)
                                    v22 = fma(v23, v14, v22)

                                    v17 = 0.0031308
                                    v26 = cmp f32 v22 <= v17
                                    v23 = 12.92
                                    v23 = fmul(v22, v23)
                                    v27 = 0.0000001
                                    v27 = fmax(v22, v27)
                                    v27 = flog2(v27)
                                    v16 = 0.4166666667
                                    v27 = fmul(v27, v16)
                                    v27 = fexp2(v27)
                                    v16 = 1.055
                                    v17 = -0.055
                                    v27 = fma(v27, v16, v17)
                                    v22 = sel(v26, v23, v27)
                                    v22 = fsat(v22)

                                    // Alpha (linear)
                                    v23 = unpack_unorm4x8(v24, 3)
                                    v26 = unpack_unorm4x8(v25, 3)
                                    v23 = fmul(v23, v15)
                                    v23 = fma(v26, v14, v23)
                                end

                                // Optional 1px hairline outer border (applied where sdf > -1.0)
                                v2  = 48
                                v24 = load32 params[v2] // border_argb
                                if u32 v24 ~= v13 then
                                    v25 = -1.0
                                    if f32 v18 >= v25 then
                                        v26 = unpack_unorm4x8(v24, 3) // border A
                                        v27 = 1.0
                                        v27 = fsub(v27, v26)          // inv_ba

                                        v25 = unpack_unorm4x8(v24, 0)
                                        v20 = fmul(v20, v27)
                                        v20 = fma(v25, v26, v20)

                                        v25 = unpack_unorm4x8(v24, 1)
                                        v21 = fmul(v21, v27)
                                        v21 = fma(v25, v26, v21)

                                        v25 = unpack_unorm4x8(v24, 2)
                                        v22 = fmul(v22, v27)
                                        v22 = fma(v25, v26, v22)

                                        // Effective alpha = max(src A, border A)
                                        v23 = fmax(v23, v26)
                                    end
                                end

                                // Effective alpha = src_a * outer_cov
                                v19 = fmul(v23, v19)
                                v15 = 1.0
                                v14 = fsub(v15, v19) // inv_a = 1 - eff_a

                                // Destination byte offset in v8
                                v2 = 16
                                v7 = load32 params[v2] // dst_stride
                                v8 = v6 * v7
                                v8 = v8 + v5
                                v8 = v8 << 2

                                v16 = 0.9999
                                if f32 v19 >= v16 then
                                    v23 = 1.0
                                    v24 = pack_unorm4x8(v20)
                                    store32 dst[v8], v24
                                else
                                    v24 = load32 dst[v8]
                                    v2  = 52
                                    v25 = load32 params[v2] // flags
                                    v25 = v25 & 1           // RECT_FLAG_LINEAR_BLEND
                                    if u32 v25 == v13 then
                                        // Fast sRGB straight-over
                                        v26 = unpack_unorm4x8(v24, 0)
                                        v20 = fmul(v20, v19)
                                        v20 = fma(v26, v14, v20)

                                        v26 = unpack_unorm4x8(v24, 1)
                                        v21 = fmul(v21, v19)
                                        v21 = fma(v26, v14, v21)

                                        v26 = unpack_unorm4x8(v24, 2)
                                        v22 = fmul(v22, v19)
                                        v22 = fma(v26, v14, v22)

                                        v23 = 1.0
                                        v24 = pack_unorm4x8(v20)
                                        store32 dst[v8], v24
                                    else
                                        // True 12-bit IEC 61966-2-1 linear-light source-over
                                        v17 = 0.04045
                                        // Blue channel
                                        v16 = unpack_unorm4x8(v24, 0)
                                        v18 = cmp f32 v16 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v16, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v16, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v16 = sel(v18, v25, v26) // dst_lin B

                                        v18 = cmp f32 v20 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v20, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v20, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v20 = sel(v18, v25, v26) // src_lin B
                                        v20 = fmul(v20, v19)
                                        v20 = fma(v16, v14, v20)

                                        // Green channel
                                        v16 = unpack_unorm4x8(v24, 1)
                                        v18 = cmp f32 v16 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v16, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v16, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v16 = sel(v18, v25, v26) // dst_lin G

                                        v18 = cmp f32 v21 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v21, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v21, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v21 = sel(v18, v25, v26) // src_lin G
                                        v21 = fmul(v21, v19)
                                        v21 = fma(v16, v14, v21)

                                        // Red channel
                                        v16 = unpack_unorm4x8(v24, 2)
                                        v18 = cmp f32 v16 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v16, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v16, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v16 = sel(v18, v25, v26) // dst_lin R

                                        v18 = cmp f32 v22 <= v17
                                        v25 = 0.0773993808
                                        v25 = fmul(v22, v25)
                                        v26 = 0.9478672986
                                        v27 = 0.0521327014
                                        v26 = fma(v22, v26, v27)
                                        v27 = 0.000001
                                        v26 = fmax(v26, v27)
                                        v26 = flog2(v26)
                                        v27 = 2.4
                                        v26 = fmul(v26, v27)
                                        v26 = fexp2(v26)
                                        v22 = sel(v18, v25, v26) // src_lin R
                                        v22 = fmul(v22, v19)
                                        v22 = fma(v16, v14, v22)

                                        // Encode linear -> sRGB
                                        v17 = 0.0031308
                                        v15 = 12.92
                                        v14 = 0.0000001
                                        v19 = 0.4166666667
                                        v27 = 1.055
                                        v16 = -0.055

                                        v18 = cmp f32 v20 <= v17
                                        v26 = fmax(v20, v14)
                                        v26 = flog2(v26)
                                        v26 = fmul(v26, v19)
                                        v26 = fexp2(v26)
                                        v26 = fma(v26, v27, v16)
                                        v25 = fmul(v20, v15)
                                        v20 = sel(v18, v25, v26)
                                        v20 = fsat(v20)

                                        v18 = cmp f32 v21 <= v17
                                        v26 = fmax(v21, v14)
                                        v26 = flog2(v26)
                                        v26 = fmul(v26, v19)
                                        v26 = fexp2(v26)
                                        v26 = fma(v26, v27, v16)
                                        v25 = fmul(v21, v15)
                                        v21 = sel(v18, v25, v26)
                                        v21 = fsat(v21)

                                        v18 = cmp f32 v22 <= v17
                                        v26 = fmax(v22, v14)
                                        v26 = flog2(v26)
                                        v26 = fmul(v26, v19)
                                        v26 = fexp2(v26)
                                        v26 = fma(v26, v27, v16)
                                        v25 = fmul(v22, v15)
                                        v22 = sel(v18, v25, v26)
                                        v22 = fsat(v22)

                                        v23 = 1.0
                                        v24 = pack_unorm4x8(v20)
                                        store32 dst[v8], v24
                                    end
                                end
                            end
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
// Machine-Checked Routine Contracts (<= 4 GP args, sysv_x64 + aapcs64 clean)
// ============================================================================

// Internal helper: lower portable ShaderIr for comp.backend_kind & create compute pipeline
contract _compile_ir_pipeline
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 4608
    stack_net 0
end

// Internal helper: bounds-checked compute dispatch for a compiled compositor pipeline
contract _dispatch_layer
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 512
    stack_net 0
end

// bf_open_best_device(comp: *Compositor, mem: *u8, mem_bytes: u64, preferred_kind: u32) -> status: i32
// Opens best hardware GPU (or explicit backend) via std/bifrost/auto.asm, falling back cleanly
// to multi-core SIMD CPU (BackendKind.CPU) if no hardware GPU is available, then lowers and
// creates all 3 portable ShaderIr compositor pipelines.
// hydro: function bf_open_best_device(comp: *Compositor, mem: *u8, mem_bytes: u64, preferred_kind: u32): i32
contract bf_open_best_device
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 5120
    stack_net 0
end

// bf_close_device(comp: *Compositor) -> status: i32
// Frees compositor compute pipelines and closes the underlying Bifrost device.
// hydro: function bf_close_device(comp: *Compositor): i32
contract bf_close_device
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 512
    stack_net 0
end

// bf_dispatch_rounded_rect(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch) -> status: i32
// hydro: function bf_dispatch_rounded_rect(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch): i32
contract bf_dispatch_rounded_rect
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 640
    stack_net 0
end

// bf_dispatch_blit_surface(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch) -> status: i32
// hydro: function bf_dispatch_blit_surface(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch): i32
contract bf_dispatch_blit_surface
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 640
    stack_net 0
end

// bf_dispatch_night_light(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch) -> status: i32
// hydro: function bf_dispatch_night_light(cmd: *bt.Cmd, comp: *const Compositor, desc: *const LayerDispatch): i32
contract bf_dispatch_night_light
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile, abi.lr, flags
    stack_max 640
    stack_net 0
end

// ============================================================================
// Compact Portable ShaderIr Blobs (Zero-Byte-On-Import; `region rodata`)
// ============================================================================
region rodata, align=8

    ir_rounded_rect:
        emit sh_rounded_rect as shader_ir
    ir_rounded_rect_end:

    ir_blit_surface:
        emit gc.sh_blit_surface as shader_ir
    ir_blit_surface_end:

    ir_present_epilogue:
        emit gc.sh_present_epilogue as shader_ir
    ir_present_epilogue_end:

end

// ============================================================================
// Implementation (`region text`, Zero-Byte-On-Import)
// ============================================================================
region text, align=16

// _compile_ir_pipeline(comp: arg0, ir_ptr: arg1, ir_bytes: arg2, out_handle: arg3, num_bufs: arg4) -> Status.OK / -err
// Lowers portable ShaderIr for comp.backend_kind via shl.resolve_program and creates compute pipeline.
_compile_ir_pipeline:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let comp @ abi.s0, ir_ptr @ abi.s1, ir_len @ abi.s2, out_h @ abi.s3, nbufs @ abi.s4
        let t0 @ abi.t0, r0 @ abi.ret0
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(src_prog: bt.Program, rdesc: shl.ResolveDesc, cdesc: bt.ComputeDesc), align 16
            comp := a0
            ir_ptr := a1
            ir_len := a2
            out_h := a3
            nbufs:32 = a4:32

            addr_stack @a0, frame.src_prog
            a1 = bt.Program.SIZE
            invoke bcore._zero

            t0:32 = bt.ProgramKind.SHADER_IR
            mem32[stack + frame.src_prog + bt.Program.kind] = t0:32
            mem64[stack + frame.src_prog + bt.Program.code_ptr] = ir_ptr
            mem64[stack + frame.src_prog + bt.Program.code_bytes] = ir_len
            t0:32 = 16
            mem32[stack + frame.src_prog + bt.Program.local_x] = t0:32
            mem32[stack + frame.src_prog + bt.Program.local_y] = t0:32
            t0:32 = 1
            mem32[stack + frame.src_prog + bt.Program.local_z] = t0:32
            mem32[stack + frame.src_prog + bt.Program.num_bufs] = nbufs:32

            addr_stack @a0, frame.rdesc
            a1 = shl.ResolveDesc.SIZE
            invoke bcore._zero
            addr_stack @t0, frame.src_prog
            mem64[stack + frame.rdesc + shl.ResolveDesc.prog] = t0
            t0 = mem64[comp + Compositor.scratch_ptr]
            mem64[stack + frame.rdesc + shl.ResolveDesc.scratch_code] = t0
            movi @t0, SCRATCH_LOWER_BYTES
            mem64[stack + frame.rdesc + shl.ResolveDesc.scratch_cap] = t0
            t0:32 = mem32[comp + Compositor.backend_kind]
            mem32[stack + frame.rdesc + shl.ResolveDesc.target_kind] = t0:32

            addr_stack @a0, frame.cdesc
            a1 = bt.ComputeDesc.SIZE
            invoke bcore._zero

            addr_stack @a0, frame.rdesc
            addr_stack @a1, frame.cdesc
            invoke shl.resolve_program
            if r0 ~= bt.Status.OK then
                goto .done
            end

            a0 := comp
            addr_stack @a1, frame.cdesc
            a2 := out_h
            invoke bf.new_compute
            .done:
        end
        ret
    end

// bf_open_best_device(comp: arg0, mem: arg1, mem_bytes: arg2, preferred_kind: arg3) -> Status.OK / -err
bf_open_best_device:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let comp @ abi.s0, mem_p @ abi.s1, mem_sz @ abi.s2, pref @ abi.s3
        let t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, locals(ddesc: bt.DeviceDesc), align 16
            if a0 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            comp := a0
            mem_p := a1
            mem_sz := a2
            pref:32 = a3:32

            // Zero caller Compositor struct BEFORE any fallible checks so bf_close_device is always safe
            a0 := comp
            a1 = Compositor.SIZE
            invoke bcore._zero

            if mem_p == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            movi @t0, MIN_DEVICE_MEM_BYTES
            if mem_sz <u t0 then
                r0 = bt.Status.OOM
                goto .done
            end
            movi @t0, SCRATCH_LOWER_BYTES
            mem_sz -= t0

            // Record tail scratch buffer for on-device ShaderIr lowering
            t0 := mem_p
            t0 += mem_sz
            mem64[comp + Compositor.scratch_ptr] = t0

            // Populate DeviceDesc
            addr_stack @a0, frame.ddesc
            a1 = bt.DeviceDesc.SIZE
            invoke bcore._zero
            mem32[stack + frame.ddesc + bt.DeviceDesc.kind] = pref:32
            t0:32 = bt.Power.HIGH
            mem32[stack + frame.ddesc + bt.DeviceDesc.power] = t0:32
            mem64[stack + frame.ddesc + bt.DeviceDesc.mem] = mem_p
            mem64[stack + frame.ddesc + bt.DeviceDesc.mem_bytes] = mem_sz

            // Open requested or best hardware GPU via std/bifrost/auto.asm
            a0 := comp
            addr_stack @a1, frame.ddesc
            invoke bfa.open
            if r0 ~= bt.Status.OK then
                if pref:32 == bt.BackendKind.AUTO then
                    // Explicit fallback to multi-core SIMD CPU
                    t0:32 = bt.BackendKind.CPU
                    mem32[stack + frame.ddesc + bt.DeviceDesc.kind] = t0:32
                    a0 := comp
                    addr_stack @a1, frame.ddesc
                    invoke bfa.open
                    if r0 ~= bt.Status.OK then
                        goto .done
                    end
                else
                    goto .done
                end
            end

            // Query capabilities; if AUTO landed on SIM, upgrade cleanly to multi-core CPU
            a0 := comp
            a1 := comp
            a1 += Compositor.caps
            invoke bf.caps
            if r0 ~= bt.Status.OK then
                goto .fail_close
            end

            t0:32 = mem32[comp + Compositor.caps + bt.Caps.kind]
            if pref:32 == bt.BackendKind.AUTO then
                if t0:32 == bt.BackendKind.SIM then
                    a0 := comp
                    invoke bf.close
                    addr_stack @a0, frame.ddesc
                    a1 = bt.DeviceDesc.SIZE
                    invoke bcore._zero
                    t0:32 = bt.BackendKind.CPU
                    mem32[stack + frame.ddesc + bt.DeviceDesc.kind] = t0:32
                    mem64[stack + frame.ddesc + bt.DeviceDesc.mem] = mem_p
                    mem64[stack + frame.ddesc + bt.DeviceDesc.mem_bytes] = mem_sz
                    a0 := comp
                    addr_stack @a1, frame.ddesc
                    invoke bfa.open
                    if r0 ~= bt.Status.OK then
                        goto .done
                    end
                    a0 := comp
                    a1 := comp
                    a1 += Compositor.caps
                    invoke bf.caps
                    if r0 ~= bt.Status.OK then
                        goto .fail_close
                    end
                    t0:32 = mem32[comp + Compositor.caps + bt.Caps.kind]
                end
            end

            mem32[comp + Compositor.backend_kind] = t0:32
            t1 = 0
            if t0:32 == bt.BackendKind.AMD then
                t1 = 1
            elseif t0:32 == bt.BackendKind.INTEL then
                t1 = 1
            elseif t0:32 == bt.BackendKind.NVIDIA then
                t1 = 1
            elseif t0:32 == bt.BackendKind.ADRENO then
                t1 = 1
            elseif t0:32 == bt.BackendKind.METAL then
                t1 = 1
            end
            mem32[comp + Compositor.is_hardware] = t1:32

            // Lower & compile all 3 portable ShaderIr compositor kernels
            a0 := comp
            addr.near @a1, ir_rounded_rect
            movi @a2, ir_rounded_rect_end - ir_rounded_rect
            a3 := comp
            a3 += Compositor.pipe_rect
            a4 = 2
            invoke _compile_ir_pipeline
            if r0 ~= bt.Status.OK then
                goto .fail_close
            end

            a0 := comp
            addr.near @a1, ir_blit_surface
            movi @a2, ir_blit_surface_end - ir_blit_surface
            a3 := comp
            a3 += Compositor.pipe_blit
            a4 = 3
            invoke _compile_ir_pipeline
            if r0 ~= bt.Status.OK then
                goto .fail_close
            end

            a0 := comp
            addr.near @a1, ir_present_epilogue
            movi @a2, ir_present_epilogue_end - ir_present_epilogue
            a3 := comp
            a3 += Compositor.pipe_present
            a4 = 3
            invoke _compile_ir_pipeline
            if r0 ~= bt.Status.OK then
                goto .fail_close
            end

            t0:32 = 1
            mem32[comp + Compositor.ready] = t0:32
            r0 = bt.Status.OK
            goto .done

            .fail_close:
            pref := r0
            a0 := comp
            invoke bf_close_device
            r0 := pref
            .done:
        end
        ret
    end

// bf_close_device(comp: arg0) -> Status.OK / -err
bf_close_device:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1
        let comp @ abi.s0, t0 @ abi.t0, r0 @ abi.ret0
        frame save abi.lr, abi.s0, align 16
            if a0 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            comp := a0
            t0 = mem64[comp + Compositor.pipe_rect]
            if t0 ~= 0 then
                a0 := comp
                a1 := t0
                invoke bf.free_pipeline
                t0 = 0
                mem64[comp + Compositor.pipe_rect] = t0
            end
            t0 = mem64[comp + Compositor.pipe_blit]
            if t0 ~= 0 then
                a0 := comp
                a1 := t0
                invoke bf.free_pipeline
                t0 = 0
                mem64[comp + Compositor.pipe_blit] = t0
            end
            t0 = mem64[comp + Compositor.pipe_present]
            if t0 ~= 0 then
                a0 := comp
                a1 := t0
                invoke bf.free_pipeline
                t0 = 0
                mem64[comp + Compositor.pipe_present] = t0
            end
            t0:32 = 0
            mem32[comp + Compositor.ready] = t0:32
            a0 := comp
            invoke bf.close
            .done:
        end
        ret
    end

// _dispatch_layer(cmd: arg0, comp: arg1, desc: arg2, pipe_handle: arg3, req_bufs: arg4) -> Status.OK / -err
_dispatch_layer:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let cmd @ abi.s0, comp @ abi.s1, desc @ abi.s2, pipe @ abi.s3, req_bufs @ abi.s4
        let t0 @ abi.t0, t1 @ abi.t1, r0 @ abi.ret0
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(disp: bt.Dispatch), align 16
            if a0 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            if a1 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            if a2 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            cmd := a0
            comp := a1
            desc := a2
            pipe := a3
            req_bufs:32 = a4:32

            t0:32 = mem32[comp + Compositor.ready]
            if t0:32 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            // Validate non-zero generational handle (upper 32 bits = gen)
            t0 := pipe
            t0 >>= 32
            if t0:32 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end

            // Zero-size damage rect -> clean, zero-work no-op; bound rw/rh <= 65536 to prevent grid overflow
            t0:32 = mem32[desc + LayerDispatch.rw]
            t1:32 = mem32[desc + LayerDispatch.rh]
            if t0:32 == 0 then
                r0 = bt.Status.OK
                goto .done
            end
            if t1:32 == 0 then
                r0 = bt.Status.OK
                goto .done
            end
            movi @a0, MAX_DISPATCH_DIM
            if t0:32 >u a0:32 then
                r0 = bt.Status.INVALID
                goto .done
            end
            if t1:32 >u a0:32 then
                r0 = bt.Status.INVALID
                goto .done
            end

            // Reject null buffer VAs before submitting to hardware compute rings / CPU workers
            t0 = mem64[desc + LayerDispatch.buf0_va]
            if t0 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            t0 = mem64[desc + LayerDispatch.buf1_va]
            if t0 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            if req_bufs:32 >=u 3 then
                t0 = mem64[desc + LayerDispatch.buf2_va]
                if t0 == 0 then
                    r0 = bt.Status.INVALID
                    goto .done
                end
            end

            addr_stack @a0, frame.disp
            a1 = bt.Dispatch.SIZE
            invoke bcore._zero

            mem64[stack + frame.disp + bt.Dispatch.pipeline] = pipe
            t0 = mem64[desc + LayerDispatch.buf0_va]
            mem64[stack + frame.disp + bt.Dispatch.buf_va + 0] = t0
            t0 = mem64[desc + LayerDispatch.buf1_va]
            mem64[stack + frame.disp + bt.Dispatch.buf_va + 8] = t0
            t0 = mem64[desc + LayerDispatch.buf2_va]
            mem64[stack + frame.disp + bt.Dispatch.buf_va + 16] = t0
            t0 = mem64[desc + LayerDispatch.buf3_va]
            mem64[stack + frame.disp + bt.Dispatch.buf_va + 24] = t0

            // Overflow-safe 64-bit ceil_div(rw, 16) and ceil_div(rh, 16)
            t0:32 = mem32[desc + LayerDispatch.rw]
            t0 += 15
            t0 >>= 4
            mem32[stack + frame.disp + bt.Dispatch.gx] = t0:32

            t0:32 = mem32[desc + LayerDispatch.rh]
            t0 += 15
            t0 >>= 4
            mem32[stack + frame.disp + bt.Dispatch.gy] = t0:32

            t0:32 = 1
            mem32[stack + frame.disp + bt.Dispatch.gz] = t0:32

            a0 := cmd
            addr_stack @a1, frame.disp
            invoke bf.dispatch
            .done:
        end
        ret
    end

// bf_dispatch_rounded_rect(cmd: arg0, comp: arg1, desc: arg2) -> Status.OK / -err
bf_dispatch_rounded_rect:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0
        frame save abi.lr, align 16
            if a1 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            a3 = mem64[a1 + Compositor.pipe_rect]
            a4 = 2
            invoke _dispatch_layer
            .done:
        end
        ret
    end

// bf_dispatch_blit_surface(cmd: arg0, comp: arg1, desc: arg2) -> Status.OK / -err
bf_dispatch_blit_surface:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0
        frame save abi.lr, align 16
            if a1 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            a3 = mem64[a1 + Compositor.pipe_blit]
            a4 = 3
            invoke _dispatch_layer
            .done:
        end
        ret
    end

// bf_dispatch_night_light(cmd: arg0, comp: arg1, desc: arg2) -> Status.OK / -err
bf_dispatch_night_light:
    do
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, r0 @ abi.ret0
        frame save abi.lr, align 16
            if a1 == 0 then
                r0 = bt.Status.INVALID
                goto .done
            end
            a3 = mem64[a1 + Compositor.pipe_present]
            a4 = 3
            invoke _dispatch_layer
            .done:
        end
        ret
    end

end
