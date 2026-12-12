// user/lib/gfx/math.asm — Pure Dual-Arch Fixed-Point, Retina Scaling & Integer Trig Math
// Dependencies: none (100% freestanding, zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import)
// Portable dual-arch (`sysv_x64` + `aapcs64`), 100% PIC.
// Regions: rodata (LUTs), text (routines)

// ============================================================================
// Constants
// ============================================================================

SCALE_ONE   = 65536                 // 1.0 in Q16.16 Retina scale
FIXED_ONE   = 65536                 // 1.0 in Q32.16 signed i64 fixed-point
FIXED_HALF  = 32768                 // 0.5 in Q32.16

FIXED_MAX   = 0x00007FFFFFFFFFFF    //  2^47 - 1 (VEX v1 Spec 13 §5 signed 48-bit Q32.16 max)
FIXED_MIN   = -0x0000800000000000   // -2^47     (VEX v1 Spec 13 §5 signed 48-bit Q32.16 min)

DEG_90_Q16  = 5898240               //  90 * 65536
DEG_180_Q16 = 11796480              // 180 * 65536
DEG_270_Q16 = 17694720              // 270 * 65536
DEG_360_Q16 = 23592960              // 360 * 65536

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

// divide_unsigned_32(num: u32, den: u32) -> quot: u32 (0 if den == 0)
// hydro: function divide_unsigned_32(num: u32, den: u32): u32
contract divide_unsigned_32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, flags
    stack_max 0
    stack_net 0
end

// divide_signed_32(num: i32, den: i32) -> quot: i32 (sign-extended; 0 if den == 0)
// hydro: function divide_signed_32(num: i32, den: i32): i32
contract divide_signed_32
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// divide_unsigned_64(num: u64, den: u64) -> quot: u64 (0 if den == 0)
// hydro: function divide_unsigned_64(num: u64, den: u64): u64
contract divide_unsigned_64
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.ret1, flags
    stack_max 0
    stack_net 0
end

// divide_signed_64(num: i64, den: i64) -> quot: i64 (0 if den == 0; INT64_MIN/-1 -> INT64_MIN)
// hydro: function divide_signed_64(num: i64, den: i64): i64
contract divide_signed_64
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// isqrt_32(n: u32) -> root: u32 (floor(sqrt(n)))
// hydro: function isqrt_32(n: u32): u32
contract isqrt_32
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

// isqrt_64(n: u64) -> root: u64 (floor(sqrt(n)))
// hydro: function isqrt_64(n: u64): u64
contract isqrt_64
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, flags
    stack_max 0
    stack_net 0
end

// scale_q16(value: i32, scale_q16: u32) -> px: i32 (rounded half-up, symmetric negatives)
// hydro: function scale_q16(value: i32, scale_q16: u32): i32
contract scale_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// scale_q16_min1(value: i32, scale_q16: u32) -> px: i32 (clamped >= 1)
// hydro: function scale_q16_min1(value: i32, scale_q16: u32): i32
contract scale_q16_min1
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// text_scale_q16(scale_q16: u32, text_scale: u32) -> eff_scale_q16: u32
// Applies system text scale preset (0=100%, 1=115%, >=2=130%) to Q16.16 display scale.
// hydro: function text_scale_q16(scale_q16: u32, text_scale: u32): u32
contract text_scale_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// pt_to_ppem_q6(pt: u32, eff_scale_q16: u32) -> ppem_q6: u32
// Converts logical point size + Q16.16 scale to Q26.6 ppem: ((pt * sc) + 512) >> 10.
// hydro: function pt_to_ppem_q6(pt: u32, eff_scale_q16: u32): u32
contract pt_to_ppem_q6
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.t0, flags
    stack_max 0
    stack_net 0
end

