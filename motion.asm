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

end
