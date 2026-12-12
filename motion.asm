// user/lib/gfx/motion.asm — Shared Motion, Easing & Smooth-Scrolling Primitives
// Dependencies: none (100% freestanding, zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import)
// Portable dual-arch (`sysv_x64` + `aapcs64`), 100% PIC.
// Regions: text (routines)

// ============================================================================
// Constants & Caller-Owned Structs
// ============================================================================

Q16_ONE               = 65536       // 1.0 in Q16.16
FRAME_NS              = 16000000    // 16 ms (~60 Hz)
SCROLL_HALF_LIFE_MS   = 45          // Crisp, deliberate smooth-scroll exponential decay
SCROLL_SETTLE_Q8      = 64          // 0.25 pt/unit snap threshold for 0% idle CPU settle
DURATION_FAST_MS      = 90
DURATION_STANDARD_MS  = 120
DURATION_EMPHASIS_MS  = 160
DURATION_WALLPAPER_MS = 220

APPEAR_MORPH_NS       = 160000000   // 160 ms theme/accent morph duration
SCROLLBAR_SETTLE_Q16  = 512         // Endpoint snap threshold for 0% idle CPU settle
SCROLLBAR_SHOW_HL_MS  = 35          // Crisp fade-in half-life (ms)
SCROLLBAR_HIDE_HL_MS  = 110         // Gentle fade-out half-life (ms)
SCROLLBAR_EXPAND_HL_MS = 45         // Hover/drag width expansion half-life (ms)
TWEEN_SEED_Q16        = 4096        // ~6% initial frame visibility on 0 -> 65536 open

// OverlayScrollbar flags
SB_FLAG_ACTIVE        = 1
SB_FLAG_DRAGGING      = 2

// Tween flags
TWEEN_FLAG_ACTIVE     = 1
TWEEN_FLAG_CLOSING    = 2

// Tween step result bitmask
TWEEN_STEP_CHANGED        = 1
TWEEN_STEP_FINISHED_CLOSE = 2
TWEEN_STEP_ACTIVE         = 4

// Smooth scroll state in Q24.8 fixed-point units (32 bytes, align 8)
struct SmoothScroller, layout=c
    pos_q8:    i32      // +0   current rendered position in Q24.8 (1/256 pt or 1/256 line)
    target_q8: i32      // +4   clamped destination in Q24.8
    min_q8:    i32      // +8   minimum bound in Q24.8
    max_q8:    i32      // +12  maximum bound in Q24.8
    active:    u32      // +16  1 while coasting, 0 when settled (0% idle CPU)
    _pad:      u32      // +20  0
    last_ns:   u64      // +24  monotonic timestamp of last step/impulse
end

assert SmoothScroller.SIZE      == 32
assert SmoothScroller.ALIGN     == 8
assert SmoothScroller.pos_q8    == 0
assert SmoothScroller.target_q8 == 4
assert SmoothScroller.min_q8    == 8
assert SmoothScroller.max_q8    == 12
assert SmoothScroller.active    == 16
assert SmoothScroller._pad      == 20
assert SmoothScroller.last_ns   == 24

// Stateless scrollbar geometry specification (32 bytes, align 4)
struct ScrollbarSpec, layout=c
    track_pos:    i32   // +0   track origin coordinate (px)
    track_len:    i32   // +4   track length (px)
    min_thumb:    i32   // +8   minimum thumb length (px)
    inverted:     u32   // +12  0 = normal (0 at top), nonzero = inverted (0 at bottom, e.g. Terminal)
    viewport_len: u32   // +16  visible viewport extent (same units as content_len)
    content_len:  u32   // +20  total scrollable content extent
    pos_q8:       i32   // +24  current scroll offset in Q24.8
    _pad:         u32   // +28  0
end

assert ScrollbarSpec.SIZE         == 32
assert ScrollbarSpec.ALIGN        == 4
assert ScrollbarSpec.track_pos    == 0
assert ScrollbarSpec.track_len    == 4
assert ScrollbarSpec.min_thumb    == 8
assert ScrollbarSpec.inverted     == 12
assert ScrollbarSpec.viewport_len == 16
assert ScrollbarSpec.content_len  == 20
assert ScrollbarSpec.pos_q8       == 24
assert ScrollbarSpec._pad         == 28

// Overlay scrollbar normalized animation state (32 bytes, align 8)
struct OverlayScrollbar, layout=c
    vis_q16:       u32  // +0   0..65536 activity/opacity blend
    expand_q16:    u32  // +4   0..65536 hover/drag width expansion
    drag_offset:   i32  // +8   pointer offset from thumb origin during drag
    flags:         u32  // +12  bit0 = active, bit1 = dragging
    hold_until_ns: u64  // +16  monotonic deadline before fade-out begins
    last_ns:       u64  // +24  monotonic timestamp of last step
end

assert OverlayScrollbar.SIZE          == 32
assert OverlayScrollbar.ALIGN         == 8
assert OverlayScrollbar.vis_q16       == 0
assert OverlayScrollbar.expand_q16    == 4
assert OverlayScrollbar.drag_offset   == 8
assert OverlayScrollbar.flags         == 12
assert OverlayScrollbar.hold_until_ns == 16
assert OverlayScrollbar.last_ns       == 24

// Ease-out-cubic Q16.16 scalar tween (32 bytes, align 8)
struct Tween, layout=c
    val_q16:    u32     // +0   current eased value (0..65536)
    from_q16:   u32     // +4   start value (0..65536)
    target_q16: u32     // +8   destination value (0..65536)
    flags:      u32     // +12  bit0 = active, bit1 = closing
    start_ns:   u64     // +16  monotonic start timestamp
    dur_ns:     u64     // +24  tween duration in nanoseconds
end

assert Tween.SIZE       == 32
assert Tween.ALIGN      == 8
assert Tween.val_q16    == 0
assert Tween.from_q16   == 4
assert Tween.target_q16 == 8
assert Tween.flags      == 12
assert Tween.start_ns   == 16
assert Tween.dur_ns     == 24

// Theme & accent appearance morph state (32 bytes, align 8)
struct AppearanceMorph, layout=c
    theme:        u32   // +0   target theme (0 = Light, 1 = Dark)
    prev_theme:   u32   // +4   previous theme during morph
    accent:       u32   // +8   target accent ID
    prev_accent:  u32   // +12  previous accent ID during morph
    progress_q16: u32   // +16  eased morph progress (0..65536)
    active:       u32   // +20  1 while morphing, 0 when settled
    start_ns:     u64   // +24  monotonic morph start timestamp
end