// px_to_pt_q8(px: i32, scale_q16: u32) -> pt_q8: i32 (rounded Q24.8 points)
// hydro: function px_to_pt_q8(px: i32, scale_q16: u32): i32
contract px_to_pt_q8
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// px_to_pt(px: i32, scale_q16: u32) -> pt: i32 (rounded integer points)
// hydro: function px_to_pt(px: i32, scale_q16: u32): i32
contract px_to_pt
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// fixed_mul_q16(a: i64, b: i64) -> (result: i64, overflow: u64)
// Exact 128-bit signed (a * b + round) >> 16; overflow=1 if outside [-2^47, 2^47 - 1].
// hydro: function fixed_mul_q16(a: i64, b: i64): (i64, u64)
contract fixed_mul_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// fixed_div_q16(a: i64, b: i64) -> (result: i64, overflow: u64)
// Exact 128-bit signed ((a << 16) + round) / b; overflow=1 on b==0 or outside [-2^47, 2^47 - 1].
// hydro: function fixed_div_q16(a: i64, b: i64): (i64, u64)
contract fixed_div_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// sine_degrees_q16(deg_q16: i64) -> sin_q16: i64 (error <= 2/65536 across full i64 range)
// hydro: function sine_degrees_q16(deg_q16: i64): i64
contract sine_degrees_q16
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// cosine_degrees_q16(deg_q16: i64) -> cos_q16: i64
// hydro: function cosine_degrees_q16(deg_q16: i64): i64
contract cosine_degrees_q16
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// atan2_degrees_q16(dy: i64, dx: i64) -> deg_q16: i64 in [0, 360*65536) (clockwise, y-down)
// hydro: function atan2_degrees_q16(dy: i64, dx: i64): i64
contract atan2_degrees_q16
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 80
    stack_net 0
end

// read_le16_u(ptr: *const u8, off: u64) -> u32
// hydro: function read_le16_u(ptr: *const u8, off: u64): u32
contract read_le16_u
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// read_le16_s(ptr: *const u8, off: u64) -> i32 (sign-extended to i64)
// hydro: function read_le16_s(ptr: *const u8, off: u64): i32
contract read_le16_s
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// read_le32_u(ptr: *const u8, off: u64) -> u32
// hydro: function read_le32_u(ptr: *const u8, off: u64): u32
contract read_le32_u
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// shift_left_var_64(val: u64, shift: u64) -> u64 (val << (shift & 63))
// hydro: function shift_left_var_64(val: u64, shift: u64): u64
contract shift_left_var_64
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg3, flags
    stack_max 0
    stack_net 0
end

// shift_arith_right_var_64(val: i64, shift: u64) -> i64 (val >>> (shift & 63))
// hydro: function shift_arith_right_var_64(val: i64, shift: u64): i64
contract shift_arith_right_var_64
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg3, flags
    stack_max 0
    stack_net 0
end

// ============================================================================
// Read-Only Lookup Tables (region rodata)
// ============================================================================

region rodata, align=8

// Quarter-wave sine table: round(sin(deg) * 65536) for deg = 0..90 (91 entries)
sin_quarter_q16:
    dword 0, 1144, 2287, 3430, 4572, 5712, 6850, 7987
    dword 9121, 10252, 11380, 12505, 13626, 14742, 15855, 16962
    dword 18064, 19161, 20252, 21336, 22415, 23486, 24550, 25607
    dword 26656, 27697, 28729, 29753, 30767, 31772, 32768, 33754
    dword 34729, 35693, 36647, 37590, 38521, 39441, 40348, 41243
    dword 42126, 42995, 43852, 44695, 45525, 46341, 47143, 47930
    dword 48703, 49461, 50203, 50931, 51643, 52339, 53020, 53684
    dword 54332, 54963, 55578, 56175, 56756, 57319, 57865, 58393
    dword 58903, 59396, 59870, 60326, 60764, 61183, 61584, 61966
    dword 62328, 62672, 62997, 63303, 63589, 63856, 64104, 64332
    dword 64540, 64729, 64898, 65048, 65177, 65287, 65376, 65446
    dword 65496, 65526, 65536
assert $ - sin_quarter_q16 == 91 * 4

// CORDIC arctangent table in Q20 degrees: round(atan(2^-i) * (180/pi) * 2^20) for i = 0..23
cordic_atan_q20:
    dword 47185920, 27855475, 14718068, 7471121, 3750058, 1876857
    dword 938658, 469357, 234682, 117342, 58671, 29335
    dword 14668, 7334, 3667, 1833, 917, 458
    dword 229, 115, 57, 29, 14, 7
assert $ - cordic_atan_q20 == 24 * 4

