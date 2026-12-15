// user/lib/gfx/gpu_submit.asm — Freestanding GPU1 Forward+ / Bindless 3D Command-Buffer Encoder & Validator
// Zero bytes emitted on import; 100% PIC, pure integer (--no-simd), --contracts proven on
// `sysv_x64` & `aapcs64`.
//
// Reuses Sapphire's canonical `std/gpu/types.asm` 3D structs directly (`GpuRenderPass`,
// `GpuDispatch`, `GpuTexDesc`, `GpuViewport`, `GpuIndirectCmd`, `GPU_PASS_PS_MULTI_BUF`)
// with zero runtime marshalling or duplicated descriptor layouts.
//
// Callers emitting `gpu_submit.text` must also emit `mem.text` and `math.text`.

module_version 1, 0, 0

import "l0/errors.asm" as err
import "std/mem.asm" as mem
import "std/gpu/types.asm" as gtypes
import "user/lib/gfx/math.asm" as math

if_arch x86
    bits 64
end

// ============================================================================
// GPU1 Wire Protocol Magic, Limits & Command Packet Opcodes
// ============================================================================

GPU_CMD_MAGIC               = 0x31555047    // "GPU1" LE
GPU_CMD_VERSION             = 1
GPU_CMD_MAX_BYTES           = 65536         // 64 KiB max command buffer (driver TOCTOU scratch cap)
GPU_CMD_MAX_PACKETS         = 256           // anti-DoS packet ceiling per submission
GPU_BINDLESS_MAX_SLOTS      = 64            // bindless table capacity (64-bit bound_mask)
GPU_SLOT_NONE               = 0xFFFFFFFF    // sentinel for optional depth / index / color attachment

GPU_CMD_BIND_TABLE          = 1             // Bindless SSBO/texture/shader surface binding
GPU_CMD_COMPUTE_DISPATCH    = 2             // Compute dispatch (Forward+ light-cull; embeds gtypes.GpuDispatch)
GPU_CMD_BARRIER             = 3             // Pipeline barrier (gtypes.GPU_BARRIER_*)
GPU_CMD_RENDER_PASS         = 4             // 3D render pass (embeds GpuRenderPass + GpuViewport + GpuTexDesc + GpuIndirectCmd)
GPU_CMD_SIGNAL_FENCE        = 5             // Monotonic timeline fence signal

GPU_BARRIER_VALID_MASK      = 0x1F          // bits 0..4 (gtypes.GPU_BARRIER_*)
GPU_MAX_RT_WIDTH            = 7680
GPU_MAX_RT_HEIGHT           = 4320

// ============================================================================
// Frozen GPU1 Wire Structs (layout=c, Compile-Time Asserted)
// ============================================================================

struct GpuCmdHeader, layout=c
    magic:        u32                       // +0x00 GPU_CMD_MAGIC ("GPU1")
    version:      u32                       // +0x04 GPU_CMD_VERSION (1)
    total_bytes:  u32                       // +0x08 exact byte length of header + all packets
    packet_count: u32                       // +0x0C exact number of packets following header
    flags:        u32                       // +0x10 submission flags
    fence_seq:    u32                       // +0x14 caller fence hint
end
assert GpuCmdHeader.SIZE == 24
assert GpuCmdHeader.ALIGN == 4

struct GpuPacketHdr, layout=c
    opcode:       u16                       // +0x00 GPU_CMD_*
    flags:        u16                       // +0x02 packet-specific flags
    byte_len:     u32                       // +0x04 exact byte length (8-byte aligned)
end
assert GpuPacketHdr.SIZE == 8
assert GpuPacketHdr.ALIGN == 4

struct GpuBindTableEntry, layout=c
    hdr:          GpuPacketHdr              // +0x00 (8 B; opcode=GPU_CMD_BIND_TABLE, byte_len=32)
    bind_slot:    u32                       // +0x08 bindless slot index (0..63)
    surface_id:   u32                       // +0x0C imported driver SurfaceEntry.surface_id (non-zero)
    offset:       u64                       // +0x10 byte offset within surface
    length:       u64                       // +0x18 byte length (> 0, offset + length <= surface.size_bytes)
end
assert GpuBindTableEntry.SIZE == 32
assert GpuBindTableEntry.ALIGN == 8
assert GpuBindTableEntry.offset == 0x10

struct GpuComputePacket, layout=c
    hdr:          GpuPacketHdr              // +0x00 (8 B; opcode=GPU_CMD_COMPUTE_DISPATCH, byte_len=128)
    shader_sid:   u32                       // +0x08 imported surface_id of compute shader binary
    buf_count:    u32                       // +0x0C 0..gtypes.GPU_MAX_BUFFERS (4)
    buf_slots:    u32[4]                    // +0x10 bindless slot indices for buf0..buf3
    dispatch:     u8[gtypes.GpuDispatch.SIZE] // +0x20 (96 B) canonical std/gpu/types.asm GpuDispatch