assert AppearanceMorph.SIZE         == 32
assert AppearanceMorph.ALIGN        == 8
assert AppearanceMorph.theme        == 0
assert AppearanceMorph.prev_theme   == 4
assert AppearanceMorph.accent       == 8
assert AppearanceMorph.prev_accent  == 12
assert AppearanceMorph.progress_q16 == 16
assert AppearanceMorph.active       == 20
assert AppearanceMorph.start_ns     == 24

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

// ease_out_cubic(t_q16: u32) -> eased_q16: u32 (0..65536)
// hydro: function ease_out_cubic(t_q16: u32): u32
contract ease_out_cubic
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// ease_in_out_cubic(t_q16: u32) -> eased_q16: u32 (0..65536)
// hydro: function ease_in_out_cubic(t_q16: u32): u32
contract ease_in_out_cubic
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// ease_out_quad(t_q16: u32) -> eased_q16: u32 (0..65536)
// hydro: function ease_out_quad(t_q16: u32): u32
contract ease_out_quad
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// progress_q16(elapsed_ns: u64, duration_ns: u64) -> t_q16: u32 (0..65536)
// hydro: function progress_q16(elapsed_ns: u64, duration_ns: u64): u32
contract progress_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, abi.t0, flags
    stack_max 0
    stack_net 0
end

// lerp_i32(start: i32, end: i32, t_q16: u32) -> value: i32
// hydro: function lerp_i32(start: i32, end: i32, t_q16: u32): i32
contract lerp_i32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

// lerp_u32(start: u32, end: u32, t_q16: u32) -> value: u32
// hydro: function lerp_u32(start: u32, end: u32, t_q16: u32): u32
contract lerp_u32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

// step_toward_q16(cur: i32, target: i32, dt_ms: u32, half_life_ms: u32) -> next: i32
// Frame-rate-independent exponential approach using pure-integer Q16.16 2^(-x).
// hydro: function step_toward_q16(cur: i32, target: i32, dt_ms: u32, half_life_ms: u32): i32
contract step_toward_q16
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scroller_init(s: *SmoothScroller, min_q8: i32, max_q8: i32)
// hydro: function scroller_init(s: *SmoothScroller, min_q8: i32, max_q8: i32)
contract scroller_init
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

// scroller_set_bounds(s: *SmoothScroller, min_q8: i32, max_q8: i32)
// hydro: function scroller_set_bounds(s: *SmoothScroller, min_q8: i32, max_q8: i32)
contract scroller_set_bounds
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scroller_impulse(s: *SmoothScroller, delta_q8: i32, now_ns: u64, reduce_motion: u32) -> active: u32
// hydro: function scroller_impulse(s: *SmoothScroller, delta_q8: i32, now_ns: u64, reduce_motion: u32): u32
contract scroller_impulse
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg1, abi.arg3, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scroller_jump(s: *SmoothScroller, pos_q8: i32)
// hydro: function scroller_jump(s: *SmoothScroller, pos_q8: i32)
contract scroller_jump
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scroller_step(s: *SmoothScroller, now_ns: u64) -> active: u32
// hydro: function scroller_step(s: *SmoothScroller, now_ns: u64): u32
contract scroller_step
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 32
    stack_net 0
end

// wheel_delta_q8(raw_dy: i32, units_per_notch: i32, min_step_q8: i32) -> delta_q8: i32
// hydro: function wheel_delta_q8(raw_dy: i32, units_per_notch: i32, min_step_q8: i32): i32
contract wheel_delta_q8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scrollbar_thumb(spec: *const ScrollbarSpec) -> (thumb_pos: i32, thumb_len: i32)
// hydro: function scrollbar_thumb(spec: *const ScrollbarSpec): (i32, i32)
contract scrollbar_thumb
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end

// scrollbar_drag_pos_q8(spec: *const ScrollbarSpec, pointer: i32, drag_offset: i32) -> pos_q8: i32
// hydro: function scrollbar_drag_pos_q8(spec: *const ScrollbarSpec, pointer: i32, drag_offset: i32): i32
contract scrollbar_drag_pos_q8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 96
    stack_net 0
end

// scrollbar_init(sb: *OverlayScrollbar)
// hydro: function scrollbar_init(sb: *OverlayScrollbar)
contract scrollbar_init
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// scrollbar_wake(sb: *OverlayScrollbar, now_ns: u64, hold_ns: u64)
// hydro: function scrollbar_wake(sb: *OverlayScrollbar, now_ns: u64, hold_ns: u64)
contract scrollbar_wake
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scrollbar_step(sb: *OverlayScrollbar, hovered: u32, dragging: u32, coasting: u32, now_ns: u64, reduce_motion: u32) -> active: u32
// hydro: function scrollbar_step(sb: *OverlayScrollbar, hovered: u32, dragging: u32, coasting: u32, now_ns: u64, reduce_motion: u32): u32
contract scrollbar_step
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

// tween_init(tw: *Tween, initial_q16: u32)
// hydro: function tween_init(tw: *Tween, initial_q16: u32)
contract tween_init
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.arg1, abi.t0, flags
    stack_max 0
    stack_net 0
end

// tween_set(tw: *Tween, target_q16: u32, dur_ns: u64, now_ns: u64, reduce_motion: u32)
// hydro: function tween_set(tw: *Tween, target_q16: u32, dur_ns: u64, now_ns: u64, reduce_motion: u32)
contract tween_set
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg1, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// tween_snap(tw: *Tween)
// hydro: function tween_snap(tw: *Tween)
contract tween_snap
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// tween_step(tw: *Tween, now_ns: u64, reduce_motion: u32) -> mask: u32
// hydro: function tween_step(tw: *Tween, now_ns: u64, reduce_motion: u32): u32
contract tween_step
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret1, abi.t0, abi.t1, flags
    stack_max 48
    stack_net 0
end

// tween_alpha_u8(tw: *const Tween) -> alpha_u8: u32
// hydro: function tween_alpha_u8(tw: *const Tween): u32
contract tween_alpha_u8
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// appear_init(m: *AppearanceMorph, theme: u32, accent: u32)
// hydro: function appear_init(m: *AppearanceMorph, theme: u32, accent: u32)
contract appear_init
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// appear_set(m: *AppearanceMorph, new_theme: u32, new_accent: u32, now_ns: u64, reduce_motion: u32) -> changed: u32
// hydro: function appear_set(m: *AppearanceMorph, new_theme: u32, new_accent: u32, now_ns: u64, reduce_motion: u32): u32
contract appear_set
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg1, abi.arg2, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// appear_step(m: *AppearanceMorph, now_ns: u64, reduce_motion: u32) -> changed: u32
// hydro: function appear_step(m: *AppearanceMorph, now_ns: u64, reduce_motion: u32): u32
contract appear_step
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret1, abi.t0, abi.t1, flags
    stack_max 32
    stack_net 0