end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// divide_unsigned_32(num: u32, den: u32) -> quot: u32
divide_unsigned_32:
    do
        let num @ abi.arg0, den @ abi.arg1
        let q @ abi.ret0

        num:32 := num:32
        den:32 := den:32
        if den == 0 then
            q = 0
            ret
        end
        if_arch aarch64
            udiv @q:32, @num:32, @den:32
        elseif_arch x86_64
            mov @q:32, @num:32
            xor edx, edx
            div @den:32
        end
        ret
    end

// divide_signed_32(num: i32, den: i32) -> quot: i32 (sign-extended to i64)
divide_signed_32:
    do
        let num @ abi.arg0, den @ abi.arg1
        let q @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Sign-extend i32 inputs to i64
        num <<= 32
        num >>>= 32
        den <<= 32
        den >>>= 32

        if den == 0 then
            q = 0
            ret
        end

        // Guard INT32_MIN / -1 so x86_64 and aarch64 both return INT32_MIN without trapping
        t0 = den
        t0 += 1
        if t0 == 0 then
            movi @t0, -0x80000000
            if num == t0 then
                q = t0
                ret
            end
        end

        if_arch aarch64
            sdiv @q, @num, @den
        elseif_arch x86_64
            mov @q, @num
            cqo
            idiv @den
        end
        ret
    end

// divide_unsigned_64(num: u64, den: u64) -> quot: u64
divide_unsigned_64:
    do
        let num @ abi.arg0, den @ abi.arg1
        let q @ abi.ret0

        if den == 0 then
            q = 0
            ret
        end
        if_arch aarch64
            udiv @q, @num, @den
        elseif_arch x86_64
            mov @q, @num
            xor edx, edx
            div @den
        end
        ret
    end

// divide_signed_64(num: i64, den: i64) -> quot: i64
divide_signed_64:
    do
        let num @ abi.arg0, den @ abi.arg1
        let q @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if den == 0 then
            q = 0
            ret
        end

        t0 = den
        t0 += 1
        if t0 == 0 then
            t1 = 1
            t1 <<= 63
            if num == t1 then
                q = t1
                ret
            end
        end

        if_arch aarch64
            sdiv @q, @num, @den
        elseif_arch x86_64
            mov @q, @num
            cqo
            idiv @den
        end
        ret
    end

// isqrt_32(n: u32) -> root: u32 (exact floor(sqrt(n)))
isqrt_32:
    do
        let rem @ abi.arg0, bit @ abi.arg1, tmp @ abi.arg2
        let root @ abi.ret0
        let acc @ abi.t0

        rem:32 := rem:32
        movi @bit, 0x40000000
        while bit >u rem do
            bit >>= 2
        end
        acc = 0
        while bit ~= 0 do
            tmp := acc
            tmp += bit
            if rem >=u tmp then
                rem -= tmp
                acc >>= 1
                acc += bit
            else
                acc >>= 1
            end
            bit >>= 2
        end
        root := acc
        ret
    end

// isqrt_64(n: u64) -> root: u64 (exact floor(sqrt(n)))
isqrt_64:
    do
        let rem @ abi.arg0, bit @ abi.arg1, tmp @ abi.arg2
        let root @ abi.ret0
        let acc @ abi.t0

        movi @bit, 0x4000000000000000
        while bit >u rem do
            bit >>= 2
        end
        acc = 0
        while bit ~= 0 do
            tmp := acc
            tmp += bit
            if rem >=u tmp then
                rem -= tmp
                acc >>= 1
                acc += bit
            else
                acc >>= 1
            end
            bit >>= 2
        end
        root := acc
        ret
    end

// scale_q16(value: i32, scale_q16: u32) -> px: i32 (rounded half-up, symmetric for negatives)
scale_q16:
    do
        let val @ abi.arg0, sc @ abi.arg1
        let res @ abi.ret0
        let neg @ abi.t0, mag @ abi.t1

        // Sign-extend val (i32) and zero-extend sc (u32)
        val <<= 32
        val >>>= 32
        sc:32 := sc:32

        neg = 0
        if val <s 0 then
            neg = 1
            val = -val
        end

        mag := val
        mag *= sc
        movi @val, FIXED_HALF
        mag += val
        mag >>= 16

        if neg ~= 0 then
            mag = -mag
        end
        res := mag
        ret
    end