end
assert GpuComputePacket.SIZE == 128
assert GpuComputePacket.ALIGN == 4
assert GpuComputePacket.dispatch == 0x20

struct GpuBarrierPacket, layout=c
    hdr:          GpuPacketHdr              // +0x00 (8 B; opcode=GPU_CMD_BARRIER, byte_len=16)
    scope_mask:   u32                       // +0x08 gtypes.GPU_BARRIER_* bitmask
    _pad:         u32                       // +0x0C 0
end
assert GpuBarrierPacket.SIZE == 16
assert GpuBarrierPacket.ALIGN == 4

struct GpuRenderPassPacket, layout=c
    hdr:          GpuPacketHdr                  // +0x00 (8 B; opcode=GPU_CMD_RENDER_PASS, byte_len=256)
    color_slot:   u32                           // +0x08 bindless slot for color RT (or GPU_SLOT_NONE for depth-only)
    depth_slot:   u32                           // +0x0C bindless slot for depth RT (or GPU_SLOT_NONE)
    vs_slot:      u32                           // +0x10 bindless slot for vertex shader
    fs_slot:      u32                           // +0x14 bindless slot for fragment shader
    vb_slot:      u32                           // +0x18 bindless slot for vertex buffer
    idx_slot:     u32                           // +0x1C bindless slot for index buffer (or GPU_SLOT_NONE)
    ssbo_count:   u32                           // +0x20 0..4 Forward+ PS SSBOs (>1 requires GPU_PASS_PS_MULTI_BUF)
    use_indirect: u32                           // +0x24 0=direct draw, 1=indirect draw via `indirect`
    ssbo_slots:   u32[4]                        // +0x28..0x37 bindless slots for light grid / light list / cluster / material SSBOs
    pass:         u8[gtypes.GpuRenderPass.SIZE] // +0x38..0xB7 (128 B) canonical std/gpu/types.asm GpuRenderPass
    viewport:     u8[gtypes.GpuViewport.SIZE]   // +0xB8..0xC7 (16 B)  canonical std/gpu/types.asm GpuViewport
    tex_desc:     u8[gtypes.GpuTexDesc.SIZE]    // +0xC8..0xE7 (32 B)  canonical std/gpu/types.asm GpuTexDesc
    indirect:     u8[gtypes.GpuIndirectCmd.SIZE]// +0xE8..0xFB (20 B)  canonical std/gpu/types.asm GpuIndirectCmd
    _pad:         u32                           // +0xFC..0xFF (4 B)   8-byte alignment tail
end
assert GpuRenderPassPacket.SIZE == 256
assert GpuRenderPassPacket.ALIGN == 4
assert GpuRenderPassPacket.pass == 0x38
assert GpuRenderPassPacket.viewport == 0xB8
assert GpuRenderPassPacket.tex_desc == 0xC8
assert GpuRenderPassPacket.indirect == 0xE8

struct GpuFencePacket, layout=c
    hdr:          GpuPacketHdr              // +0x00 (8 B; opcode=GPU_CMD_SIGNAL_FENCE, byte_len=24)
    fence_value:  u64                       // +0x08 monotonic fence value (> 0)
    flags:        u32                       // +0x10 0
    _pad:         u32                       // +0x14 0
end
assert GpuFencePacket.SIZE == 24
assert GpuFencePacket.ALIGN == 8

// Caller-owned linear command-buffer encoder (32 bytes, align 8)
struct GpuCmdEncoder, layout=c
    buf_ptr:      u64                       // +0x00 destination buffer pointer
    cap_bytes:    u64                       // +0x08 byte capacity (<= GPU_CMD_MAX_BYTES)
    cursor:       u64                       // +0x10 current write cursor
    packet_count: u32                       // +0x18 emitted packet count
    err:          i32                       // +0x1C sticky error code (0 = err.OK)
end
assert GpuCmdEncoder.SIZE == 32
assert GpuCmdEncoder.ALIGN == 8

// Validation summary emitted by validate_cmd_buf (32 bytes, align 8)
struct GpuValidateSummary, layout=c
    packet_count:   u32                     // +0x00 total validated packets
    bind_count:     u32                     // +0x04 GPU_CMD_BIND_TABLE count
    compute_count:  u32                     // +0x08 GPU_CMD_COMPUTE_DISPATCH count
    barrier_count:  u32                     // +0x0C GPU_CMD_BARRIER count
    render_count:   u32                     // +0x10 GPU_CMD_RENDER_PASS count
    fence_count:    u32                     // +0x14 GPU_CMD_SIGNAL_FENCE count
    last_fence_val: u64                     // +0x18 last GPU_CMD_SIGNAL_FENCE value (0 if none)
end
assert GpuValidateSummary.SIZE == 32
assert GpuValidateSummary.ALIGN == 8

// ============================================================================
// Typed Callback & Routine Contracts
// ============================================================================

// Surface lookup callback: (ctx, surface_id) -> (ret0 = size_bytes (0 if missing), ret1 = ggtt_addr)
contract cb_lookup_surface
    callback
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract _call_lookup
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.volatile_gp, flags
    stack_max 160
    stack_net 0