end

// appear_snap(m: *AppearanceMorph)
// hydro: function appear_snap(m: *AppearanceMorph)
contract appear_snap
    inputs    abi.arg0
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// appear_theme_dark_q16(m: *const AppearanceMorph) -> dark_q16: u32
// hydro: function appear_theme_dark_q16(m: *const AppearanceMorph): u32
contract appear_theme_dark_q16
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// ease_out_cubic(t_q16: u32) -> eased_q16: u32
ease_out_cubic:
    do
        let t @ abi.arg0
        let res @ abi.ret0
        let inv @ abi.t0, inv2 @ abi.t1

        t:32 := t:32
        movi @inv, Q16_ONE
        if t >=u inv then
            res := inv
            ret
        end

        inv -= t
        inv2 := inv
        inv2 *= inv
        inv2 >>= 16
        inv2 *= inv
        inv2 >>= 16

        movi @res, Q16_ONE
        res -= inv2
        ret
    end

// ease_in_out_cubic(t_q16: u32) -> eased_q16: u32
ease_in_out_cubic:
    do
        let t @ abi.arg0
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t:32 := t:32
        movi @t0, Q16_ONE
        if t >=u t0 then
            res := t0
            ret
        end

        movi @t1, 32768
        if t <u t1 then
            // 4 * t^3 in Q16.16 = (((t * t) >> 16) * t) >> 14
            t0 := t
            t0 *= t
            t0 >>= 16
            t0 *= t
            t0 >>= 14
            res := t0
            ret
        end

        // inv = 65536 - t; return 65536 - ((((inv * inv) >> 16) * inv) >> 14)
        t0 -= t
        t1 := t0
        t1 *= t0
        t1 >>= 16
        t1 *= t0
        t1 >>= 14
        movi @res, Q16_ONE
        res -= t1
        ret
    end

// ease_out_quad(t_q16: u32) -> eased_q16: u32
ease_out_quad:
    do
        let t @ abi.arg0
        let res @ abi.ret0
        let inv @ abi.t0, inv2 @ abi.t1

        t:32 := t:32
        movi @inv, Q16_ONE
        if t >=u inv then
            res := inv
            ret
        end

        inv -= t
        inv2 := inv
        inv2 *= inv
        inv2 >>= 16

        movi @res, Q16_ONE
        res -= inv2
        ret
    end

// progress_q16(elapsed_ns: u64, duration_ns: u64) -> t_q16: u32
progress_q16:
    do
        let elapsed @ abi.arg0, dur @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0

        if dur == 0 then
            movi @res, Q16_ONE
            ret
        end
        if elapsed >=u dur then
            movi @res, Q16_ONE
            ret
        end

        // Prevent overflow on (elapsed << 16) when duration_ns > 0x0000FFFFFFFFFFFF
        t0 := dur
        t0 >>= 48
        if t0 ~= 0 then
            elapsed >>= 16
            dur >>= 16
        end

        elapsed <<= 16
        if_arch aarch64
            udiv @res, @elapsed, @dur
        elseif_arch x86_64
            mov @res, @elapsed
            xor edx, edx
            div @dur
        end

        movi @t0, Q16_ONE
        if res >u t0 then
            res := t0
        end
        ret
    end

// lerp_i32(start: i32, end: i32, t_q16: u32) -> value: i32
lerp_i32:
    do
        let start_v @ abi.arg0, end_v @ abi.arg1, t @ abi.arg2
        let res @ abi.ret0
        let lim @ abi.t0

        start_v <<= 32
        start_v >>>= 32
        end_v <<= 32
        end_v >>>= 32
        t:32 := t:32

        movi @lim, Q16_ONE
        if t >u lim then
            t := lim
        end

        end_v -= start_v
        end_v *= t
        end_v >>>= 16
        res := start_v
        res += end_v
        ret
    end

// lerp_u32(start: u32, end: u32, t_q16: u32) -> value: u32
lerp_u32:
    do
        let start_v @ abi.arg0, end_v @ abi.arg1, t @ abi.arg2
        let res @ abi.ret0
        let lim @ abi.t0

        start_v:32 := start_v:32
        end_v:32 := end_v:32
        t:32 := t:32

        movi @lim, Q16_ONE
        if t >u lim then
            t := lim
        end

        end_v -= start_v
        end_v *= t
        end_v >>>= 16
        res := start_v
        res += end_v
        res:32 := res:32
        ret
    end

// step_toward_q16(cur: i32, target: i32, dt_ms: u32, half_life_ms: u32) -> next: i32
step_toward_q16:
    do
        let cur_in @ abi.arg0, tgt_in @ abi.arg1, dt_in @ abi.arg2, hl_in @ abi.arg3
        let cur_r @ abi.arg4, tgt_r @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Sign-extend i32 cur/target and zero-extend u32 dt_ms/half_life_ms into safe regs
        cur_r := cur_in
        cur_r <<= 32
        cur_r >>>= 32

        tgt_r := tgt_in
        tgt_r <<= 32
        tgt_r >>>= 32

        if cur_r == tgt_r then
            res := tgt_r
            ret
        end

        t0:32 := dt_in:32
        t1:32 := hl_in:32

        if t1 == 0 then
            res := tgt_r
            ret
        end
        if t0 == 0 then
            res := cur_r
            ret
        end

        // If dt_ms >= half_life_ms * 12, decay < 2^-12 -> snap to target
        cur_in := t1
        tgt_in = 12
        cur_in *= tgt_in
        if t0 >=u cur_in then
            res := tgt_r
            ret
        end

        // x_q16 = (dt_ms << 16) / half_life_ms
        cur_in := t0
        cur_in <<= 16
        if_arch aarch64
            udiv @cur_in, @cur_in, @t1
        elseif_arch x86_64
            mov rax, @cur_in
            xor edx, edx
            div @t1
            mov @cur_in, rax
        end

        // Split x_q16 into integer part n (in hl_in == rcx on x86_64) and fractional f (in tgt_in)
        hl_in := cur_in
        hl_in >>= 16
        tgt_in := cur_in
        tgt_in &= 0xFFFF

        // Degree-3 Taylor for 2^(-f) in Q16.16:
        //   decay = 65536 - ((f*45426)>>16) + ((f2*15743)>>16) - ((f3*3638)>>16)
        t0 := tgt_in
        t0 *= tgt_in
        t0 >>= 16           // f2
        t1 := t0
        t1 *= tgt_in
        t1 >>= 16           // f3

        movi @dt_in, 45426
        tgt_in *= dt_in
        tgt_in >>= 16       // term1

        movi @dt_in, 15743
        t0 *= dt_in
        t0 >>= 16           // term2

        movi @dt_in, 3638
        t1 *= dt_in
        t1 >>= 16           // term3

        movi @cur_in, Q16_ONE
        cur_in -= tgt_in
        cur_in += t0
        cur_in -= t1

        // decay_q16 = decay >> n (note: hl_in @ abi.arg3 == rcx on sysv_x64)
        if_arch aarch64
            lsr @cur_in, @cur_in, @hl_in
        elseif_arch x86_64
            shr @cur_in, cl
        end

        // alpha_q16 = 65536 - decay_q16
        movi @t0, Q16_ONE
        t0 -= cur_in

        // delta = ((target - cur) * alpha_q16) >>> 16; ensure at least +/-1 progress
        tgt_in := tgt_r
        tgt_in -= cur_r
        cur_in := tgt_in
        cur_in *= t0
        cur_in >>>= 16
        if cur_in == 0 then
            if tgt_in >s 0 then
                cur_in = 1
            else
                cur_in = -1
            end
        end

        cur_in += cur_r
        res := cur_in
        ret
    end