// scale_q16_min1(value: i32, scale_q16: u32) -> px: i32 (clamped >= 1)
scale_q16_min1:
    do
        let val @ abi.arg0, sc @ abi.arg1
        let res @ abi.ret0
        let neg @ abi.t0, mag @ abi.t1

        val <<= 32
        val >>>= 32
        sc:32 := sc:32

        if val <=s 0 then
            res = 1
            ret
        end

        mag := val
        mag *= sc
        movi @val, FIXED_HALF
        mag += val
        mag >>= 16
        if mag <s 1 then
            mag = 1
        end
        res := mag
        ret
    end

// text_scale_q16(scale_q16: u32, text_scale: u32) -> eff_scale_q16: u32
// Presets: 0 = 100%, 1 = 115%, >=2 = 130% (rounded half-up).
text_scale_q16:
    do
        let sc @ abi.arg0, ts @ abi.arg1
        let res @ abi.ret0
        let mult @ abi.t0, den @ abi.t1

        sc:32 := sc:32
        ts:32 := ts:32
        if sc == 0 then
            movi @sc, SCALE_ONE
        end
        if ts == 0 then
            res := sc
            ret
        elseif ts == 1 then
            mult = 115
        else
            mult = 130
        end

        sc *= mult
        sc += 50
        den = 100
        if_arch aarch64
            udiv @res, @sc, @den
        elseif_arch x86_64
            mov @res, @sc
            xor edx, edx
            div @den
        end
        ret
    end

// pt_to_ppem_q6(pt: u32, eff_scale_q16: u32) -> ppem_q6: u32
pt_to_ppem_q6:
    do
        let pt @ abi.arg0, sc @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0

        pt:32 := pt:32
        sc:32 := sc:32
        if sc == 0 then
            movi @sc, SCALE_ONE
        end
        t0 := pt
        t0 *= sc
        t0 += 512
        t0 >>= 10
        res := t0
        ret
    end

// px_to_pt_q8(px: i32, scale_q16: u32) -> pt_q8: i32
px_to_pt_q8:
    do
        let px @ abi.arg0, sc @ abi.arg1
        let res @ abi.ret0
        let neg @ abi.t0, num @ abi.t1

        px <<= 32
        px >>>= 32
        sc:32 := sc:32
        if sc == 0 then
            res = 0
            ret
        end

        neg = 0
        if px <s 0 then
            neg = 1
            px = -px
        end

        num := px
        num <<= 24
        px := sc
        px >>= 1
        num += px

        if_arch aarch64
            udiv @res, @num, @sc
        elseif_arch x86_64
            mov @res, @num
            xor edx, edx
            div @sc
        end

        if neg ~= 0 then
            res = -res
        end
        ret
    end

// px_to_pt(px: i32, scale_q16: u32) -> pt: i32
px_to_pt:
    do
        let px @ abi.arg0, sc @ abi.arg1
        let res @ abi.ret0
        let neg @ abi.t0, num @ abi.t1

        px <<= 32
        px >>>= 32
        sc:32 := sc:32
        if sc == 0 then
            res = 0
            ret
        end

        neg = 0
        if px <s 0 then
            neg = 1
            px = -px
        end

        num := px
        num <<= 16
        px := sc
        px >>= 1
        num += px

        if_arch aarch64
            udiv @res, @num, @sc
        elseif_arch x86_64
            mov @res, @num
            xor edx, edx
            div @sc
        end

        if neg ~= 0 then
            res = -res
        end
        ret
    end

