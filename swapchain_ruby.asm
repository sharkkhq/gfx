// user/lib/gfx/swapchain_ruby.asm — Freestanding Dual-Arch Ruby 3D Swapchain Client Library
// Zero bytes emitted on import; 100% PIC, pure integer (--no-simd), --contracts proven on
// `sysv_x64` & `aapcs64`.
//
// Provides a `std/gfx`-compatible 2..4 slot VSync / tear-free Mailbox swapchain state machine
// over RO-VMO + Emerald `MSG_ATTACH_SWAPCHAIN` / `MSG_PRESENT` / `EVENT_BUFFER_RELEASED`, plus
// pure-integer IEEE-754 binary16 (RGBA16F) sanitization, Reinhard HDR tonemapping, and IEC
// 61966-2-1 sRGB encoding (reusing `user/lib/gfx/color.asm`).
//
// Regions:
//   text     — Pure freestanding swapchain state machine + RGBA16F tonemapper (0 OS syscalls).
//              Callers emitting `text` must also emit `mem.text`, `math.text`, `color.rodata`, `color.text`.
//   text_ipc — Ruby Emerald IPC wrappers (`attach_window`, `present_window`).
//              Callers emitting `text_ipc` must also emit `window.text`, `usys.text`.

module_version 1, 0, 0

import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color
import "user/lib/emerald/protocol.asm" as proto
import "user/lib/emerald/client.asm" as window

if_arch x86
    bits 64
end

// ============================================================================
// Constants & Limits
// ============================================================================

SWAP_MIN_SLOTS          = 2
SWAP_MAX_SLOTS          = proto.SWAP_MAX_SLOTS      // 4
SWAP_PITCH_ALIGN        = 256                       // 256-byte linear GPU row pitch alignment
SWAP_PAGE_ALIGN         = 4096                      // 4 KiB VmObj slot stride alignment
SWAP_MAX_WIDTH          = 7680                      // 8K width ceiling
SWAP_MAX_HEIGHT         = 4320                      // 8K height ceiling
SWAP_NO_SLOT            = -1

SLOT_FREE               = 0
SLOT_ACQUIRED           = 1
SLOT_QUEUED             = 2
SLOT_FRONT              = 3

// ============================================================================
// Caller-Owned N-Slot Ruby Swapchain State (152 bytes, align 8)
// ============================================================================

struct RubySwapchain, layout=c
    vmo_h:            u64        // +0x00 backing VmObj handle (0 in host/unit tests)
    vmo_va:           u64        // +0x08 mapped base VA of contiguous multi-slot pool
    vmo_bytes:        u64        // +0x10 total pool byte capacity
    slot_stride:      u64        // +0x18 4 KiB-aligned byte stride between consecutive slots
    width:            u32        // +0x20 backing physical width (px)
    height:           u32        // +0x24 backing physical height (px)
    stride_bytes:     u32        // +0x28 256 B-aligned row stride (bytes)
    bpp:              u32        // +0x2C bytes per pixel (4 for 8-bit, 8 for RGBA16F)
    num_slots:        u32        // +0x30 2..4
    pixel_format:     u32        // +0x34 proto.PIXEL_* (0..4)
    present_mode:     u32        // +0x38 proto.PRESENT_MODE_VSYNC (0) / MAILBOX (1)
    swap_flags:       u32        // +0x3C proto.SWAP_FLAG_*
    pool_generation:  u32        // +0x40 monotonic pool generation (>= 1 after rebind)
    frame_seq:        u32        // +0x44 monotonic frame serial counter
    cur_slot:         u32        // +0x48 round-robin acquire cursor (0..num_slots-1)
    in_flight_count:  u32        // +0x4C count of slots in SLOT_QUEUED / SLOT_FRONT
    front_slot:       i32        // +0x50 slot currently composited/scanned out (-1 if none)
    queued_slot:      i32        // +0x54 latest presented uncomposited slot (-1 if none)
    viewport_x:       i32        // +0x58 underlay 3D viewport X (relative to window origin)
    viewport_y:       i32        // +0x5C underlay 3D viewport Y (relative to window origin)
    viewport_w:       u32        // +0x60 underlay 3D viewport W (px)
    viewport_h:       u32        // +0x64 underlay 3D viewport H (px)
    slot_state:       u32[4]     // +0x68..0x77 SLOT_FREE/ACQUIRED/QUEUED/FRONT
    slot_serial:      u32[4]     // +0x78..0x87 last frame_seq presented in each slot
    superseded_cnt:   u32        // +0x88 Mailbox superseded-before-scanout release count
    release_cnt:      u32        // +0x8C total EVENT_BUFFER_RELEASED processed
    frame_shown_cnt:  u32        // +0x90 total EVENT_FRAME_SHOWN processed
    _pad0:            u32        // +0x94 8-byte alignment tail