// scroller_init(s: *SmoothScroller, min_q8: i32, max_q8: i32)
scroller_init:
    do
        let s @ abi.arg0, min_v @ abi.arg1, max_v @ abi.arg2
        let zero @ abi.t0

        if s == 0 then
            ret
        end

        min_v <<= 32
        min_v >>>= 32
        max_v <<= 32
        max_v >>>= 32
        if max_v <s min_v then
            max_v := min_v
        end

        mem32[s + SmoothScroller.pos_q8] = min_v:32
        mem32[s + SmoothScroller.target_q8] = min_v:32
        mem32[s + SmoothScroller.min_q8] = min_v:32
        mem32[s + SmoothScroller.max_q8] = max_v:32
        zero = 0
        mem32[s + SmoothScroller.active] = zero:32
        mem32[s + SmoothScroller._pad] = zero:32
        mem64[s + SmoothScroller.last_ns] = zero
        ret
    end

// scroller_set_bounds(s: *SmoothScroller, min_q8: i32, max_q8: i32)
scroller_set_bounds:
    do
        let s @ abi.arg0, min_v @ abi.arg1, max_v @ abi.arg2
        let pos @ abi.t0, tgt @ abi.t1

        if s == 0 then
            ret
        end

        min_v <<= 32
        min_v >>>= 32
        max_v <<= 32
        max_v >>>= 32
        if max_v <s min_v then
            max_v := min_v
        end

        mem32[s + SmoothScroller.min_q8] = min_v:32
        mem32[s + SmoothScroller.max_q8] = max_v:32

        pos:32 = mem32[s + SmoothScroller.pos_q8]
        pos <<= 32
        pos >>>= 32
        if pos <s min_v then
            pos := min_v
        elseif pos >s max_v then
            pos := max_v
        end
        mem32[s + SmoothScroller.pos_q8] = pos:32

        tgt:32 = mem32[s + SmoothScroller.target_q8]
        tgt <<= 32
        tgt >>>= 32
        if tgt <s min_v then
            tgt := min_v
        elseif tgt >s max_v then
            tgt := max_v
        end
        mem32[s + SmoothScroller.target_q8] = tgt:32

        if pos == tgt then
            pos = 0
            mem32[s + SmoothScroller.active] = pos:32
        end
        ret
    end

// scroller_impulse(s: *SmoothScroller, delta_q8: i32, now_ns: u64, reduce_motion: u32) -> active: u32
scroller_impulse:
    do
        let s @ abi.arg0, delta @ abi.arg1, now_ns @ abi.arg2, reduce @ abi.arg3
        let res @ abi.ret0
        let tgt @ abi.t0, bound @ abi.t1

        if s == 0 then
            res = 0
            ret
        end

        delta <<= 32
        delta >>>= 32
        reduce:32 := reduce:32

        tgt:32 = mem32[s + SmoothScroller.target_q8]
        tgt <<= 32
        tgt >>>= 32
        tgt += delta

        bound:32 = mem32[s + SmoothScroller.min_q8]
        bound <<= 32
        bound >>>= 32
        if tgt <s bound then
            tgt := bound
        end

        bound:32 = mem32[s + SmoothScroller.max_q8]
        bound <<= 32
        bound >>>= 32
        if tgt >s bound then
            tgt := bound
        end

        mem32[s + SmoothScroller.target_q8] = tgt:32

        if reduce ~= 0 then
            mem32[s + SmoothScroller.pos_q8] = tgt:32
            bound = 0
            mem32[s + SmoothScroller.active] = bound:32
            res = 0
            ret
        end

        bound:32 = mem32[s + SmoothScroller.active]
        if bound == 0 then
            mem64[s + SmoothScroller.last_ns] = now_ns
        end

        bound:32 = mem32[s + SmoothScroller.pos_q8]
        bound <<= 32
        bound >>>= 32
        if bound ~= tgt then
            tgt = 1
        else
            tgt = 0
        end
        mem32[s + SmoothScroller.active] = tgt:32
        res := tgt
        ret
    end

// scroller_jump(s: *SmoothScroller, pos_q8: i32)
scroller_jump:
    do
        let s @ abi.arg0, pos @ abi.arg1
        let min_v @ abi.t0, max_v @ abi.t1

        if s == 0 then
            ret
        end

        pos <<= 32
        pos >>>= 32

        min_v:32 = mem32[s + SmoothScroller.min_q8]
        min_v <<= 32
        min_v >>>= 32
        if pos <s min_v then
            pos := min_v
        end

        max_v:32 = mem32[s + SmoothScroller.max_q8]
        max_v <<= 32
        max_v >>>= 32
        if pos >s max_v then
            pos := max_v
        end

        mem32[s + SmoothScroller.pos_q8] = pos:32
        mem32[s + SmoothScroller.target_q8] = pos:32
        min_v = 0
        mem32[s + SmoothScroller.active] = min_v:32
        ret
    end