// fixed_mul_q16(a: i64, b: i64) -> (result: i64, overflow: u64)
fixed_mul_q16:
    do
        let a @ abi.arg0, b @ abi.arg1
        let sign @ abi.arg2, lim @ abi.arg3
        let r_val @ abi.ret0, r_ovf @ abi.ret1
        let lo @ abi.t0, hi @ abi.t1

        if a == 0 then
            r_val = 0
            r_ovf = 0
            ret
        end
        if b == 0 then
            r_val = 0
            r_ovf = 0
            ret
        end

        sign = 0
        if a <s 0 then
            sign ~= 1
            a = -a
        end
        if b <s 0 then
            sign ~= 1
            b = -b
        end

        // Exact unsigned 64x64 -> 128-bit product in (hi, lo)
        if_arch aarch64
            mul   @lo, @a, @b
            umulh @hi, @a, @b
        elseif_arch x86_64
            // Note: abi.arg2 is rdx on x86_64, so save sign in @lim temporarily!
            mov @lim, @sign
            mov rax, @a
            mul @b
            mov @lo, rax
            mov @hi, rdx
            mov @sign, @lim
        end

        // Add symmetric rounding half (+32768) with carry into hi
        movi @lim, FIXED_HALF
        lo += lim
        if lo <u lim then
            hi += 1
        end

        // Any nonzero hi means (hi<<48)|(lo>>16) >= 2^48 > 2^47 -> definite overflow
        if hi ~= 0 then
            r_val = 0
            r_ovf = 1
            ret
        end

        lo >>= 16
        if sign == 0 then
            movi @lim, FIXED_MAX
            if lo >u lim then
                r_val = 0
                r_ovf = 1
                ret
            end
            r_val := lo
            r_ovf = 0
            ret
        else
            movi @lim, 0x0000800000000000
            if lo >u lim then
                r_val = 0
                r_ovf = 1
                ret
            end
            lo = -lo
            r_val := lo
            r_ovf = 0
            ret
        end
    end

// fixed_div_q16(a: i64, b: i64) -> (result: i64, overflow: u64)
fixed_div_q16:
    do
        let a @ abi.arg0, b @ abi.arg1
        let n_hi @ abi.arg2, n_lo @ abi.arg3
        let sign @ abi.arg4, quot @ abi.arg5
        let r_val @ abi.ret0, r_ovf @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if b == 0 then
            r_val = 0
            r_ovf = 1
            ret
        end
        if a == 0 then
            r_val = 0
            r_ovf = 0
            ret
        end

        sign = 0
        if a <s 0 then
            sign ~= 1
            a = -a
        end
        if b <s 0 then
            sign ~= 1
            b = -b
        end

        // Build 128-bit numerator: (a << 16) + (b >> 1)
        n_hi := a
        n_hi >>= 48
        n_lo := a
        n_lo <<= 16
        t0 := b
        t0 >>= 1
        n_lo += t0
        if n_lo <u t0 then
            n_hi += 1
        end

        // If n_hi >= b, quotient >= 2^64 -> definite overflow
        if n_hi >=u b then
            r_val = 0
            r_ovf = 1
            ret
        end

        if n_hi == 0 then
            if_arch x86_64
                xor edx, edx
                mov rax, @n_lo
                div @b
                mov @quot, rax
            elseif_arch aarch64
                udiv @quot, @n_lo, @b
            end
        else
            // Exact 128/64 unsigned restoring division (n_hi < b guaranteed; rare path for |a| >= 2^48)
            quot = 0
            t0 = 64
            while t0 ~= 0 do
                t1 := n_hi
                t1 >>= 63
                n_hi <<= 1
                a := n_lo
                a >>= 63
                n_hi |= a
                n_lo <<= 1
                quot <<= 1
                if t1 ~= 0 then
                    n_hi -= b
                    quot |= 1
                elseif n_hi >=u b then
                    n_hi -= b
                    quot |= 1
                end
                t0 -= 1
            end
        end

        if sign == 0 then
            movi @t0, FIXED_MAX
            if quot >u t0 then
                r_val = 0
                r_ovf = 1
                ret
            end
            r_val := quot
            r_ovf = 0
            ret
        else
            movi @t0, 0x0000800000000000
            if quot >u t0 then
                r_val = 0
                r_ovf = 1
                ret
            end
            quot = -quot
            r_val := quot
            r_ovf = 0
            ret
        end
    end