end

contract _slot_is_bound
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract cmd_begin
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 96
    stack_net 0
end

contract cmd_bind_surface
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract cmd_compute_dispatch
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cmd_barrier
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract cmd_render_pass
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 128
    stack_net 0
end

contract cmd_signal_fence
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 64
    stack_net 0
end

contract cmd_end
    inputs    abi.arg0
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract validate_cmd_buf
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 448
    stack_net 0
end

// ============================================================================
// Portable Dual-Arch Implementation (region text)
// ============================================================================

region text, align=16

    // _call_lookup(fn_ptr, ctx, surface_id) -> (size_bytes, ggtt_addr)
    align 4
    _call_lookup:
        do
            let fn_p @ abi.t1, a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            frame save abi.lr, align 16
                fn_p := a0
                a0 := a1
                a1 := a2
                if_arch x86_64
                    call r11                    // advise:contract cb_lookup_surface
                elseif_arch aarch64
                    blr x10                     // advise:contract cb_lookup_surface
                end
            end
            ret
        end

    // _slot_is_bound(bound_mask: u64, slot_idx: u32) -> 1 if slot < 64 && bit set, else 0
    align 4
    _slot_is_bound:
        do
            let mask_s @ abi.s0
            let a0 @ abi.arg0, a1 @ abi.arg1, r0 @ abi.ret0
            if a1:32 >=u GPU_BINDLESS_MAX_SLOTS then
                r0 = 0
                ret
            end
            frame save abi.lr, abi.s0, align 16
                mask_s := a0
                a0 = 1
                a1:32 := a1:32
                invoke math.shift_left_var_64
                r0 &= mask_s
                if r0 ~= 0 then
                    r0 = 1
                end
            end
            ret
        end

    // ---- Encoder API ----

    // cmd_begin(enc*, buf_ptr*, cap_bytes, flags) -> err
    align 4
    cmd_begin:
        do
            let enc_s @ abi.s0, buf_s @ abi.s1, cap_s @ abi.s2, flg_s @ abi.s3
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
            let r0 @ abi.ret0, t0 @ abi.t0

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a2 <u GpuCmdHeader.SIZE then
                r0 = err.ERR_RANGE
                ret
            end
            movi @t0, GPU_CMD_MAX_BYTES
            if a2 >u t0 then
                a2 := t0
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
                enc_s := a0
                buf_s := a1
                cap_s := a2
                flg_s:32 := a3:32

                mem64[enc_s + GpuCmdEncoder.buf_ptr] = buf_s
                mem64[enc_s + GpuCmdEncoder.cap_bytes] = cap_s
                t0 = GpuCmdHeader.SIZE
                mem64[enc_s + GpuCmdEncoder.cursor] = t0
                t0 = 0
                mem32[enc_s + GpuCmdEncoder.packet_count] = t0:32
                mem32[enc_s + GpuCmdEncoder.err] = t0:32

                a0 := buf_s
                a1 = GpuCmdHeader.SIZE
                invoke mem.zero

                movi @t0, GPU_CMD_MAGIC
                mem32[buf_s + GpuCmdHeader.magic] = t0:32
                t0 = GPU_CMD_VERSION
                mem32[buf_s + GpuCmdHeader.version] = t0:32
                t0 = GpuCmdHeader.SIZE
                mem32[buf_s + GpuCmdHeader.total_bytes] = t0:32
                mem32[buf_s + GpuCmdHeader.flags] = flg_s:32

                r0 = err.OK
            end
            ret
        end

    // cmd_bind_surface(enc*, bind_slot, surface_id, offset, length) -> err
    align 4
    cmd_bind_surface:
        do
            let enc @ abi.arg0, slot @ abi.arg1, sid @ abi.arg2, off @ abi.arg3, len @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if enc == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = smem32[enc + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            if slot:32 >=u GPU_BINDLESS_MAX_SLOTS then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            if sid:32 == 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            if len == 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            // Require 64-byte alignment on offset so MI_BATCH_BUFFER_START low bits can never be injected
            t0 := off
            t0 &= 63
            if t0 ~= 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            // Reject u64 offset + length wraparound at encode time too
            t0 := off
            t0 += len
            if t0 <u off then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end

            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            if t0:32 >=u GPU_CMD_MAX_PACKETS then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0 = mem64[enc + GpuCmdEncoder.cursor]
            t1 := t0
            t1 += GpuBindTableEntry.SIZE
            let cap_r @ abi.arg5
            cap_r = mem64[enc + GpuCmdEncoder.cap_bytes]
            if t1 >u cap_r then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end

            mem64[enc + GpuCmdEncoder.cursor] = t1
            t1 = mem64[enc + GpuCmdEncoder.buf_ptr]
            t0 += t1

            t1 = GPU_CMD_BIND_TABLE
            mem16[t0 + GpuPacketHdr.opcode] = t1
            t1 = 0
            mem16[t0 + GpuPacketHdr.flags] = t1
            t1 = GpuBindTableEntry.SIZE
            mem32[t0 + GpuPacketHdr.byte_len] = t1:32
            mem32[t0 + GpuBindTableEntry.bind_slot] = slot:32
            mem32[t0 + GpuBindTableEntry.surface_id] = sid:32
            mem64[t0 + GpuBindTableEntry.offset] = off
            mem64[t0 + GpuBindTableEntry.length] = len

            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            t0 += 1
            mem32[enc + GpuCmdEncoder.packet_count] = t0:32
            r0 = err.OK
            ret
        end

    // cmd_compute_dispatch(enc*, shader_sid, buf_slots_ptr*, buf_count, dispatch_ptr*: *gtypes.GpuDispatch) -> err
    align 4
    cmd_compute_dispatch:
        do
            let enc_s @ abi.s0, sh_s @ abi.s1, bs_s @ abi.s2, bc_s @ abi.s3, dsp_s @ abi.s4, pkt_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a4 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = smem32[a0 + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            if a1:32 == 0 then
                t0 = err.ERR_INVAL
                mem32[a0 + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            if a3:32 >u gtypes.GPU_MAX_BUFFERS then
                t0 = err.ERR_RANGE
                mem32[a0 + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            if a3:32 ~= 0 then
                if a2 == 0 then
                    t0 = err.ERR_INVAL
                    mem32[a0 + GpuCmdEncoder.err] = t0:32
                    r0 := t0
                    ret
                end
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
                enc_s := a0
                sh_s:32 := a1:32
                bs_s := a2
                bc_s:32 := a3:32
                dsp_s := a4

                t0:32 = mem32[enc_s + GpuCmdEncoder.packet_count]
                if t0:32 >=u GPU_CMD_MAX_PACKETS then
                    r0 = err.ERR_RANGE
                    mem32[enc_s + GpuCmdEncoder.err] = r0:32
                    goto .done
                end
                t0 = mem64[enc_s + GpuCmdEncoder.cursor]
                t1 := t0
                t1 += GpuComputePacket.SIZE
                a0 = mem64[enc_s + GpuCmdEncoder.cap_bytes]
                if t1 >u a0 then
                    r0 = err.ERR_RANGE
                    mem32[enc_s + GpuCmdEncoder.err] = r0:32
                    goto .done
                end
                mem64[enc_s + GpuCmdEncoder.cursor] = t1
                pkt_s = mem64[enc_s + GpuCmdEncoder.buf_ptr]
                pkt_s += t0

                a0 := pkt_s
                a1 = GpuComputePacket.SIZE
                invoke mem.zero

                t1 = GPU_CMD_COMPUTE_DISPATCH
                mem16[pkt_s + GpuPacketHdr.opcode] = t1
                t1 = GpuComputePacket.SIZE
                mem32[pkt_s + GpuPacketHdr.byte_len] = t1:32
                mem32[pkt_s + GpuComputePacket.shader_sid] = sh_s:32
                mem32[pkt_s + GpuComputePacket.buf_count] = bc_s:32

                t0 = 0
                while t0 <u bc_s do
                    a0 := t0
                    a0 <<= 2
                    t1:32 = mem32[bs_s + a0]
                    a1 := pkt_s
                    a1 += GpuComputePacket.buf_slots
                    mem32[a1 + a0] = t1:32
                    t0 += 1
                end

                a0 := pkt_s
                a0 += GpuComputePacket.dispatch
                a1 := dsp_s
                a2 = gtypes.GpuDispatch.SIZE
                invoke mem.copy

                t0:32 = mem32[enc_s + GpuCmdEncoder.packet_count]
                t0 += 1
                mem32[enc_s + GpuCmdEncoder.packet_count] = t0:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // cmd_barrier(enc*, scope_mask) -> err
    align 4
    cmd_barrier:
        do
            let enc @ abi.arg0, mask @ abi.arg1, cap_r @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if enc == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = smem32[enc + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            if mask:32 == 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0 := mask
            t0 &= ~GPU_BARRIER_VALID_MASK
            if t0:32 ~= 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            if t0:32 >=u GPU_CMD_MAX_PACKETS then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0 = mem64[enc + GpuCmdEncoder.cursor]
            t1 := t0
            t1 += GpuBarrierPacket.SIZE
            cap_r = mem64[enc + GpuCmdEncoder.cap_bytes]
            if t1 >u cap_r then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            mem64[enc + GpuCmdEncoder.cursor] = t1
            t1 = mem64[enc + GpuCmdEncoder.buf_ptr]
            t0 += t1

            t1 = GPU_CMD_BARRIER
            mem16[t0 + GpuPacketHdr.opcode] = t1
            t1 = 0
            mem16[t0 + GpuPacketHdr.flags] = t1
            t1 = GpuBarrierPacket.SIZE
            mem32[t0 + GpuPacketHdr.byte_len] = t1:32
            mem32[t0 + GpuBarrierPacket.scope_mask] = mask:32
            t1 = 0
            mem32[t0 + GpuBarrierPacket._pad] = t1:32

            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            t0 += 1
            mem32[enc + GpuCmdEncoder.packet_count] = t0:32
            r0 = err.OK
            ret
        end

    // cmd_render_pass(enc*, src_pkt*: *GpuRenderPassPacket) -> err
    // Copies caller's GpuRenderPassPacket (stamping opcode/byte_len) into command buffer.
    align 4
    cmd_render_pass:
        do
            let enc_s @ abi.s0, src_s @ abi.s1, pkt_s @ abi.s2
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
            let r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1

            if a0 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            if a1 == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = smem32[a0 + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 := t0
                ret
            end

            frame save abi.lr, abi.s0, abi.s1, abi.s2, align 16
                enc_s := a0
                src_s := a1

                t0:32 = mem32[enc_s + GpuCmdEncoder.packet_count]
                if t0:32 >=u GPU_CMD_MAX_PACKETS then
                    r0 = err.ERR_RANGE
                    mem32[enc_s + GpuCmdEncoder.err] = r0:32
                    goto .done
                end
                t0 = mem64[enc_s + GpuCmdEncoder.cursor]
                t1 := t0
                t1 += GpuRenderPassPacket.SIZE
                a0 = mem64[enc_s + GpuCmdEncoder.cap_bytes]
                if t1 >u a0 then
                    r0 = err.ERR_RANGE
                    mem32[enc_s + GpuCmdEncoder.err] = r0:32
                    goto .done
                end
                mem64[enc_s + GpuCmdEncoder.cursor] = t1
                pkt_s = mem64[enc_s + GpuCmdEncoder.buf_ptr]
                pkt_s += t0

                a0 := pkt_s
                a1 := src_s
                a2 = GpuRenderPassPacket.SIZE
                invoke mem.copy

                t1 = GPU_CMD_RENDER_PASS
                mem16[pkt_s + GpuPacketHdr.opcode] = t1
                t1 = 0
                mem16[pkt_s + GpuPacketHdr.flags] = t1
                t1 = GpuRenderPassPacket.SIZE
                mem32[pkt_s + GpuPacketHdr.byte_len] = t1:32

                t0:32 = mem32[enc_s + GpuCmdEncoder.packet_count]
                t0 += 1
                mem32[enc_s + GpuCmdEncoder.packet_count] = t0:32
                r0 = err.OK
            .done:
            end
            ret
        end

    // cmd_signal_fence(enc*, fence_value: u64) -> err
    align 4
    cmd_signal_fence:
        do
            let enc @ abi.arg0, fval @ abi.arg1, cap_r @ abi.arg2, r0 @ abi.ret0, t0 @ abi.t0, t1 @ abi.t1
            if enc == 0 then
                r0 = err.ERR_INVAL
                ret
            end
            t0 = smem32[enc + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 := t0
                ret
            end
            if fval == 0 then
                t0 = err.ERR_INVAL
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            if t0:32 >=u GPU_CMD_MAX_PACKETS then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            t0 = mem64[enc + GpuCmdEncoder.cursor]
            t1 := t0
            t1 += GpuFencePacket.SIZE
            cap_r = mem64[enc + GpuCmdEncoder.cap_bytes]
            if t1 >u cap_r then
                t0 = err.ERR_RANGE
                mem32[enc + GpuCmdEncoder.err] = t0:32
                r0 := t0
                ret
            end
            mem64[enc + GpuCmdEncoder.cursor] = t1
            t1 = mem64[enc + GpuCmdEncoder.buf_ptr]
            t0 += t1

            t1 = GPU_CMD_SIGNAL_FENCE
            mem16[t0 + GpuPacketHdr.opcode] = t1
            t1 = 0
            mem16[t0 + GpuPacketHdr.flags] = t1
            t1 = GpuFencePacket.SIZE
            mem32[t0 + GpuPacketHdr.byte_len] = t1:32
            mem64[t0 + GpuFencePacket.fence_value] = fval
            t1 = 0
            mem32[t0 + GpuFencePacket.flags] = t1:32
            mem32[t0 + GpuFencePacket._pad] = t1:32

            t0:32 = mem32[enc + GpuCmdEncoder.packet_count]
            t0 += 1
            mem32[enc + GpuCmdEncoder.packet_count] = t0:32
            r0 = err.OK
            ret
        end

    // cmd_end(enc*) -> (ret0=total_bytes, ret1=err)
    // Finalizes GpuCmdHeader.total_bytes and packet_count.
    align 4
    cmd_end:
        do
            let enc @ abi.arg0, cur_v @ abi.arg1, r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1
            if enc == 0 then
                r0 = 0
                r1 = err.ERR_INVAL
                ret
            end
            t0 = smem32[enc + GpuCmdEncoder.err]
            if t0 ~= 0 then
                r0 = 0
                r1 := t0
                ret
            end
            cur_v = mem64[enc + GpuCmdEncoder.cursor]
            t0 = mem64[enc + GpuCmdEncoder.buf_ptr]
            mem32[t0 + GpuCmdHeader.total_bytes] = cur_v:32
            t1:32 = mem32[enc + GpuCmdEncoder.packet_count]
            mem32[t0 + GpuCmdHeader.packet_count] = t1:32
            r0 := cur_v
            r1 = err.OK
            ret
        end

    // ========================================================================
    // Zero-Trust Adversarial GPU1 Command-Buffer Validator
    // ========================================================================

    // validate_cmd_buf(buf_ptr*, buf_len, lookup_fn_or_0, lookup_ctx, out_summary_or_0) -> err
    // Strictly validates:
    //   - Header magic ("GPU1"), version (1), total_bytes == buf_len (<= 64 KiB), packet_count (<= 256)
    //   - Exact packet framing, 8-byte alignment, and exact EOF consumption
    //   - GPU_CMD_BIND_TABLE: bind_slot < 64, surface_id != 0, length > 0, no u64 wraparound on
    //     offset + length, and (when lookup_fn != 0) surface exists & offset + length <= size_bytes!
    //   - GPU_CMD_COMPUTE_DISPATCH: shader_sid valid, buf_count <= 4, all buf_slots previously bound,
    //     grid_x/y/z > 0, num_uniforms <= 8
    //   - GPU_CMD_BARRIER: non-zero valid GPU_BARRIER_* scope_mask
    //   - GPU_CMD_RENDER_PASS: color/depth/vs/fs/vb/idx/ssbo slots bound, ssbo_count <= 4,
    //     ssbo_count > 1 requires GPU_PASS_PS_MULTI_BUF, width/height in 1..8K, viewport inside RT
    //   - GPU_CMD_SIGNAL_FENCE: fence_value > 0
    align 4
    validate_cmd_buf:
        do
            let buf_s @ abi.s0, cur_s @ abi.s1, tot_s @ abi.s2, rem_s @ abi.s3, bmask_s @ abi.s4
            let pkt_s @ abi.s5
            let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
            let r0 @ abi.ret0, r1 @ abi.ret1, t0 @ abi.t0, t1 @ abi.t1

            frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(fn_lk: u64, ctx_lk: u64, sum_p: u64, i_tmp: u64, lim_tmp: u64, local_sum: u8[GpuValidateSummary.SIZE]), align 16
                buf_s := a0
                tot_s := a1
                mem64[stack + frame.fn_lk] = a2
                mem64[stack + frame.ctx_lk] = a3
                mem64[stack + frame.sum_p] = a4
                bmask_s = 0

                if buf_s == 0 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                if tot_s <u GpuCmdHeader.SIZE then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                movi @t0, GPU_CMD_MAX_BYTES
                if tot_s >u t0 then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                // Validate header magic, version, total_bytes, packet_count
                t0:32 = mem32[buf_s + GpuCmdHeader.magic]
                movi @t1, GPU_CMD_MAGIC
                if t0:32 ~= t1:32 then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0:32 = mem32[buf_s + GpuCmdHeader.version]
                if t0:32 ~= GPU_CMD_VERSION then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                t0:32 = mem32[buf_s + GpuCmdHeader.total_bytes]
                if t0 ~= tot_s then
                    r0 = err.ERR_INVAL
                    goto .done
                end
                rem_s:32 = mem32[buf_s + GpuCmdHeader.packet_count]
                if rem_s:32 >u GPU_CMD_MAX_PACKETS then
                    r0 = err.ERR_RANGE
                    goto .done
                end

                addr_stack @a0, frame.local_sum
                a1 = GpuValidateSummary.SIZE
                invoke mem.zero

                cur_s = GpuCmdHeader.SIZE
                while rem_s ~= 0 do
                    // Require at least GpuPacketHdr.SIZE bytes remaining
                    t0 := tot_s
                    t0 -= cur_s
                    if t0 <u GpuPacketHdr.SIZE then
                        r0 = err.ERR_INVAL
                        goto .done
                    end

                    pkt_s := buf_s
                    pkt_s += cur_s
                    a0 = mem16[pkt_s + GpuPacketHdr.opcode]
                    a1:32 = mem32[pkt_s + GpuPacketHdr.byte_len]

                    // Every packet must be 8-byte aligned and fit strictly inside remaining buffer
                    if a1 <u GpuPacketHdr.SIZE then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    t1 := a1
                    t1 &= 7
                    if t1 ~= 0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end
                    if a1 >u t0 then
                        r0 = err.ERR_INVAL
                        goto .done
                    end

                    if a0 == GPU_CMD_BIND_TABLE then
                        if a1 ~= GpuBindTableEntry.SIZE then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a2:32 = mem32[pkt_s + GpuBindTableEntry.bind_slot]
                        if a2:32 >=u GPU_BINDLESS_MAX_SLOTS then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        a3:32 = mem32[pkt_s + GpuBindTableEntry.surface_id]
                        if a3:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0 = mem64[pkt_s + GpuBindTableEntry.offset]
                        // Require 64-byte alignment so MI_BATCH_BUFFER_START low privilege/address-space bits can never be injected
                        t1 := t0
                        t1 &= 63
                        if t1 ~= 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t1 = mem64[pkt_s + GpuBindTableEntry.length]
                        if t1 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        // Overflow check: end = offset + length must not wrap!
                        t1 += t0
                        if t1 <u t0 then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        mem64[stack + frame.lim_tmp] = t1
                        mem64[stack + frame.i_tmp] = a2

                        // If driver surface table lookup provided, verify surface exists & end <= size_bytes!
                        a0 = mem64[stack + frame.fn_lk]
                        if a0 ~= 0 then
                            a1 = mem64[stack + frame.ctx_lk]
                            a2 := a3
                            invoke _call_lookup
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                            t1 = mem64[stack + frame.lim_tmp]
                            if t1 >u r0 then
                                r0 = err.ERR_RANGE
                                goto .done
                            end
                        end

                        // Mark bind_slot present in 64-bit bound_mask
                        a0 = 1
                        a1 = mem64[stack + frame.i_tmp]
                        invoke math.shift_left_var_64
                        bmask_s |= r0

                        addr_stack @t0, frame.local_sum
                        t1:32 = mem32[t0 + GpuValidateSummary.bind_count]
                        t1 += 1
                        mem32[t0 + GpuValidateSummary.bind_count] = t1:32

                    elseif a0 == GPU_CMD_COMPUTE_DISPATCH then
                        if a1 ~= GpuComputePacket.SIZE then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a2:32 = mem32[pkt_s + GpuComputePacket.shader_sid]
                        if a2:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a0 = mem64[stack + frame.fn_lk]
                        if a0 ~= 0 then
                            a1 = mem64[stack + frame.ctx_lk]
                            invoke _call_lookup
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                        end

                        t0:32 = mem32[pkt_s + GpuComputePacket.buf_count]
                        if t0:32 >u gtypes.GPU_MAX_BUFFERS then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        mem64[stack + frame.lim_tmp] = t0
                        t1 = 0
                        mem64[stack + frame.i_tmp] = t1
                        a2 = mem64[stack + frame.lim_tmp]
                        while t1 <u a2 do
                            a0 := t1
                            a0 <<= 2
                            a0 += GpuComputePacket.buf_slots
                            a1:32 = mem32[pkt_s + a0]
                            a0 := bmask_s
                            invoke _slot_is_bound
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                            t1 = mem64[stack + frame.i_tmp]
                            t1 += 1
                            mem64[stack + frame.i_tmp] = t1
                            a2 = mem64[stack + frame.lim_tmp]
                        end

                        // Validate GpuDispatch grid dimensions & uniform count
                        t0:32 = mem32[pkt_s + GpuComputePacket.dispatch + gtypes.GpuDispatch.grid_x]
                        if t0:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0:32 = mem32[pkt_s + GpuComputePacket.dispatch + gtypes.GpuDispatch.grid_y]
                        if t0:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0:32 = mem32[pkt_s + GpuComputePacket.dispatch + gtypes.GpuDispatch.grid_z]
                        if t0:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0:32 = mem32[pkt_s + GpuComputePacket.dispatch + gtypes.GpuDispatch.num_uniforms]
                        if t0:32 >u gtypes.GPU_MAX_UNIFORMS then
                            r0 = err.ERR_RANGE
                            goto .done
                        end

                        addr_stack @t0, frame.local_sum
                        t1:32 = mem32[t0 + GpuValidateSummary.compute_count]
                        t1 += 1
                        mem32[t0 + GpuValidateSummary.compute_count] = t1:32

                    elseif a0 == GPU_CMD_BARRIER then
                        if a1 ~= GpuBarrierPacket.SIZE then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0:32 = mem32[pkt_s + GpuBarrierPacket.scope_mask]
                        if t0:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0 &= ~GPU_BARRIER_VALID_MASK
                        if t0:32 ~= 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        addr_stack @t0, frame.local_sum
                        t1:32 = mem32[t0 + GpuValidateSummary.barrier_count]
                        t1 += 1
                        mem32[t0 + GpuValidateSummary.barrier_count] = t1:32

                    elseif a0 == GPU_CMD_RENDER_PASS then
                        if a1 ~= GpuRenderPassPacket.SIZE then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        // Verify required VS, FS, VB slots are bound
                        a0 := bmask_s
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.vs_slot]
                        invoke _slot_is_bound
                        if r0 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a0 := bmask_s
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.fs_slot]
                        invoke _slot_is_bound
                        if r0 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        a0 := bmask_s
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.vb_slot]
                        invoke _slot_is_bound
                        if r0 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        // Optional color, depth, index slots (must be bound if != GPU_SLOT_NONE)
                        movi @t1, GPU_SLOT_NONE
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.color_slot]
                        if a1:32 ~= t1:32 then
                            a0 := bmask_s
                            invoke _slot_is_bound
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                        end
                        movi @t1, GPU_SLOT_NONE
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.depth_slot]
                        if a1:32 ~= t1:32 then
                            a0 := bmask_s
                            invoke _slot_is_bound
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                        end
                        movi @t1, GPU_SLOT_NONE
                        a1:32 = mem32[pkt_s + GpuRenderPassPacket.idx_slot]
                        if a1:32 ~= t1:32 then
                            a0 := bmask_s
                            invoke _slot_is_bound
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                        end

                        // Validate Forward+ PS multi-SSBO slots (ssbo_count > 1 requires GPU_PASS_PS_MULTI_BUF)
                        t0:32 = mem32[pkt_s + GpuRenderPassPacket.ssbo_count]
                        if t0:32 >u gtypes.GPU_MAX_BUFFERS then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        if t0:32 >u 1 then
                            t1:32 = mem32[pkt_s + GpuRenderPassPacket.pass + gtypes.GpuRenderPass.pass_flags]
                            movi @a0, gtypes.GPU_PASS_PS_MULTI_BUF
                            t1 &= a0
                            if t1 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                        end
                        mem64[stack + frame.lim_tmp] = t0
                        t1 = 0
                        mem64[stack + frame.i_tmp] = t1
                        a2 = mem64[stack + frame.lim_tmp]
                        while t1 <u a2 do
                            a0 := t1
                            a0 <<= 2
                            a0 += GpuRenderPassPacket.ssbo_slots
                            a1:32 = mem32[pkt_s + a0]
                            a0 := bmask_s
                            invoke _slot_is_bound
                            if r0 == 0 then
                                r0 = err.ERR_INVAL
                                goto .done
                            end
                            t1 = mem64[stack + frame.i_tmp]
                            t1 += 1
                            mem64[stack + frame.i_tmp] = t1
                            a2 = mem64[stack + frame.lim_tmp]
                        end

                        // Validate render target dimensions & viewport bounds
                        a2:32 = mem32[pkt_s + GpuRenderPassPacket.pass + gtypes.GpuRenderPass.width]
                        a3:32 = mem32[pkt_s + GpuRenderPassPacket.pass + gtypes.GpuRenderPass.height]
                        if a2:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        if a3:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        movi @t0, GPU_MAX_RT_WIDTH
                        if a2:32 >u t0:32 then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        movi @t0, GPU_MAX_RT_HEIGHT
                        if a3:32 >u t0:32 then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        // Viewport x + w <= width && y + h <= height (64-bit, overflow-free)
                        t0:32 = mem32[pkt_s + GpuRenderPassPacket.viewport + gtypes.GpuViewport.x]
                        t1:32 = mem32[pkt_s + GpuRenderPassPacket.viewport + gtypes.GpuViewport.w]
                        if t1:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0 += t1
                        if t0 >u a2 then
                            r0 = err.ERR_RANGE
                            goto .done
                        end
                        t0:32 = mem32[pkt_s + GpuRenderPassPacket.viewport + gtypes.GpuViewport.y]
                        t1:32 = mem32[pkt_s + GpuRenderPassPacket.viewport + gtypes.GpuViewport.h]
                        if t1:32 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0 += t1
                        if t0 >u a3 then
                            r0 = err.ERR_RANGE
                            goto .done
                        end

                        addr_stack @t0, frame.local_sum
                        t1:32 = mem32[t0 + GpuValidateSummary.render_count]
                        t1 += 1
                        mem32[t0 + GpuValidateSummary.render_count] = t1:32

                    elseif a0 == GPU_CMD_SIGNAL_FENCE then
                        if a1 ~= GpuFencePacket.SIZE then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        t0 = mem64[pkt_s + GpuFencePacket.fence_value]
                        if t0 == 0 then
                            r0 = err.ERR_INVAL
                            goto .done
                        end
                        addr_stack @a2, frame.local_sum
                        t1:32 = mem32[a2 + GpuValidateSummary.fence_count]
                        t1 += 1
                        mem32[a2 + GpuValidateSummary.fence_count] = t1:32
                        mem64[a2 + GpuValidateSummary.last_fence_val] = t0

                    else
                        r0 = err.ERR_INVAL
                        goto .done
                    end

                    // Advance cursor by validated packet byte_len
                    a1:32 = mem32[pkt_s + GpuPacketHdr.byte_len]
                    cur_s += a1
                    addr_stack @t0, frame.local_sum
                    t1:32 = mem32[t0 + GpuValidateSummary.packet_count]
                    t1 += 1
                    mem32[t0 + GpuValidateSummary.packet_count] = t1:32
                    rem_s -= 1
                end

                // Exact EOF consumption required (no trailing unvalidated garbage!)
                if cur_s ~= tot_s then
                    r0 = err.ERR_INVAL
                    goto .done
                end

                a0 = mem64[stack + frame.sum_p]
                if a0 ~= 0 then
                    addr_stack @a1, frame.local_sum
                    a2 = GpuValidateSummary.SIZE
                    invoke mem.copy
                end
                r0 = err.OK
            .done:
            end
            ret
        end

end