// scroller_step(s: *SmoothScroller, now_ns: u64) -> active: u32
scroller_step:
    do
        let s_in @ abi.arg0, now_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if s_in == 0 then
            res = 0
            ret
        end

        t0:32 = mem32[s_in + SmoothScroller.active]
        if t0 == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, align 16
            let s @ abi.s0, tgt @ abi.s1

            s := s_in
            t0 = mem64[s + SmoothScroller.last_ns]
            mem64[s + SmoothScroller.last_ns] = now_in

            // Compute dt_ms clamped to [1, 100] if now_ns > last_ns, else 16 if last_ns == 0, else 1
            if t0 == 0 then
                a2 = 16
            elseif now_in >u t0 then
                a0 := now_in
                a0 -= t0
                movi @t1, 1000000
                if_arch aarch64
                    udiv @a2, @a0, @t1
                elseif_arch x86_64
                    mov rax, @a0
                    xor edx, edx
                    div @t1
                    mov @a2, rax
                end
                if a2 <u 1 then
                    a2 = 1
                elseif a2 >u 100 then
                    a2 = 100
                end
            else
                a2 = 1
            end

            tgt:32 = mem32[s + SmoothScroller.target_q8]
            tgt <<= 32
            tgt >>>= 32

            a0:32 = mem32[s + SmoothScroller.pos_q8]
            a1 := tgt
            a3 = SCROLL_HALF_LIFE_MS
            invoke step_toward_q16

            // Snap to target when within SCROLL_SETTLE_Q8 so idle CPU returns to 0%
            t0 := res
            t0 -= tgt
            if t0 <s 0 then
                t0 = -t0
            end
            if t0 <=u SCROLL_SETTLE_Q8 then
                mem32[s + SmoothScroller.pos_q8] = tgt:32
                res = 0
            else
                mem32[s + SmoothScroller.pos_q8] = res:32
                res = 1
            end
            mem32[s + SmoothScroller.active] = res:32
        end
        ret
    end

// wheel_delta_q8(raw_dy: i32, units_per_notch: i32, min_step_q8: i32) -> delta_q8: i32
wheel_delta_q8:
    do
        let dy @ abi.arg0, upn @ abi.arg1, min_in @ abi.arg2
        let min_v @ abi.arg3
        let res @ abi.ret0
        let neg @ abi.t0, denom @ abi.t1

        dy <<= 32
        dy >>>= 32
        upn <<= 32
        upn >>>= 32
        min_v := min_in
        min_v <<= 32
        min_v >>>= 32

        if dy == 0 then
            res = 0
            ret
        end
        if upn <=s 0 then
            res = 0
            ret
        end

        neg = 0
        if dy <s 0 then
            neg = 1
            dy = -dy
        end

        // mag = (|raw_dy| * units_per_notch * 256) / 120 (64-bit unsigned intermediate)
        dy *= upn
        dy <<= 8
        denom = 120
        if_arch aarch64
            udiv @res, @dy, @denom
        elseif_arch x86_64
            mov @res, @dy
            xor edx, edx
            div @denom
        end

        if min_v >s 0 then
            if res <u min_v then
                res := min_v
            end
        end

        if neg ~= 0 then
            res = -res
        end
        res <<= 32
        res >>>= 32
        ret
    end

// scrollbar_thumb(spec: *const ScrollbarSpec) -> (ret0=thumb_pos: i32, ret1=thumb_len: i32)
scrollbar_thumb:
    do
        let spec_in @ abi.arg0
        let res0 @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            res0 = 0
            res1 = 0
            ret
        end

        frame save abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let track_pos @ abi.s0, track_len @ abi.s1, travel @ abi.s2, thumb_len @ abi.s3
            let vp @ abi.arg1, ct @ abi.arg3, pos_v @ abi.arg4, inv_f @ abi.arg5

            track_pos:32 = mem32[spec_in + ScrollbarSpec.track_pos]
            track_pos <<= 32
            track_pos >>>= 32

            track_len:32 = mem32[spec_in + ScrollbarSpec.track_len]
            track_len <<= 32
            track_len >>>= 32

            vp:32 = mem32[spec_in + ScrollbarSpec.viewport_len]
            ct:32 = mem32[spec_in + ScrollbarSpec.content_len]

            if track_len <=s 0 then
                res0 := track_pos
                res1 = 0
                goto .done
            end
            if vp == 0 then
                res0 := track_pos
                res1 = 0
                goto .done
            end
            if ct <=u vp then
                res0 := track_pos
                res1 = 0
                goto .done
            end

            // thumb_len = clamp((track_len * viewport_len) / content_len, min_thumb, track_len)
            t0 := track_len
            t0 *= vp
            if_arch aarch64
                udiv @thumb_len, @t0, @ct
            elseif_arch x86_64
                mov rax, @t0
                xor edx, edx
                div @ct
                mov @thumb_len, rax
            end

            t0:32 = mem32[spec_in + ScrollbarSpec.min_thumb]
            t0 <<= 32
            t0 >>>= 32
            if t0 >s 0 then
                if thumb_len <s t0 then
                    thumb_len := t0
                end
            end
            if thumb_len >s track_len then
                thumb_len := track_len
            end

            travel := track_len
            travel -= thumb_len

            // max_scroll_q8 = (content_len - viewport_len) << 8 (64-bit)
            ct -= vp
            ct <<= 8

            pos_v:32 = mem32[spec_in + ScrollbarSpec.pos_q8]
            pos_v <<= 32
            pos_v >>>= 32
            if pos_v <s 0 then
                pos_v = 0
            elseif pos_v >u ct then
                pos_v := ct
            end

            // off = (clamped_pos_q8 * travel) / max_scroll_q8
            if travel == 0 then
                t1 = 0
            elseif ct == 0 then
                t1 = 0
            else
                t0 := pos_v
                t0 *= travel
                if_arch aarch64
                    udiv @t1, @t0, @ct
                elseif_arch x86_64
                    mov rax, @t0
                    xor edx, edx
                    div @ct
                    mov @t1, rax
                end
            end

            inv_f:32 = mem32[spec_in + ScrollbarSpec.inverted]
            res0 := track_pos
            if inv_f ~= 0 then
                res0 += travel
                res0 -= t1
            else
                res0 += t1
            end
            res0 <<= 32
            res0 >>>= 32
            res1 := thumb_len
            res1 <<= 32
            res1 >>>= 32
        .done:
        end
        ret
    end