end
assert RubySwapchain.SIZE == 152
assert RubySwapchain.ALIGN == 8
assert RubySwapchain.slot_stride == 0x18
assert RubySwapchain.front_slot == 0x50
assert RubySwapchain.queued_slot == 0x54
assert RubySwapchain.slot_state == 0x68
assert RubySwapchain.superseded_cnt == 0x88

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract init
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract rebind
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract set_viewport
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.ret0, flags
    stack_max 0
    stack_net 0
end

contract build_attach_request
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract acquire
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract slot_va
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract submit_present
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract on_frame_shown
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract on_buffer_released
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract drain
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.arg0, abi.ret0, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract half_to_srgb_u8
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract half_to_alpha_u8
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract rgba16f_to_xrgb8888
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 192
    stack_net 0
end

contract rgba16f_to_argb8888
    inputs    abi.arg0
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 224
    stack_net 0
end

contract attach_window
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 384
    stack_net 0
end

contract present_window
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 704
    stack_net 0
end

// ============================================================================
// Pure Freestanding Swapchain State Machine & RGBA16F Tonemapper (0 syscalls)
// ============================================================================

region text, align=16

    // init(sw*, num_slots(2..4), pixel_format(0..4), present_mode(0..1), swap_flags) -> err
    align 4
    init:
        do
            let sw_s @ abi.s0, n_s @ abi.s1, fmt_s @ abi.s2, mode_s @ abi.s3, flg_s @ abi.s4
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1:32 <u SWAP_MIN_SLOTS then
                r0 = err.ERR_INVAL
                ret
            end
            if a1:32 >u SWAP_MAX_SLOTS then
                r0 = err.ERR_INVAL
                ret
            end
            if a2:32 >u proto.PIXEL_RGBA16F then
                r0 = err.ERR_INVAL
                ret
            end
            if a3:32 >u proto.PRESENT_MODE_MAILBOX then
                r0 = err.ERR_INVAL
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
                sw_s := a0
                n_s:32 := a1:32
                fmt_s:32 := a2:32
                mode_s:32 := a3:32
                flg_s:32 := a4:32

                a0 := sw_s
                a1 = RubySwapchain.SIZE
                invoke mem.zero

                mem32[sw_s + RubySwapchain.num_slots] = n_s:32
                mem32[sw_s + RubySwapchain.pixel_format] = fmt_s:32
                mem32[sw_s + RubySwapchain.present_mode] = mode_s:32
                mem32[sw_s + RubySwapchain.swap_flags] = flg_s:32
                if fmt_s:32 == proto.PIXEL_RGBA16F then
                    t0 = 8
                else
                    t0 = 4
                end
                mem32[sw_s + RubySwapchain.bpp] = t0:32
                t0 = SWAP_NO_SLOT
                mem32[sw_s + RubySwapchain.front_slot] = t0:32
                mem32[sw_s + RubySwapchain.queued_slot] = t0:32
                r0 = err.OK
            end
            ret
        end

    // rebind(sw*, width, height, vmo_h, vmo_va, vmo_bytes) -> (ret0=slot_stride, ret1=err)
    // Computes 256B-aligned GPU row pitch and 4 KiB-aligned slot stride, validates pool size,
    // increments pool_generation, and resets all slots to SLOT_FREE.
    align 4
    rebind:
        do
            let sw_s @ abi.s0, w_s @ abi.s1, h_s @ abi.s2, vh_s @ abi.s3, va_s @ abi.s4, vb_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a1:32 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            if a2:32 == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            movi @t0, SWAP_MAX_WIDTH
            if a1:32 >u t0:32 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            movi @t0, SWAP_MAX_HEIGHT
            if a2:32 >u t0:32 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                sw_s := a0
                w_s:32 := a1:32
                h_s:32 := a2:32
                vh_s := a3
                va_s := a4
                vb_s := a5

                t0:32 = mem32[sw_s + RubySwapchain.num_slots]
                if t0:32 <u SWAP_MIN_SLOTS then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end
                if t0:32 >u SWAP_MAX_SLOTS then
                    r0 = 0
                    r1 = err.ERR_INVAL
                    goto .done
                end

                // stride_bytes = align_up(width * bpp, SWAP_PITCH_ALIGN (256))
                t1:32 = mem32[sw_s + RubySwapchain.bpp]
                if t1:32 ~= 8 then
                    t1 = 4
                end
                a0 := w_s
                a0 *= t1
                a0 += SWAP_PITCH_ALIGN - 1
                movi @t1, ~(SWAP_PITCH_ALIGN - 1)
                a0 &= t1                        // a0 = stride_bytes

                // slot_stride = align_up(stride_bytes * height, SWAP_PAGE_ALIGN (4096))
                a1 := a0
                a1 *= h_s
                a1 += SWAP_PAGE_ALIGN - 1
                movi @t1, ~(SWAP_PAGE_ALIGN - 1)
                a1 &= t1                        // a1 = slot_stride

                // total_bytes = slot_stride * num_slots (checked against vmo_bytes when vmo_bytes != 0)
                a2 := a1
                a2 *= t0
                if vb_s ~= 0 then
                    if a2 >u vb_s then
                        r0 = 0
                        r1 = err.ERR_RANGE
                        goto .done
                    end
                end

                mem64[sw_s + RubySwapchain.vmo_h] = vh_s
                mem64[sw_s + RubySwapchain.vmo_va] = va_s
                mem64[sw_s + RubySwapchain.vmo_bytes] = vb_s
                mem64[sw_s + RubySwapchain.slot_stride] = a1
                mem32[sw_s + RubySwapchain.width] = w_s:32
                mem32[sw_s + RubySwapchain.height] = h_s:32
                mem32[sw_s + RubySwapchain.stride_bytes] = a0:32

                // Default viewport_w/h to backing width/height when unset
                t0:32 = mem32[sw_s + RubySwapchain.viewport_w]
                if t0:32 == 0 then
                    mem32[sw_s + RubySwapchain.viewport_w] = w_s:32
                end
                t0:32 = mem32[sw_s + RubySwapchain.viewport_h]
                if t0:32 == 0 then
                    mem32[sw_s + RubySwapchain.viewport_h] = h_s:32
                end

                t0:32 = mem32[sw_s + RubySwapchain.pool_generation]
                t0 += 1
                mem32[sw_s + RubySwapchain.pool_generation] = t0:32

                t0 = 0
                mem32[sw_s + RubySwapchain.cur_slot] = t0:32
                mem32[sw_s + RubySwapchain.in_flight_count] = t0:32
                mem32[sw_s + RubySwapchain.slot_state + 0] = t0:32
                mem32[sw_s + RubySwapchain.slot_state + 4] = t0:32
                mem32[sw_s + RubySwapchain.slot_state + 8] = t0:32
                mem32[sw_s + RubySwapchain.slot_state + 12] = t0:32
                t0 = SWAP_NO_SLOT
                mem32[sw_s + RubySwapchain.front_slot] = t0:32
                mem32[sw_s + RubySwapchain.queued_slot] = t0:32

                r0 := a1
                r1 = err.OK
            .done:
            end
            ret
        end

    // set_viewport(sw*, vp_x, vp_y, vp_w, vp_h) -> err
    align 4
    set_viewport:
        do
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0
            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            mem32[a0 + RubySwapchain.viewport_x] = a1:32
            mem32[a0 + RubySwapchain.viewport_y] = a2:32
            mem32[a0 + RubySwapchain.viewport_w] = a3:32
            mem32[a0 + RubySwapchain.viewport_h] = a4:32
            r0 = err.OK
            ret
        end

    // build_attach_request(sw*, out_req*) -> err
    align 4
    build_attach_request:
        do
            let sw_s @ abi.s0, req_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0
            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, align 16
                sw_s := a0
                req_s := a1

                a0 := req_s
                a1 = proto.AttachSwapchainRequest.SIZE
                invoke mem.zero

                t0 = proto.MSG_ATTACH_SWAPCHAIN
                mem16[req_s + proto.Header.kind] = t0
                t0 = proto.AttachSwapchainRequest.SIZE
                mem32[req_s + proto.Header.size] = t0:32

                t0:32 = mem32[sw_s + RubySwapchain.width]
                mem32[req_s + proto.AttachSwapchainRequest.width] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.height]
                mem32[req_s + proto.AttachSwapchainRequest.height] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.stride_bytes]
                mem32[req_s + proto.AttachSwapchainRequest.stride_bytes] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.num_slots]
                mem32[req_s + proto.AttachSwapchainRequest.slot_count] = t0:32
                t0 = mem64[sw_s + RubySwapchain.slot_stride]
                mem64[req_s + proto.AttachSwapchainRequest.slot_stride] = t0
                t0:32 = mem32[sw_s + RubySwapchain.pixel_format]
                mem32[req_s + proto.AttachSwapchainRequest.pixel_format] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.present_mode]
                mem32[req_s + proto.AttachSwapchainRequest.present_mode] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.pool_generation]
                mem32[req_s + proto.AttachSwapchainRequest.pool_generation] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.swap_flags]
                mem32[req_s + proto.AttachSwapchainRequest.swap_flags] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.viewport_x]
                mem32[req_s + proto.AttachSwapchainRequest.viewport_x] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.viewport_y]
                mem32[req_s + proto.AttachSwapchainRequest.viewport_y] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.viewport_w]
                mem32[req_s + proto.AttachSwapchainRequest.viewport_w] = t0:32
                t0:32 = mem32[sw_s + RubySwapchain.viewport_h]
                mem32[req_s + proto.AttachSwapchainRequest.viewport_h] = t0:32

                r0 = err.OK
            end
            ret
        end

    // acquire(sw*) -> (ret0=slot_idx or SWAP_NO_SLOT, ret1=err.OK / err.ERR_AGAIN / err.ERR_INVAL)
    // Round-robin acquires the next SLOT_FREE slot. Never returns a SLOT_FRONT or SLOT_QUEUED slot.
    align 4
    acquire:
        do
            let sw @ abi.arg0, num @ abi.arg1, tries @ abi.arg2, idx @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if sw == 0 then
                r0 = SWAP_NO_SLOT
                r1 = err.ERR_INVAL
                ret
            end
            num:32 = mem32[sw + RubySwapchain.num_slots]
            if num:32 <u SWAP_MIN_SLOTS then
                r0 = SWAP_NO_SLOT
                r1 = err.ERR_INVAL
                ret
            end
            if num:32 >u SWAP_MAX_SLOTS then
                r0 = SWAP_NO_SLOT
                r1 = err.ERR_INVAL
                ret
            end

            idx:32 = mem32[sw + RubySwapchain.cur_slot]
            if idx:32 >=u num:32 then
                idx = 0
            end

            tries = 0
            while tries <u num do
                t0 := idx
                t0 <<= 2
                t0 += RubySwapchain.slot_state
                t1:32 = mem32[sw + t0]
                if t1:32 == SLOT_FREE then
                    t1 = SLOT_ACQUIRED
                    mem32[sw + t0] = t1:32
                    t1 := idx
                    t1 += 1
                    if t1 >=u num then
                        t1 = 0
                    end
                    mem32[sw + RubySwapchain.cur_slot] = t1:32
                    r0 := idx
                    r1 = err.OK
                    ret
                end
                idx += 1
                if idx >=u num then
                    idx = 0
                end
                tries += 1
            end

            r0 = SWAP_NO_SLOT
            r1 = err.ERR_AGAIN
            ret
        end

    // slot_va(sw*, slot_idx) -> ret0=vmo_va + slot_idx * slot_stride (0 on invalid input)
    align 4
    slot_va:
        do
            let sw @ abi.arg0, idx @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if sw == 0 then
                r0 = 0
                ret
            end
            t0:32 = mem32[sw + RubySwapchain.num_slots]
            if idx:32 >=u t0:32 then
                r0 = 0
                ret
            end
            t0:32 := idx:32
            t1 = mem64[sw + RubySwapchain.slot_stride]
            t0 *= t1
            t1 = mem64[sw + RubySwapchain.vmo_va]
            t0 += t1
            r0 := t0
            ret
        end

    // submit_present(sw*, slot_idx) -> (ret0=frame_seq, ret1=err)
    // Transitions SLOT_ACQUIRED -> SLOT_QUEUED, records monotonic frame_seq and queued_slot.
    align 4
    submit_present:
        do
            let sw @ abi.arg0, idx @ abi.arg1, off @ abi.arg2, seq_v @ abi.arg3
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            if sw == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0:32 = mem32[sw + RubySwapchain.num_slots]
            if idx:32 >=u t0:32 then
                r0 = 0
                r1 = err.ERR_RANGE
                ret
            end
            off:32 := idx:32
            off <<= 2
            t0 := off
            t0 += RubySwapchain.slot_state
            t1:32 = mem32[sw + t0]
            if t1:32 ~= SLOT_ACQUIRED then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end

            t1 = SLOT_QUEUED
            mem32[sw + t0] = t1:32

            seq_v:32 = mem32[sw + RubySwapchain.frame_seq]
            seq_v += 1
            mem32[sw + RubySwapchain.frame_seq] = seq_v:32

            t0 := off
            t0 += RubySwapchain.slot_serial
            mem32[sw + t0] = seq_v:32

            mem32[sw + RubySwapchain.queued_slot] = idx:32

            t0:32 = mem32[sw + RubySwapchain.in_flight_count]
            t0 += 1
            mem32[sw + RubySwapchain.in_flight_count] = t0:32

            r0 := seq_v
            r1 = err.OK
            ret
        end

    // on_frame_shown(sw*, frame_seq, slot_idx) -> err
    // Promotes slot_idx -> SLOT_FRONT (protected from early release until replaced by next frame!).
    align 4
    on_frame_shown:
        do
            let sw @ abi.arg0, seq @ abi.arg1, idx @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if sw == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0:32 = mem32[sw + RubySwapchain.num_slots]
            if idx:32 >=u t0:32 then
                r0 = err.ERR_RANGE
                ret
            end

            // Demote previous front_slot (if valid, != idx, and still SLOT_FRONT) -> SLOT_QUEUED
            // so its subsequent EVENT_BUFFER_RELEASED can always reclaim it cleanly!
            t0 = smem32[sw + RubySwapchain.front_slot]
            t1:32 := idx:32
            if t0 >=s 0 then
                if t0 ~= t1 then
                    t1:32 = mem32[sw + RubySwapchain.num_slots]
                    if t0 <u t1 then
                        t0 <<= 2
                        t0 += RubySwapchain.slot_state
                        t1:32 = mem32[sw + t0]
                        if t1:32 == SLOT_FRONT then
                            t1 = SLOT_QUEUED
                            mem32[sw + t0] = t1:32
                        end
                    end
                end
            end

            // Update front_slot -> idx; clear queued_slot if it matched idx
            mem32[sw + RubySwapchain.front_slot] = idx:32
            t0 = smem32[sw + RubySwapchain.queued_slot]
            t1:32 := idx:32
            if t0 == t1 then
                t0 = SWAP_NO_SLOT
                mem32[sw + RubySwapchain.queued_slot] = t0:32
            end

            t0:32 := idx:32
            t0 <<= 2
            t0 += RubySwapchain.slot_state
            t1 = SLOT_FRONT
            mem32[sw + t0] = t1:32

            t0:32 = mem32[sw + RubySwapchain.frame_shown_cnt]
            t0 += 1
            mem32[sw + RubySwapchain.frame_shown_cnt] = t0:32
            r0 = err.OK
            ret
        end

    // on_buffer_released(sw*, slot_idx) -> err
    // Processes compositor EVENT_BUFFER_RELEASED(slot_idx).
    // Enforces tear-free front-slot protection: rejects release of active front_slot with ERR_BUSY!
    // Strictly transitions ONLY SLOT_QUEUED -> SLOT_FREE (rejects SLOT_FREE / SLOT_ACQUIRED with ERR_INVAL
    // without corrupting in_flight_count or freeing an actively acquired slot).
    align 4
    on_buffer_released:
        do
            let sw @ abi.arg0, idx @ abi.arg1, prev_st @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if sw == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0:32 = mem32[sw + RubySwapchain.num_slots]
            if idx:32 >=u t0:32 then
                r0 = err.ERR_RANGE
                ret
            end

            // Tear-free invariant: NEVER release the slot currently being scanned/composited as front_slot!
            t0 = smem32[sw + RubySwapchain.front_slot]
            t1:32 := idx:32
            if t0 == t1 then
                r0 = err.ERR_BUSY
                ret
            end

            t0:32 := idx:32
            t0 <<= 2
            t0 += RubySwapchain.slot_state
            prev_st:32 = mem32[sw + t0]
            if prev_st:32 ~= SLOT_QUEUED then
                r0 = err.ERR_INVAL
                ret
            end

            t1:32 = mem32[sw + RubySwapchain.superseded_cnt]
            t1 += 1
            mem32[sw + RubySwapchain.superseded_cnt] = t1:32

            t1 = SLOT_FREE
            mem32[sw + t0] = t1:32

            t0 = smem32[sw + RubySwapchain.queued_slot]
            t1:32 := idx:32
            if t0 == t1 then
                t0 = SWAP_NO_SLOT
                mem32[sw + RubySwapchain.queued_slot] = t0:32
            end

            t0:32 = mem32[sw + RubySwapchain.in_flight_count]
            if t0:32 ~= 0 then
                t0 -= 1
                mem32[sw + RubySwapchain.in_flight_count] = t0:32
            end

            t0:32 = mem32[sw + RubySwapchain.release_cnt]
            t0 += 1
            mem32[sw + RubySwapchain.release_cnt] = t0:32
            r0 = err.OK
            ret
        end

    // drain(sw*) -> err
    // Resets all slots to SLOT_FREE after resize/teardown fence completion.
    align 4
    drain:
        do
            let sw @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            if sw == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = 0
            mem32[sw + RubySwapchain.slot_state + 0] = t0:32
            mem32[sw + RubySwapchain.slot_state + 4] = t0:32
            mem32[sw + RubySwapchain.slot_state + 8] = t0:32
            mem32[sw + RubySwapchain.slot_state + 12] = t0:32
            mem32[sw + RubySwapchain.in_flight_count] = t0:32
            t0 = SWAP_NO_SLOT
            mem32[sw + RubySwapchain.front_slot] = t0:32
            mem32[sw + RubySwapchain.queued_slot] = t0:32
            r0 = err.OK
            ret
        end

    // ========================================================================
    // Pure-Integer IEEE-754 binary16 (RGBA16F) Sanitization & Reinhard Tonemap
    // ========================================================================

    // half_to_srgb_u8(half_u16: u32) -> srgb_u8 (0..255)
    // Pure integer (--no-simd):
    //   - NaN, -Inf, negative values, -0.0 -> 0
    //   - +Inf -> 255
    //   - Finite positive x -> Reinhard x/(1+x) in 12-bit linear light -> color.from_linear12!
    align 4
    half_to_srgb_u8:
        do
            let sign_s @ abi.s0, exp_s @ abi.s1, mant_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                t0 := a0
                t0 &= 0xFFFF
                sign_s := t0
                sign_s >>= 15
                exp_s := t0
                exp_s >>= 10
                exp_s &= 0x1F
                mant_s := t0
                mant_s &= 0x3FF

                // Sanitize Inf / NaN (exp == 31)
                if exp_s == 31 then
                    if mant_s ~= 0 then
                        r0 = 0                  // NaN -> 0
                    elseif sign_s ~= 0 then
                        r0 = 0                  // -Inf -> 0
                    else
                        r0 = 255                // +Inf -> Reinhard limit 1.0 -> sRGB 255
                    end
                    goto .done
                end

                // Negative or -0.0 -> 0
                if sign_s ~= 0 then
                    r0 = 0
                    goto .done
                end

                // +0.0 -> 0
                if exp_s == 0 then
                    if mant_s == 0 then
                        r0 = 0
                        goto .done
                    end
                    // Subnormal: mant * 2^-24 -> in Q16.16: mant >> 8
                    t0 := mant_s
                    t0 >>= 8
                else
                    // Normal: sig = (1024 + mant), shift = exp - 9 -> Q16.16 value
                    a0 := mant_s
                    a0 += 1024
                    if exp_s >=u 9 then
                        a1 := exp_s
                        a1 -= 9
                        invoke math.shift_left_var_64
                        t0 := r0
                    else
                        a1 = 9
                        a1 -= exp_s
                        invoke math.shift_arith_right_var_64
                        t0 := r0
                    end
                end

                // Reinhard tonemap in Q16.16 -> 12-bit linear light (0..4095):
                // lin12 = (val_q16 * 4095 + ((val_q16 + 65536) >> 1)) / (val_q16 + 65536)
                a1 := t0
                movi @t1, 65536
                a1 += t1                        // denom = val_q16 + 65536
                a0 := t0
                movi @t1, 4095
                a0 *= t1
                t1 := a1
                t1 >>= 1
                a0 += t1
                invoke math.divide_unsigned_64
                if r0 >u 4095 then
                    r0 = 4095
                end
                a0 := r0
                invoke color.from_linear12
            .done:
            end
            ret
        end

    // half_to_alpha_u8(half_u16: u32) -> alpha_u8 (0..255, linear clamp [0.0, 1.0])
    align 4
    half_to_alpha_u8:
        do
            let sign_s @ abi.s0, exp_s @ abi.s1, mant_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0, t0 @ abi.t0

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                t0 := a0
                t0 &= 0xFFFF
                sign_s := t0
                sign_s >>= 15
                exp_s := t0
                exp_s >>= 10
                exp_s &= 0x1F
                mant_s := t0
                mant_s &= 0x3FF

                if exp_s == 31 then
                    if mant_s ~= 0 then
                        r0 = 0
                    elseif sign_s ~= 0 then
                        r0 = 0
                    else
                        r0 = 255
                    end
                    goto .done
                end
                if sign_s ~= 0 then
                    r0 = 0
                    goto .done
                end
                // >= 1.0 (exp >= 15) -> 255
                if exp_s >=u 15 then
                    r0 = 255
                    goto .done
                end
                if exp_s == 0 then
                    r0 = 0
                    goto .done
                end
                // exp in 1..14: val_q16 = (1024 + mant) << or >> (exp - 9)
                a0 := mant_s
                a0 += 1024
                if exp_s >=u 9 then
                    a1 := exp_s
                    a1 -= 9
                    invoke math.shift_left_var_64
                else
                    a1 = 9
                    a1 -= exp_s
                    invoke math.shift_arith_right_var_64
                end
                // alpha_u8 = (val_q16 * 255 + 32768) >> 16
                t0 = 255
                r0 *= t0
                movi @t0, 32768
                r0 += t0
                r0 >>= 16
                if r0 >u 255 then
                    r0 = 255
                end
            .done:
            end
            ret
        end

    // rgba16f_to_xrgb8888(pixel_u64: u64) -> argb32 (0xFFRRGGBB)
    align 4
    rgba16f_to_xrgb8888:
        do
            let pix_s @ abi.s0, out_s @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0, t0 @ abi.t0
            frame save abi.lr, abi.s0, abi.s1, align 16
                pix_s := a0
                movi @out_s, 0xFF000000

                a0 := pix_s
                invoke half_to_srgb_u8
                r0 <<= 16
                out_s |= r0

                a0 := pix_s
                a0 >>= 16
                invoke half_to_srgb_u8
                r0 <<= 8
                out_s |= r0

                a0 := pix_s
                a0 >>= 32
                invoke half_to_srgb_u8
                out_s |= r0

                r0 := out_s
            end
            ret
        end

    // rgba16f_to_argb8888(pixel_u64: u64) -> argb32 (0xAARRGGBB)
    align 4
    rgba16f_to_argb8888:
        do
            let pix_s @ abi.s0, out_s @ abi.s1
            let a0 @ abi.arg0, r0 @ abi.ret0
            frame save abi.lr, abi.s0, abi.s1, align 16
                pix_s := a0
                invoke rgba16f_to_xrgb8888
                out_s := r0
                movi @a0, 0x00FFFFFF
                out_s &= a0

                a0 := pix_s
                a0 >>= 48
                invoke half_to_alpha_u8
                r0 <<= 24
                out_s |= r0
                r0 := out_s
            end
            ret
        end