// sine_degrees_q16(deg_q16: i64) -> sin_q16: i64
// Quadrant reduction + 91-entry quarter-wave Q16 LUT + linear interpolation + quadratic
// curvature correction (proven max error <= 1.45 / 65536 across full 360 deg range).
sine_degrees_q16:
    do
        let deg @ abi.arg0, neg @ abi.arg1, idx @ abi.arg2, frac @ abi.arg3, tbl @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Reduce deg modulo 360*65536 into [0, DEG_360_Q16)
        movi @t0, DEG_360_Q16
        if_arch aarch64
            sdiv @t1, @deg, @t0
            msub @deg, @t1, @t0, @deg
        elseif_arch x86_64
            mov rax, @deg
            cqo
            idiv @t0
            mov @deg, rdx
        end
        if deg <s 0 then
            deg += t0
        end

        // Quadrant fold: [0, 360) -> [0, 90] with sign
        neg = 0
        movi @t0, DEG_180_Q16
        if deg >=s t0 then
            deg -= t0
            neg = 1
        end
        movi @t1, DEG_90_Q16
        if deg >s t1 then
            t0 -= deg
            deg := t0
        end

        idx := deg
        idx >>= 16
        if idx >=u 90 then
            movi @t0, FIXED_ONE
        else
            frac := deg
            frac &= 0xFFFF
            addr @tbl, sin_quarter_q16
            t0:32 = mem32[tbl + idx * 4]
            idx += 1
            t1:32 = mem32[tbl + idx * 4]

            // Linear interpolation: y_lin = y0 + ((y1 - y0) * frac + 32768) >> 16
            t1 -= t0
            t1 *= frac
            movi @idx, FIXED_HALF
            t1 += idx
            t1 >>= 16
            t0 += t1

            // Quadratic curvature correction: corr = (frac*(65536 - frac) >> 16) * y_lin * 10 >> 32
            if frac ~= 0 then
                movi @t1, FIXED_ONE
                t1 -= frac
                t1 *= frac
                t1 >>= 16
                t1 *= t0
                idx = 10
                t1 *= idx
                movi @idx, 0x80000000
                t1 += idx
                t1 >>= 32
                t0 += t1
                movi @idx, FIXED_ONE
                if t0 >u idx then
                    t0 := idx
                end
            end
        end

        if neg ~= 0 then
            t0 = -t0
        end
        res := t0
        ret
    end

// cosine_degrees_q16(deg_q16: i64) -> cos_q16: i64
cosine_degrees_q16:
    do
        let deg @ abi.arg0, t0 @ abi.t0
        movi @t0, DEG_90_Q16
        deg += t0
        tail_invoke sine_degrees_q16
    end