// scrollbar_drag_pos_q8(spec: *const ScrollbarSpec, pointer: i32, drag_offset: i32) -> pos_q8: i32
scrollbar_drag_pos_q8:
    do
        let spec_in @ abi.arg0, ptr_in @ abi.arg1, off_in @ abi.arg2
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if spec_in == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            let spec @ abi.s0, ptr_v @ abi.s1, drag_off @ abi.s2

            spec := spec_in
            ptr_v := ptr_in
            ptr_v <<= 32
            ptr_v >>>= 32
            drag_off := off_in
            drag_off <<= 32
            drag_off >>>= 32

            invoke scrollbar_thumb
            // res1 == thumb_len
            if res1 <=s 0 then
                res = 0
                goto .done
            end

            t0:32 = mem32[spec + ScrollbarSpec.track_len]
            t0 <<= 32
            t0 >>>= 32
            t0 -= res1                  // travel = track_len - thumb_len
            if t0 <=s 0 then
                res = 0
                goto .done
            end

            // rel = clamp(pointer - drag_offset - track_pos, 0, travel)
            t1:32 = mem32[spec + ScrollbarSpec.track_pos]
            t1 <<= 32
            t1 >>>= 32
            ptr_v -= drag_off
            ptr_v -= t1
            if ptr_v <s 0 then
                ptr_v = 0
            elseif ptr_v >s t0 then
                ptr_v := t0
            end

            t1:32 = mem32[spec + ScrollbarSpec.inverted]
            if t1 ~= 0 then
                t1 := t0
                t1 -= ptr_v
                ptr_v := t1
            end

            // max_scroll_q8 = (content_len - viewport_len) << 8
            let ct @ abi.arg1, vp @ abi.arg3
            ct:32 = mem32[spec + ScrollbarSpec.content_len]
            vp:32 = mem32[spec + ScrollbarSpec.viewport_len]
            if ct <=u vp then
                res = 0
                goto .done
            end
            ct -= vp
            ct <<= 8

            // pos_q8 = (rel * max_scroll_q8) / travel (divisor t0 is safe on x86_64: r10)
            ct *= ptr_v
            if_arch aarch64
                udiv @res, @ct, @t0
            elseif_arch x86_64
                mov @res, @ct
                xor edx, edx
                div @t0
            end
            movi @t1, 0x7FFFFFFF
            if res >u t1 then
                res := t1
            end
        .done:
        end
        ret
    end

// scrollbar_init(sb: *OverlayScrollbar)
scrollbar_init:
    do
        let sb @ abi.arg0
        let zero @ abi.t0

        if sb == 0 then
            ret
        end
        zero = 0
        mem64[sb + 0] = zero
        mem64[sb + 8] = zero
        mem64[sb + 16] = zero
        mem64[sb + 24] = zero
        ret
    end

// scrollbar_wake(sb: *OverlayScrollbar, now_ns: u64, hold_ns: u64)
scrollbar_wake:
    do
        let sb @ abi.arg0, now_ns @ abi.arg1, hold_ns @ abi.arg2
        let t0 @ abi.t0, t1 @ abi.t1

        if sb == 0 then
            ret
        end

        t0 := now_ns
        t0 += hold_ns
        mem64[sb + OverlayScrollbar.hold_until_ns] = t0

        t1:32 = mem32[sb + OverlayScrollbar.flags]
        t0 := t1
        t0 &= SB_FLAG_ACTIVE
        if t0 == 0 then
            mem64[sb + OverlayScrollbar.last_ns] = now_ns
        end
        t1 |= SB_FLAG_ACTIVE
        mem32[sb + OverlayScrollbar.flags] = t1:32
        ret
    end

// scrollbar_step(sb: *OverlayScrollbar, hovered: u32, dragging: u32, coasting: u32, now_ns: u64, reduce_motion: u32) -> active: u32
scrollbar_step:
    do
        let sb_in @ abi.arg0, hov_in @ abi.arg1, drg_in @ abi.arg2, cst_in @ abi.arg3
        let now_in @ abi.arg4, red_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if sb_in == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let sb @ abi.s0, dt_ms @ abi.s1, want_vis @ abi.s2, want_exp @ abi.s3, holding @ abi.s4, flags_r @ abi.s5

            sb := sb_in
            hov_in:32 := hov_in:32
            drg_in:32 := drg_in:32
            cst_in:32 := cst_in:32
            red_in:32 := red_in:32

            // Update dragging bit (bit1) in flags_r
            flags_r:32 = mem32[sb + OverlayScrollbar.flags]
            if drg_in ~= 0 then
                flags_r |= SB_FLAG_DRAGGING
            else
                movi @t0, 0xFFFFFFFD
                flags_r &= t0
            end

            // Check hold timer: holding = 1 iff hold_until_ns != 0 && now_ns < hold_until_ns
            holding = 0
            t0 = mem64[sb + OverlayScrollbar.hold_until_ns]
            if t0 ~= 0 then
                if now_in <u t0 then
                    holding = 1
                else
                    t1 = 0
                    mem64[sb + OverlayScrollbar.hold_until_ns] = t1
                end
            end

            // Target normalized channels (0..65536)
            want_vis = 0
            t0 := hov_in
            t0 |= drg_in
            t0 |= cst_in
            t0 |= holding
            if t0 ~= 0 then
                movi @want_vis, Q16_ONE
            end

            want_exp = 0
            t0 := hov_in
            t0 |= drg_in
            if t0 ~= 0 then
                movi @want_exp, Q16_ONE
            end

            // Compute dt_ms clamped to [1, 100] and update last_ns
            t0 = mem64[sb + OverlayScrollbar.last_ns]
            mem64[sb + OverlayScrollbar.last_ns] = now_in
            if t0 == 0 then
                dt_ms = 16
            elseif now_in >u t0 then
                a0 := now_in
                a0 -= t0
                movi @t1, 1000000
                if_arch aarch64
                    udiv @dt_ms, @a0, @t1
                elseif_arch x86_64
                    mov rax, @a0
                    xor edx, edx
                    div @t1
                    mov @dt_ms, rax
                end
                if dt_ms <u 1 then
                    dt_ms = 1
                elseif dt_ms >u 100 then
                    dt_ms = 100
                end
            else
                dt_ms = 1
            end

            if red_in ~= 0 then
                mem32[sb + OverlayScrollbar.vis_q16] = want_vis:32
                mem32[sb + OverlayScrollbar.expand_q16] = want_exp:32
            else
                // Step vis_q16 toward want_vis
                a0:32 = mem32[sb + OverlayScrollbar.vis_q16]
                if a0 ~= want_vis then
                    a1 := want_vis
                    a2 := dt_ms
                    if want_vis >u a0 then
                        a3 = SCROLLBAR_SHOW_HL_MS
                    else
                        a3 = SCROLLBAR_HIDE_HL_MS
                    end
                    invoke step_toward_q16
                    t0 := res
                    t0 -= want_vis
                    if t0 <s 0 then
                        t0 = -t0
                    end
                    if t0 <=u SCROLLBAR_SETTLE_Q16 then
                        res := want_vis
                    end
                    mem32[sb + OverlayScrollbar.vis_q16] = res:32
                end

                // Step expand_q16 toward want_exp
                a0:32 = mem32[sb + OverlayScrollbar.expand_q16]
                if a0 ~= want_exp then
                    a1 := want_exp
                    a2 := dt_ms
                    a3 = SCROLLBAR_EXPAND_HL_MS
                    invoke step_toward_q16
                    t0 := res
                    t0 -= want_exp
                    if t0 <s 0 then
                        t0 = -t0
                    end
                    if t0 <=u SCROLLBAR_SETTLE_Q16 then
                        res := want_exp
                    end
                    mem32[sb + OverlayScrollbar.expand_q16] = res:32
                end
            end

            // Still active iff holding OR either channel has not yet reached target
            res = 0
            if holding ~= 0 then
                res = 1
            else
                t0:32 = mem32[sb + OverlayScrollbar.vis_q16]
                if t0 ~= want_vis then
                    res = 1
                else
                    t1:32 = mem32[sb + OverlayScrollbar.expand_q16]
                    if t1 ~= want_exp then
                        res = 1
                    end
                end
            end

            if res ~= 0 then
                flags_r |= SB_FLAG_ACTIVE
            else
                movi @t0, 0xFFFFFFFE
                flags_r &= t0
            end
            mem32[sb + OverlayScrollbar.flags] = flags_r:32
        end
        ret
    end