end

// ============================================================================
// Ruby Emerald IPC Wrappers (Optional region text_ipc)
// ============================================================================

region text_ipc, align=16

    // attach_window(sw*, channel_h, vmo_h) -> err
    // Builds AttachSwapchainRequest from RubySwapchain and moves attenuated RO VmObj via MSG_ATTACH_SWAPCHAIN.
    align 4
    attach_window:
        do
            let ch_s @ abi.s0, vh_s @ abi.s1
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, r0 @ abi.ret0
            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a2 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, locals(req: u8[proto.AttachSwapchainRequest.SIZE]), align 16
                ch_s := a1
                vh_s := a2
                addr_stack @a1, frame.req
                invoke build_attach_request
                if r0 == err.OK then
                    a0 := ch_s
                    a1 := vh_s
                    addr_stack @a2, frame.req
                    invoke window.attach_swapchain
                end
            end
            ret
        end

    // present_window(sw*, channel_h, slot_idx, config_serial, damage_ptr, damage_count) -> err
    // Submits slot_idx in swapchain state and sends MSG_PRESENT (ORing PRESENT_FLAG_SUBSURFACE_3D when underlay).
    align 4
    present_window:
        do
            let sw_s @ abi.s0, ch_s @ abi.s1, slot_s @ abi.s2, cfg_s @ abi.s3, dp_s @ abi.s4, dc_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0
            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                sw_s := a0
                ch_s := a1
                slot_s:32 := a2:32
                cfg_s:32 := a3:32
                dp_s := a4
                dc_s:32 := a5:32

                a0 := sw_s
                a1 := slot_s
                invoke submit_present
                if r1 ~= err.OK then
                    r0 := r1
                    goto .done
                end

                // Route to underlay 3D subsurface when SWAP_FLAG_SUBSURFACE_3D is set
                a2 := r0
                t0:32 = mem32[sw_s + RubySwapchain.swap_flags]
                t0 &= proto.SWAP_FLAG_SUBSURFACE_3D
                if t0 ~= 0 then
                    movi @t0, proto.PRESENT_FLAG_SUBSURFACE_3D
                    cfg_s |= t0
                end

                a0 := ch_s
                a1 := slot_s
                a3 := cfg_s
                a4 := dp_s
                a5 := dc_s
                invoke window.present_damage
            .done:
            end
            ret
        end

end