// atan2_degrees_q16(dy: i64, dx: i64) -> deg_q16: i64 in [0, 360*65536) (clockwise, y-down)
atan2_degrees_q16:
    do
        let dy_in @ abi.arg0, dx_in @ abi.arg1
        let x @ abi.arg2, y @ abi.arg4, z @ abi.arg5
        let shift @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if dy_in == 0 then
            if dx_in <s 0 then
                movi @res, DEG_180_Q16
            else
                res = 0
            end
            ret
        end
        if dx_in == 0 then
            if dy_in >s 0 then
                movi @res, DEG_90_Q16
            else
                movi @res, DEG_270_Q16
            end
            ret
        end

        frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(sign_x: u64, sign_y: u64, swapped: u64), align 16
            let tbl @ abi.s0, lim_hi @ abi.s1, lim_lo @ abi.s2, ang @ abi.s3

            t0 = 0
            if dx_in <s 0 then
                t0 = 1
                dx_in = -dx_in
            end
            mem64[stack + frame.sign_x] = t0

            t0 = 0
            if dy_in <s 0 then
                t0 = 1
                dy_in = -dy_in
            end
            mem64[stack + frame.sign_y] = t0

            // Map into first octant: 0 <= y <= x
            if dy_in >u dx_in then
                t0 = 1
                mem64[stack + frame.swapped] = t0
                x := dy_in
                y := dx_in
            else
                t0 = 0
                mem64[stack + frame.swapped] = t0
                x := dx_in
                y := dy_in
            end

            if y == x then
                movi @ang, 2949120      // 45 * 65536
            else
                // Normalize (x, y) so x is in [2^29, 2^30) for full precision without overflow
                movi @lim_hi, 0x40000000
                movi @lim_lo, 0x20000000
                while x >=u lim_hi do
                    x >>= 1
                    y >>= 1
                end
                while x <u lim_lo do
                    x <<= 1
                    y <<= 1
                end

                // 24-iteration CORDIC vectoring mode in Q20 degrees
                addr @tbl, cordic_atan_q20
                z = 0
                shift = 0
                while shift <u 24 do
                    // t0 = y >>> shift, t1 = x >>> shift (note: shift @ abi.arg3 == rcx on x86_64)
                    t0 := y
                    t1 := x
                    if_arch aarch64
                        asr @t0, @t0, @shift
                        asr @t1, @t1, @shift
                    elseif_arch x86_64
                        sar @t0, cl
                        sar @t1, cl
                    end

                    ang:32 = mem32[tbl + shift * 4]
                    if y >=s 0 then
                        x += t0
                        y -= t1
                        z += ang
                    else
                        x -= t0
                        y += t1
                        z -= ang
                    end
                    shift += 1
                end

                // Round Q20 -> Q16 degrees
                if z <s 0 then
                    z = 0
                end
                z += 8
                z >>= 4
                ang := z
            end

            // Reconstruct first quadrant [0, 90 deg]
            t0 = mem64[stack + frame.swapped]
            if t0 ~= 0 then
                movi @t1, DEG_90_Q16
                t1 -= ang
                ang := t1
            end

            // Reconstruct full circle [0, 360 deg) clockwise in y-down space
            t0 = mem64[stack + frame.sign_x]
            t1 = mem64[stack + frame.sign_y]
            if t0 == 0 then
                if t1 ~= 0 then
                    // dx > 0, dy < 0 -> (270, 360)
                    if ang ~= 0 then
                        movi @t0, DEG_360_Q16
                        t0 -= ang
                        ang := t0
                    end
                end
            else
                movi @t0, DEG_180_Q16
                if t1 == 0 then
                    // dx < 0, dy > 0 -> (90, 180)
                    t0 -= ang
                    ang := t0
                else
                    // dx < 0, dy < 0 -> (180, 270)
                    ang += t0
                end
            end

            movi @t0, DEG_360_Q16
            if ang >=s t0 then
                ang -= t0
            end
            res := ang
        end
        ret
    end

// read_le16_u(ptr: *const u8, off: u64) -> u32 (alignment-safe little-endian)
read_le16_u:
    do
        let ptr @ abi.arg0, off @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t0 := ptr
        t0 += off
        t1 = mem8[t0 + 1]
        t1 <<= 8
        res = mem8[t0]
        res |= t1
        ret
    end

// read_le16_s(ptr: *const u8, off: u64) -> i32 (sign-extended to i64)
read_le16_s:
    do
        let ptr @ abi.arg0, off @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t0 := ptr
        t0 += off
        t1 = mem8[t0 + 1]
        t1 <<= 8
        res = mem8[t0]
        res |= t1
        res <<= 48
        res >>>= 48
        ret
    end

// read_le32_u(ptr: *const u8, off: u64) -> u32 (alignment-safe little-endian)
read_le32_u:
    do
        let ptr @ abi.arg0, off @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        t0 := ptr
        t0 += off
        res = mem8[t0]
        t1 = mem8[t0 + 1]
        t1 <<= 8
        res |= t1
        t1 = mem8[t0 + 2]
        t1 <<= 16
        res |= t1
        t1 = mem8[t0 + 3]
        t1 <<= 24
        res |= t1
        ret
    end

// shift_left_var_64(val: u64, shift: u64) -> u64 (val << (shift & 63))
shift_left_var_64:
    do
        let val @ abi.arg0, sh @ abi.arg1
        let res @ abi.ret0

        if_arch aarch64
            lsl @res, @val, @sh
        elseif_arch x86_64
            mov @res, @val
            mov rcx, @sh
            shl @res, cl
        end
        ret
    end

// shift_arith_right_var_64(val: i64, shift: u64) -> i64 (val >>> (shift & 63))
shift_arith_right_var_64:
    do
        let val @ abi.arg0, sh @ abi.arg1
        let res @ abi.ret0

        if_arch aarch64
            asr @res, @val, @sh
        elseif_arch x86_64
            mov @res, @val
            mov rcx, @sh
            sar @res, cl
        end
        ret
    end

end