// tween_init(tw: *Tween, initial_q16: u32)
tween_init:
    do
        let tw @ abi.arg0, init_v @ abi.arg1
        let t0 @ abi.t0

        if tw == 0 then
            ret
        end
        init_v:32 := init_v:32
        movi @t0, Q16_ONE
        if init_v >u t0 then
            init_v := t0
        end

        mem32[tw + Tween.val_q16] = init_v:32
        mem32[tw + Tween.from_q16] = init_v:32
        mem32[tw + Tween.target_q16] = init_v:32
        t0 = 0
        mem32[tw + Tween.flags] = t0:32
        mem64[tw + Tween.start_ns] = t0
        mem64[tw + Tween.dur_ns] = t0
        ret
    end

// tween_set(tw: *Tween, target_q16: u32, dur_ns: u64, now_ns: u64, reduce_motion: u32)
tween_set:
    do
        let tw @ abi.arg0, tgt @ abi.arg1, dur @ abi.arg2, now_ns @ abi.arg3, red @ abi.arg4
        let t0 @ abi.t0, t1 @ abi.t1

        if tw == 0 then
            ret
        end
        tgt:32 := tgt:32
        red:32 := red:32
        movi @t0, Q16_ONE
        if tgt >u t0 then
            tgt := t0
        end

        // Snap immediately when reduce_motion != 0, dur_ns == 0, now_ns == 0, or already at target
        t1:32 = mem32[tw + Tween.val_q16]
        if red ~= 0 then
            goto .snap
        end
        if dur == 0 then
            goto .snap
        end
        if now_ns == 0 then
            goto .snap
        end
        if t1 == tgt then
            goto .snap
        end

        mem32[tw + Tween.from_q16] = t1:32
        mem32[tw + Tween.target_q16] = tgt:32
        mem64[tw + Tween.start_ns] = now_ns
        mem64[tw + Tween.dur_ns] = dur

        t0 = TWEEN_FLAG_ACTIVE
        if tgt == 0 then
            t0 |= TWEEN_FLAG_CLOSING
        end
        mem32[tw + Tween.flags] = t0:32

        // Seed ~6% initial frame visibility on 0 -> 65536 open
        if t1 == 0 then
            movi @t0, Q16_ONE
            if tgt == t0 then
                movi @t0, TWEEN_SEED_Q16
                mem32[tw + Tween.val_q16] = t0:32
            end
        end
        ret

    .snap:
        mem32[tw + Tween.val_q16] = tgt:32
        mem32[tw + Tween.from_q16] = tgt:32
        mem32[tw + Tween.target_q16] = tgt:32
        t0 = 0
        mem32[tw + Tween.flags] = t0:32
        mem64[tw + Tween.start_ns] = t0
        mem64[tw + Tween.dur_ns] = t0
        ret
    end

// tween_snap(tw: *Tween)
tween_snap:
    do
        let tw @ abi.arg0
        let t0 @ abi.t0

        if tw == 0 then
            ret
        end
        t0:32 = mem32[tw + Tween.target_q16]
        mem32[tw + Tween.val_q16] = t0:32
        mem32[tw + Tween.from_q16] = t0:32
        t0 = 0
        mem32[tw + Tween.flags] = t0:32
        mem64[tw + Tween.start_ns] = t0
        mem64[tw + Tween.dur_ns] = t0
        ret
    end

// tween_step(tw: *Tween, now_ns: u64, reduce_motion: u32) -> mask: u32
// Returns bitmask: bit0 = changed, bit1 = finished_close, bit2 = still_active
tween_step:
    do
        let tw_in @ abi.arg0, now_in @ abi.arg1, red_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if tw_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[tw_in + Tween.flags]
        t1 := t0
        t1 &= TWEEN_FLAG_ACTIVE
        if t1 == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
            let tw @ abi.s0, old_val @ abi.s1, was_close @ abi.s2

            tw := tw_in
            old_val:32 = mem32[tw + Tween.val_q16]
            was_close := t0
            was_close &= TWEEN_FLAG_CLOSING
            red_in:32 := red_in:32

            t1 = mem64[tw + Tween.dur_ns]
            if red_in ~= 0 then
                goto .finish
            end
            if t1 == 0 then
                goto .finish
            end

            t0 = mem64[tw + Tween.start_ns]
            if now_in >u t0 then
                a0 := now_in
                a0 -= t0
            else
                a0 = 0
            end
            a1 := t1

            if a0 >=u a1 then
                goto .finish
            end

            // Compute eased value via ease_out_cubic(progress_q16(elapsed, dur))
            invoke progress_q16
            a0 := res
            invoke ease_out_cubic
            a2 := res
            a0:32 = mem32[tw + Tween.from_q16]
            a1:32 = mem32[tw + Tween.target_q16]
            invoke lerp_u32

            // Never regress below the initial open seed on a 0-ns first step
            t0:32 = mem32[tw + Tween.from_q16]
            if t0 == 0 then
                t1:32 = mem32[tw + Tween.target_q16]
                movi @a1, Q16_ONE
                if t1 == a1 then
                    movi @a1, TWEEN_SEED_Q16
                    if res <u a1 then
                        res := a1
                    end
                end
            end

            mem32[tw + Tween.val_q16] = res:32
            t0 = TWEEN_STEP_ACTIVE
            if res ~= old_val then
                t0 |= TWEEN_STEP_CHANGED
            end
            res := t0
            goto .done

        .finish:
            t1:32 = mem32[tw + Tween.target_q16]
            mem32[tw + Tween.val_q16] = t1:32
            mem32[tw + Tween.from_q16] = t1:32
            t0 = 0
            mem32[tw + Tween.flags] = t0:32
            mem64[tw + Tween.start_ns] = t0
            mem64[tw + Tween.dur_ns] = t0

            res = 0
            if t1 ~= old_val then
                res |= TWEEN_STEP_CHANGED
            end
            if was_close ~= 0 then
                res |= TWEEN_STEP_FINISHED_CLOSE
            end
        .done:
        end
        ret
    end

// tween_alpha_u8(tw: *const Tween) -> alpha_u8: u32
tween_alpha_u8:
    do
        let tw @ abi.arg0
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if tw == 0 then
            res = 0
            ret
        end
        res:32 = mem32[tw + Tween.val_q16]
        t0 = 255
        res *= t0
        movi @t1, 32768
        res += t1
        res >>= 16
        if res >u 255 then
            res = 255
        end
        ret
    end

// appear_init(m: *AppearanceMorph, theme: u32, accent: u32)
appear_init:
    do
        let m @ abi.arg0, theme @ abi.arg1, accent @ abi.arg2
        let t0 @ abi.t0

        if m == 0 then
            ret
        end
        mem32[m + AppearanceMorph.theme] = theme:32
        mem32[m + AppearanceMorph.prev_theme] = theme:32
        mem32[m + AppearanceMorph.accent] = accent:32
        mem32[m + AppearanceMorph.prev_accent] = accent:32
        movi @t0, Q16_ONE
        mem32[m + AppearanceMorph.progress_q16] = t0:32
        t0 = 0
        mem32[m + AppearanceMorph.active] = t0:32
        mem64[m + AppearanceMorph.start_ns] = t0
        ret
    end

// appear_set(m: *AppearanceMorph, new_theme: u32, new_accent: u32, now_ns: u64, reduce_motion: u32) -> changed: u32
appear_set:
    do
        let m @ abi.arg0, nt @ abi.arg1, na @ abi.arg2, now_ns @ abi.arg3, red @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if m == 0 then
            res = 0
            ret
        end
        nt:32 := nt:32
        na:32 := na:32
        red:32 := red:32

        // No-op when unchanged: never abort an in-flight morph!
        t0:32 = mem32[m + AppearanceMorph.theme]
        t1:32 = mem32[m + AppearanceMorph.accent]
        if nt == t0 then
            if na == t1 then
                res = 0
                ret
            end
        end

        if red ~= 0 then
            goto .snap
        end
        if now_ns == 0 then
            goto .snap
        end

        mem32[m + AppearanceMorph.prev_theme] = t0:32
        mem32[m + AppearanceMorph.prev_accent] = t1:32
        mem32[m + AppearanceMorph.theme] = nt:32
        mem32[m + AppearanceMorph.accent] = na:32
        movi @t0, TWEEN_SEED_Q16
        mem32[m + AppearanceMorph.progress_q16] = t0:32
        t0 = 1
        mem32[m + AppearanceMorph.active] = t0:32
        mem64[m + AppearanceMorph.start_ns] = now_ns
        res = 1
        ret

    .snap:
        mem32[m + AppearanceMorph.theme] = nt:32
        mem32[m + AppearanceMorph.prev_theme] = nt:32
        mem32[m + AppearanceMorph.accent] = na:32
        mem32[m + AppearanceMorph.prev_accent] = na:32
        movi @t0, Q16_ONE
        mem32[m + AppearanceMorph.progress_q16] = t0:32
        t0 = 0
        mem32[m + AppearanceMorph.active] = t0:32
        mem64[m + AppearanceMorph.start_ns] = t0
        res = 1
        ret
    end

// appear_step(m: *AppearanceMorph, now_ns: u64, reduce_motion: u32) -> changed: u32
appear_step:
    do
        let m_in @ abi.arg0, now_in @ abi.arg1, red_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if m_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[m_in + AppearanceMorph.active]
        if t0 == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, align 16
            let m @ abi.s0, old_prog @ abi.s1

            m := m_in
            old_prog:32 = mem32[m + AppearanceMorph.progress_q16]
            red_in:32 := red_in:32

            if red_in ~= 0 then
                goto .finish
            end

            t0 = mem64[m + AppearanceMorph.start_ns]
            if now_in >u t0 then
                a0 := now_in
                a0 -= t0
            else
                a0 = 0
            end

            movi @a1, APPEAR_MORPH_NS
            if a0 >=u a1 then
                goto .finish
            end

            invoke progress_q16
            a0 := res
            invoke ease_out_cubic
            movi @t0, TWEEN_SEED_Q16
            if res <u t0 then
                res := t0
            end
            mem32[m + AppearanceMorph.progress_q16] = res:32
            if res ~= old_prog then
                res = 1
            else
                res = 0
            end
            goto .done

        .finish:
            t0:32 = mem32[m + AppearanceMorph.theme]
            mem32[m + AppearanceMorph.prev_theme] = t0:32
            t0:32 = mem32[m + AppearanceMorph.accent]
            mem32[m + AppearanceMorph.prev_accent] = t0:32
            movi @t0, Q16_ONE
            mem32[m + AppearanceMorph.progress_q16] = t0:32
            t0 = 0
            mem32[m + AppearanceMorph.active] = t0:32
            res = 1
        .done:
        end
        ret
    end

// appear_snap(m: *AppearanceMorph)
appear_snap:
    do
        let m @ abi.arg0
        let t0 @ abi.t0

        if m == 0 then
            ret
        end
        t0:32 = mem32[m + AppearanceMorph.theme]
        mem32[m + AppearanceMorph.prev_theme] = t0:32
        t0:32 = mem32[m + AppearanceMorph.accent]
        mem32[m + AppearanceMorph.prev_accent] = t0:32
        movi @t0, Q16_ONE
        mem32[m + AppearanceMorph.progress_q16] = t0:32
        t0 = 0
        mem32[m + AppearanceMorph.active] = t0:32
        mem64[m + AppearanceMorph.start_ns] = t0
        ret
    end

// appear_theme_dark_q16(m: *const AppearanceMorph) -> dark_q16: u32
appear_theme_dark_q16:
    do
        let m @ abi.arg0
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if m == 0 then
            res = 0
            ret
        end

        t0:32 = mem32[m + AppearanceMorph.theme]
        if t0 ~= 0 then
            t0 = 1
        end
        t1:32 = mem32[m + AppearanceMorph.active]
        if t1 == 0 then
            if t0 ~= 0 then
                movi @res, Q16_ONE
            else
                res = 0
            end
            ret
        end

        t1:32 = mem32[m + AppearanceMorph.prev_theme]
        if t1 ~= 0 then
            t1 = 1
        end
        if t0 == t1 then
            if t0 ~= 0 then
                movi @res, Q16_ONE
            else
                res = 0
            end
            ret
        end

        res:32 = mem32[m + AppearanceMorph.progress_q16]
        movi @t1, Q16_ONE
        if res >u t1 then
            res := t1
        end
        if t0 == 0 then
            // Dark -> Light: 65536 - progress_q16
            t1 -= res
            res := t1
        end
        ret
    end

end
