// user/lib/gfx/font.asm — Pure Dual-Arch GLYF v2 Typography Engine (Emerald FontService)
// Spec: docs/spec/16-glyf-font-format.md (wire version 2)
// Dependencies: std/gfx/blit.asm, std/compress/deflate.asm, user/lib/gfx/math.asm, user/lib/gfx/color.asm
// Zero OS, zero heap, zero FP/SIMD, 0 bytes emitted on import, 100% PIC (`sysv_x64` + `aapcs64`).
// Regions: text
//
// Rendering pipeline:
//   - Unified GLYF v2 container (1..16 faces, full-file Castagnoli CRC32C verification,
//     strict bounds-checked sections, full Unicode U+0000..U+10FFFF cmap, dual-format kerning).
//   - Authoritative outlines at ALL sizes when optional MTSDF is omitted (`msdf_len == 0`):
//     exact analytic signed-area integer outline rasterizer (cover + area prefix sum,
//     automatic horizontal band striping for huge display sizes in bounded cache arenas),
//     vertical blue-zone & primary interior h-stem grid fitting, on-the-fly miter-clamped
//     Q14 outward vertex normals for polarity-aware optical horizontal stem darkening,
//     4-phase 26.6 subpixel X positioning, grayscale AA default (elementary HIG), and opt-in
//     3x RGB LCD subpixel AA with balanced 5-tap FIR filter [8, 77, 86, 77, 8] / 256.
//   - Optional MTSDF display acceleration (`msdf_len > 0` and >= 28 ppem or FLAG_FORCE_MSDF):
//     pure-integer bilinear Chlumsky evaluator (median(R, G, B) + true-SDF A safety gate).
//   - True 12-bit IEC 61966-2-1 linear-light compositing via color.to_linear12 / color.from_linear12
//     plus shared 8-bucket perceptual contrast LUT from color.contrast_lut_ptr (never embedded in .glyf).
//   - Optional secondary fallback pack (`set_fallback`) for transparent `.notdef` fallback.
//   - Byte-bounded 4-way LRU glyph coverage cache with automatic arena wrap reset.

import "std/gfx/blit.asm" as blit
import "std/compress/deflate.asm" as deflate
import "user/lib/gfx/math.asm" as math
import "user/lib/gfx/color.asm" as color

// ============================================================================
// Public Constants
// ============================================================================

// Status / error codes
OK                  = 0
ERR_INVALID_ARG     = 1
ERR_BAD_PACK        = 2
ERR_CACHE_TOO_SMALL = 3
ERR_NOT_INITIALIZED = 4
ERR_INVALID_FACE    = 5

// Legacy 5-face typography index aliases (mapped cleanly to face slots 0..4)
FACE_SANS_REGULAR   = 0             // Inter Regular (400)
FACE_SANS_MEDIUM    = 1             // Inter Medium (500)
FACE_SANS_SEMIBOLD  = 2             // Inter SemiBold (600)
FACE_SANS_BOLD      = 3             // Inter Bold (700)
FACE_MONO_REGULAR   = 4             // Roboto Mono Regular (400)
MAX_FACES           = 16
FACE_FALLBACK_BASE  = 16            // Fallback pack face indices: 16 .. 16 + fb_num_faces - 1

// GLYF v2 role / slant / width / kerning constants (Spec 16 §3)
ROLE_SANS           = 0
ROLE_SERIF          = 1
ROLE_MONO           = 2
ROLE_DISPLAY        = 3
ROLE_SYMBOL         = 4
ROLE_MAX            = 4

SLANT_UPRIGHT       = 0
SLANT_ITALIC        = 1
SLANT_OBLIQUE       = 2
SLANT_MAX           = 2

WIDTH_NORMAL        = 0
WIDTH_CONDENSED     = 1
WIDTH_EXPANDED      = 2
WIDTH_MAX           = 2

KERN_NONE           = 0
KERN_CLASS_MATRIX   = 1
KERN_SORTED_PAIRS   = 2

PACK_FLAG_HAS_CRC   = 1 << 0

FACE_FLAG_MONOSPACE = 1 << 0
FACE_FLAG_HAS_KERN  = 1 << 1
FACE_FLAG_HAS_MSDF  = 1 << 2
FACE_FLAGS_KNOWN    = 0x7

HSTEM_UNUSED        = -32768

// Rendering & shaping flags (0 = grayscale AA default per elementary HIG)
FLAG_LCD_RGB        = 1 << 0        // opt-in 3x RGB LCD subpixel AA (opaque views only)
FLAG_NO_HINT        = 1 << 1        // disable vertical blue-zone & h-stem snapping
FLAG_NO_DARKEN      = 1 << 2        // disable optical horizontal stem darkening
FLAG_NO_KERN        = 1 << 3        // disable kerning
FLAG_FORCE_MSDF     = 1 << 4        // force Chlumsky MTSDF evaluator when msdf_len > 0
FLAG_TOP_Y          = 1 << 5        // treat base_y as top of line box (+ ascent)
FLAG_MONO_GRID      = 1 << 6        // center each glyph on fixed cell_w pixel grid

// Coverage mask storage modes
MODE_GRAY           = 0
MODE_LCD_RGB        = 1

// Caller-supplied cache buffer layout & minimum capacity
CACHE_SLOTS         = 2048
CACHE_MASK          = 2047
OFF_SLOTS           = 0             // 2048 * 32 = 65,536 B
OFF_SCRATCH         = 65536         // 16,384 B (pts_x[512], pts_y[512], nx_q14[512], sub_row[512])
OFF_DEFLATE_WS      = 81920         // 8,192 B (DEFLATE_SCRATCH_BYTES)
OFF_MSDF_CHUNK      = 90112         // 36,864 B (decompressed MTSDF chunk)
OFF_ARENA           = 126976        // glyph coverage mask arena start
MIN_CACHE_BYTES     = 192512        // OFF_ARENA + 65,536 B minimum cache size

// Internal rasterizer & format limits (Spec 16 §5)
MAX_RAST_COLS       = 512
MAX_RAST_ROWS       = 384
MAX_MSDF_DIM        = 384
MAX_CONTOURS        = 64
MAX_PTS             = 512
MSDF_THRESHOLD_Q6   = 28 * 64
MSDF_CHUNK_CAP      = 36864

GLYF_MAGIC_LE       = 0x46594C47    // "GLYF"
GLYF_VERSION        = 2
GLYF_FILE_HDR_SIZE  = 48
GLYF_FACE_DIR_SIZE  = 16
GLYF_FACE_HDR_SIZE  = 96
GLYF_GLYPH_SIZE     = 24
GLYF_POINT_SIZE     = 6
GLYF_MAX_BYTES      = 64 * 1024 * 1024
GLYF_MAX_STRINGS    = 65536
GLYF_MIN_UPEM       = 64
GLYF_MAX_UPEM       = 16384
GLYF_MAX_GLYPHS     = 65535
GLYF_MAX_KERN_CLS   = 255
GLYF_MAX_UNICODE    = 0x10FFFF

// ============================================================================
// Public & Internal Structs (layout=c with compile-time proofs)
// ============================================================================

// Scaled line metrics output (24 bytes, align 4)
struct LineMetrics, layout=c
    ascent_px:  i32                 // +0  rounded ascent in pixels
    descent_px: i32                 // +4  rounded positive descent depth in pixels
    line_h_px:  i32                 // +8  total line height (ascent + descent + gap)
    x_height:   i32                 // +12 rounded x-height in pixels
    cap_height: i32                 // +16 rounded cap-height in pixels
    mono_adv:   i32                 // +20 reference 'M' advance in pixels (>= 4)
end
assert LineMetrics.SIZE       == 24
assert LineMetrics.ALIGN      == 4
assert LineMetrics.ascent_px  == 0
assert LineMetrics.descent_px == 4
assert LineMetrics.line_h_px  == 8
assert LineMetrics.x_height   == 12
assert LineMetrics.cap_height == 16
assert LineMetrics.mono_adv   == 20

// Text draw & measure parameters (32 bytes, align 4)
struct DrawParams, layout=c
    face:    u32                    // +0  face index (0..num_faces-1)
    ppem_q6: u32                    // +4  font size in 26.6 pixels per em (e.g. 14 * 64)
    x_q6:    i32                    // +8  starting pen X in 26.6 subpixels
    base_y:  i32                    // +12 baseline Y (or line top if FLAG_TOP_Y)
    fg_argb: u32                    // +16 straight ARGB8888 text color
    flags:   u32                    // +20 bitmask of FLAG_*
    cell_w:  i32                    // +24 pixel cell width when FLAG_MONO_GRID is set
    _pad:    u32                    // +28 reserved (0)
end
assert DrawParams.SIZE    == 32
assert DrawParams.ALIGN   == 4
assert DrawParams.face    == 0
assert DrawParams.ppem_q6 == 4
assert DrawParams.x_q6    == 8
assert DrawParams.base_y  == 12
assert DrawParams.fg_argb == 16
assert DrawParams.flags   == 20
assert DrawParams.cell_w  == 24
assert DrawParams._pad    == 28

// Cache & rasterizer telemetry (24 bytes, align 4)
struct Stats, layout=c
    hits:          u32              // +0  coverage cache hits
    misses:        u32              // +4  coverage cache misses
    outline_rasts: u32              // +8  analytic outline rasterizations
    msdf_rasts:    u32              // +12 Chlumsky MTSDF evaluations
    resets:        u32              // +16 automatic arena wrap resets
    arena_used:    u32              // +20 current mask arena bytes used
end
assert Stats.SIZE          == 24
assert Stats.ALIGN         == 4
assert Stats.hits          == 0
assert Stats.misses        == 4
assert Stats.outline_rasts == 8
assert Stats.msdf_rasts    == 12
assert Stats.resets        == 16
assert Stats.arena_used    == 20

// Public face metadata output (72 bytes, align 8)
struct FaceInfo, layout=c
    family_ptr:  u64                // +0  *const u8 UTF-8 family name in pack string table (0 if empty)
    family_len:  u32                // +8  UTF-8 byte length of family name
    style_len:   u32                // +12 UTF-8 byte length of style name
    style_ptr:   u64                // +16 *const u8 UTF-8 style name in pack string table (0 if empty)
    license_ptr: u64                // +24 *const u8 UTF-8 SPDX/license tag (0 if omitted)
    license_len: u32                // +32 UTF-8 byte length of license tag
    role:        u32                // +36 ROLE_* (0..4)
    slant:       u32                // +40 SLANT_* (0..2)
    weight:      u32                // +44 CSS weight (100..900)
    width_class: u32                // +48 WIDTH_* (0..2)
    kern_format: u32                // +52 KERN_* (0..2)
    flags:       u32                // +56 FACE_FLAG_*
    glyph_count: u32                // +60 number of glyphs (1..65535)
    upem:        u32                // +64 units per em (64..16384)
    _pad:        u32                // +68 tail alignment padding
end
assert FaceInfo.SIZE        == 72
assert FaceInfo.ALIGN       == 8
assert FaceInfo.family_ptr  == 0
assert FaceInfo.family_len  == 8
assert FaceInfo.style_len   == 12
assert FaceInfo.style_ptr   == 16
assert FaceInfo.license_ptr == 24
assert FaceInfo.license_len == 32
assert FaceInfo.role        == 36
assert FaceInfo.slant       == 40
assert FaceInfo.weight      == 44
assert FaceInfo.width_class == 48
assert FaceInfo.kern_format == 52
assert FaceInfo.flags       == 56
assert FaceInfo.glyph_count == 60
assert FaceInfo.upem        == 64

// Caller-owned FontService context (392 bytes, align 8)
struct Service, layout=c
    pack_ptr:       u64             // +0   *const u8 primary GLYF v2 binary pack
    pack_len:       u64             // +8   primary pack byte length
    cache_ptr:      u64             // +16  *u8 caller-provided cache memory
    cache_cap:      u64             // +24  cache byte capacity (>= MIN_CACHE_BYTES)
    cc_ptr:         u64             // +32  *const u8 8x256 perceptual contrast LUT (from color.asm)
    fb_pack_ptr:    u64             // +40  *const u8 optional fallback GLYF v2 binary pack
    fb_pack_len:    u64             // +48  fallback pack byte length
    face_offs:      u32[16]         // +56  validated primary face offsets within pack_ptr
    face_lens:      u32[16]         // +120 validated primary face byte lengths
    fb_face_offs:   u32[16]         // +184 validated fallback face offsets within fb_pack_ptr
    fb_face_lens:   u32[16]         // +248 validated fallback face byte lengths
    strings_off:    u32             // +312 primary string table offset
    strings_len:    u32             // +316 primary string table length
    fb_strings_off: u32             // +320 fallback string table offset
    fb_strings_len: u32             // +324 fallback string table length
    valid:          u32             // +328 1 when initialized
    num_faces:      u32             // +332 number of faces in primary pack (1..16)
    fb_valid:       u32             // +336 1 when fallback pack attached
    fb_num_faces:   u32             // +340 number of faces in fallback pack (1..16)
    arena_pos:      u32             // +344 current mask arena bump cursor
    arena_cap:      u32             // +348 mask arena byte capacity
    msdf_cur_face:  u32             // +352 cached decompressed MTSDF chunk face tag (0..31)
    msdf_cur_cid:   u32             // +356 cached decompressed MTSDF chunk index
    msdf_cur_len:   u32             // +360 cached decompressed MTSDF chunk raw length
    hits:           u32             // +364 cache hit counter
    misses:         u32             // +368 cache miss counter
    outline_rasts:  u32             // +372 outline rasterization counter
    msdf_rasts:     u32             // +376 MTSDF evaluation counter
    resets:         u32             // +380 arena reset counter
    lru_clock:      u32             // +384 monotonic 4-way LRU timestamp
    _pad0:          u32             // +388 tail alignment padding
end
assert Service.SIZE           == 392
assert Service.ALIGN          == 8
assert Service.pack_ptr       == 0
assert Service.pack_len       == 8
assert Service.cache_ptr      == 16
assert Service.cache_cap      == 24
assert Service.cc_ptr         == 32
assert Service.fb_pack_ptr    == 40
assert Service.fb_pack_len    == 48
assert Service.face_offs      == 56
assert Service.face_lens      == 120
assert Service.fb_face_offs   == 184
assert Service.fb_face_lens   == 248
assert Service.strings_off    == 312
assert Service.strings_len    == 316
assert Service.fb_strings_off == 320
assert Service.fb_strings_len == 324
assert Service.valid          == 328
assert Service.num_faces      == 332
assert Service.fb_valid       == 336
assert Service.fb_num_faces   == 340
assert Service.arena_pos      == 344
assert Service.arena_cap      == 348
assert Service.msdf_cur_face  == 352
assert Service.msdf_cur_cid   == 356
assert Service.msdf_cur_len   == 360
assert Service.hits           == 364
assert Service.misses         == 368
assert Service.outline_rasts  == 372
assert Service.msdf_rasts     == 376
assert Service.resets         == 380
assert Service.lru_clock      == 384

// Internal pack validation output (144 bytes, align 4)
struct PackMeta, layout=c
    face_offs:   u32[16]            // +0   validated face offsets
    face_lens:   u32[16]            // +64  validated face lengths
    num_faces:   u32                // +128 face count (1..16)
    strings_off: u32                // +132 string table offset
    strings_len: u32                // +136 string table length
    _pad:        u32                // +140
end
assert PackMeta.SIZE        == 144
assert PackMeta.face_offs   == 0
assert PackMeta.face_lens   == 64
assert PackMeta.num_faces   == 128
assert PackMeta.strings_off == 132
assert PackMeta.strings_len == 136

// Internal glyph coverage cache slot (32 bytes, power-of-2 for fast shift indexing)
struct CacheSlot, layout=c
    key:      u64                   // +0  packed glyph/size/phase/mode/flags key
    mask_off: u32                   // +8  byte offset inside mask arena
    lru_tick: u32                   // +12 last-used monotonic tick
    w:        u16                   // +16 coverage width in pixels
    h:        u16                   // +18 coverage height in pixels
    bear_x:   i16                   // +20 horizontal bearing (px)
    bear_y:   i16                   // +22 vertical bearing from baseline upward (px)
    stride:   u16                   // +24 mask row stride in bytes (w or 3*w)
    mode:     u8                    // +26 MODE_GRAY or MODE_LCD_RGB
    valid:    u8                    // +27 1 if slot populated
    _pad:     u32                   // +28
end
assert CacheSlot.SIZE     == 32
assert CacheSlot.ALIGN    == 8
assert CacheSlot.key      == 0
assert CacheSlot.mask_off == 8
assert CacheSlot.lru_tick == 12
assert CacheSlot.w        == 16
assert CacheSlot.h        == 18
assert CacheSlot.bear_x   == 20
assert CacheSlot.bear_y   == 22
assert CacheSlot.stride   == 24
assert CacheSlot.mode     == 26
assert CacheSlot.valid    == 27

// Internal vertical blue-zone warp coordinates (32 bytes)
struct BlueZones, layout=c
    z0:  i32                        // +0  unhinted descent (26.6)
    z2:  i32                        // +4  unhinted x-height (26.6)
    z3:  i32                        // +8  unhinted cap-height (26.6)
    z4:  i32                        // +12 unhinted ascent (26.6)
    z0p: i32                        // +16 snapped descent (26.6)
    z2p: i32                        // +20 snapped x-height (26.6)
    z3p: i32                        // +24 snapped cap-height (26.6)
    z4p: i32                        // +28 snapped ascent (26.6)
end
assert BlueZones.SIZE == 32
assert BlueZones.z0   == 0
assert BlueZones.z2   == 4
assert BlueZones.z3   == 8
assert BlueZones.z4   == 12
assert BlueZones.z0p  == 16
assert BlueZones.z2p  == 20
assert BlueZones.z3p  == 24
assert BlueZones.z4p  == 28

// Internal signed-area cell grid descriptor (24 bytes)
struct AreaGrid, layout=c
    area:  u64                      // +0  *i32 per-cell trapezoidal area
    cover: u64                      // +8  *i32 per-cell coverage delta
    cols:  i32                      // +16 subpixel column count
    rows:  i32                      // +20 pixel row count
end
assert AreaGrid.SIZE  == 24
assert AreaGrid.area  == 0
assert AreaGrid.cover == 8
assert AreaGrid.cols  == 16
assert AreaGrid.rows  == 20

// Internal glyph rasterization request (40 bytes)
struct RastRequest, layout=c
    fb:       u64                   // +0  *const u8 validated face base
    face_len: u32                   // +8  validated face byte length
    face:     u32                   // +12 face index
    pgid:     u32                   // +16 packed glyph id
    ppem_q6:  u32                   // +20 font size in 26.6
    phase:    u32                   // +24 subpixel X phase (0..3)
    mode:     u32                   // +28 MODE_GRAY or MODE_LCD_RGB
    flags:    u32                   // +32 effective flags
    _pad:     u32                   // +36
end
assert RastRequest.SIZE     == 40
assert RastRequest.fb       == 0
assert RastRequest.face_len == 8
assert RastRequest.face     == 12
assert RastRequest.pgid     == 16
assert RastRequest.ppem_q6  == 20
assert RastRequest.phase    == 24
assert RastRequest.mode     == 28
assert RastRequest.flags    == 32

// ============================================================================
// Machine-Checked Routine Contracts
// ============================================================================

contract _clear_cache_slots
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _face_slice
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _crc32c_pack
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

contract _validate_glyphs_outlines
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract _validate_pack
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 640
    stack_net 0
end

contract _init_impl
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 896
    stack_net 0
end

contract _resolve_face_in_pack
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract _compute_contour_normals_x
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract _decode_utf8
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0, abi.ret1
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _cmap_lookup
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 160
    stack_net 0
end

contract _kern_lookup
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 192
    stack_net 0
end

contract _warp_y_q6
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.ret1, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract _hint_x_stems
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 768
    stack_net 0
end

contract _area_add_cell
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _area_emit_row_seg
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 256
    stack_net 0
end

contract _area_emit_line
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

contract _area_emit_quad
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 768
    stack_net 0
end

contract _arena_alloc
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 64
    stack_net 0
end

contract _raster_outline_to_slot
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 1536
    stack_net 0
end

contract _ensure_msdf_chunk
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 512
    stack_net 0
end

contract _med3_u32
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

contract _raster_msdf_to_slot
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 896
    stack_net 0
end

contract _get_glyph_slot
    inputs    abi.arg0, abi.arg1
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 1792
    stack_net 0
end

contract _blit_glyph_linear
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret0, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

// Public API contracts

// init(service: *Service, pack_ptr: *const u8, pack_len: u64, cache_ptr: *u8, cache_cap: u64) -> err: u64
// hydro: function init(service: *Service, pack_ptr: *const u8, pack_len: u64, cache_ptr: *u8, cache_cap: u64): u64
contract init
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 896
    stack_net 0
end

// init_trusted(service: *Service, pack_ptr: *const u8, pack_len: u64, cache_ptr: *u8, cache_cap: u64) -> err: u64
// hydro: function init_trusted(service: *Service, pack_ptr: *const u8, pack_len: u64, cache_ptr: *u8, cache_cap: u64): u64
contract init_trusted
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 896
    stack_net 0
end

// set_fallback(service: *Service, fb_pack_ptr: *const u8, fb_pack_len: u64) -> err: u64
// hydro: function set_fallback(service: *Service, fb_pack_ptr: *const u8, fb_pack_len: u64): u64
contract set_fallback
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 896
    stack_net 0
end

// resolve_face(service: *const Service, role: u32, weight: u32, slant: u32) -> face_idx: u32
// hydro: function resolve_face(service: *const Service, role: u32, weight: u32, slant: u32): u32
contract resolve_face
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 320
    stack_net 0
end

// face_info(service: *const Service, face_idx: u32, out_info: *FaceInfo) -> err: u64
// hydro: function face_info(service: *const Service, face_idx: u32, out_info: *FaceInfo): u64
contract face_info
    inputs    abi.arg0, abi.arg1, abi.arg2
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 128
    stack_net 0
end

// reset_cache(service: *Service)
// hydro: function reset_cache(service: *Service)
contract reset_cache
    inputs    abi.arg0
    outputs   none
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.t0, abi.t1, flags
    stack_max 0
    stack_net 0
end

// line_metrics(service: *const Service, face: u32, ppem_q6: u32, out_metrics: *LineMetrics) -> err: u64
// hydro: function line_metrics(service: *const Service, face: u32, ppem_q6: u32, out_metrics: *LineMetrics): u64
contract line_metrics
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 288
    stack_net 0
end

// measure_text(service: *const Service, params: *const DrawParams, text_ptr: *const u8, text_len: u64) -> width_q6: i32
// hydro: function measure_text(service: *const Service, params: *const DrawParams, text_ptr: *const u8, text_len: u64): i32
contract measure_text
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3
    outputs   abi.ret0
    clobbers  abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4, abi.arg5, abi.ret1, abi.t0, abi.t1, flags
    stack_max 512
    stack_net 0
end

// draw_text(service: *Service, surf: *blit.BlitSurface, params: *const DrawParams, text_ptr: *const u8, text_len: u64) -> end_x_q6: i32
// hydro: function draw_text(service: *Service, surf: *blit.BlitSurface, params: *const DrawParams, text_ptr: *const u8, text_len: u64): i32
contract draw_text
    inputs    abi.arg0, abi.arg1, abi.arg2, abi.arg3, abi.arg4
    outputs   abi.ret0
    clobbers  abi.volatile_gp, flags
    stack_max 2304
    stack_net 0
end

// stats(service: *const Service, out_stats: *Stats)
// hydro: function stats(service: *const Service, out_stats: *Stats)
contract stats
    inputs    abi.arg0, abi.arg1
    outputs   none
    clobbers  abi.t0, flags
    stack_max 0
    stack_net 0
end

// ============================================================================
// Executable Code (region text)
// ============================================================================

region text, align=16

// _clear_cache_slots(arg0=service)
_clear_cache_slots:
    do
        let svc @ abi.arg0, slot_p @ abi.arg1, cnt @ abi.arg2
        let t0 @ abi.t0, t1 @ abi.t1

        slot_p = mem64[svc + Service.cache_ptr]
        if slot_p == 0 then
            ret
        end
        movi @cnt, CACHE_SLOTS
        t0 = 0
        while cnt ~= 0 do
            mem64[slot_p + CacheSlot.key] = t0
            mem8[slot_p + CacheSlot.valid] = t0:32
            mem32[slot_p + CacheSlot.lru_tick] = t0:32
            slot_p += CacheSlot.SIZE
            cnt -= 1
        end
        mem32[svc + Service.arena_pos] = t0:32
        mem32[svc + Service.lru_clock] = t0:32
        movi @t1, 0xFFFFFFFF
        mem32[svc + Service.msdf_cur_face] = t1:32
        mem32[svc + Service.msdf_cur_cid] = t1:32
        mem32[svc + Service.msdf_cur_len] = t0:32
        ret
    end

// _face_slice(arg0=service, arg1=face) -> (ret0=fb, ret1=face_len)
// Supports primary faces [0..num_faces) and fallback faces [FACE_FALLBACK_BASE .. FACE_FALLBACK_BASE + fb_num_faces).
_face_slice:
    do
        let svc @ abi.arg0, face @ abi.arg1
        let r_fb @ abi.ret0, r_len @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        face:32 := face:32
        if face >=u FACE_FALLBACK_BASE then
            t0:32 = mem32[svc + Service.fb_valid]
            if t0 ~= 0 then
                t1 := face
                t1 -= FACE_FALLBACK_BASE
                t0:32 = mem32[svc + Service.fb_num_faces]
                if t1 <u t0 then
                    t0 := svc
                    t0 += Service.fb_face_offs
                    face:32 = mem32[t0 + t1 * 4]

                    t0 := svc
                    t0 += Service.fb_face_lens
                    t0:32 = mem32[t0 + t1 * 4]

                    t1 = mem64[svc + Service.fb_pack_ptr]
                    t1 += face
                    r_fb := t1
                    r_len := t0
                    ret
                end
            end
            face = 0
        else
            t0:32 = mem32[svc + Service.num_faces]
            if face >=u t0 then
                face = 0
            end
        end

        // Load validated primary face_offs[face] and face_lens[face]
        t0 := svc
        t0 += Service.face_offs
        t1:32 = mem32[t0 + face * 4]

        t0 := svc
        t0 += Service.face_lens
        t0:32 = mem32[t0 + face * 4]

        // Compute fb = pack_ptr + face_off (assign ret0/ret1 safely across x64/arm64)
        face = mem64[svc + Service.pack_ptr]
        face += t1
        r_fb := face
        r_len := t0
        ret
    end

// _crc32c_pack(arg0=data, arg1=len) -> ret0=crc32c (Castagnoli 0x82F63B78, bytes [16..20) zeroed)
_crc32c_pack:
    do
        let data_in @ abi.arg0, len_in @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.s0, abi.s1, abi.s2, abi.s3, locals(tbl: u8[64]), align 16
            let tbl_p @ abi.s0, crc @ abi.s1, idx @ abi.s2, poly @ abi.s3
            let b @ abi.arg2, k @ abi.arg3

            // Build 16-entry nibble CRC32C table on stack (zero rodata required)
            addr_stack @tbl_p, frame.tbl
            movi @poly, 0x82F63B78
            idx = 0
            while idx <u 16 do
                crc:32 := idx:32
                k = 4
                while k ~= 0 do
                    t0:32 := crc:32
                    t0:32 &= 1
                    crc:32 >>= 1
                    if t0 ~= 0 then
                        crc:32 ~= poly:32
                    end
                    k -= 1
                end
                mem32[tbl_p + idx * 4] = crc:32
                idx += 1
            end

            // Stream bytes [0..len_in), substituting 0 for [16..20)
            movi @crc, 0xFFFFFFFF
            idx = 0
            while idx <u len_in do
                if idx >=u 16 then
                    if idx <u 20 then
                        b = 0
                    else
                        b = mem8[data_in + idx]
                    end
                else
                    b = mem8[data_in + idx]
                end

                // Low nibble
                t0:32 := crc:32
                t0:32 ~= b:32
                t0:32 &= 15
                crc:32 >>= 4
                t1:32 = mem32[tbl_p + t0 * 4]
                crc:32 ~= t1:32

                // High nibble
                b:32 >>= 4
                t0:32 := crc:32
                t0:32 ~= b:32
                t0:32 &= 15
                crc:32 >>= 4
                t1:32 = mem32[tbl_p + t0 * 4]
                crc:32 ~= t1:32

                idx += 1
            end

            crc:32 = ~crc:32
            res:32 := crc:32
        end
        ret
    end

// _validate_glyphs_outlines(arg0=fb, arg1=glyphs_off, arg2=outlines_off, arg3=outlines_len, arg4=glyph_count) -> ret0=err
// Upfront Spec 16 §3.5/§3.6/§5 validation of every GlyphEntry and outline record inside a face.
_validate_glyphs_outlines:
    do
        let fb_in @ abi.arg0, goff_in @ abi.arg1, ooff_in @ abi.arg2, olen_in @ abi.arg3, gcnt_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(goff: u64, ooff: u64, olen: u64, gcnt: u64, o_abs: u64, ncont: u64, npts: u64, hdr_b: u64), align 16
            let fb @ abi.s0, g @ abi.s1, ge_off @ abi.s2, rec_off @ abi.s3, rec_len @ abi.s4, acc @ abi.s5

            fb := fb_in
            mem64[stack + frame.goff] = goff_in
            mem64[stack + frame.ooff] = ooff_in
            mem64[stack + frame.olen] = olen_in
            mem64[stack + frame.gcnt] = gcnt_in

            g = 0
            while g == g do
                t0 = mem64[stack + frame.gcnt]
                if g >=u t0 then
                    break
                end

                // ge_off = goff + g * 24
                ge_off := g
                t0 := g
                ge_off <<= 4
                t0 <<= 3
                ge_off += t0
                t0 = mem64[stack + frame.goff]
                ge_off += t0

                a0 := fb
                a1 := ge_off
                a1 += 16
                invoke math.read_le32_u
                rec_off := res

                a0 := fb
                a1 := ge_off
                a1 += 20
                invoke math.read_le32_u
                rec_len := res

                if rec_len == 0 then
                    if rec_off ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                else
                    t0 := rec_off
                    t0 &= 1
                    if t0 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 = mem64[stack + frame.olen]
                    if rec_off >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 -= rec_off
                    if rec_len >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if rec_len <u 4 then
                        res = ERR_BAD_PACK
                        goto .done
                    end

                    t0 = mem64[stack + frame.ooff]
                    t0 += rec_off
                    mem64[stack + frame.o_abs] = t0

                    // contour_count (+0) in [1, 64], total_points (+2) in [3, 512]
                    a0 := fb
                    a1 := t0
                    invoke math.read_le16_u
                    if res == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if res >u MAX_CONTOURS then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    mem64[stack + frame.ncont] = res

                    a0 := fb
                    a1 = mem64[stack + frame.o_abs]
                    a1 += 2
                    invoke math.read_le16_u
                    if res <u 3 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if res >u MAX_PTS then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    mem64[stack + frame.npts] = res

                    // hdr_b = (4 + ncont*2 + 3) & ~3; hdr_b + npts*6 <= rec_len
                    t0 = mem64[stack + frame.ncont]
                    t0 <<= 1
                    t0 += 7
                    t0 >>= 2
                    t0 <<= 2
                    mem64[stack + frame.hdr_b] = t0

                    t1 := res
                    a0 := res
                    t1 <<= 2
                    a0 <<= 1
                    t1 += a0
                    t1 += t0
                    if t1 >u rec_len then
                        res = ERR_BAD_PACK
                        goto .done
                    end

                    // Validate contour_lens[0..ncont-1]: each >= 3, sum == total_points
                    rec_off = 0                 // c
                    acc = 0                     // sum_pts
                    while rec_off == rec_off do
                        t0 = mem64[stack + frame.ncont]
                        if rec_off >=u t0 then
                            break
                        end
                        a0 := fb
                        a1 = mem64[stack + frame.o_abs]
                        a1 += 4
                        t1 := rec_off
                        t1 <<= 1
                        a1 += t1
                        invoke math.read_le16_u
                        if res <u 3 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        acc += res
                        rec_off += 1
                    end
                    t0 = mem64[stack + frame.npts]
                    if acc ~= t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end

                    // Validate OutlinePoint on_curve <= 1 and flags == 0
                    rec_off = mem64[stack + frame.o_abs]
                    t1 = mem64[stack + frame.hdr_b]
                    rec_off += t1
                    rec_off += fb               // raw point cursor
                    acc = 0
                    while acc <u t0 do
                        a0 = mem8[rec_off + 4]
                        if a0 >u 1 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        a0 = mem8[rec_off + 5]
                        if a0 ~= 0 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        rec_off += 6
                        acc += 1
                    end
                end

                g += 1
            end

            res = OK
        .done:
        end
        ret
    end

// _validate_pack(arg0=pack_ptr, arg1=pack_len, arg2=out_meta, arg3=trusted) -> ret0=err (OK or ERR_BAD_PACK)
// When trusted != 0 (OS-sealed RO Slot 4 VMO), skips O(file) _crc32c_pack and O(glyphs) _validate_glyphs_outlines.
_validate_pack:
    do
        let pack_in @ abi.arg0, plen_in @ abi.arg1, meta_in @ abi.arg2, trusted_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if pack_in == 0 then
            res = ERR_BAD_PACK
            ret
        end
        if plen_in <u GLYF_FILE_HDR_SIZE then
            res = ERR_BAD_PACK
            ret
        end
        movi @t0, GLYF_MAX_BYTES
        if plen_in >u t0 then
            res = ERR_BAD_PACK
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pack: u64, plen: u64, meta: u64, trusted: u64, nfaces: u64, str_off: u64, str_len: u64, file_prev_end: u64, stored_crc: u64, flags: u64, fi: u64, foff: u64, flen: u64, fb: u64, dir_role: u64, dir_slant: u64, dir_wt: u64, dir_flags: u64, glyph_cnt: u64, kfmt: u64, sec_off: u64, sec_len: u64, sec_end: u64, glyphs_off_loc: u64, prev_end: u64, run_cnt: u64, ri: u64), align 16
            let pack_r @ abi.s0, fb_r @ abi.s1, flen_r @ abi.s2, fi_r @ abi.s3, tmp_r @ abi.s4, tmp2_r @ abi.s5

            mem64[stack + frame.pack] = pack_in
            mem64[stack + frame.plen] = plen_in
            mem64[stack + frame.meta] = meta_in
            mem64[stack + frame.trusted] = trusted_in
            pack_r := pack_in

            // Magic "GLYF" (+0)
            a0 := pack_r
            a1 = 0
            invoke math.read_le32_u
            movi @t0, GLYF_MAGIC_LE
            if res ~= t0 then
                res = ERR_BAD_PACK
                goto .done
            end

            // Version == 2 (+4)
            a0 := pack_r
            a1 = 4
            invoke math.read_le16_u
            if res ~= GLYF_VERSION then
                res = ERR_BAD_PACK
                goto .done
            end

            // face_count in 1..MAX_FACES (+6)
            a0 := pack_r
            a1 = 6
            invoke math.read_le16_u
            if res == 0 then
                res = ERR_BAD_PACK
                goto .done
            end
            if res >u MAX_FACES then
                res = ERR_BAD_PACK
                goto .done
            end
            mem64[stack + frame.nfaces] = res

            // flags (+8): only bit 0 (PACK_FLAG_HAS_CRC) allowed
            a0 := pack_r
            a1 = 8
            invoke math.read_le32_u
            mem64[stack + frame.flags] = res
            t0 := res
            t0 >>= 1
            if t0 ~= 0 then
                res = ERR_BAD_PACK
                goto .done
            end

            // total_bytes (+12) MUST equal pack_len
            a0 := pack_r
            a1 = 12
            invoke math.read_le32_u
            t0 = mem64[stack + frame.plen]
            if res ~= t0 then
                res = ERR_BAD_PACK
                goto .done
            end

            // stored crc32c (+16)
            a0 := pack_r
            a1 = 16
            invoke math.read_le32_u
            mem64[stack + frame.stored_crc] = res

            // face_dir_off (+20) MUST be 48
            a0 := pack_r
            a1 = 20
            invoke math.read_le32_u
            if res ~= GLYF_FILE_HDR_SIZE then
                res = ERR_BAD_PACK
                goto .done
            end

            // strings_off (+24), strings_len (+28)
            a0 := pack_r
            a1 = 24
            invoke math.read_le32_u
            mem64[stack + frame.str_off] = res
            t0 := res
            t0 &= 3
            if t0 ~= 0 then
                res = ERR_BAD_PACK
                goto .done
            end

            a0 := pack_r
            a1 = 28
            invoke math.read_le32_u
            mem64[stack + frame.str_len] = res
            movi @t0, GLYF_MAX_STRINGS
            if res >u t0 then
                res = ERR_BAD_PACK
                goto .done
            end

            // Reserved words (+32..+44) MUST be 0
            fi_r = 32
            while fi_r <u 48 do
                a0 := pack_r
                a1 := fi_r
                invoke math.read_le32_u
                if res ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                fi_r += 4
            end

            // Face directory & strings bounds
            t0 = mem64[stack + frame.nfaces]
            t0 <<= 4                // nfaces * 16
            t0 += GLYF_FILE_HDR_SIZE
            t1 = mem64[stack + frame.plen]
            if t0 >u t1 then
                res = ERR_BAD_PACK
                goto .done
            end
            tmp_r = mem64[stack + frame.str_off]
            if tmp_r <u t0 then
                res = ERR_BAD_PACK
                goto .done
            end
            if tmp_r >u t1 then
                res = ERR_BAD_PACK
                goto .done
            end
            t1 -= tmp_r
            tmp2_r = mem64[stack + frame.str_len]
            if tmp2_r >u t1 then
                res = ERR_BAD_PACK
                goto .done
            end

            // File-level monotonic cursor starts after 4-byte-aligned string table
            t0 := tmp_r
            t0 += tmp2_r
            t0 += 3
            t0 >>= 2
            t0 <<= 2
            mem64[stack + frame.file_prev_end] = t0

            // Verify CRC32C if PACK_FLAG_HAS_CRC set (skipped when trusted != 0)
            t1 = mem64[stack + frame.trusted]
            if t1 == 0 then
                t0 = mem64[stack + frame.flags]
                t0 &= PACK_FLAG_HAS_CRC
                if t0 ~= 0 then
                    a0 := pack_r
                    a1 = mem64[stack + frame.plen]
                    invoke _crc32c_pack
                    t0 = mem64[stack + frame.stored_crc]
                    if res ~= t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                end
            end

            // Zero out_meta face arrays
            a0 = mem64[stack + frame.meta]
            t0 = 0
            fi_r = 0
            while fi_r <u MAX_FACES do
                t1 := a0
                t1 += PackMeta.face_offs
                mem32[t1 + fi_r * 4] = t0:32
                t1 := a0
                t1 += PackMeta.face_lens
                mem32[t1 + fi_r * 4] = t0:32
                fi_r += 1
            end

            // Validate each face directory entry & FaceHeader + sections
            fi_r = 0
            while fi_r == fi_r do
                t0 = mem64[stack + frame.nfaces]
                if fi_r >=u t0 then
                    break
                end
                mem64[stack + frame.fi] = fi_r

                // dir_off = 48 + fi_r * 16
                tmp2_r := fi_r
                tmp2_r <<= 4
                tmp2_r += GLYF_FILE_HDR_SIZE

                a0 := pack_r
                a1 := tmp2_r
                invoke math.read_le32_u
                mem64[stack + frame.foff] = res
                tmp_r := res
                t0 := tmp_r
                t0 &= 3
                if t0 ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                a0 := pack_r
                a1 := tmp2_r
                a1 += 4
                invoke math.read_le32_u
                if res <u GLYF_FACE_HDR_SIZE then
                    res = ERR_BAD_PACK
                    goto .done
                end
                flen_r := res
                mem64[stack + frame.flen] = flen_r

                t1 = mem64[stack + frame.plen]
                if tmp_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 -= tmp_r
                if flen_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // File-level monotonic non-overlapping face check
                t0 = mem64[stack + frame.file_prev_end]
                if tmp_r <u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 := tmp_r
                t0 += flen_r
                mem64[stack + frame.file_prev_end] = t0

                // dir_role (+8), dir_slant (+9), dir_weight (+10), dir_flags (+12)
                t0 := pack_r
                t0 += tmp2_r
                t1 = mem8[t0 + 8]
                if t1 >u ROLE_MAX then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.dir_role] = t1

                t1 = mem8[t0 + 9]
                if t1 >u SLANT_MAX then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.dir_slant] = t1

                a0 := pack_r
                a1 := tmp2_r
                a1 += 10
                invoke math.read_le16_u
                if res <u 100 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                if res >u 900 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.dir_wt] = res

                a0 := pack_r
                a1 := tmp2_r
                a1 += 12
                invoke math.read_le32_u
                mem64[stack + frame.dir_flags] = res
                t0 := res
                t0 >>= 3
                if t0 ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Record face offset & length into out_meta
                a0 = mem64[stack + frame.meta]
                t0 := a0
                t0 += PackMeta.face_offs
                mem32[t0 + fi_r * 4] = tmp_r:32
                t0 := a0
                t0 += PackMeta.face_lens
                mem32[t0 + fi_r * 4] = flen_r:32

                fb_r := pack_r
                fb_r += tmp_r
                mem64[stack + frame.fb] = fb_r

                // Validate FaceHeader string spans against str_len
                // family: off(+0), len(+4)
                a0 := fb_r
                a1 = 0
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 4
                invoke math.read_le16_u
                t1 = mem64[stack + frame.str_len]
                if tmp_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 -= tmp_r
                if res >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // style: off(+8), len(+6)
                a0 := fb_r
                a1 = 8
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 6
                invoke math.read_le16_u
                t1 = mem64[stack + frame.str_len]
                if tmp_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 -= tmp_r
                if res >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // license: off(+12), len(+16)
                a0 := fb_r
                a1 = 12
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 16
                invoke math.read_le16_u
                t1 = mem64[stack + frame.str_len]
                if tmp_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 -= tmp_r
                if res >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Mirror checks: role(+18), slant(+19), weight(+20), flags(+46)
                t0 = mem8[fb_r + 18]
                t1 = mem64[stack + frame.dir_role]
                if t0 ~= t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem8[fb_r + 19]
                t1 = mem64[stack + frame.dir_slant]
                if t0 ~= t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 20
                invoke math.read_le16_u
                t1 = mem64[stack + frame.dir_wt]
                if res ~= t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 46
                invoke math.read_le16_u
                t1 = mem64[stack + frame.dir_flags]
                if res ~= t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // width_class(+22) <= 2, kern_format(+23) <= 2
                t0 = mem8[fb_r + 22]
                if t0 >u WIDTH_MAX then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem8[fb_r + 23]
                if t0 >u KERN_SORTED_PAIRS then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.kfmt] = t0

                // upem(+24) in [64, 16384]
                a0 := fb_r
                a1 = 24
                invoke math.read_le16_u
                if res <u GLYF_MIN_UPEM then
                    res = ERR_BAD_PACK
                    goto .done
                end
                movi @t0, GLYF_MAX_UPEM
                if res >u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // ascent(+26) > 0, descent(+28) <= 0, line_gap(+30) >= 0, x_height(+32) >= 0, cap_height(+34) >= 0
                a0 := fb_r
                a1 = 26
                invoke math.read_le16_s
                if res <=s 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 28
                invoke math.read_le16_s
                if res >s 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 30
                invoke math.read_le16_s
                if res <s 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 32
                invoke math.read_le16_s
                if res <s 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                a0 := fb_r
                a1 = 34
                invoke math.read_le16_s
                if res <s 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // glyph_count(+48) in [1, 65535], reserved(+92) == 0
                a0 := fb_r
                a1 = 48
                invoke math.read_le32_u
                if res == 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                movi @t0, GLYF_MAX_GLYPHS
                if res >u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.glyph_cnt] = res

                a0 := fb_r
                a1 = 92
                invoke math.read_le32_u
                if res ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Validate cmap section (+52 off, +56 len) — canonical section 1 (>= FaceHeader.SIZE)
                t0 = GLYF_FACE_HDR_SIZE
                mem64[stack + frame.sec_end] = t0
                a0 := fb_r
                a1 = 52
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 56
                invoke math.read_le32_u
                tmp2_r := res
                t0 := tmp_r
                t0 &= 3
                if t0 ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem64[stack + frame.sec_end]
                if tmp_r <u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                if tmp2_r <u 260 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                if tmp_r >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 := flen_r
                t1 -= tmp_r
                if tmp2_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.sec_off] = tmp_r
                mem64[stack + frame.sec_len] = tmp2_r
                t0 := tmp_r
                t0 += tmp2_r
                mem64[stack + frame.sec_end] = t0

                // Validate ASCII[128] GIDs < glyph_count
                t0 = 0
                mem64[stack + frame.ri] = t0
                while t0 == t0 do
                    t0 = mem64[stack + frame.ri]
                    if t0 >=u 128 then
                        break
                    end
                    a0 := fb_r
                    a1 := t0
                    a1 <<= 1
                    t1 = mem64[stack + frame.sec_off]
                    a1 += t1
                    invoke math.read_le16_u
                    t1 = mem64[stack + frame.glyph_cnt]
                    if res >=u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 = mem64[stack + frame.ri]
                    t0 += 1
                    mem64[stack + frame.ri] = t0
                end

                // Validate run_count and each CodepointRun
                a0 := fb_r
                a1 = mem64[stack + frame.sec_off]
                a1 += 256
                invoke math.read_le32_u
                mem64[stack + frame.run_cnt] = res
                movi @t0, 0x110000
                if res >u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                // runs_bytes = run_count * 12
                t0 := res
                t0 <<= 3
                t1 := res
                t1 <<= 2
                t0 += t1
                t1 = mem64[stack + frame.sec_len]
                t1 -= 260
                if t0 >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end

                t0 = 0x80
                mem64[stack + frame.prev_end] = t0
                t0 = 0
                mem64[stack + frame.ri] = t0
                while t0 == t0 do
                    t0 = mem64[stack + frame.ri]
                    t1 = mem64[stack + frame.run_cnt]
                    if t0 >=u t1 then
                        break
                    end
                    // roff = sec_off + 260 + ri * 12
                    tmp_r := t0
                    tmp_r <<= 3
                    t0 <<= 2
                    tmp_r += t0
                    t1 = mem64[stack + frame.sec_off]
                    tmp_r += t1
                    tmp_r += 260

                    a0 := fb_r
                    a1 := tmp_r
                    invoke math.read_le32_u
                    tmp2_r := res           // cp_start
                    t0 = mem64[stack + frame.prev_end]
                    if tmp2_r <u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end

                    a0 := fb_r
                    a1 := tmp_r
                    a1 += 4
                    invoke math.read_le32_u
                    if res == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    movi @t0, 0x110000
                    if res >u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := tmp2_r
                    t1 += res               // cp_end
                    if t1 >u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    mem64[stack + frame.prev_end] = t1
                    tmp2_r := res           // count

                    a0 := fb_r
                    a1 := tmp_r
                    a1 += 8
                    invoke math.read_le32_u // gid_start
                    t0 = mem64[stack + frame.glyph_cnt]
                    if res >=u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 -= res
                    if tmp2_r >u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end

                    t0 = mem64[stack + frame.ri]
                    t0 += 1
                    mem64[stack + frame.ri] = t0
                end

                // Validate glyphs section (+60 off, +64 len == glyph_count * 24) — canonical section 2
                a0 := fb_r
                a1 = 60
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 64
                invoke math.read_le32_u
                tmp2_r := res
                t0 := tmp_r
                t0 &= 3
                if t0 ~= 0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem64[stack + frame.sec_end]
                if tmp_r <u t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t0 = mem64[stack + frame.glyph_cnt]
                t1 := t0
                t0 <<= 4
                t1 <<= 3
                t0 += t1                // glyph_cnt * 24
                if tmp2_r ~= t0 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                if tmp_r >u flen_r then
                    res = ERR_BAD_PACK
                    goto .done
                end
                t1 := flen_r
                t1 -= tmp_r
                if tmp2_r >u t1 then
                    res = ERR_BAD_PACK
                    goto .done
                end
                mem64[stack + frame.glyphs_off_loc] = tmp_r
                t0 := tmp_r
                t0 += tmp2_r
                mem64[stack + frame.sec_end] = t0

                // Validate outlines section (+68 off, +72 len) — canonical section 3 (optional)
                a0 := fb_r
                a1 = 68
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 72
                invoke math.read_le32_u
                tmp2_r := res
                if tmp2_r ~= 0 then
                    t0 := tmp_r
                    t0 &= 3
                    if t0 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 = mem64[stack + frame.sec_end]
                    if tmp_r <u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp_r >u flen_r then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := flen_r
                    t1 -= tmp_r
                    if tmp2_r >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 := tmp_r
                    t0 += tmp2_r
                    mem64[stack + frame.sec_end] = t0
                elseif tmp_r ~= 0 then
                    // When outlines_len == 0, outlines_off MUST be 0
                    res = ERR_BAD_PACK
                    goto .done
                end

                // Upfront validation of every GlyphEntry and outline record (Spec 16 §5; skipped when trusted != 0)
                t0 = mem64[stack + frame.trusted]
                if t0 == 0 then
                    a0 := fb_r
                    a1 = mem64[stack + frame.glyphs_off_loc]
                    a2 := tmp_r
                    a3 := tmp2_r
                    a4 = mem64[stack + frame.glyph_cnt]
                    invoke _validate_glyphs_outlines
                    if res ~= OK then
                        goto .done
                    end
                end

                // Validate kern section (+76 off, +80 len) — canonical section 4 (optional)
                a0 := fb_r
                a1 = 76
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 80
                invoke math.read_le32_u
                tmp2_r := res
                t0 = mem64[stack + frame.kfmt]
                t1 = mem64[stack + frame.dir_flags]
                t1 &= FACE_FLAG_HAS_KERN
                if t0 == KERN_NONE then
                    if tmp_r ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp2_r ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if t1 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                else
                    if t1 == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp2_r == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := tmp_r
                    t1 &= 3
                    if t1 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 = mem64[stack + frame.sec_end]
                    if tmp_r <u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp_r >u flen_r then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := flen_r
                    t1 -= tmp_r
                    if tmp2_r >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := tmp_r
                    t1 += tmp2_r
                    mem64[stack + frame.sec_end] = t1
                    mem64[stack + frame.sec_off] = tmp_r
                    mem64[stack + frame.sec_len] = tmp2_r

                    if t0 == KERN_CLASS_MATRIX then
                        if tmp2_r <u 8 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        // nL (+0), nR (+2), reserved (+4)
                        a0 := fb_r
                        a1 := tmp_r
                        invoke math.read_le16_u
                        if res == 0 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        if res >u GLYF_MAX_KERN_CLS then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        mem64[stack + frame.ri] = res   // nL

                        a0 := fb_r
                        a1 := tmp_r
                        a1 += 2
                        invoke math.read_le16_u
                        if res == 0 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        if res >u GLYF_MAX_KERN_CLS then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        mem64[stack + frame.run_cnt] = res // nR

                        a0 := fb_r
                        a1 := tmp_r
                        a1 += 4
                        invoke math.read_le32_u
                        if res ~= 0 then
                            res = ERR_BAD_PACK
                            goto .done
                        end

                        // needed = 8 + 2*align4(glyph_cnt) + align4(nL*nR*2)
                        t0 = mem64[stack + frame.glyph_cnt]
                        t0 += 3
                        t0 >>= 2
                        t0 <<= 3            // 2 * cls_stride
                        t0 += 8
                        t1 = mem64[stack + frame.ri]
                        a0 = mem64[stack + frame.run_cnt]
                        t1 *= a0
                        t1 <<= 1
                        t1 += 3
                        t1 >>= 2
                        t1 <<= 2
                        t0 += t1
                        if t0 >u tmp2_r then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                    else
                        // KERN_SORTED_PAIRS: pair_count (+0), pairs[pair_count] (8 B each)
                        if tmp2_r <u 4 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        a0 := fb_r
                        a1 := tmp_r
                        invoke math.read_le32_u
                        movi @t0, 8388608
                        if res >u t0 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                        t0 := res
                        t0 <<= 3
                        t1 := tmp2_r
                        t1 -= 4
                        if t0 >u t1 then
                            res = ERR_BAD_PACK
                            goto .done
                        end
                    end
                end

                // Validate optional msdf section (+84 off, +88 len)
                a0 := fb_r
                a1 = 84
                invoke math.read_le32_u
                tmp_r := res
                a0 := fb_r
                a1 = 88
                invoke math.read_le32_u
                tmp2_r := res
                t1 = mem64[stack + frame.dir_flags]
                t1 &= FACE_FLAG_HAS_MSDF
                if tmp2_r == 0 then
                    if tmp_r ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if t1 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    a0 := fb_r
                    a1 = 42
                    invoke math.read_le16_u
                    if res ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    a0 := fb_r
                    a1 = 44
                    invoke math.read_le16_u
                    if res ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                else
                    if t1 == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 := tmp_r
                    t0 &= 3
                    if t0 ~= 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 = mem64[stack + frame.sec_end]
                    if tmp_r <u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp2_r <u 8 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    if tmp_r >u flen_r then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t1 := flen_r
                    t1 -= tmp_r
                    if tmp2_r >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    a0 := fb_r
                    a1 = 42
                    invoke math.read_le16_u
                    if res == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    a0 := fb_r
                    a1 = 44
                    invoke math.read_le16_u
                    if res == 0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    // Validate msdf header: nchunks (+0), desc_count (+4), 8 + (desc_count + nchunks) * 12 <= msdf_len
                    a0 := fb_r
                    a1 := tmp_r
                    invoke math.read_le32_u
                    mem64[stack + frame.ri] = res       // nchunks
                    a0 := fb_r
                    a1 := tmp_r
                    a1 += 4
                    invoke math.read_le32_u             // desc_count
                    t0 = mem64[stack + frame.glyph_cnt]
                    if res >u t0 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 = mem64[stack + frame.ri]
                    movi @t1, 65535
                    if t0 >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                    t0 += res
                    t1 := t0
                    t0 <<= 3
                    t1 <<= 2
                    t0 += t1
                    t1 := tmp2_r
                    t1 -= 8
                    if t0 >u t1 then
                        res = ERR_BAD_PACK
                        goto .done
                    end
                end

                fi_r = mem64[stack + frame.fi]
                fi_r += 1
            end

            // Populate remaining out_meta fields
            a0 = mem64[stack + frame.meta]
            t0 = mem64[stack + frame.nfaces]
            mem32[a0 + PackMeta.num_faces] = t0:32
            t0 = mem64[stack + frame.str_off]
            mem32[a0 + PackMeta.strings_off] = t0:32
            t0 = mem64[stack + frame.str_len]
            mem32[a0 + PackMeta.strings_len] = t0:32
            res = OK
        .done:
        end
        ret
    end

// _resolve_face_in_pack(arg0=pack_ptr, arg1=face_offs_ptr, arg2=num_faces, arg3=role, arg4=weight, arg5=slant) -> (ret0=face_idx, ret1=best_pen)
// Spec 16 §4 deterministic nearest-weight face matching.
// Penalty tiers: role mismatch = 0x10000000, slant upright fallback = 0x01000000, other slant = 0x02000000, + |f_weight - weight|.
_resolve_face_in_pack:
    do
        let pack_in @ abi.arg0, offs_in @ abi.arg1, nfaces_in @ abi.arg2
        let role_in @ abi.arg3, wt_in @ abi.arg4, slant_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0, r_pen @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        nfaces_in:32 := nfaces_in:32
        if nfaces_in == 0 then
            movi @res, 0xFFFFFFFF
            r_pen = 0
            r_pen = ~r_pen
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pack: u64, offs: u64, nfaces: u64, role: u64, wt: u64, slant: u64), align 16
            let fi @ abi.s0, best_idx @ abi.s1, best_pen @ abi.s2, fb @ abi.s3, pen @ abi.s4, fwt @ abi.s5

            mem64[stack + frame.pack] = pack_in
            mem64[stack + frame.offs] = offs_in
            mem64[stack + frame.nfaces] = nfaces_in
            role_in:32 := role_in:32
            wt_in:32 := wt_in:32
            slant_in:32 := slant_in:32
            mem64[stack + frame.role] = role_in
            mem64[stack + frame.wt] = wt_in
            mem64[stack + frame.slant] = slant_in

            best_idx = 0
            best_pen = 0
            best_pen = ~best_pen
            fi = 0
            while fi == fi do
                t0 = mem64[stack + frame.nfaces]
                if fi >=u t0 then
                    break
                end
                t1 = mem64[stack + frame.offs]
                t0:32 = mem32[t1 + fi * 4]
                fb = mem64[stack + frame.pack]
                fb += t0

                // f_role (+18), f_slant (+19), f_weight (+20)
                t0 = mem8[fb + 18]
                t1 = mem64[stack + frame.role]
                if t0 == t1 then
                    pen = 0
                else
                    movi @pen, 0x10000000
                end

                t0 = mem8[fb + 19]
                t1 = mem64[stack + frame.slant]
                if t0 ~= t1 then
                    if t0 == SLANT_UPRIGHT then
                        movi @t1, 0x01000000
                    else
                        movi @t1, 0x02000000
                    end
                    pen += t1
                end

                a0 := fb
                a1 = 20
                invoke math.read_le16_u
                fwt := res
                t1 = mem64[stack + frame.wt]
                if fwt >=u t1 then
                    fwt -= t1
                else
                    t1 -= fwt
                    fwt := t1
                end
                // Clamp weight delta to 0xFFFFFF so it never crosses slant/role penalty tiers
                movi @t0, 0x00FFFFFF
                if fwt >u t0 then
                    fwt := t0
                end
                pen += fwt

                if pen <u best_pen then
                    best_pen := pen
                    best_idx := fi
                end
                fi += 1
            end
            res := best_idx
            r_pen := best_pen
        end
        ret
    end

// _compute_contour_normals_x(arg0=pts_raw_ptr, arg1=c_start, arg2=clen, arg3=out_nx_ptr)
// Computes miter-clamped Q14 outward X normals (TrueType CW outer winding: outward = (-dy, dx))
// on-the-fly for a single contour [c_start .. c_start + clen - 1] into i32 out_nx_ptr[c_start + i].
_compute_contour_normals_x:
    do
        let pts_in @ abi.arg0, cstart_in @ abi.arg1, clen_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if clen_in <u 3 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(pts: u64, cstart: u64, clen: u64, out_nx: u64, idx: u64, l0: u64, n0x: u64, n0y: u64, n1x: u64, n1y: u64, bx: u64, by: u64, ux: u64, uy: u64), align 16
            let cur_x @ abi.s0, cur_y @ abi.s1, ddx @ abi.s2, ddy @ abi.s3, px @ abi.s4, py @ abi.s5

            mem64[stack + frame.pts] = pts_in
            mem64[stack + frame.cstart] = cstart_in
            mem64[stack + frame.clen] = clen_in
            mem64[stack + frame.out_nx] = out_in
            t0 = 0
            mem64[stack + frame.idx] = t0

            while t0 == t0 do
                t0 = mem64[stack + frame.idx]
                t1 = mem64[stack + frame.clen]
                if t0 >=u t1 then
                    break
                end

                // Read cur point at (cstart + idx) * 6
                a1 = mem64[stack + frame.cstart]
                a1 += t0
                t1 := a1
                a1 <<= 2
                t1 <<= 1
                a1 += t1
                a0 = mem64[stack + frame.pts]
                invoke math.read_le16_s
                cur_x := res
                a0 = mem64[stack + frame.pts]
                a1 += 2
                invoke math.read_le16_s
                cur_y := res

                // prev = (idx == 0 ? clen - 1 : idx - 1)
                t0 = mem64[stack + frame.idx]
                if t0 == 0 then
                    t0 = mem64[stack + frame.clen]
                end
                t0 -= 1
                a1 = mem64[stack + frame.cstart]
                a1 += t0
                t1 := a1
                a1 <<= 2
                t1 <<= 1
                a1 += t1
                a0 = mem64[stack + frame.pts]
                invoke math.read_le16_s
                px := res
                a0 = mem64[stack + frame.pts]
                a1 += 2
                invoke math.read_le16_s
                py := res

                // Edge 0: (ddx, ddy) = cur - prev; outward normal n0 = (-ddy, ddx) / l0
                ddx := cur_x
                ddx -= px
                ddy := cur_y
                ddy -= py
                t0 := ddx
                t0 *= ddx
                t1 := ddy
                t1 *= ddy
                a0 := t0
                a0 += t1
                invoke math.isqrt_64
                mem64[stack + frame.l0] = res
                if res ~= 0 then
                    a1 := res
                    a0 := ddy
                    a0 = -a0
                    a0 <<= 14
                    invoke math.divide_signed_64
                    mem64[stack + frame.n0x] = res
                    a0 := ddx
                    a0 <<= 14
                    a1 = mem64[stack + frame.l0]
                    invoke math.divide_signed_64
                    mem64[stack + frame.n0y] = res
                else
                    t0 = 0
                    mem64[stack + frame.n0x] = t0
                    mem64[stack + frame.n0y] = t0
                end

                // next = (idx + 1 == clen ? 0 : idx + 1)
                t0 = mem64[stack + frame.idx]
                t0 += 1
                t1 = mem64[stack + frame.clen]
                if t0 >=u t1 then
                    t0 = 0
                end
                a1 = mem64[stack + frame.cstart]
                a1 += t0
                t1 := a1
                a1 <<= 2
                t1 <<= 1
                a1 += t1
                a0 = mem64[stack + frame.pts]
                invoke math.read_le16_s
                px := res
                a0 = mem64[stack + frame.pts]
                a1 += 2
                invoke math.read_le16_s
                py := res

                // Edge 1: (ddx, ddy) = next - cur; outward normal n1 = (-ddy, ddx) / l1
                ddx := px
                ddx -= cur_x
                ddy := py
                ddy -= cur_y
                t0 := ddx
                t0 *= ddx
                t1 := ddy
                t1 *= ddy
                a0 := t0
                a0 += t1
                invoke math.isqrt_64
                if res ~= 0 then
                    px := res               // l1
                    a0 := ddy
                    a0 = -a0
                    a0 <<= 14
                    a1 := px
                    invoke math.divide_signed_64
                    mem64[stack + frame.n1x] = res
                    a0 := ddx
                    a0 <<= 14
                    a1 := px
                    invoke math.divide_signed_64
                    mem64[stack + frame.n1y] = res
                else
                    t0 = 0
                    mem64[stack + frame.n1x] = t0
                    mem64[stack + frame.n1y] = t0
                end

                // Bisector b = n0 + n1; bl = isqrt(bx^2 + by^2)
                ddx = mem64[stack + frame.n0x]
                t0 = mem64[stack + frame.n1x]
                ddx += t0
                mem64[stack + frame.bx] = ddx

                ddy = mem64[stack + frame.n0y]
                t0 = mem64[stack + frame.n1y]
                ddy += t0
                mem64[stack + frame.by] = ddy

                t0 := ddx
                t0 *= ddx
                t1 := ddy
                t1 *= ddy
                a0 := t0
                a0 += t1
                invoke math.isqrt_64
                if res ~= 0 then
                    px := res               // bl
                    a0 = mem64[stack + frame.bx]
                    a0 <<= 14
                    a1 := px
                    invoke math.divide_signed_64
                    mem64[stack + frame.ux] = res

                    a0 = mem64[stack + frame.by]
                    a0 <<= 14
                    a1 := px
                    invoke math.divide_signed_64
                    mem64[stack + frame.uy] = res

                    t0 = mem64[stack + frame.l0]
                    if t0 ~= 0 then
                        // dot_q14 = (ux * n0x + uy * n0y) >>> 14, clamped to [11703, 16384] (miter <= 1.4x)
                        t0 = mem64[stack + frame.ux]
                        t1 = mem64[stack + frame.n0x]
                        t0 *= t1
                        a0 = mem64[stack + frame.uy]
                        t1 = mem64[stack + frame.n0y]
                        a0 *= t1
                        t0 += a0
                        t0 >>>= 14
                        movi @t1, 11703
                        if t0 <s t1 then
                            t0 := t1
                        end
                        movi @t1, 16384
                        if t0 >s t1 then
                            t0 := t1
                        end
                        a0 = mem64[stack + frame.ux]
                        a0 <<= 14
                        a1 := t0
                        invoke math.divide_signed_64
                    else
                        res = mem64[stack + frame.ux]
                    end
                else
                    res = mem64[stack + frame.n0x]
                end

                // Clamp nx_q14 to [-24000, 24000]
                movi @t0, 24000
                if res >s t0 then
                    res := t0
                end
                movi @t0, -24000
                if res <s t0 then
                    res := t0
                end

                t0 = mem64[stack + frame.cstart]
                t1 = mem64[stack + frame.idx]
                t0 += t1
                a1 = mem64[stack + frame.out_nx]
                mem32[a1 + t0 * 4] = res:32

                t1 += 1
                mem64[stack + frame.idx] = t1
            end
        end
        ret
    end

// _decode_utf8(arg0=ptr, arg1=pos, arg2=len) -> (ret0=cp, ret1=adv)
_decode_utf8:
    do
        let s_ptr @ abi.arg0, pos @ abi.arg1, len @ abi.arg2
        let lead @ abi.arg3, cp @ abi.arg4
        let r_cp @ abi.ret0, r_adv @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        t0 := s_ptr
        t0 += pos
        lead = mem8[t0]
        if lead <u 0x80 then
            r_cp := lead
            r_adv = 1
            ret
        end

        // 2-byte UTF-8: 110xxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xE0
        if t1 == 0xC0 then
            t1 := pos
            t1 += 1
            if t1 <u len then
                t1 = mem8[t0 + 1]
                cp := t1
                cp &= 0xC0
                if cp == 0x80 then
                    cp := lead
                    cp &= 0x1F
                    cp <<= 6
                    t1 &= 0x3F
                    cp |= t1
                    if cp >=u 0x80 then
                        r_cp := cp
                        r_adv = 2
                        ret
                    end
                end
            end
            movi @r_cp, 0xFFFD
            r_adv = 1
            ret
        end

        // 3-byte UTF-8: 1110xxxx 10xxxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xF0
        if t1 == 0xE0 then
            t1 := pos
            t1 += 2
            if t1 <u len then
                cp = mem8[t0 + 1]
                t1 := cp
                t1 &= 0xC0
                if t1 == 0x80 then
                    t1 = mem8[t0 + 2]
                    lead &= 0x0F
                    lead <<= 12
                    cp &= 0x3F
                    cp <<= 6
                    lead |= cp
                    cp := t1
                    cp &= 0xC0
                    if cp == 0x80 then
                        t1 &= 0x3F
                        lead |= t1
                        if lead >=u 0x800 then
                            // Reject UTF-16 surrogates U+D800..U+DFFF per RFC 3629
                            t1 := lead
                            t1 >>= 11
                            if t1 ~= 0x1B then
                                r_cp := lead
                                r_adv = 3
                                ret
                            end
                        end
                    end
                end
            end
            movi @r_cp, 0xFFFD
            r_adv = 1
            ret
        end

        // 4-byte UTF-8: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx
        t1 := lead
        t1 &= 0xF8
        if t1 == 0xF0 then
            t1 := pos
            t1 += 3
            if t1 <u len then
                cp = mem8[t0 + 1]
                t1 := cp
                t1 &= 0xC0
                if t1 == 0x80 then
                    lead &= 0x07
                    lead <<= 18
                    cp &= 0x3F
                    cp <<= 12
                    lead |= cp
                    cp = mem8[t0 + 2]
                    t1 := cp
                    t1 &= 0xC0
                    if t1 == 0x80 then
                        cp &= 0x3F
                        cp <<= 6
                        lead |= cp
                        cp = mem8[t0 + 3]
                        t1 := cp
                        t1 &= 0xC0
                        if t1 == 0x80 then
                            cp &= 0x3F
                            lead |= cp
                            movi @t1, 0x10000
                            if lead >=u t1 then
                                movi @t1, 0x10FFFF
                                if lead <=u t1 then
                                    r_cp := lead
                                    r_adv = 4
                                    ret
                                end
                            end
                        end
                    end
                end
            end
        end

        movi @r_cp, 0xFFFD
        r_adv = 1
        ret
    end

// _cmap_lookup(arg0=fb, arg1=cp) -> ret0=pgid (clamped < glyph_count, else 0)
// GLYF v2 Spec 16 §3.4: O(1) ascii[128] + O(log R) sorted CodepointRun[run_count]
_cmap_lookup:
    do
        let fb_in @ abi.arg0, cp_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, mid @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(cp_start: u64, roff: u64), align 16
            let fb @ abi.s0, cp @ abi.s1, cmap_off @ abi.s2, num_g @ abi.s3, lo @ abi.s4, hi @ abi.s5

            fb := fb_in
            cp:32 := cp_in:32

            // glyph_count (+48, u32) and cmap_off (+52, u32)
            a0 := fb
            a1 = 48
            invoke math.read_le32_u
            num_g := res

            a0 := fb
            a1 = 52
            invoke math.read_le32_u
            cmap_off := res

            if cp <u 128 then
                a0 := fb
                a1 := cp
                a1 <<= 1
                a1 += cmap_off
                invoke math.read_le16_u
                if res >=u num_g then
                    res = 0
                end
                goto .done
            end

            // Non-ASCII: u32 run_count at cmap_off+256, CodepointRun[run_count] (12 B each) at cmap_off+260
            a0 := fb
            a1 := cmap_off
            a1 += 256
            invoke math.read_le32_u
            if res == 0 then
                res = 0
                goto .done
            end

            lo = 0
            hi := res
            cmap_off += 260

            while lo <u hi do
                mid := hi
                mid -= lo
                mid >>= 1
                mid += lo
                // roff = cmap_off + mid * 12
                t0 := mid
                t0 <<= 3
                t1 := mid
                t1 <<= 2
                t0 += t1
                t0 += cmap_off
                mem64[stack + frame.roff] = t0

                a0 := fb
                a1 := t0
                invoke math.read_le32_u
                mem64[stack + frame.cp_start] = res
                if cp <u res then
                    hi := mid
                else
                    a0 := fb
                    a1 = mem64[stack + frame.roff]
                    a1 += 4
                    invoke math.read_le32_u
                    t0 = mem64[stack + frame.cp_start]
                    t0 += res               // cp_start + count
                    if cp >=u t0 then
                        lo := mid
                        lo += 1
                    else
                        // Found! gid = gid_start + (cp - cp_start)
                        a0 := fb
                        a1 = mem64[stack + frame.roff]
                        a1 += 8
                        invoke math.read_le32_u
                        t0 = mem64[stack + frame.cp_start]
                        t1 := cp
                        t1 -= t0
                        res += t1
                        if res >=u num_g then
                            res = 0
                        end
                        goto .done
                    end
                end
            end

            res = 0
        .done:
        end
        ret
    end

// _kern_lookup(arg0=fb, arg1=g1, arg2=g2) -> ret0=kern_fu (sign-extended i64)
// GLYF v2 Spec 16 §3.7: KERN_NONE (0), KERN_CLASS_MATRIX (1), KERN_SORTED_PAIRS (2)
_kern_lookup:
    do
        let fb_in @ abi.arg0, g1_in @ abi.arg1, g2_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, mid @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Fast check kern_format (+23) before saving frame!
        t0 = mem8[fb_in + 23]
        if t0 == KERN_NONE then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(kfmt: u64, kern_off: u64, target: u64, poff: u64), align 16
            let fb @ abi.s0, g1 @ abi.s1, g2 @ abi.s2, num_g @ abi.s3, r_s4 @ abi.s4, r_s5 @ abi.s5

            fb := fb_in
            g1:32 := g1_in:32
            g2:32 := g2_in:32
            mem64[stack + frame.kfmt] = t0

            // Check kern_len (+80) > 0 and glyph bounds (+48)
            a0 := fb
            a1 = 80
            invoke math.read_le32_u
            if res == 0 then
                res = 0
                goto .done
            end

            a0 := fb
            a1 = 48
            invoke math.read_le32_u
            num_g := res
            if g1 >=u num_g then
                res = 0
                goto .done
            end
            if g2 >=u num_g then
                res = 0
                goto .done
            end

            a0 := fb
            a1 = 76
            invoke math.read_le32_u
            mem64[stack + frame.kern_off] = res

            t0 = mem64[stack + frame.kfmt]
            if t0 == KERN_CLASS_MATRIX then
                // Header (8 B): u16 nL (+0), u16 nR (+2), u32 reserved (+4)
                a1 := res
                a0 := fb
                invoke math.read_le16_u
                r_s4 := res                 // nL
                if r_s4 == 0 then
                    res = 0
                    goto .done
                end

                a0 := fb
                a1 = mem64[stack + frame.kern_off]
                a1 += 2
                invoke math.read_le16_u
                r_s5 := res                 // nR
                if r_s5 == 0 then
                    res = 0
                    goto .done
                end

                // cls_stride = (num_g + 3) & ~3
                t0 := num_g
                t0 += 3
                t0 >>= 2
                t0 <<= 2

                // cL = fb[kern_off + 8 + g1], cR = fb[kern_off + 8 + cls_stride + g2]
                t1 = mem64[stack + frame.kern_off]
                a1 := fb
                a1 += t1
                a1 += 8
                a0 := a1
                a0 += g1
                g1 = mem8[a0]
                if g1 >=u r_s4 then
                    res = 0
                    goto .done
                end

                a0 := a1
                a0 += t0
                a0 += g2
                g2 = mem8[a0]
                if g2 >=u r_s5 then
                    res = 0
                    goto .done
                end

                // mat_off = kern_off + 8 + 2 * cls_stride + (cL * nR + cR) * 2
                a1 := g1
                a1 *= r_s5
                a1 += g2
                a1 <<= 1
                a1 += t1
                a1 += 8
                t0 <<= 1
                a1 += t0
                a0 := fb
                invoke math.read_le16_s
                goto .done
            elseif t0 == KERN_SORTED_PAIRS then
                // Header (4 B): u32 pair_count (+0); KernPair[pair_count] (8 B each) at +4
                a1 := res
                a0 := fb
                invoke math.read_le32_u
                if res == 0 then
                    res = 0
                    goto .done
                end

                // target = (g1 << 16) | g2
                t0 := g1
                t0 <<= 16
                t0 |= g2
                mem64[stack + frame.target] = t0

                r_s4 = 0                    // lo
                r_s5 := res                 // hi = pair_count
                t1 = mem64[stack + frame.kern_off]
                t1 += 4
                mem64[stack + frame.kern_off] = t1

                while r_s4 <u r_s5 do
                    mid := r_s5
                    mid -= r_s4
                    mid >>= 1
                    mid += r_s4
                    // poff = pairs_base + mid * 8
                    t0 := mid
                    t0 <<= 3
                    t1 = mem64[stack + frame.kern_off]
                    t0 += t1
                    mem64[stack + frame.poff] = t0

                    a0 := fb
                    a1 := t0
                    invoke math.read_le16_u
                    g1 := res               // lg
                    a0 := fb
                    a1 = mem64[stack + frame.poff]
                    a1 += 2
                    invoke math.read_le16_u // rg
                    g1 <<= 16
                    g1 |= res               // key = (lg << 16) | rg

                    t0 = mem64[stack + frame.target]
                    if t0 <u g1 then
                        r_s5 := mid
                    elseif t0 >u g1 then
                        r_s4 := mid
                        r_s4 += 1
                    else
                        a0 := fb
                        a1 = mem64[stack + frame.poff]
                        a1 += 4
                        invoke math.read_le16_s
                        goto .done
                    end
                end
            end

            res = 0
        .done:
        end
        ret
    end

// _warp_y_q6(arg0=y_q6, arg1=zones) -> ret0=warped_y_q6 (sign-extended i64)
_warp_y_q6:
    do
        let y_in @ abi.arg0, zn_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let y @ abi.s0, zn @ abi.s1, z_lo @ abi.s2, zp_lo @ abi.s3

            y := y_in
            y <<= 32
            y >>>= 32
            zn := zn_in

            if y <=s 0 then
                z_lo:32 = mem32[zn + BlueZones.z0]
                z_lo <<= 32
                z_lo >>>= 32
                if z_lo >=s 0 then
                    res := y
                    goto .done
                end
                zp_lo:32 = mem32[zn + BlueZones.z0p]
                zp_lo <<= 32
                zp_lo >>>= 32
                if y >=s z_lo then
                    a0 := y
                    a0 *= zp_lo
                    t0 := z_lo
                    t0 >>>= 1
                    a0 += t0
                    a1 := z_lo
                    invoke math.divide_signed_64
                    goto .done
                end
                res := y
                res -= z_lo
                res += zp_lo
                goto .done
            end

            z_lo:32 = mem32[zn + BlueZones.z2]
            z_lo <<= 32
            z_lo >>>= 32
            if y <=s z_lo then
                if z_lo <=s 0 then
                    res := y
                    goto .done
                end
                zp_lo:32 = mem32[zn + BlueZones.z2p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a0 := y
                a0 *= zp_lo
                t0 := z_lo
                t0 >>>= 1
                a0 += t0
                a1 := z_lo
                invoke math.divide_signed_64
                goto .done
            end

            t0:32 = mem32[zn + BlueZones.z3]
            t0 <<= 32
            t0 >>>= 32
            if y <=s t0 then
                // z_lo = z2, t0 = z3
                zp_lo:32 = mem32[zn + BlueZones.z2p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a1 := t0
                a1 -= z_lo
                if a1 <=s 0 then
                    res := y
                    res -= z_lo
                    res += zp_lo
                    goto .done
                end
                t1:32 = mem32[zn + BlueZones.z3p]
                t1 <<= 32
                t1 >>>= 32
                t1 -= zp_lo
                a0 := y
                a0 -= z_lo
                a0 *= t1
                t0 := a1
                t0 >>>= 1
                a0 += t0
                invoke math.divide_signed_64
                res += zp_lo
                goto .done
            end

            // z3 < y <= z4
            z_lo := t0
            t0:32 = mem32[zn + BlueZones.z4]
            t0 <<= 32
            t0 >>>= 32
            if y <=s t0 then
                zp_lo:32 = mem32[zn + BlueZones.z3p]
                zp_lo <<= 32
                zp_lo >>>= 32
                a1 := t0
                a1 -= z_lo
                if a1 <=s 0 then
                    res := y
                    res -= z_lo
                    res += zp_lo
                    goto .done
                end
                t1:32 = mem32[zn + BlueZones.z4p]
                t1 <<= 32
                t1 >>>= 32
                t1 -= zp_lo
                a0 := y
                a0 -= z_lo
                a0 *= t1
                t0 := a1
                t0 >>>= 1
                a0 += t0
                invoke math.divide_signed_64
                res += zp_lo
                goto .done
            end

            // y > z4
            zp_lo:32 = mem32[zn + BlueZones.z4p]
            zp_lo <<= 32
            zp_lo >>>= 32
            res := y
            res -= t0
            res += zp_lo
        .done:
        end
        ret
    end

// _hint_x_stems(arg0=pts_x, arg1=pts_y, arg2=fb, arg3=clens_off, arg4=ncont, arg5=npts)
// Horizontal vertical-stem auto-hinter for small grayscale UI sizes (ppem <= 20):
// detects near-vertical contour stems, pairs left/right edges into [0.5..3.0 px] stems,
// snaps left edges to integer pixels and stem widths to integer pixels (>= 1 px),
// then strictly monotonically piecewise-linearly warps all pts_x[0..npts).
_hint_x_stems:
    do
        let px_in @ abi.arg0, py_in @ abi.arg1, fb_in @ abi.arg2, cl_in @ abi.arg3, nc_in @ abi.arg4, np_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if nc_in == 0 then
            ret
        end
        if np_in <u 3 then
            ret
        end

        // Stack arrays: 16 left edges (x, ylo, yhi = 12B * 16 = 192B), 16 right edges (192B),
        // 16 anchor pairs (orig_x, dst_x = 8B * 16 = 128B) -> 512 B + locals < 768 B
        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(l_edges: u8[192], r_edges: u8[192], anchors: u8[128], p_px: u64, p_py: u64, p_fb: u64, cl_off: u64, ncont: u64, npts: u64, n_left: u64, n_right: u64, n_anc: u64, ci: u64, c_start: u64, c_len: u64, best_j: u64, best_w: u64), align 16
            let r_i @ abi.s0, r_j @ abi.s1, r_x0 @ abi.s2, r_y0 @ abi.s3, r_x1 @ abi.s4, r_y1 @ abi.s5

            mem64[stack + frame.p_px] = px_in
            mem64[stack + frame.p_py] = py_in
            mem64[stack + frame.p_fb] = fb_in
            mem64[stack + frame.cl_off] = cl_in
            mem64[stack + frame.ncont] = nc_in
            mem64[stack + frame.npts] = np_in
            t0 = 0
            mem64[stack + frame.n_left] = t0
            mem64[stack + frame.n_right] = t0
            mem64[stack + frame.n_anc] = t0
            mem64[stack + frame.ci] = t0
            mem64[stack + frame.c_start] = t0

            // Pass 1: collect near-vertical contour edges (|dx| <= 6, |dy| >= 80 = 1.25 px)
            while t0 == t0 do
                t0 = mem64[stack + frame.ci]
                t1 = mem64[stack + frame.ncont]
                if t0 >=u t1 then
                    break
                end
                a0 = mem64[stack + frame.p_fb]
                a1 = mem64[stack + frame.cl_off]
                t1 := t0
                t1 <<= 1
                a1 += t1
                invoke math.read_le16_u
                mem64[stack + frame.c_len] = res

                r_i = 0
                while r_i <u res do
                    r_j := r_i
                    r_j += 1
                    t1 = mem64[stack + frame.c_len]
                    if r_j >=u t1 then
                        r_j = 0
                    end
                    t0 = mem64[stack + frame.c_start]
                    a2 := t0
                    a2 += r_i
                    a3 := t0
                    a3 += r_j

                    t0 = mem64[stack + frame.p_px]
                    r_x0:32 = mem32[t0 + a2 * 4]
                    r_x0 <<= 32
                    r_x0 >>>= 32
                    r_x1:32 = mem32[t0 + a3 * 4]
                    r_x1 <<= 32
                    r_x1 >>>= 32

                    t1 := r_x1
                    t1 -= r_x0
                    if t1 <s 0 then
                        t1 = -t1
                    end
                    if t1 <=s 4 then
                        t0 = mem64[stack + frame.p_py]
                        r_y0:32 = mem32[t0 + a2 * 4]
                        r_y0 <<= 32
                        r_y0 >>>= 32
                        r_y1:32 = mem32[t0 + a3 * 4]
                        r_y1 <<= 32
                        r_y1 >>>= 32

                        t1 := r_y1
                        t1 -= r_y0
                        a0 := r_x0
                        a0 += r_x1
                        a0 >>>= 1       // avg x

                        if t1 >=s 80 then
                            // Upward edge (dy > 0) = left side of CW TTF dark stem
                            t0 = mem64[stack + frame.n_left]
                            if t0 <u 16 then
                                addr_stack @a1, frame.l_edges
                                a2 := t0
                                a2 <<= 3
                                a3 := t0
                                a3 <<= 2
                                a2 += a3        // t0 * 12
                                a1 += a2
                                mem32[a1 + 0] = a0:32
                                mem32[a1 + 4] = r_y0:32
                                mem32[a1 + 8] = r_y1:32
                                t0 += 1
                                mem64[stack + frame.n_left] = t0
                            end
                        elseif t1 <s 0 then
                            t1 = -t1
                            if t1 >=s 80 then
                                // Downward edge (dy < 0) = right side of CW TTF dark stem
                                t0 = mem64[stack + frame.n_right]
                                if t0 <u 16 then
                                    addr_stack @a1, frame.r_edges
                                    a2 := t0
                                    a2 <<= 3
                                    a3 := t0
                                    a3 <<= 2
                                    a2 += a3        // t0 * 12
                                    a1 += a2
                                    mem32[a1 + 0] = a0:32
                                    mem32[a1 + 4] = r_y1:32
                                    mem32[a1 + 8] = r_y0:32
                                    t0 += 1
                                    mem64[stack + frame.n_right] = t0
                                end
                            end
                        end
                    end
                    res = mem64[stack + frame.c_len]
                    r_i += 1
                end

                t0 = mem64[stack + frame.c_start]
                t1 = mem64[stack + frame.c_len]
                t0 += t1
                mem64[stack + frame.c_start] = t0
                t0 = mem64[stack + frame.ci]
                t0 += 1
                mem64[stack + frame.ci] = t0
            end

            t0 = mem64[stack + frame.n_left]
            t1 = mem64[stack + frame.n_right]
            if t0 == 0 then
                goto .done
            end
            if t1 == 0 then
                goto .done
            end

            // Pass 2: pair each left edge with nearest overlapping right edge in [32 .. 192] (0.5 .. 3.0 px)
            r_i = 0
            while r_i == r_i do
                t0 = mem64[stack + frame.n_left]
                if r_i >=u t0 then
                    break
                end
                addr_stack @a1, frame.l_edges
                a2 := r_i
                a2 <<= 3
                a3 := r_i
                a3 <<= 2
                a2 += a3
                a1 += a2
                r_x0:32 = mem32[a1 + 0]
                r_x0 <<= 32
                r_x0 >>>= 32
                r_y0:32 = mem32[a1 + 4]
                r_y0 <<= 32
                r_y0 >>>= 32
                r_y1:32 = mem32[a1 + 8]
                r_y1 <<= 32
                r_y1 >>>= 32

                movi @t0, 999999
                mem64[stack + frame.best_w] = t0
                t0 = 99
                mem64[stack + frame.best_j] = t0

                r_j = 0
                while r_j == r_j do
                    t0 = mem64[stack + frame.n_right]
                    if r_j >=u t0 then
                        break
                    end
                    addr_stack @a1, frame.r_edges
                    a2 := r_j
                    a2 <<= 3
                    a3 := r_j
                    a3 <<= 2
                    a2 += a3
                    a1 += a2
                    r_x1:32 = mem32[a1 + 0]
                    r_x1 <<= 32
                    r_x1 >>>= 32
                    t1 := r_x1
                    t1 -= r_x0
                    if t1 >=s 32 then
                        if t1 <=s 192 then
                            // Check vertical overlap: max(yloL, yloR) < min(yhiL, yhiR)
                            a2:32 = mem32[a1 + 4]
                            a2 <<= 32
                            a2 >>>= 32
                            a3:32 = mem32[a1 + 8]
                            a3 <<= 32
                            a3 >>>= 32
                            if a2 <s r_y0 then
                                a2 := r_y0
                            end
                            if a3 >s r_y1 then
                                a3 := r_y1
                            end
                            if a2 <s a3 then
                                t0 = mem64[stack + frame.best_w]
                                if t1 <s t0 then
                                    mem64[stack + frame.best_w] = t1
                                    mem64[stack + frame.best_j] = r_j
                                end
                            end
                        end
                    end
                    r_j += 1
                end

                t0 = mem64[stack + frame.best_j]
                if t0 <u 16 then
                    r_j = mem64[stack + frame.best_w]   // stem width w_q6
                    r_x1 := r_x0
                    r_x1 += r_j                         // orig xR

                    // Snap xL' = (xL + 24) & ~63; sw' = max(64, (w + 32) & ~63); xR' = xL' + sw'
                    a0 := r_x0
                    a0 += 24
                    a0 >>>= 6
                    a0 <<= 6                            // dst xL'

                    a1 := r_j
                    a1 += 32
                    a1 >>>= 6
                    a1 <<= 6
                    if a1 <s 64 then
                        a1 = 64
                    end
                    a2 := a0
                    a2 += a1                            // dst xR'

                    t1 = mem64[stack + frame.n_anc]
                    if t1 <=u 14 then
                        addr_stack @a3, frame.anchors
                        t0 := t1
                        t0 <<= 3
                        a3 += t0
                        mem32[a3 + 0] = r_x0:32
                        mem32[a3 + 4] = a0:32
                        mem32[a3 + 8] = r_x1:32
                        mem32[a3 + 12] = a2:32
                        t1 += 2
                        mem64[stack + frame.n_anc] = t1
                    end
                end
                r_i += 1
            end

            t0 = mem64[stack + frame.n_anc]
            if t0 <u 2 then
                goto .done
            end

            // Pass 3: insertion sort anchors[0..n_anc) by orig_x
            r_i = 1
            while r_i <u t0 do
                addr_stack @a3, frame.anchors
                a1 := r_i
                a1 <<= 3
                a3 += a1
                r_x0:32 = mem32[a3 + 0]
                r_x0 <<= 32
                r_x0 >>>= 32
                r_y0:32 = mem32[a3 + 4]
                r_y0 <<= 32
                r_y0 >>>= 32
                r_j := r_i
                while r_j >u 0 do
                    addr_stack @a3, frame.anchors
                    a0 := r_j
                    a0 -= 1
                    a0 <<= 3
                    a3 += a0
                    r_x1:32 = mem32[a3 + 0]
                    r_x1 <<= 32
                    r_x1 >>>= 32
                    if r_x1 <=s r_x0 then
                        break
                    end
                    r_y1:32 = mem32[a3 + 4]
                    mem32[a3 + 8] = r_x1:32
                    mem32[a3 + 12] = r_y1:32
                    r_j -= 1
                end
                addr_stack @a3, frame.anchors
                a1 := r_j
                a1 <<= 3
                a3 += a1
                mem32[a3 + 0] = r_x0:32
                mem32[a3 + 4] = r_y0:32
                r_i += 1
            end

            // Deduplicate & enforce strict monotonicity (orig_x > prev_orig + 16 and dst_x > prev_dst)
            r_j = 1     // write cursor
            r_i = 1     // read cursor
            while r_i <u t0 do
                addr_stack @a3, frame.anchors
                a0 := r_j
                a0 -= 1
                a0 <<= 3
                a2 := a3
                a2 += a0
                r_x0:32 = mem32[a2 + 0]
                r_x0 <<= 32
                r_x0 >>>= 32
                r_y0:32 = mem32[a2 + 4]
                r_y0 <<= 32
                r_y0 >>>= 32
                a1 := r_i
                a1 <<= 3
                a3 += a1
                r_x1:32 = mem32[a3 + 0]
                r_x1 <<= 32
                r_x1 >>>= 32
                r_y1:32 = mem32[a3 + 4]
                r_y1 <<= 32
                r_y1 >>>= 32
                a1 := r_x0
                a1 += 16
                if r_x1 >s a1 then
                    if r_y1 >s r_y0 then
                        mem32[a2 + 8] = r_x1:32
                        mem32[a2 + 12] = r_y1:32
                        r_j += 1
                    end
                end
                r_i += 1
            end
            mem64[stack + frame.n_anc] = r_j
            if r_j <u 2 then
                goto .done
            end

            // Pass 4: piecewise-linearly warp every pts_x[0..npts)
            r_i = 0
            while r_i == r_i do
                t0 = mem64[stack + frame.npts]
                if r_i >=u t0 then
                    break
                end
                t1 = mem64[stack + frame.p_px]
                r_x0:32 = mem32[t1 + r_i * 4]
                r_x0 <<= 32
                r_x0 >>>= 32

                addr_stack @a3, frame.anchors
                r_y0:32 = mem32[a3 + 0]
                r_y0 <<= 32
                r_y0 >>>= 32
                if r_x0 <=s r_y0 then
                    // Below first anchor: constant shift
                    r_y1:32 = mem32[a3 + 4]
                    r_y1 <<= 32
                    r_y1 >>>= 32
                    r_x0 -= r_y0
                    r_x0 += r_y1
                else
                    t0 = mem64[stack + frame.n_anc]
                    a0 := t0
                    a0 -= 1
                    a1 := a0
                    a1 <<= 3
                    a2 := a3
                    a2 += a1
                    r_x1:32 = mem32[a2 + 0]
                    r_x1 <<= 32
                    r_x1 >>>= 32
                    if r_x0 >=s r_x1 then
                        // Above last anchor: constant shift
                        r_y1:32 = mem32[a2 + 4]
                        r_y1 <<= 32
                        r_y1 >>>= 32
                        r_x0 -= r_x1
                        r_x0 += r_y1
                    else
                        // Find interval [anchors[k], anchors[k+1]]
                        r_j = 0
                        while r_j <u a0 do
                            addr_stack @a3, frame.anchors
                            a1 := r_j
                            a1 <<= 3
                            a3 += a1
                            r_x1:32 = mem32[a3 + 8]
                            r_x1 <<= 32
                            r_x1 >>>= 32
                            if r_x0 <=s r_x1 then
                                r_y0:32 = mem32[a3 + 0]
                                r_y0 <<= 32
                                r_y0 >>>= 32
                                a2:32 = mem32[a3 + 4]
                                a2 <<= 32
                                a2 >>>= 32
                                r_y1:32 = mem32[a3 + 12]
                                r_y1 <<= 32
                                r_y1 >>>= 32
                                // warped = dst0 + ((x - src0) * (dst1 - dst0) + (src1 - src0)/2) / (src1 - src0)
                                a1 := r_x1
                                a1 -= r_y0          // span = src1 - src0 > 0
                                a0 := r_x0
                                a0 -= r_y0
                                r_y1 -= a2          // dspan = dst1 - dst0
                                a0 *= r_y1
                                t0 := a1
                                t0 >>>= 1
                                a0 += t0
                                r_x1 := a2          // preserve dst0 across call
                                invoke math.divide_signed_64
                                r_x0 := res
                                r_x0 += r_x1
                                break
                            end
                            r_j += 1
                        end
                    end
                end
                t1 = mem64[stack + frame.p_px]
                mem32[t1 + r_i * 4] = r_x0:32
                r_i += 1
            end
        .done:
        end
        ret
    end

// _area_add_cell(arg0=grid, arg1=roff, arg2=ix, arg3=fx_sum, arg4=cdy)
_area_add_cell:
    do
        let grid @ abi.arg0, roff @ abi.arg1, ix @ abi.arg2, fx_sum @ abi.arg3, cdy @ abi.arg4
        let t0 @ abi.t0, t1 @ abi.t1

        cdy <<= 32
        cdy >>>= 32
        if cdy == 0 then
            ret
        end
        roff <<= 32
        roff >>>= 32
        ix <<= 32
        ix >>>= 32

        if ix <s 0 then
            t0 = mem64[grid + AreaGrid.cover]
            t1:32 = mem32[t0 + roff * 4]
            t1 <<= 32
            t1 >>>= 32
            t1 += cdy
            mem32[t0 + roff * 4] = t1:32
            ret
        end

        t0:32 = mem32[grid + AreaGrid.cols]
        t0 <<= 32
        t0 >>>= 32
        if ix >=s t0 then
            ret
        end

        // idx = roff + ix
        roff += ix
        fx_sum <<= 32
        fx_sum >>>= 32

        // area[idx] += cdy * (128 - fx_sum)
        t1 = 128
        t1 -= fx_sum
        t1 *= cdy
        t0 = mem64[grid + AreaGrid.area]
        ix:32 = mem32[t0 + roff * 4]
        ix <<= 32
        ix >>>= 32
        ix += t1
        mem32[t0 + roff * 4] = ix:32

        // cover[idx] += cdy
        t0 = mem64[grid + AreaGrid.cover]
        ix:32 = mem32[t0 + roff * 4]
        ix <<= 32
        ix >>>= 32
        ix += cdy
        mem32[t0 + roff * 4] = ix:32
        ret
    end

// _area_emit_row_seg(arg0=grid, arg1=row, arg2=sx0, arg3=sy0, arg4=sx1, arg5=sy1)
_area_emit_row_seg:
    do
        let g_in @ abi.arg0, row_in @ abi.arg1, sx0_in @ abi.arg2, sy0_in @ abi.arg3, sx1_in @ abi.arg4, sy1_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        // Sign-extend sy0, sy1 and early out if dy == 0
        sy0_in <<= 32
        sy0_in >>>= 32
        sy1_in <<= 32
        sy1_in >>>= 32
        t0 := sy1_in
        t0 -= sy0_in
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, roff: u64, sx0: u64, sy0: u64, sx1: u64, sy1: u64, dx: u64, dy: u64, c1: u64, step: u64), align 16
            let col @ abi.s0, cur_x @ abi.s1, cur_y @ abi.s2, edge_x @ abi.s3, fx_end @ abi.s4, c1_r @ abi.s5

            mem64[stack + frame.grid] = g_in
            row_in <<= 32
            row_in >>>= 32
            sx0_in <<= 32
            sx0_in >>>= 32
            sx1_in <<= 32
            sx1_in >>>= 32

            mem64[stack + frame.sx0] = sx0_in
            mem64[stack + frame.sy0] = sy0_in
            mem64[stack + frame.sx1] = sx1_in
            mem64[stack + frame.sy1] = sy1_in
            mem64[stack + frame.dy] = t0

            // roff = row * (grid.cols + 1)
            t1:32 = mem32[g_in + AreaGrid.cols]
            t1 <<= 32
            t1 >>>= 32
            t1 += 1
            t1 *= row_in
            mem64[stack + frame.roff] = t1

            col := sx0_in
            col >>>= 6
            c1_r := sx1_in
            c1_r >>>= 6
            if col == c1_r then
                // Single column: fx_sum = (sx0 - (c0<<6)) + (sx1 - (c1<<6))
                t0 := col
                t0 <<= 6
                a3 := sx0_in
                a3 -= t0
                a4 := sx1_in
                a4 -= t0
                a3 += a4
                a0 := g_in
                a1 := t1
                a2 := col
                a4 = mem64[stack + frame.dy]
                invoke _area_add_cell
                goto .done
            end

            t0 := sx1_in
            t0 -= sx0_in
            mem64[stack + frame.dx] = t0
            t1 = 1
            if t0 <s 0 then
                t1 = -1
            end
            mem64[stack + frame.step] = t1
            mem64[stack + frame.c1] = c1_r

            cur_x := sx0_in
            cur_y := sy0_in

            while col ~= c1_r do
                t0 = mem64[stack + frame.step]
                if t0 >s 0 then
                    edge_x := col
                    edge_x += 1
                    edge_x <<= 6
                    fx_end = 64
                else
                    edge_x := col
                    edge_x <<= 6
                    fx_end = 0
                end

                // ny = sy0 + ((edge_x - sx0) * dy) / dx
                a0 := edge_x
                t0 = mem64[stack + frame.sx0]
                a0 -= t0
                t0 = mem64[stack + frame.dy]
                a0 *= t0
                a1 = mem64[stack + frame.dx]
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.sy0]
                res += t0

                // Emit cell for [cur_x..edge_x], [cur_y..ny]
                a4 := res
                a4 -= cur_y
                t0 := col
                t0 <<= 6
                a3 := cur_x
                a3 -= t0
                a3 += fx_end
                cur_x := edge_x
                cur_y := res
                a0 = mem64[stack + frame.grid]
                a1 = mem64[stack + frame.roff]
                a2 := col
                invoke _area_add_cell

                t0 = mem64[stack + frame.step]
                col += t0
            end

            // Final column c1
            t0 := c1_r
            t0 <<= 6
            a3 := cur_x
            a3 -= t0
            t1 = mem64[stack + frame.sx1]
            t1 -= t0
            a3 += t1
            a4 = mem64[stack + frame.sy1]
            a4 -= cur_y
            a0 = mem64[stack + frame.grid]
            a1 = mem64[stack + frame.roff]
            a2 := c1_r
            invoke _area_add_cell
        .done:
        end
        ret
    end

// _area_emit_line(arg0=grid, arg1=x0, arg2=y0, arg3=x1, arg4=y1)
_area_emit_line:
    do
        let g_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2, x1_in @ abi.arg3, y1_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        y0_in <<= 32
        y0_in >>>= 32
        y1_in <<= 32
        y1_in >>>= 32
        if y0_in == y1_in then
            ret
        end

        // Vertical culling against [0, rows << 6]
        if y0_in <=s 0 then
            if y1_in <=s 0 then
                ret
            end
        end
        t0:32 = mem32[g_in + AreaGrid.rows]
        t0 <<= 32
        t0 >>>= 32
        t1 := t0
        t1 <<= 6
        if y0_in >=s t1 then
            if y1_in >=s t1 then
                ret
            end
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, rows: u64, x0: u64, y0: u64, x1: u64, y1: u64, dx: u64, dy: u64, step: u64), align 16
            let row @ abi.s0, r1_r @ abi.s1, cur_x @ abi.s2, cur_y @ abi.s3, edge_y @ abi.s4, nx_r @ abi.s5

            mem64[stack + frame.grid] = g_in
            mem64[stack + frame.rows] = t0
            x0_in <<= 32
            x0_in >>>= 32
            x1_in <<= 32
            x1_in >>>= 32
            mem64[stack + frame.x0] = x0_in
            mem64[stack + frame.y0] = y0_in
            mem64[stack + frame.x1] = x1_in
            mem64[stack + frame.y1] = y1_in

            row := y0_in
            row >>>= 6
            r1_r := y1_in
            r1_r >>>= 6
            if row == r1_r then
                if row >=s 0 then
                    if row <s t0 then
                        a0 = mem64[stack + frame.grid]
                        a1 := row
                        a2 = mem64[stack + frame.x0]
                        a3 = mem64[stack + frame.y0]
                        a4 = mem64[stack + frame.x1]
                        a5 = mem64[stack + frame.y1]
                        invoke _area_emit_row_seg
                    end
                end
                goto .done
            end

            t0 := x1_in
            t0 -= x0_in
            mem64[stack + frame.dx] = t0
            t0 := y1_in
            t0 -= y0_in
            mem64[stack + frame.dy] = t0
            t1 = 1
            if t0 <s 0 then
                t1 = -1
            end
            mem64[stack + frame.step] = t1

            cur_x := x0_in
            cur_y := y0_in

            while row ~= r1_r do
                t0 = mem64[stack + frame.step]
                if t0 >s 0 then
                    edge_y := row
                    edge_y += 1
                    edge_y <<= 6
                else
                    edge_y := row
                    edge_y <<= 6
                end

                // nx = x0 + ((edge_y - y0) * dx) / dy
                a0 := edge_y
                t0 = mem64[stack + frame.y0]
                a0 -= t0
                t0 = mem64[stack + frame.dx]
                a0 *= t0
                a1 = mem64[stack + frame.dy]
                invoke math.divide_signed_64
                t0 = mem64[stack + frame.x0]
                nx_r := res
                nx_r += t0

                if row >=s 0 then
                    t0 = mem64[stack + frame.rows]
                    if row <s t0 then
                        a0 = mem64[stack + frame.grid]
                        a1 := row
                        a2 := cur_x
                        a3 := cur_y
                        a4 := nx_r
                        a5 := edge_y
                        invoke _area_emit_row_seg
                    end
                end

                cur_x := nx_r
                cur_y := edge_y
                t0 = mem64[stack + frame.step]
                row += t0
            end

            if r1_r >=s 0 then
                t0 = mem64[stack + frame.rows]
                if r1_r <s t0 then
                    a0 = mem64[stack + frame.grid]
                    a1 := r1_r
                    a2 := cur_x
                    a3 := cur_y
                    a4 = mem64[stack + frame.x1]
                    a5 = mem64[stack + frame.y1]
                    invoke _area_emit_row_seg
                end
            end
        .done:
        end
        ret
    end

// _area_emit_quad(arg0=grid, arg1=x0, arg2=y0, arg3=cx, arg4=cy, arg5=x1_y1_packed)
_area_emit_quad:
    do
        let g_in @ abi.arg0, x0_in @ abi.arg1, y0_in @ abi.arg2, cx_in @ abi.arg3, cy_in @ abi.arg4, xy1_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(grid: u64, x0: u64, y0: u64, cx: u64, cy: u64, x1: u64, y1: u64, n: u64, n2: u64, half_n2: u64, nx: u64), align 16
            let k @ abi.s0, px @ abi.s1, py @ abi.s2, wt0 @ abi.s3, wt1 @ abi.s4, wt2 @ abi.s5

            mem64[stack + frame.grid] = g_in
            x0_in <<= 32
            x0_in >>>= 32
            y0_in <<= 32
            y0_in >>>= 32
            cx_in <<= 32
            cx_in >>>= 32
            cy_in <<= 32
            cy_in >>>= 32
            mem64[stack + frame.x0] = x0_in
            mem64[stack + frame.y0] = y0_in
            mem64[stack + frame.cx] = cx_in
            mem64[stack + frame.cy] = cy_in

            t0 := xy1_in
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.x1] = t0

            t1 := xy1_in
            t1 >>>= 32
            mem64[stack + frame.y1] = t1

            // Curvature deviation dev = |x0 - 2*cx + x1| + |y0 - 2*cy + y1|
            px := x0_in
            px -= cx_in
            px -= cx_in
            px += t0
            if px <s 0 then
                px = -px
            end

            py := y0_in
            py -= cy_in
            py -= cy_in
            py += t1
            if py <s 0 then
                py = -py
            end

            px += py
            k = 2
            if px >u 4 then
                a0 := px
                invoke math.isqrt_32
                k := res
                k += 1
                if k <s 2 then
                    k = 2
                end
                if k >s 16 then
                    k = 16
                end
            end

            mem64[stack + frame.n] = k
            t0 := k
            t0 *= k
            mem64[stack + frame.n2] = t0
            t0 >>= 1
            mem64[stack + frame.half_n2] = t0

            px = mem64[stack + frame.x0]
            py = mem64[stack + frame.y0]
            k = 1
            t0 = mem64[stack + frame.n]
            while k <s t0 do
                // nk = n - k, wt0 = nk*nk, wt1 = 2*nk*k, wt2 = k*k
                t0 -= k
                wt0 := t0
                wt0 *= t0
                wt1 := t0
                wt1 *= k
                wt1 <<= 1
                wt2 := k
                wt2 *= k

                // Shift-invariant exact evaluation (guarantees bit-identical multi-band striping!):
                // nx = x0 + (wt1*(cx - x0) + wt2*(x1 - x0) + half_n2) / n2
                t1 = mem64[stack + frame.x0]
                a0 = mem64[stack + frame.cx]
                a0 -= t1
                a0 *= wt1
                t0 = mem64[stack + frame.x1]
                t0 -= t1
                t0 *= wt2
                a0 += t0
                t0 = mem64[stack + frame.half_n2]
                a0 += t0
                a1 = mem64[stack + frame.n2]
                invoke math.divide_signed_64
                t1 = mem64[stack + frame.x0]
                res += t1
                mem64[stack + frame.nx] = res

                // ny = y0 + (wt1*(cy - y0) + wt2*(y1 - y0) + half_n2) / n2
                t1 = mem64[stack + frame.y0]
                a0 = mem64[stack + frame.cy]
                a0 -= t1
                a0 *= wt1
                t0 = mem64[stack + frame.y1]
                t0 -= t1
                t0 *= wt2
                a0 += t0
                t0 = mem64[stack + frame.half_n2]
                a0 += t0
                a1 = mem64[stack + frame.n2]
                invoke math.divide_signed_64
                t1 = mem64[stack + frame.y0]
                res += t1

                a4 := res
                a0 = mem64[stack + frame.grid]
                a1 := px
                a2 := py
                a3 = mem64[stack + frame.nx]
                px := a3
                py := a4
                invoke _area_emit_line

                k += 1
                t0 = mem64[stack + frame.n]
            end

            a0 = mem64[stack + frame.grid]
            a1 := px
            a2 := py
            a3 = mem64[stack + frame.x1]
            a4 = mem64[stack + frame.y1]
            invoke _area_emit_line
        end
        ret
    end

// _arena_alloc(arg0=service, arg1=nbytes) -> ret0=off (0xFFFFFFFF if > arena_cap)
_arena_alloc:
    do
        let svc_in @ abi.arg0, nb_in @ abi.arg1
        let a0 @ abi.arg0
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, align 16
            let svc @ abi.s0, aligned @ abi.s1

            svc := svc_in
            aligned:32 := nb_in:32
            aligned += 3
            aligned >>= 2
            aligned <<= 2

            t0:32 = mem32[svc + Service.arena_cap]
            if aligned >u t0 then
                movi @res, 0xFFFFFFFF
                goto .done
            end

            t1:32 = mem32[svc + Service.arena_pos]
            t1 += aligned
            if t1 >u t0 then
                a0 := svc
                invoke _clear_cache_slots
                t0:32 = mem32[svc + Service.resets]
                t0 += 1
                mem32[svc + Service.resets] = t0:32
            end

            res:32 = mem32[svc + Service.arena_pos]
            t0 := res
            t0 += aligned
            mem32[svc + Service.arena_pos] = t0:32
        .done:
        end
        ret
    end

// _raster_outline_to_slot(arg0=service, arg1=req, arg2=slot) -> ret0=ok (1=ok, 0=failed/fallback)
_raster_outline_to_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1, slot_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(zones: u8[32], grid: u8[24], svc: u64, req: u64, slot: u64, fb: u64, face_len: u64, ge_off: u64, out_base: u64, ncont: u64, npts: u64, clens_off: u64, pts_raw_off: u64, s16: u64, do_hint: u64, hs_active: u64, hs0_fu: u64, hs1_fu: u64, hs0p: u64, hs1p: u64, dark_q6: u64, phase_q6: u64, mode: u64, pts_x: u64, pts_y: u64, nx_buf: u64, sub_row: u64, pts_oc: u64, min_x: u64, max_x: u64, min_y: u64, max_y: u64, px0: u64, py_top: u64, out_w: u64, out_h: u64, cols: u64, stride_b: u64, mask_off: u64, mask_aligned: u64, band_h: u64, band_y: u64, cur_h: u64, area_buf: u64, cover_buf: u64, ci: u64, c_start: u64, c_end: u64, st_x: u64, st_y: u64, ox_p: u64, oy_p: u64, has_off: u64, lim: u64, dst_mask: u64), align 16
            let r_idx @ abi.s0, r_x @ abi.s1, r_y @ abi.s2, r_acc @ abi.s3, r_p0 @ abi.s4, r_p1 @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in
            mem64[stack + frame.slot] = slot_in

            r_p0 = mem64[req_in + RastRequest.fb]
            mem64[stack + frame.fb] = r_p0
            t0:32 = mem32[req_in + RastRequest.face_len]
            mem64[stack + frame.face_len] = t0
            t0:32 = mem32[req_in + RastRequest.mode]
            mem64[stack + frame.mode] = t0

            // ge_off = glyphs_off (+60) + pgid * 24
            a0 := r_p0
            a1 = 60
            invoke math.read_le32_u
            a1 := res
            t1 = mem64[stack + frame.req]
            t0:32 = mem32[t1 + RastRequest.pgid]
            r_x := t0
            t0 <<= 4
            r_x <<= 3
            t0 += r_x
            a1 += t0
            mem64[stack + frame.ge_off] = a1

            // Read GlyphEntry.outline_len (+20) and outline_off (+16)
            a0 := r_p0
            a1 += 20
            invoke math.read_le32_u
            if res == 0 then
                // Empty glyph (e.g. space)
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                mem32[a0 + CacheSlot.mask_off] = t0:32
                t1 = mem64[stack + frame.mode]
                mem8[a0 + CacheSlot.mode] = t1:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            r_x := res                      // outline_len

            a0 := r_p0
            a1 = mem64[stack + frame.ge_off]
            a1 += 16
            invoke math.read_le32_u
            r_p1 := res                     // outline_off

            // Bounds-check against FaceHeader.outlines_off (+68) and outlines_len (+72)
            a0 := r_p0
            a1 = 72
            invoke math.read_le32_u
            if r_p1 >u res then
                res = 0
                goto .done
            end
            res -= r_p1
            if r_x >u res then
                res = 0
                goto .done
            end
            if r_x <u 4 then
                res = 0
                goto .done
            end

            a0 := r_p0
            a1 = 68
            invoke math.read_le32_u
            res += r_p1
            mem64[stack + frame.out_base] = res

            // Read ncont (+0) and npts (+2)
            a1 := res
            a0 := r_p0
            invoke math.read_le16_u
            mem64[stack + frame.ncont] = res
            if res == 0 then
                res = 0
                goto .done
            end
            if res >u MAX_CONTOURS then
                res = 0
                goto .done
            end
            r_idx := res                    // ncont

            a0 := r_p0
            a1 = mem64[stack + frame.out_base]
            a1 += 2
            invoke math.read_le16_u
            mem64[stack + frame.npts] = res
            if res <u 3 then
                res = 0
                goto .done
            end
            if res >u MAX_PTS then
                res = 0
                goto .done
            end
            r_y := res                      // npts

            // hdr_bytes = (4 + ncont*2 + 3) & ~3; pts_bytes = npts * 6
            t0 := r_idx
            t0 <<= 1
            t0 += 7
            t0 >>= 2
            t0 <<= 2                        // hdr_bytes
            a0 := r_y
            a1 := r_y
            a0 <<= 2
            a1 <<= 1
            a0 += a1                        // npts * 6
            a0 += t0
            if a0 >u r_x then               // must fit inside outline_len
                res = 0
                goto .done
            end

            a0 = mem64[stack + frame.out_base]
            a1 := a0
            a1 += 4
            mem64[stack + frame.clens_off] = a1
            a0 += t0
            mem64[stack + frame.pts_raw_off] = a0

            // Validate contour_lens[0..ncont-1]: each >= 3, sum == npts
            r_acc = 0
            r_x = 0
            while r_x <u r_idx do
                a0 := r_p0
                a1 = mem64[stack + frame.clens_off]
                t0 := r_x
                t0 <<= 1
                a1 += t0
                invoke math.read_le16_u
                if res <u 3 then
                    res = 0
                    goto .done
                end
                r_acc += res
                r_x += 1
            end
            if r_acc ~= r_y then
                res = 0
                goto .done
            end

            // s16 = (ppem_q6 << 16) / upem (FaceHeader +24)
            a0 := r_p0
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            t0 = mem64[stack + frame.req]
            a0:32 = mem32[t0 + RastRequest.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res
            r_p1 := res

            // Vertical blue-zone light hinting (DirectWrite natural-symmetric when ppem <= 26)
            t0 = 0
            a3 = mem64[stack + frame.req]
            t1:32 = mem32[a3 + RastRequest.flags]
            a0 := t1
            a0 &= FLAG_NO_HINT
            if a0 == 0 then
                a1:32 = mem32[a3 + RastRequest.ppem_q6]
                movi @a2, 26 * 64
                if a1 <=u a2 then
                    t0 = 1
                end
            end
            mem64[stack + frame.do_hint] = t0

            // Build BlueZones struct on stack (descent +28, x_height +32, cap_height +34, ascent +26)
            addr_stack @r_acc, frame.zones
            a0 := r_p0
            a1 = 28
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z0] = res:32
            mem32[r_acc + BlueZones.z0p] = res:32

            a0 := r_p0
            a1 = 32
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z2] = res:32
            mem32[r_acc + BlueZones.z2p] = res:32

            a0 := r_p0
            a1 = 34
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z3] = res:32
            mem32[r_acc + BlueZones.z3p] = res:32

            a0 := r_p0
            a1 = 26
            invoke math.read_le16_s
            res *= r_p1
            res >>>= 16
            mem32[r_acc + BlueZones.z4] = res:32
            mem32[r_acc + BlueZones.z4p] = res:32

            t0 = mem64[stack + frame.do_hint]
            if t0 ~= 0 then
                // z0p = (z0 + 32) & ~63
                t0:32 = mem32[r_acc + BlueZones.z0]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                mem32[r_acc + BlueZones.z0p] = t0:32

                // z2p = max(64, (z2 + 40) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z2]
                t0 <<= 32
                t0 >>>= 32
                t0 += 40
                t0 >>>= 6
                t0 <<= 6
                if t0 <s 64 then
                    t0 = 64
                end
                mem32[r_acc + BlueZones.z2p] = t0:32
                r_x := t0

                // z3p = max(z2p + 64, (z3 + 32) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z3]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                r_x += 64
                if t0 <s r_x then
                    t0 := r_x
                end
                mem32[r_acc + BlueZones.z3p] = t0:32
                r_x := t0

                // z4p = max(z3p, (z4 + 32) & ~63)
                t0:32 = mem32[r_acc + BlueZones.z4]
                t0 <<= 32
                t0 >>>= 32
                t0 += 32
                t0 >>>= 6
                t0 <<= 6
                if t0 <s r_x then
                    t0 := r_x
                end
                mem32[r_acc + BlueZones.z4p] = t0:32
            end

            // Snap primary interior horizontal stem from GlyphEntry.hstem0 (+12) & hstem1 (+14)
            t0 = 0
            mem64[stack + frame.hs_active] = t0
            t1 = mem64[stack + frame.do_hint]
            if t1 ~= 0 then
                a0 := r_p0
                a1 = mem64[stack + frame.ge_off]
                a1 += 12
                invoke math.read_le16_s
                r_x := res
                a0 := r_p0
                a1 = mem64[stack + frame.ge_off]
                a1 += 14
                invoke math.read_le16_s
                r_y := res
                movi @t0, HSTEM_UNUSED
                if r_x ~= t0 then
                    if r_y ~= t0 then
                        if r_y >s r_x then
                            mem64[stack + frame.hs0_fu] = r_x
                            mem64[stack + frame.hs1_fu] = r_y
                            a0 := r_x
                            a0 *= r_p1
                            a0 >>>= 16
                            addr_stack @a1, frame.zones
                            invoke _warp_y_q6
                            r_x := res

                            a0 := r_y
                            a0 *= r_p1
                            a0 >>>= 16
                            addr_stack @a1, frame.zones
                            invoke _warp_y_q6
                            r_y := res

                            // hwp = max(64, (ht - hb + 32) & ~63)
                            t0 := r_y
                            t0 -= r_x
                            t0 += 32
                            t0 >>>= 6
                            t0 <<= 6
                            if t0 <s 64 then
                                t0 = 64
                            end
                            r_x += 32
                            r_x >>>= 6
                            r_x <<= 6
                            mem64[stack + frame.hs0p] = r_x
                            r_x += t0
                            mem64[stack + frame.hs1p] = r_x
                            t0 = 1
                            mem64[stack + frame.hs_active] = t0
                        end
                    end
                end
            end

            // Optical horizontal stem darkening (weight at FaceHeader +20)
            r_x = 0
            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.flags]
            t0 &= FLAG_NO_DARKEN
            if t0 == 0 then
                t1:32 = mem32[a0 + RastRequest.ppem_q6]
                if t1 <=u 12 * 64 then
                    r_x = 6
                elseif t1 <=u 18 * 64 then
                    r_x = 4
                elseif t1 <=u 26 * 64 then
                    r_x = 2
                end
                if r_x ~= 0 then
                    a0 := r_p0
                    a1 = 20
                    invoke math.read_le16_u
                    if res >=u 600 then
                        t0 := r_x
                        t0 <<= 1
                        t0 += r_x
                        t0 >>>= 2
                        r_x := t0
                    end
                end
            end
            mem64[stack + frame.dark_q6] = r_x

            // Set up scratch pointers inside cache buffer (7,168 B total <= 16,384 B)
            t0 = mem64[stack + frame.svc]
            t0 = mem64[t0 + Service.cache_ptr]
            movi @t1, OFF_SCRATCH
            t0 += t1
            mem64[stack + frame.pts_x] = t0
            t0 += 2048
            mem64[stack + frame.pts_y] = t0
            t0 += 2048
            mem64[stack + frame.nx_buf] = t0
            t0 += 2048
            mem64[stack + frame.sub_row] = t0
            t0 += 512
            mem64[stack + frame.pts_oc] = t0

            // Compute miter-clamped Q14 outward X normals on the fly only when stem darkening is active
            t0 = mem64[stack + frame.dark_q6]
            if t0 ~= 0 then
                r_x = 0                     // ci
                r_y = 0                     // c_start
                while r_x == r_x do
                    t0 = mem64[stack + frame.ncont]
                    if r_x >=u t0 then
                        break
                    end
                    a0 := r_p0
                    a1 = mem64[stack + frame.clens_off]
                    t0 := r_x
                    t0 <<= 1
                    a1 += t0
                    invoke math.read_le16_u
                    r_acc := res            // clen
                    a0 := r_p0
                    t0 = mem64[stack + frame.pts_raw_off]
                    a0 += t0
                    a1 := r_y
                    a2 := r_acc
                    a3 = mem64[stack + frame.nx_buf]
                    invoke _compute_contour_normals_x
                    r_y += r_acc
                    r_x += 1
                end
            end

            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.phase]
            t0 <<= 4                        // phase * 16
            mem64[stack + frame.phase_q6] = t0

            movi @t0, 0x7FFFFFFF
            mem64[stack + frame.min_x] = t0
            mem64[stack + frame.min_y] = t0
            movi @t0, -0x7FFFFFFF
            mem64[stack + frame.max_x] = t0
            mem64[stack + frame.max_y] = t0

            // Transform all npts vertices into device 26.6 space (with stem darkening + blue zones + h-stem)
            r_idx = 0
            while t0 == t0 do
                t0 = mem64[stack + frame.npts]
                if r_idx >=u t0 then
                    break
                end
                // po = pts_raw_off + r_idx * 6
                r_acc = mem64[stack + frame.pts_raw_off]
                t0 := r_idx
                t1 := r_idx
                t0 <<= 2
                t1 <<= 1
                t0 += t1
                r_acc += t0

                // Cache on_curve (+4) into pts_oc[r_idx]
                t0 := r_p0
                t0 += r_acc
                t1 = mem8[t0 + 4]
                a0 = mem64[stack + frame.pts_oc]
                mem8[a0 + r_idx] = t1:32

                // x_fu (+0), y_fu (+2)
                a0 := r_p0
                a1 := r_acc
                invoke math.read_le16_s
                r_x := res

                a0 := r_p0
                a1 := r_acc
                a1 += 2
                invoke math.read_le16_s
                r_y := res

                // xq = ((x_fu * s16 + 32768) >>> 16) + ((nx_q14 * dark_q6) >>> 14) + phase_q6
                r_x *= r_p1
                movi @t0, 32768
                r_x += t0
                r_x >>>= 16
                t0 = mem64[stack + frame.dark_q6]
                if t0 ~= 0 then
                    a0 = mem64[stack + frame.nx_buf]
                    t1:32 = mem32[a0 + r_idx * 4]
                    t1 <<= 32
                    t1 >>>= 32
                    t1 *= t0
                    t1 >>>= 14
                    r_x += t1
                end
                t0 = mem64[stack + frame.phase_q6]
                r_x += t0
                t0 = mem64[stack + frame.mode]
                if t0 == MODE_LCD_RGB then
                    t1 := r_x
                    r_x <<= 1
                    r_x += t1
                end

                // yq = (y_fu * s16 + 32768) >>> 16, then h-stem snap or blue-zone warp
                a2 := r_y
                r_y *= r_p1
                movi @t0, 32768
                r_y += t0
                r_y >>>= 16

                t0 = mem64[stack + frame.do_hint]
                if t0 ~= 0 then
                    a3 = 0
                    t1 = mem64[stack + frame.hs_active]
                    if t1 ~= 0 then
                        t0 := a2
                        t1 = mem64[stack + frame.hs0_fu]
                        t0 -= t1
                        if t0 <s 0 then
                            t0 = -t0
                        end
                        if t0 <=s 10 then
                            r_y = mem64[stack + frame.hs0p]
                            a3 = 1
                        else
                            t0 := a2
                            t1 = mem64[stack + frame.hs1_fu]
                            t0 -= t1
                            if t0 <s 0 then
                                t0 = -t0
                            end
                            if t0 <=s 10 then
                                r_y = mem64[stack + frame.hs1p]
                                a3 = 1
                            end
                        end
                    end
                    if a3 == 0 then
                        a0 := r_y
                        addr_stack @a1, frame.zones
                        invoke _warp_y_q6
                        r_y := res
                    end
                end

                t0 = mem64[stack + frame.pts_x]
                mem32[t0 + r_idx * 4] = r_x:32
                t0 = mem64[stack + frame.pts_y]
                mem32[t0 + r_idx * 4] = r_y:32

                t0 = mem64[stack + frame.min_x]
                if r_x <s t0 then
                    mem64[stack + frame.min_x] = r_x
                end
                t0 = mem64[stack + frame.max_x]
                if r_x >s t0 then
                    mem64[stack + frame.max_x] = r_x
                end
                t0 = mem64[stack + frame.min_y]
                if r_y <s t0 then
                    mem64[stack + frame.min_y] = r_y
                end
                t0 = mem64[stack + frame.max_y]
                if r_y >s t0 then
                    mem64[stack + frame.max_y] = r_y
                end
                r_idx += 1
            end

            // Horizontal vertical-stem grid fitting for small grayscale UI sizes (ppem <= 20)
            t0 = mem64[stack + frame.do_hint]
            if t0 ~= 0 then
                t1 = mem64[stack + frame.mode]
                if t1 == MODE_GRAY then
                    a3 = mem64[stack + frame.req]
                    t0:32 = mem32[a3 + RastRequest.ppem_q6]
                    movi @t1, 20 * 64
                    if t0 <=u t1 then
                        a0 = mem64[stack + frame.pts_x]
                        a1 = mem64[stack + frame.pts_y]
                        a2 = mem64[stack + frame.fb]
                        a3 = mem64[stack + frame.clens_off]
                        a4 = mem64[stack + frame.ncont]
                        a5 = mem64[stack + frame.npts]
                        invoke _hint_x_stems

                        // Recompute min_x / max_x after X stem warping
                        movi @t0, 0x7FFFFFFF
                        mem64[stack + frame.min_x] = t0
                        movi @t0, -0x7FFFFFFF
                        mem64[stack + frame.max_x] = t0
                        r_idx = 0
                        a0 = mem64[stack + frame.pts_x]
                        a1 = mem64[stack + frame.npts]
                        while r_idx <u a1 do
                            r_x:32 = mem32[a0 + r_idx * 4]
                            r_x <<= 32
                            r_x >>>= 32
                            t0 = mem64[stack + frame.min_x]
                            if r_x <s t0 then
                                mem64[stack + frame.min_x] = r_x
                            end
                            t0 = mem64[stack + frame.max_x]
                            if r_x >s t0 then
                                mem64[stack + frame.max_x] = r_x
                            end
                            r_idx += 1
                        end
                    end
                end
            end

            // Compute tight pixel bounding box (+1 px pad; LCD aligns to 3 subpixels + FIR halo)
            t0 = mem64[stack + frame.mode]
            if t0 == MODE_LCD_RGB then
                a0 = mem64[stack + frame.min_x]
                a0 >>>= 6
                a0 -= 3
                if a0 <s 0 then
                    a0 -= 2
                end
                a1 = 3
                invoke math.divide_signed_32
                r_x := res
                mem64[stack + frame.px0] = r_x

                a0 = mem64[stack + frame.max_x]
                a0 += 63
                a0 >>>= 6
                a0 += 4
                if a0 >=s 0 then
                    a0 += 2
                end
                a1 = 3
                invoke math.divide_signed_32
                res -= r_x
                mem64[stack + frame.out_w] = res
                t0 := res
                t0 <<= 1
                t0 += res
                mem64[stack + frame.cols] = t0
            else
                r_x = mem64[stack + frame.min_x]
                r_x >>>= 6
                r_x -= 1
                mem64[stack + frame.px0] = r_x

                t0 = mem64[stack + frame.max_x]
                t0 += 63
                t0 >>>= 6
                t0 += 1
                t0 -= r_x
                mem64[stack + frame.out_w] = t0
                mem64[stack + frame.cols] = t0
            end

            r_y = mem64[stack + frame.min_y]
            r_y >>>= 6
            r_y -= 1
            t0 = mem64[stack + frame.max_y]
            t0 += 63
            t0 >>>= 6
            t0 += 1
            mem64[stack + frame.py_top] = t0
            t0 -= r_y
            mem64[stack + frame.out_h] = t0

            // Validate dimensions
            t1 = mem64[stack + frame.out_w]
            if t1 <=s 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            if t0 <=s 0 then
                a0 = mem64[stack + frame.slot]
                t0 = 0
                mem16[a0 + CacheSlot.w] = t0:32
                mem16[a0 + CacheSlot.h] = t0:32
                t0 = 1
                mem8[a0 + CacheSlot.valid] = t0:32
                res = 1
                goto .done
            end
            t1 = mem64[stack + frame.cols]
            if t1 >s MAX_RAST_COLS then
                res = 0
                goto .done
            end
            if t0 >s MAX_RAST_ROWS then
                res = 0
                goto .done
            end

            // Bias all points to local top-left origin (Y-down!)
            r_x = mem64[stack + frame.px0]
            t0 = mem64[stack + frame.mode]
            if t0 == MODE_LCD_RGB then
                t1 := r_x
                r_x <<= 1
                r_x += t1
            end
            r_x <<= 6
            r_y = mem64[stack + frame.py_top]
            r_y <<= 6

            r_idx = 0
            r_acc = mem64[stack + frame.npts]
            a2 = mem64[stack + frame.pts_x]
            a3 = mem64[stack + frame.pts_y]
            while r_idx <u r_acc do
                t0:32 = mem32[a2 + r_idx * 4]
                t0 <<= 32
                t0 >>>= 32
                t0 -= r_x
                mem32[a2 + r_idx * 4] = t0:32

                t0:32 = mem32[a3 + r_idx * 4]
                t0 <<= 32
                t0 >>>= 32
                t1 := r_y
                t1 -= t0
                mem32[a3 + r_idx * 4] = t1:32
                r_idx += 1
            end

            // Allocate mask + transient area/cover workspace (with automatic band striping for huge glyphs)
            t0 = mem64[stack + frame.out_h]
            t1 = mem64[stack + frame.out_w]
            a0 = mem64[stack + frame.mode]
            if a0 == MODE_LCD_RGB then
                a1 := t1
                t1 <<= 1
                t1 += a1
            end
            mem64[stack + frame.stride_b] = t1
            t1 *= t0                        // mask_bytes
            t1 += 3
            t1 >>= 2
            t1 <<= 2                        // mask_aligned
            mem64[stack + frame.mask_aligned] = t1

            // row_cell_bytes = (cols + 1) * 8
            r_x = mem64[stack + frame.cols]
            r_x += 1
            r_y := r_x
            r_y <<= 3                       // bytes per row for area + cover

            a3 = mem64[stack + frame.svc]
            a4:32 = mem32[a3 + Service.arena_cap]
            a2 := t1
            a2 += r_y
            if a2 >u a4 then
                // Even 1 band row + mask doesn't fit in arena
                res = 0
                goto .done
            end

            // Choose band_h = min(out_h, (arena_cap - mask_aligned) / row_cell_bytes)
            a0 := a4
            a0 -= t1
            a1 := r_y
            invoke math.divide_unsigned_64
            t0 = mem64[stack + frame.out_h]
            if res >u t0 then
                res := t0
            end
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.band_h] = res

            // total_need = mask_aligned + band_h * row_cell_bytes
            a2 := res
            a2 *= r_y
            t1 = mem64[stack + frame.mask_aligned]
            a2 += t1
            a3 = mem64[stack + frame.svc]
            a4:32 = mem32[a3 + Service.arena_cap]
            a5:32 = mem32[a3 + Service.arena_pos]
            a5 += a2
            if a5 >u a4 then
                a0 := a3
                invoke _clear_cache_slots
                t0:32 = mem32[a3 + Service.resets]
                t0 += 1
                mem32[a3 + Service.resets] = t0:32
            end

            a5:32 = mem32[a3 + Service.arena_pos]
            mem64[stack + frame.mask_off] = a5

            // dst_mask = cache_ptr + OFF_ARENA + mask_off
            t0 = mem64[a3 + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t0 += a5
            mem64[stack + frame.dst_mask] = t0

            // area_buf = dst_mask + mask_aligned, cover_buf = area_buf + (cols+1)*band_h*4
            t1 = mem64[stack + frame.mask_aligned]
            t0 += t1
            mem64[stack + frame.area_buf] = t0
            a0 = mem64[stack + frame.cols]
            a0 += 1
            a1 = mem64[stack + frame.band_h]
            a0 *= a1
            a0 <<= 2
            a0 += t0
            mem64[stack + frame.cover_buf] = a0

            // Rasterize horizontally in 1 (normal) or more (huge display glyph) bands
            t0 = 0
            mem64[stack + frame.band_y] = t0

            while t0 == t0 do
                t0 = mem64[stack + frame.band_y]
                t1 = mem64[stack + frame.out_h]
                if t0 >=u t1 then
                    break
                end
                // cur_h = min(band_h, out_h - band_y)
                t1 -= t0
                t0 = mem64[stack + frame.band_h]
                if t0 >u t1 then
                    t0 := t1
                end
                mem64[stack + frame.cur_h] = t0

                // Zero area_buf & cover_buf for (cols + 1) * cur_h cells
                r_x = mem64[stack + frame.cols]
                r_x += 1
                r_x *= t0
                t0 = mem64[stack + frame.area_buf]
                a0 = mem64[stack + frame.cover_buf]
                r_idx = 0
                t1 = 0
                while r_idx <u r_x do
                    mem32[t0 + r_idx * 4] = t1:32
                    mem32[a0 + r_idx * 4] = t1:32
                    r_idx += 1
                end

                // Populate stack-local AreaGrid for this band
                addr_stack @a1, frame.grid
                mem64[a1 + AreaGrid.area] = t0
                mem64[a1 + AreaGrid.cover] = a0
                t0 = mem64[stack + frame.cols]
                mem32[a1 + AreaGrid.cols] = t0:32
                t0 = mem64[stack + frame.cur_h]
                mem32[a1 + AreaGrid.rows] = t0:32

                // Walk all contours and emit exact analytic lines & quadratic Beziers
                r_p0 = mem64[stack + frame.fb]
                t0 = 0
                mem64[stack + frame.c_start] = t0
                mem64[stack + frame.ci] = t0

                while t0 == t0 do
                    t0 = mem64[stack + frame.ci]
                    t1 = mem64[stack + frame.ncont]
                    if t0 >=u t1 then
                        break
                    end
                    a0 := r_p0
                    a1 = mem64[stack + frame.clens_off]
                    t0 <<= 1
                    a1 += t0
                    invoke math.read_le16_u
                    r_x = mem64[stack + frame.c_start]
                    res += r_x
                    res -= 1                // c_end = c_start + clen - 1
                    mem64[stack + frame.c_end] = res

                    if r_x <=u res then
                        a3 = mem64[stack + frame.pts_oc]
                        a4 = mem64[stack + frame.pts_x]
                        a5 = mem64[stack + frame.pts_y]

                        t0 = mem8[a3 + r_x]
                        t0 &= 1
                        if t0 ~= 0 then
                            t0:32 = mem32[a4 + r_x * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            mem64[stack + frame.st_x] = t0
                            t0:32 = mem32[a5 + r_x * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            mem64[stack + frame.st_y] = t0
                            r_idx := r_x
                            r_idx += 1
                            mem64[stack + frame.lim] = res
                        else
                            t0 = mem8[a3 + res]
                            t0 &= 1
                            if t0 ~= 0 then
                                t0:32 = mem32[a4 + res * 4]
                                t0 <<= 32
                                t0 >>>= 32
                                mem64[stack + frame.st_x] = t0
                                t0:32 = mem32[a5 + res * 4]
                                t0 <<= 32
                                t0 >>>= 32
                                mem64[stack + frame.st_y] = t0
                                if res >u r_x then
                                    r_idx := r_x
                                    t1 := res
                                    t1 -= 1
                                    mem64[stack + frame.lim] = t1
                                else
                                    r_idx := res
                                    r_idx += 1
                                    mem64[stack + frame.lim] = res
                                end
                            else
                                t0:32 = mem32[a4 + res * 4]
                                t0 <<= 32
                                t0 >>>= 32
                                t1:32 = mem32[a4 + r_x * 4]
                                t1 <<= 32
                                t1 >>>= 32
                                t0 += t1
                                t0 >>>= 1
                                mem64[stack + frame.st_x] = t0

                                t0:32 = mem32[a5 + res * 4]
                                t0 <<= 32
                                t0 >>>= 32
                                t1:32 = mem32[a5 + r_x * 4]
                                t1 <<= 32
                                t1 >>>= 32
                                t0 += t1
                                t0 >>>= 1
                                mem64[stack + frame.st_y] = t0
                                r_idx := r_x
                                mem64[stack + frame.lim] = res
                            end
                        end

                        r_x = mem64[stack + frame.st_x]
                        r_y = mem64[stack + frame.st_y]
                        t0 = 0
                        mem64[stack + frame.has_off] = t0
                        mem64[stack + frame.ox_p] = t0
                        mem64[stack + frame.oy_p] = t0

                        t0 = mem64[stack + frame.lim]
                        while r_idx <=u t0 do
                            t0 = mem64[stack + frame.pts_x]
                            r_acc:32 = mem32[t0 + r_idx * 4]
                            r_acc <<= 32
                            r_acc >>>= 32   // qx
                            t0 = mem64[stack + frame.pts_y]
                            r_p1:32 = mem32[t0 + r_idx * 4]
                            r_p1 <<= 32
                            r_p1 >>>= 32    // qy

                            t0 = mem64[stack + frame.pts_oc]
                            t1 = mem8[t0 + r_idx]
                            t1 &= 1
                            if t1 == 0 then
                                // Off-curve control point
                                t0 = mem64[stack + frame.has_off]
                                if t0 ~= 0 then
                                    // Implied on-curve midpoint (mx, my)
                                    a3 = mem64[stack + frame.ox_p]
                                    a4 = mem64[stack + frame.oy_p]
                                    t0 := a3
                                    t0 += r_acc
                                    t0 >>>= 1
                                    t1 := a4
                                    t1 += r_p1
                                    t1 >>>= 1

                                    a5 := t1
                                    a5 <<= 32
                                    a2:32 := t0:32
                                    a5 |= a2

                                    addr_stack @a0, frame.grid
                                    a1 := r_x
                                    a2 := r_y
                                    r_x := t0
                                    r_y := t1
                                    invoke _area_emit_quad
                                end
                                mem64[stack + frame.ox_p] = r_acc
                                mem64[stack + frame.oy_p] = r_p1
                                t0 = 1
                                mem64[stack + frame.has_off] = t0
                            else
                                // On-curve point
                                t0 = mem64[stack + frame.has_off]
                                if t0 ~= 0 then
                                    a5 := r_p1
                                    a5 <<= 32
                                    a2:32 := r_acc:32
                                    a5 |= a2
                                    addr_stack @a0, frame.grid
                                    a1 := r_x
                                    a2 := r_y
                                    a3 = mem64[stack + frame.ox_p]
                                    a4 = mem64[stack + frame.oy_p]
                                    invoke _area_emit_quad
                                    t0 = 0
                                    mem64[stack + frame.has_off] = t0
                                else
                                    addr_stack @a0, frame.grid
                                    a1 := r_x
                                    a2 := r_y
                                    a3 := r_acc
                                    a4 := r_p1
                                    invoke _area_emit_line
                                end
                                r_x := r_acc
                                r_y := r_p1
                            end
                            r_idx += 1
                            t0 = mem64[stack + frame.lim]
                        end

                        // Close contour back to (st_x, st_y)
                        t0 = mem64[stack + frame.has_off]
                        if t0 ~= 0 then
                            a5 = mem64[stack + frame.st_y]
                            a5 <<= 32
                            a2 = mem64[stack + frame.st_x]
                            a2:32 := a2:32
                            a5 |= a2
                            addr_stack @a0, frame.grid
                            a1 := r_x
                            a2 := r_y
                            a3 = mem64[stack + frame.ox_p]
                            a4 = mem64[stack + frame.oy_p]
                            invoke _area_emit_quad
                        else
                            addr_stack @a0, frame.grid
                            a1 := r_x
                            a2 := r_y
                            a3 = mem64[stack + frame.st_x]
                            a4 = mem64[stack + frame.st_y]
                            invoke _area_emit_line
                        end
                    end

                    t0 = mem64[stack + frame.c_end]
                    t0 += 1
                    mem64[stack + frame.c_start] = t0
                    t1 = mem64[stack + frame.ci]
                    t1 += 1
                    mem64[stack + frame.ci] = t1
                end

                // Prefix-sum signed area + cover into final 8-bit coverage mask for [band_y .. band_y + cur_h)
                r_idx = 0
                r_p0 = mem64[stack + frame.area_buf]
                r_p1 = mem64[stack + frame.cover_buf]

                while t0 == t0 do
                    t0 = mem64[stack + frame.cur_h]
                    if r_idx >=u t0 then
                        break
                    end
                    // roff = r_idx * (cols + 1)
                    a0 = mem64[stack + frame.cols]
                    a1 := a0
                    a1 += 1
                    a1 *= r_idx
                    r_acc = 0

                    // dst_row = dst_mask + (band_y + r_idx) * stride_b
                    a4 = mem64[stack + frame.band_y]
                    a4 += r_idx
                    t0 = mem64[stack + frame.stride_b]
                    a4 *= t0
                    t0 = mem64[stack + frame.dst_mask]
                    a4 += t0

                    a2 = mem64[stack + frame.mode]
                    if a2 == MODE_LCD_RGB then
                        a3 = mem64[stack + frame.sub_row]
                        r_x = 0
                        while r_x <u a0 do
                            a5 := a1
                            a5 += r_x
                            t0:32 = mem32[r_p0 + a5 * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            t1 := r_acc
                            t1 <<= 7
                            t0 += t1
                            t1:32 = mem32[r_p1 + a5 * 4]
                            t1 <<= 32
                            t1 >>>= 32
                            r_acc += t1
                            if t0 <s 0 then
                                t0 = -t0
                            end
                            t1 = 255
                            t0 *= t1
                            movi @t1, 4096
                            t0 += t1
                            t0 >>= 13
                            if t0 >u 255 then
                                t0 = 255
                            end
                            mem8[a3 + r_x] = t0:32
                            r_x += 1
                        end

                        // 5-tap ClearType FIR filter: [8, 77, 86, 77, 8] / 256
                        r_x = 0
                        while r_x <u a0 do
                            r_y = 0
                            if r_x >=u 2 then
                                t0 := r_x
                                t0 -= 2
                                r_y = mem8[a3 + t0]
                            end
                            t0 := r_x
                            t0 += 2
                            if t0 <u a0 then
                                t1 = mem8[a3 + t0]
                                r_y += t1
                            end
                            r_y <<= 3

                            a5 = 0
                            if r_x >=u 1 then
                                t0 := r_x
                                t0 -= 1
                                a5 = mem8[a3 + t0]
                            end
                            t0 := r_x
                            t0 += 1
                            if t0 <u a0 then
                                t1 = mem8[a3 + t0]
                                a5 += t1
                            end
                            t0 = 77
                            a5 *= t0
                            r_y += a5

                            t0 = mem8[a3 + r_x]
                            t1 = 86
                            t0 *= t1
                            r_y += t0
                            r_y += 128
                            r_y >>= 8
                            if r_y >u 255 then
                                r_y = 255
                            end
                            mem8[a4 + r_x] = r_y:32
                            r_x += 1
                        end
                    else
                        // Grayscale AA direct output
                        r_x = 0
                        while r_x <u a0 do
                            a5 := a1
                            a5 += r_x
                            t0:32 = mem32[r_p0 + a5 * 4]
                            t0 <<= 32
                            t0 >>>= 32
                            t1 := r_acc
                            t1 <<= 7
                            t0 += t1
                            t1:32 = mem32[r_p1 + a5 * 4]
                            t1 <<= 32
                            t1 >>>= 32
                            r_acc += t1
                            if t0 <s 0 then
                                t0 = -t0
                            end
                            t1 = 255
                            t0 *= t1
                            movi @t1, 4096
                            t0 += t1
                            t0 >>= 13
                            if t0 >u 255 then
                                t0 = 255
                            end
                            mem8[a4 + r_x] = t0:32
                            r_x += 1
                        end
                    end
                    r_idx += 1
                end

                // Advance band_y; shift pts_y up by cur_h << 6 if more bands remain
                t0 = mem64[stack + frame.band_y]
                t1 = mem64[stack + frame.cur_h]
                t0 += t1
                mem64[stack + frame.band_y] = t0
                a0 = mem64[stack + frame.out_h]
                if t0 <u a0 then
                    t1 <<= 6
                    r_idx = 0
                    r_acc = mem64[stack + frame.npts]
                    a3 = mem64[stack + frame.pts_y]
                    while r_idx <u r_acc do
                        t0:32 = mem32[a3 + r_idx * 4]
                        t0 <<= 32
                        t0 >>>= 32
                        t0 -= t1
                        mem32[a3 + r_idx * 4] = t0:32
                        r_idx += 1
                    end
                end
            end

            // Commit arena_pos & CacheSlot metadata
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.mask_off]
            t1 = mem64[stack + frame.mask_aligned]
            t1 += t0
            mem32[a0 + Service.arena_pos] = t1:32
            t1:32 = mem32[a0 + Service.outline_rasts]
            t1 += 1
            mem32[a0 + Service.outline_rasts] = t1:32

            a1 = mem64[stack + frame.slot]
            mem32[a1 + CacheSlot.mask_off] = t0:32
            t0 = mem64[stack + frame.out_w]
            mem16[a1 + CacheSlot.w] = t0:32
            t0 = mem64[stack + frame.out_h]
            mem16[a1 + CacheSlot.h] = t0:32
            t0 = mem64[stack + frame.px0]
            mem16[a1 + CacheSlot.bear_x] = t0:32
            t0 = mem64[stack + frame.py_top]
            mem16[a1 + CacheSlot.bear_y] = t0:32
            t0 = mem64[stack + frame.stride_b]
            mem16[a1 + CacheSlot.stride] = t0:32
            t0 = mem64[stack + frame.mode]
            mem8[a1 + CacheSlot.mode] = t0:32
            t0 = 1
            mem8[a1 + CacheSlot.valid] = t0:32
            res = 1
        .done:
        end
        ret
    end

// _ensure_msdf_chunk(arg0=service, arg1=face, arg2=fb, arg3=face_len, arg4=cid) -> ret0=buf_ptr (0 on error)
_ensure_msdf_chunk:
    do
        let svc_in @ abi.arg0, face_in @ abi.arg1, fb_in @ abi.arg2, flen_in @ abi.arg3, cid_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0, ok_z @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, face: u64, fb: u64, face_len: u64, cid: u64, msdf_sec: u64, msdf_len: u64, buf_ptr: u64), align 16
            let coff @ abi.s0, clen @ abi.s1, rlen @ abi.s2, dir_off @ abi.s3

            mem64[stack + frame.svc] = svc_in
            face_in:32 := face_in:32
            cid_in:32 := cid_in:32
            mem64[stack + frame.face] = face_in
            mem64[stack + frame.fb] = fb_in
            mem64[stack + frame.face_len] = flen_in
            mem64[stack + frame.cid] = cid_in

            t0 = mem64[svc_in + Service.cache_ptr]
            movi @t1, OFF_MSDF_CHUNK
            t0 += t1
            mem64[stack + frame.buf_ptr] = t0

            // Cache hit on currently inflated MTSDF chunk?
            t1:32 = mem32[svc_in + Service.msdf_cur_face]
            if t1 == face_in then
                t1:32 = mem32[svc_in + Service.msdf_cur_cid]
                if t1 == cid_in then
                    res := t0
                    goto .done
                end
            end

            // Read msdf_off (+84) and msdf_len (+88)
            a0 := fb_in
            a1 = 84
            invoke math.read_le32_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.msdf_sec] = res

            a0 = mem64[stack + frame.fb]
            a1 = 88
            invoke math.read_le32_u
            if res <u 8 then
                res = 0
                goto .done
            end
            mem64[stack + frame.msdf_len] = res

            t0 = mem64[stack + frame.msdf_sec]
            t0 += res
            t1 = mem64[stack + frame.face_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end

            // Read nchunks (+0) and desc_count (+4) at msdf_sec
            a0 = mem64[stack + frame.fb]
            a1 = mem64[stack + frame.msdf_sec]
            invoke math.read_le32_u
            t0 = mem64[stack + frame.cid]
            if t0 >=u res then
                res = 0
                goto .done
            end

            a0 = mem64[stack + frame.fb]
            a1 = mem64[stack + frame.msdf_sec]
            a1 += 4
            invoke math.read_le32_u
            // desc_bytes = desc_count * 12
            dir_off := res
            dir_off <<= 3
            res <<= 2
            dir_off += res
            dir_off += 8                    // chunk dir offset relative to msdf_sec

            // Validate chunk directory entry fits in msdf_len: dir_off + (cid+1)*12 <= msdf_len
            t0 = mem64[stack + frame.cid]
            t1 := t0
            t1 += 1
            a0 := t1
            a0 <<= 3
            t1 <<= 2
            a0 += t1
            a0 += dir_off
            t1 = mem64[stack + frame.msdf_len]
            if a0 >u t1 then
                res = 0
                goto .done
            end

            // dir_off = msdf_sec + dir_off + cid * 12
            a0 := t0
            a0 <<= 3
            t0 <<= 2
            a0 += t0
            dir_off += a0
            t0 = mem64[stack + frame.msdf_sec]
            dir_off += t0

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            invoke math.read_le32_u
            coff := res

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            a1 += 4
            invoke math.read_le32_u
            clen := res

            a0 = mem64[stack + frame.fb]
            a1 := dir_off
            a1 += 8
            invoke math.read_le32_u
            rlen := res

            movi @t0, MSDF_CHUNK_CAP
            if rlen >u t0 then
                res = 0
                goto .done
            end
            t0 := coff
            t0 += clen
            t1 = mem64[stack + frame.msdf_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end

            // Invalidate cached chunk tags BEFORE inflating into OFF_MSDF_CHUNK so partial/failed inflate never leaves stale tags
            a0 = mem64[stack + frame.svc]
            movi @t0, 0xFFFFFFFF
            mem32[a0 + Service.msdf_cur_face] = t0:32
            mem32[a0 + Service.msdf_cur_cid] = t0:32
            t0 = 0
            mem32[a0 + Service.msdf_cur_len] = t0:32

            // Inflate zlib chunk via std/compress/deflate.asm
            a0 = mem64[stack + frame.fb]
            t0 = mem64[stack + frame.msdf_sec]
            a0 += t0
            a0 += coff
            a1 := clen
            a2 = mem64[stack + frame.buf_ptr]
            movi @a3, MSDF_CHUNK_CAP
            a4 = mem64[stack + frame.svc]
            a4 = mem64[a4 + Service.cache_ptr]
            movi @t0, OFF_DEFLATE_WS
            a4 += t0
            invoke deflate.zlib_decompress
            if ok_z == 0 then
                res = 0
                goto .done
            end

            a1 := res
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.face]
            mem32[a0 + Service.msdf_cur_face] = t0:32
            t0 = mem64[stack + frame.cid]
            mem32[a0 + Service.msdf_cur_cid] = t0:32
            mem32[a0 + Service.msdf_cur_len] = a1:32
            res = mem64[stack + frame.buf_ptr]
        .done:
        end
        ret
    end

// _med3_u32(arg0=a, arg1=b, arg2=c) -> ret0=median(a, b, c)
_med3_u32:
    do
        let a @ abi.arg0, b @ abi.arg1, c @ abi.arg2
        let res @ abi.ret0
        let mn @ abi.t0, mx @ abi.t1

        a:32 := a:32
        b:32 := b:32
        c:32 := c:32
        if b <u a then
            mn := b
            mx := a
        else
            mn := a
            mx := b
        end
        if c <u mx then
            mx := c
        end
        if mn >u mx then
            res := mn
        else
            res := mx
        end
        ret
    end

// _raster_msdf_to_slot(arg0=service, arg1=req, arg2=slot) -> ret0=ok (1=ok, 0=fallback to outline)
_raster_msdf_to_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1, slot_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, req: u64, slot: u64, fb: u64, ge_off: u64, desc_off: u64, tile: u64, tw: u64, th: u64, upem: u64, dens: u64, pxr: u64, tx0_fu: u64, ty0_fu: u64, ppem_q6: u64, phase_q6: u64, px0: u64, py_top: u64, out_w: u64, out_h: u64, mask_off: u64, dst_mask: u64, step_q8: u64, sd_scale_q8: u64, u0_q8: u64, v_q8: u64, row: u64, col: u64, max_u: u64, max_v: u64, fv: u64, ifv: u64, r0_off: u64, r1_off: u64, drow: u64, u_q8: u64, tr: u64, tg: u64, tb: u64, ta: u64), align 16
            let r_s0 @ abi.s0, r_s1 @ abi.s1, r_s2 @ abi.s2, r_s3 @ abi.s3, r_s4 @ abi.s4, r_s5 @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in
            mem64[stack + frame.slot] = slot_in

            r_s0 = mem64[req_in + RastRequest.fb]
            mem64[stack + frame.fb] = r_s0

            // Check msdf_len (+88) >= 8 and msdf_off (+84) != 0
            a0 := r_s0
            a1 = 88
            invoke math.read_le32_u
            if res <u 8 then
                res = 0
                goto .done
            end
            a0 := r_s0
            a1 = 84
            invoke math.read_le32_u
            if res == 0 then
                res = 0
                goto .done
            end
            r_s2 := res                     // msdf_sec

            // Check pgid < desc_count (at msdf_sec + 4)
            a0 := r_s0
            a1 := r_s2
            a1 += 4
            invoke math.read_le32_u
            t1 = mem64[stack + frame.req]
            t0:32 = mem32[t1 + RastRequest.pgid]
            if t0 >=u res then
                res = 0
                goto .done
            end

            // desc_off = msdf_sec + 8 + pgid * 12
            r_s1 := t0
            r_s1 <<= 3
            t0 <<= 2
            r_s1 += t0
            r_s1 += r_s2
            r_s1 += 8
            mem64[stack + frame.desc_off] = r_s1

            // ge_off = glyphs_off (+60) + pgid * 24
            a0 := r_s0
            a1 = 60
            invoke math.read_le32_u
            t1 = mem64[stack + frame.req]
            t0:32 = mem32[t1 + RastRequest.pgid]
            a1 := t0
            t0 <<= 4
            a1 <<= 3
            t0 += a1
            res += t0
            mem64[stack + frame.ge_off] = res

            // mch = le16u(fb, desc_off + 0)
            a0 := r_s0
            a1 := r_s1
            invoke math.read_le16_u
            movi @t0, 0xFFFF
            if res == t0 then
                res = 0
                goto .done
            end
            r_s2 := res                     // mch

            // tw = fb[desc_off + 2], th = fb[desc_off + 3]
            t0 := r_s0
            t0 += r_s1
            r_s3 = mem8[t0 + 2]
            r_s4 = mem8[t0 + 3]
            if r_s3 <u 2 then
                res = 0
                goto .done
            end
            if r_s4 <u 2 then
                res = 0
                goto .done
            end
            mem64[stack + frame.tw] = r_s3
            mem64[stack + frame.th] = r_s4

            // moff = le32u(fb, desc_off + 4)
            a0 := r_s0
            a1 := r_s1
            a1 += 4
            invoke math.read_le32_u
            r_s5 := res

            // Inflate / fetch MTSDF chunk
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.req]
            a1:32 = mem32[t0 + RastRequest.face]
            a2 := r_s0
            a3:32 = mem32[t0 + RastRequest.face_len]
            a4 := r_s2
            invoke _ensure_msdf_chunk
            if res == 0 then
                res = 0
                goto .done
            end

            // Bounds-check tile slice against msdf_cur_len: moff + tw * th * 4 <= msdf_cur_len
            a1 := res
            t0 := r_s3
            t0 *= r_s4
            t0 <<= 2
            t0 += r_s5
            a0 = mem64[stack + frame.svc]
            t1:32 = mem32[a0 + Service.msdf_cur_len]
            if t0 >u t1 then
                res = 0
                goto .done
            end
            a1 += r_s5
            mem64[stack + frame.tile] = a1

            // Read face upem (+24), dens (+42), pxr (+44)
            a0 := r_s0
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.upem] = res

            a0 := r_s0
            a1 = 42
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.dens] = res

            a0 := r_s0
            a1 = 44
            invoke math.read_le16_u
            if res == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.pxr] = res

            // Read tx0_fu (desc_off + 8), ty0_fu (desc_off + 10)
            a0 := r_s0
            a1 = mem64[stack + frame.desc_off]
            a1 += 8
            invoke math.read_le16_s
            mem64[stack + frame.tx0_fu] = res

            a0 := r_s0
            a1 = mem64[stack + frame.desc_off]
            a1 += 10
            invoke math.read_le16_s
            mem64[stack + frame.ty0_fu] = res

            // Switch r_s1 to ge_off for GlyphEntry bbox (+4 x0, +6 y0, +8 x1, +10 y1)
            r_s1 = mem64[stack + frame.ge_off]

            // s16 = (ppem_q6 << 16) / upem
            a0 = mem64[stack + frame.req]
            t0:32 = mem32[a0 + RastRequest.ppem_q6]
            if t0 == 0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.ppem_q6] = t0
            t1:32 = mem32[a0 + RastRequest.phase]
            t1 <<= 4
            mem64[stack + frame.phase_q6] = t1

            a0 := t0
            a0 <<= 16
            a1 = mem64[stack + frame.upem]
            invoke math.divide_unsigned_64
            r_s2 := res             // s16

            // px0 = (((xmin_fu * s16) >>> 16) + phase_q6) >>> 6 - 1
            a0 := r_s0
            a1 := r_s1
            a1 += 4
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            t0 = mem64[stack + frame.phase_q6]
            res += t0
            res >>>= 6
            res -= 1
            mem64[stack + frame.px0] = res
            r_s3 := res             // px0

            // px1 = (((xmax_fu * s16) >>> 16) + phase_q6 + 63) >>> 6 + 1
            a0 := r_s0
            a1 := r_s1
            a1 += 8
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            t0 = mem64[stack + frame.phase_q6]
            res += t0
            res += 63
            res >>>= 6
            res += 1
            res -= r_s3
            mem64[stack + frame.out_w] = res

            // py_bot = ((ymin_fu * s16) >>> 16) >>> 6 - 1
            a0 := r_s0
            a1 := r_s1
            a1 += 6
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 22
            res -= 1
            r_s4 := res             // py_bot

            // py_top = (((ymax_fu * s16) >>> 16) + 63) >>> 6 + 1
            a0 := r_s0
            a1 := r_s1
            a1 += 10
            invoke math.read_le16_s
            res *= r_s2
            res >>>= 16
            res += 63
            res >>>= 6
            res += 1
            mem64[stack + frame.py_top] = res
            res -= r_s4
            mem64[stack + frame.out_h] = res

            // Check out_w, out_h in [1..MAX_MSDF_DIM]
            t0 = mem64[stack + frame.out_w]
            if t0 <=s 0 then
                res = 0
                goto .done
            end
            if res <=s 0 then
                res = 0
                goto .done
            end
            if t0 >s MAX_MSDF_DIM then
                res = 0
                goto .done
            end
            if res >s MAX_MSDF_DIM then
                res = 0
                goto .done
            end

            // Allocate mask from arena
            a1 := t0
            a1 *= res
            a0 = mem64[stack + frame.svc]
            t1:32 = mem32[a0 + Service.arena_cap]
            if a1 >u t1 then
                res = 0
                goto .done
            end
            invoke _arena_alloc
            movi @t0, 0xFFFFFFFF
            if res == t0 then
                res = 0
                goto .done
            end
            mem64[stack + frame.mask_off] = res
            a0 = mem64[stack + frame.svc]
            t0 = mem64[a0 + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t1 = mem64[stack + frame.mask_off]
            t0 += t1
            mem64[stack + frame.dst_mask] = t0

            // step_q8 = ((dens << 14) + (ppem_q6 >> 1)) / ppem_q6
            a0 = mem64[stack + frame.dens]
            a0 <<= 14
            a1 = mem64[stack + frame.ppem_q6]
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            mem64[stack + frame.step_q8] = res

            // sd_scale_q8 = ((pxr * ppem_q6 * 4) + (dens >> 1)) / dens
            a0 = mem64[stack + frame.pxr]
            t0 = mem64[stack + frame.ppem_q6]
            a0 *= t0
            a0 <<= 2
            a1 = mem64[stack + frame.dens]
            t0 := a1
            t0 >>= 1
            a0 += t0
            invoke math.divide_unsigned_64
            mem64[stack + frame.sd_scale_q8] = res

            // u0_q8 = sdiv64((px0*64 + 32 - phase_q6) * dens * 256, ppem_q6) - sdiv64(tx0_fu * dens * 256, upem)
            a0 = mem64[stack + frame.px0]
            a0 <<= 6
            a0 += 32
            t0 = mem64[stack + frame.phase_q6]
            a0 -= t0
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.ppem_q6]
            invoke math.divide_signed_64
            r_s3 := res

            a0 = mem64[stack + frame.tx0_fu]
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.upem]
            invoke math.divide_signed_64
            r_s3 -= res
            mem64[stack + frame.u0_q8] = r_s3

            // v0_q8 = sdiv64(ty0_fu * dens * 256, upem) - sdiv64((py_top*64 - 32) * dens * 256, ppem_q6)
            a0 = mem64[stack + frame.ty0_fu]
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.upem]
            invoke math.divide_signed_64
            r_s3 := res

            a0 = mem64[stack + frame.py_top]
            a0 <<= 6
            a0 -= 32
            t0 = mem64[stack + frame.dens]
            a0 *= t0
            a0 <<= 8
            a1 = mem64[stack + frame.ppem_q6]
            invoke math.divide_signed_64
            r_s3 -= res
            mem64[stack + frame.v_q8] = r_s3

            t0 = mem64[stack + frame.tw]
            t0 -= 1
            mem64[stack + frame.max_u] = t0
            t0 = mem64[stack + frame.th]
            t0 -= 1
            mem64[stack + frame.max_v] = t0

            // Evaluate every pixel (row, col) via integer bilinear interpolation + median3(R,G,B) + A gate
            t0 = 0
            mem64[stack + frame.row] = t0

            while t0 == t0 do
                t0 = mem64[stack + frame.row]
                t1 = mem64[stack + frame.out_h]
                if t0 >=s t1 then
                    break
                end

                // iv0, fv, iv1, ifv
                a0 = mem64[stack + frame.v_q8]
                a1 := a0
                a1 >>>= 8           // iv0
                a2 := a0
                a2 &= 255           // fv
                t1 = mem64[stack + frame.max_v]
                if a1 <s 0 then
                    a1 = 0
                    a2 = 0
                elseif a1 >=s t1 then
                    a1 := t1
                    a2 = 0
                end
                a3 := a1
                a3 += 1
                if a3 >s t1 then
                    a3 := t1
                end
                mem64[stack + frame.fv] = a2
                a4 = 256
                a4 -= a2
                mem64[stack + frame.ifv] = a4

                // r0_off = (iv0 * tw) << 2, r1_off = (iv1 * tw) << 2
                t1 = mem64[stack + frame.tw]
                a1 *= t1
                a1 <<= 2
                mem64[stack + frame.r0_off] = a1
                a3 *= t1
                a3 <<= 2
                mem64[stack + frame.r1_off] = a3

                // drow = row * out_w
                t1 = mem64[stack + frame.out_w]
                t0 *= t1
                mem64[stack + frame.drow] = t0

                t0 = mem64[stack + frame.u0_q8]
                mem64[stack + frame.u_q8] = t0
                t0 = 0
                mem64[stack + frame.col] = t0

                while t0 == t0 do
                    t0 = mem64[stack + frame.col]
                    t1 = mem64[stack + frame.out_w]
                    if t0 >=s t1 then
                        break
                    end

                    // iu0, fu, iu1, ifu
                    a0 = mem64[stack + frame.u_q8]
                    a1 := a0
                    a1 >>>= 8       // iu0
                    a2 := a0
                    a2 &= 255       // fu
                    t1 = mem64[stack + frame.max_u]
                    if a1 <s 0 then
                        a1 = 0
                        a2 = 0
                    elseif a1 >=s t1 then
                        a1 := t1
                        a2 = 0
                    end
                    a3 := a1
                    a3 += 1
                    if a3 >s t1 then
                        a3 := t1
                    end
                    a4 = 256
                    a4 -= a2        // ifu

                    // Compute 4 RGBA pointers in r_s0..r_s3
                    r_s4 = mem64[stack + frame.tile]
                    t0 = mem64[stack + frame.r0_off]
                    t1 = mem64[stack + frame.r1_off]
                    a1 <<= 2
                    a3 <<= 2
                    r_s0 := r_s4
                    r_s0 += t0
                    r_s0 += a1      // p00
                    r_s1 := r_s4
                    r_s1 += t0
                    r_s1 += a3      // p10
                    r_s2 := r_s4
                    r_s2 += t1
                    r_s2 += a1      // p01
                    r_s3 := r_s4
                    r_s3 += t1
                    r_s3 += a3      // p11

                    // Bilinear sample channels 0 (R), 1 (G), 2 (B), 3 (A)
                    // a2 = fu, a4 = ifu, r_s4 = fv, r_s5 = ifv
                    r_s4 = mem64[stack + frame.fv]
                    r_s5 = mem64[stack + frame.ifv]

                    // Channel 0 (R)
                    t0 = mem8[r_s0]
                    t0 *= a4
                    t1 = mem8[r_s1]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2]
                    a0 *= a4
                    a1 = mem8[r_s3]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tr] = t0

                    // Channel 1 (G)
                    t0 = mem8[r_s0 + 1]
                    t0 *= a4
                    t1 = mem8[r_s1 + 1]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 1]
                    a0 *= a4
                    a1 = mem8[r_s3 + 1]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tg] = t0

                    // Channel 2 (B)
                    t0 = mem8[r_s0 + 2]
                    t0 *= a4
                    t1 = mem8[r_s1 + 2]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 2]
                    a0 *= a4
                    a1 = mem8[r_s3 + 2]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.tb] = t0

                    // Channel 3 (A = true Euclidean SDF)
                    t0 = mem8[r_s0 + 3]
                    t0 *= a4
                    t1 = mem8[r_s1 + 3]
                    t1 *= a2
                    t0 += t1
                    t0 *= r_s5
                    a0 = mem8[r_s2 + 3]
                    a0 *= a4
                    a1 = mem8[r_s3 + 3]
                    a1 *= a2
                    a0 += a1
                    a0 *= r_s4
                    t0 += a0
                    mem64[stack + frame.ta] = t0

                    // med = _med3_u32(tr, tg, tb)
                    a0 = mem64[stack + frame.tr]
                    a1 = mem64[stack + frame.tg]
                    a2 = mem64[stack + frame.tb]
                    invoke _med3_u32

                    // True-SDF A channel safety gate
                    t0 = mem64[stack + frame.ta]
                    movi @t1, 6291456
                    if t0 <u t1 then
                        res := t0
                    else
                        movi @t1, 10420224
                        if t0 >u t1 then
                            res := t0
                        end
                    end

                    // sd_q8 = sdiv64((med - 8355840) * sd_scale_q8, 16711680)
                    movi @t0, 8355840
                    a0 := res
                    a0 -= t0
                    t1 = mem64[stack + frame.sd_scale_q8]
                    a0 *= t1
                    movi @a1, 16711680
                    invoke math.divide_signed_64
                    res += 128
                    if res <s 0 then
                        res = 0
                    elseif res >s 255 then
                        res = 255
                    end

                    t0 = mem64[stack + frame.dst_mask]
                    t1 = mem64[stack + frame.drow]
                    t0 += t1
                    t1 = mem64[stack + frame.col]
                    mem8[t0 + t1] = res:32

                    t0 = mem64[stack + frame.u_q8]
                    a0 = mem64[stack + frame.step_q8]
                    t0 += a0
                    mem64[stack + frame.u_q8] = t0
                    t1 += 1
                    mem64[stack + frame.col] = t1
                end

                t0 = mem64[stack + frame.v_q8]
                a0 = mem64[stack + frame.step_q8]
                t0 += a0
                mem64[stack + frame.v_q8] = t0
                t1 = mem64[stack + frame.row]
                t1 += 1
                mem64[stack + frame.row] = t1
            end

            // Populate CacheSlot & increment msdf_rasts
            a1 = mem64[stack + frame.slot]
            t0 = mem64[stack + frame.mask_off]
            mem32[a1 + CacheSlot.mask_off] = t0:32
            t0 = mem64[stack + frame.out_w]
            mem16[a1 + CacheSlot.w] = t0:32
            mem16[a1 + CacheSlot.stride] = t0:32
            t0 = mem64[stack + frame.out_h]
            mem16[a1 + CacheSlot.h] = t0:32
            t0 = mem64[stack + frame.px0]
            mem16[a1 + CacheSlot.bear_x] = t0:32
            t0 = mem64[stack + frame.py_top]
            mem16[a1 + CacheSlot.bear_y] = t0:32
            t0 = MODE_GRAY
            mem8[a1 + CacheSlot.mode] = t0:32
            t0 = 1
            mem8[a1 + CacheSlot.valid] = t0:32

            a0 = mem64[stack + frame.svc]
            t0:32 = mem32[a0 + Service.msdf_rasts]
            t0 += 1
            mem32[a0 + Service.msdf_rasts] = t0:32
            res = 1
        .done:
        end
        ret
    end

// _get_glyph_slot(arg0=service, arg1=req) -> ret0=slot_ptr
_get_glyph_slot:
    do
        let svc_in @ abi.arg0, req_in @ abi.arg1
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, req: u64, key: u64, slot_ptr: u64), align 16
            let key_r @ abi.s0, h_r @ abi.s1, slots @ abi.s2, probe @ abi.s3, victim @ abi.s4, best_lru @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.req] = req_in

            // Build 64-bit cache key:
            //   bits 0..4:   face_tag (5b: 0..15 primary, 16..31 fallback)
            //   bit  5:      mode (1b: 0=GRAY, 1=LCD_RGB)
            //   bits 6..7:   phase (2b)
            //   bits 8..12:  flags & (NO_HINT|NO_DARKEN|FORCE_MSDF)
            //   bits 16..31: ppem_q6 (16b)
            //   bits 32..47: pgid (16b)
            key_r:32 = mem32[req_in + RastRequest.face]
            key_r &= 31
            t0:32 = mem32[req_in + RastRequest.mode]
            t0 &= 1
            t0 <<= 5
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.phase]
            t0 &= 3
            t0 <<= 6
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.flags]
            movi @t1, FLAG_NO_HINT | FLAG_NO_DARKEN | FLAG_FORCE_MSDF
            t0 &= t1
            t0 &= 31
            t0 <<= 8
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.ppem_q6]
            movi @t1, 0xFFFF
            if t0 >u t1 then
                t0 := t1
            end
            t0 <<= 16
            key_r |= t0
            t0:32 = mem32[req_in + RastRequest.pgid]
            t0 &= 0xFFFF
            t0 <<= 32
            key_r |= t0
            mem64[stack + frame.key] = key_r

            // Knuth 64-bit Fibonacci hash into 2048 slots, 4-way LRU probe
            movi @t0, 11400714819323198485
            h_r := key_r
            h_r *= t0
            h_r >>= 53
            h_r &= CACHE_MASK

            slots = mem64[svc_in + Service.cache_ptr]
            probe = 0
            victim := h_r
            movi @best_lru, 0xFFFFFFFF

            while probe <u 4 do
                t0 := h_r
                t0 += probe
                t0 &= CACHE_MASK
                t1 := t0
                t1 <<= 5            // * 32 (CacheSlot.SIZE)
                a0 := slots
                a0 += t1

                a1 = mem8[a0 + CacheSlot.valid]
                if a1 ~= 0 then
                    a2 = mem64[a0 + CacheSlot.key]
                    if a2 == key_r then
                        // Cache hit! Update LRU tick & hits counter
                        a1 = mem64[stack + frame.svc]
                        t0:32 = mem32[a1 + Service.hits]
                        t0 += 1
                        mem32[a1 + Service.hits] = t0:32
                        t0:32 = mem32[a1 + Service.lru_clock]
                        t0 += 1
                        mem32[a1 + Service.lru_clock] = t0:32
                        mem32[a0 + CacheSlot.lru_tick] = t0:32
                        res := a0
                        goto .done
                    end
                    // Track least-recently-used slot across the 4-way set
                    a2:32 = mem32[a0 + CacheSlot.lru_tick]
                    if a2 <u best_lru then
                        best_lru := a2
                        victim := t0
                    end
                else
                    victim := t0
                    break
                end
                probe += 1
            end

            // Cache miss: populate victim slot
            a0 = mem64[stack + frame.svc]
            t0:32 = mem32[a0 + Service.misses]
            t0 += 1
            mem32[a0 + Service.misses] = t0:32

            victim <<= 5
            slots += victim
            mem64[stack + frame.slot_ptr] = slots
            t0 = 0
            mem8[slots + CacheSlot.valid] = t0:32
            mem64[slots + CacheSlot.key] = key_r

            // Choose MTSDF ONLY when msdf_len > 0 AND grayscale AND (>= 28 ppem or FLAG_FORCE_MSDF);
            // when msdf_len == 0, outlines are authoritative at ALL pixel sizes!
            t0 = 0
            a2 = mem64[stack + frame.req]
            t1:32 = mem32[a2 + RastRequest.mode]
            if t1 == MODE_GRAY then
                a0 = mem64[a2 + RastRequest.fb]
                a1 = 88                     // FaceHeader.msdf_len
                invoke math.read_le32_u
                t0 = 0
                if res ~= 0 then
                    a2 = mem64[stack + frame.req]
                    a0:32 = mem32[a2 + RastRequest.flags]
                    a0 &= FLAG_FORCE_MSDF
                    if a0 ~= 0 then
                        t0 = 1
                    else
                        a1:32 = mem32[a2 + RastRequest.ppem_q6]
                        movi @a2, MSDF_THRESHOLD_Q6
                        if a1 >=u a2 then
                            t0 = 1
                        end
                    end
                end
            end

            if t0 ~= 0 then
                a0 = mem64[stack + frame.svc]
                a1 = mem64[stack + frame.req]
                a2 := slots
                invoke _raster_msdf_to_slot
                if res ~= 0 then
                    goto .commit_key
                end
            end

            a0 = mem64[stack + frame.svc]
            a1 = mem64[stack + frame.req]
            a2 := slots
            invoke _raster_outline_to_slot
            if res ~= 0 then
                goto .commit_key
            end

            // Fallback empty slot if rasterization exceeded limits
            t0 = 0
            mem16[slots + CacheSlot.w] = t0:32
            mem16[slots + CacheSlot.h] = t0:32
            t0 = 1
            mem8[slots + CacheSlot.valid] = t0:32

        .commit_key:
            // Re-stamp key & lru_tick AFTER rasterization (in case arena wrap cleared cache slots!)
            a0 = mem64[stack + frame.svc]
            t0 = mem64[stack + frame.key]
            mem64[slots + CacheSlot.key] = t0
            t1:32 = mem32[a0 + Service.lru_clock]
            t1 += 1
            mem32[a0 + Service.lru_clock] = t1:32
            mem32[slots + CacheSlot.lru_tick] = t1:32
            res := slots
        .done:
        end
        ret
    end

// _blit_glyph_linear(arg0=service, arg1=surf, arg2=gx, arg3=gy, arg4=slot, arg5=fg_argb)
// Uses color.linear_lut_ptrs once at entry for zero-call inline 12-bit linear-light compositing
// (with color.blend_linear_over fallback for translucent destination surfaces).
_blit_glyph_linear:
    do
        let svc_in @ abi.arg0, surf_in @ abi.arg1, gx_in @ abi.arg2, gy_in @ abi.arg3, slot_in @ abi.arg4, fg_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, res1 @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        // Early checks: non-empty glyph, non-zero fg alpha, valid surface
        t0 = mem16[slot_in + CacheSlot.w]
        if t0 == 0 then
            ret
        end
        t1 = mem16[slot_in + CacheSlot.h]
        if t1 == 0 then
            ret
        end
        fg_in:32 := fg_in:32
        t0 := fg_in
        t0 >>= 24
        if t0 == 0 then
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, surf: u64, slot: u64, surf_pix: u64, fb_stride: u64, gx: u64, gy: u64, x0: u64, y0: u64, x1: u64, y1: u64, fg_a: u64, fg_opaque: u64, ls_r: u64, ls_g: u64, ls_b: u64, cc_row: u64, use_cc: u64, mask_base: u64, m_stride: u64, mode: u64, py: u64, mrow: u64, drow: u64, s2l: u64, l2s: u64, cr: u64, cg: u64, cb: u64), align 16
            let px @ abi.s0, x1_r @ abi.s1, dp @ abi.s2, cov_r @ abi.s3, m_ptr @ abi.s4, d_ptr @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.slot] = slot_in
            dp := fg_in

            t0 = mem64[surf_in + blit.BlitSurface.pixels]
            if t0 == 0 then
                goto .done
            end
            mem64[stack + frame.surf_pix] = t0
            t0:32 = mem32[surf_in + blit.BlitSurface.stride_px]
            t1:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 == 0 then
                goto .done
            end
            if t0 <u t1 then
                goto .done
            end
            mem64[stack + frame.fb_stride] = t0

            // Clamp surface clip bounds against [0..width] x [0..height]
            gx_in <<= 32
            gx_in >>>= 32
            gy_in <<= 32
            gy_in >>>= 32
            mem64[stack + frame.gx] = gx_in
            mem64[stack + frame.gy] = gy_in

            // x0 = max(gx, max(0, clip_x0))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_x0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if gx_in >s t0 then
                t0 := gx_in
            end
            mem64[stack + frame.x0] = t0

            // x1 = min(gx + gw, min(width, clip_x1))
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_x1]
            t1 <<= 32
            t1 >>>= 32
            px:32 = mem32[surf_in + blit.BlitSurface.width]
            if t1 >s px then
                t1 := px
            end
            px = mem16[slot_in + CacheSlot.w]
            px += gx_in
            if px <s t1 then
                t1 := px
            end
            if t0 >=s t1 then
                goto .done
            end
            mem64[stack + frame.x1] = t1

            // y0 = max(gy, max(0, clip_y0))
            t0:32 = mem32[surf_in + blit.BlitSurface.clip_y0]
            t0 <<= 32
            t0 >>>= 32
            if t0 <s 0 then
                t0 = 0
            end
            if gy_in >s t0 then
                t0 := gy_in
            end
            mem64[stack + frame.y0] = t0

            // y1 = min(gy + gh, min(height, clip_y1))
            t1:32 = mem32[surf_in + blit.BlitSurface.clip_y1]
            t1 <<= 32
            t1 >>>= 32
            px:32 = mem32[surf_in + blit.BlitSurface.height]
            if t1 >s px then
                t1 := px
            end
            px = mem16[slot_in + CacheSlot.h]
            px += gy_in
            if px <s t1 then
                t1 := px
            end
            if t0 >=s t1 then
                goto .done
            end
            mem64[stack + frame.y1] = t1

            // Save mask metadata & fg color info
            t0 = mem16[slot_in + CacheSlot.stride]
            mem64[stack + frame.m_stride] = t0
            t0 = mem8[slot_in + CacheSlot.mode]
            mem64[stack + frame.mode] = t0

            t0 = mem64[svc_in + Service.cache_ptr]
            movi @t1, OFF_ARENA
            t0 += t1
            t1:32 = mem32[slot_in + CacheSlot.mask_off]
            t0 += t1
            mem64[stack + frame.mask_base] = t0

            t0 := dp
            t0 >>= 24
            t0 &= 0xFF
            mem64[stack + frame.fg_a] = t0
            t1 = 0
            if t0 == 255 then
                t1 = 1
            end
            mem64[stack + frame.use_cc] = t1

            movi @t0, 0x00FFFFFF
            t1 := dp
            t1 &= t0
            movi @t0, 0xFF000000
            t1 |= t0
            mem64[stack + frame.fg_opaque] = t1

            // Fetch shared linear-light LUT pointers ONCE for the entire glyph blit
            invoke color.linear_lut_ptrs
            a4 := res
            a5 := res1
            mem64[stack + frame.s2l] = a4
            mem64[stack + frame.l2s] = a5

            // Linearize foreground R, G, B inline via s2l
            a0 := dp
            a0 >>= 16
            a0 &= 0xFF
            cov_r = mem16[a4 + a0 * 2]
            mem64[stack + frame.ls_r] = cov_r

            a0 := dp
            a0 >>= 8
            a0 &= 0xFF
            px = mem16[a4 + a0 * 2]
            mem64[stack + frame.ls_g] = px

            a0 := dp
            a0 &= 0xFF
            a1 = mem16[a4 + a0 * 2]
            mem64[stack + frame.ls_b] = a1

            // Select perceptual contrast compensation bucket from linear luminance
            // luma12 = (ls_r * 54 + ls_g * 183 + ls_b * 19) >> 8; bucket = min(7, luma12 >> 9)
            t0 = 54
            cov_r *= t0
            t0 = 183
            px *= t0
            cov_r += px
            t0 = 19
            a1 *= t0
            cov_r += a1
            cov_r >>= 17            // (>> 8) >> 9
            if cov_r >u 7 then
                cov_r = 7
            end
            cov_r <<= 8             // * 256
            t0 = mem64[stack + frame.svc]
            t0 = mem64[t0 + Service.cc_ptr]
            t0 += cov_r
            mem64[stack + frame.cc_row] = t0

            t0 = mem64[stack + frame.y0]
            mem64[stack + frame.py] = t0
            x1_r = mem64[stack + frame.x1]

            t1 = mem64[stack + frame.mode]
            if t1 == MODE_LCD_RGB then
                // ---- 3x RGB LCD Subpixel AA Linear-Light Blitter (a4=s2l, a5=l2s live throughout) ----
                while t0 == t0 do
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.y1]
                    if t0 >=s t1 then
                        break
                    end
                    // m_ptr = mask_base + (py - gy) * m_stride
                    t1 = mem64[stack + frame.gy]
                    t0 -= t1
                    t1 = mem64[stack + frame.m_stride]
                    t0 *= t1
                    m_ptr = mem64[stack + frame.mask_base]
                    m_ptr += t0

                    // d_ptr = surf_pix + py * fb_stride * 4
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.fb_stride]
                    t0 *= t1
                    t0 <<= 2
                    d_ptr = mem64[stack + frame.surf_pix]
                    d_ptr += t0

                    px = mem64[stack + frame.x0]
                    while px <s x1_r do
                        t0 := px
                        t1 = mem64[stack + frame.gx]
                        t0 -= t1
                        t1 := t0
                        t0 <<= 1
                        t0 += t1            // (px - gx) * 3
                        t0 += m_ptr

                        a0 = mem8[t0]       // cr
                        a1 = mem8[t0 + 1]   // cg
                        a2 = mem8[t0 + 2]   // cb
                        t1 := a0
                        t1 |= a1
                        t1 |= a2
                        if t1 ~= 0 then
                            t0 = mem64[stack + frame.use_cc]
                            if t0 ~= 0 then
                                if a0 == 255 then
                                    if a1 == 255 then
                                        if a2 == 255 then
                                            t0 = mem64[stack + frame.fg_opaque]
                                            mem32[d_ptr + px * 4] = t0:32
                                            px += 1
                                            continue
                                        end
                                    end
                                end
                                t1 = mem64[stack + frame.cc_row]
                                a0 = mem8[t1 + a0]
                                a1 = mem8[t1 + a1]
                                a2 = mem8[t1 + a2]
                            else
                                t1 = mem64[stack + frame.fg_a]
                                a0 *= t1
                                a0 += 128
                                a0 >>= 8
                                a1 *= t1
                                a1 += 128
                                a1 >>= 8
                                a2 *= t1
                                a2 += 128
                                a2 >>= 8
                            end
                            mem64[stack + frame.cr] = a0
                            mem64[stack + frame.cg] = a1
                            mem64[stack + frame.cb] = a2

                            dp:32 = mem32[d_ptr + px * 4]
                            movi @a3, 0xFF000000

                            // Red channel (inline LUT)
                            a0 := dp
                            a0 >>= 16
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_r]
                            t0 -= a0
                            t1 = mem64[stack + frame.cr]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a0 <<= 16
                            a3 |= a0

                            // Green channel (inline LUT)
                            a0 := dp
                            a0 >>= 8
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_g]
                            t0 -= a0
                            t1 = mem64[stack + frame.cg]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a0 <<= 8
                            a3 |= a0

                            // Blue channel (inline LUT)
                            a0 := dp
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_b]
                            t0 -= a0
                            t1 = mem64[stack + frame.cb]
                            a1 := t1
                            a1 >>= 7
                            t1 += a1
                            t0 *= t1
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a3 |= a0
                            mem32[d_ptr + px * 4] = a3:32
                        end
                        px += 1
                    end
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                end
            else
                // ---- Grayscale AA Default Linear-Light Blitter (a4=s2l, a5=l2s live in hot loop) ----
                while t0 == t0 do
                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.y1]
                    if t0 >=s t1 then
                        break
                    end
                    t1 = mem64[stack + frame.gy]
                    t0 -= t1
                    t1 = mem64[stack + frame.m_stride]
                    t0 *= t1
                    m_ptr = mem64[stack + frame.mask_base]
                    m_ptr += t0

                    t0 = mem64[stack + frame.py]
                    t1 = mem64[stack + frame.fb_stride]
                    t0 *= t1
                    t0 <<= 2
                    d_ptr = mem64[stack + frame.surf_pix]
                    d_ptr += t0

                    px = mem64[stack + frame.x0]
                    while px <s x1_r do
                        t0 := px
                        t1 = mem64[stack + frame.gx]
                        t0 -= t1
                        cov_r = mem8[m_ptr + t0]
                        if cov_r ~= 0 then
                            t0 = mem64[stack + frame.use_cc]
                            if t0 ~= 0 then
                                if cov_r == 255 then
                                    t0 = mem64[stack + frame.fg_opaque]
                                    mem32[d_ptr + px * 4] = t0:32
                                    px += 1
                                    continue
                                end
                                t1 = mem64[stack + frame.cc_row]
                                cov_r = mem8[t1 + cov_r]
                            else
                                t1 = mem64[stack + frame.fg_a]
                                cov_r *= t1
                                cov_r += 128
                                cov_r >>= 8
                                if cov_r == 0 then
                                    px += 1
                                    continue
                                end
                            end

                            dp:32 = mem32[d_ptr + px * 4]
                            t0 := dp
                            t0 >>= 24
                            if t0 ~= 255 then
                                // Translucent surface target: full Porter-Duff linear-light source-over
                                a0 := dp
                                a1 = mem64[stack + frame.fg_opaque]
                                a2 := cov_r
                                invoke color.blend_linear_over
                                mem32[d_ptr + px * 4] = res:32
                                a4 = mem64[stack + frame.s2l]
                                a5 = mem64[stack + frame.l2s]
                                px += 1
                                continue
                            end

                            // Opaque destination fast path: a256 = cov + (cov >> 7), inline LUTs
                            t0 := cov_r
                            t0 >>= 7
                            cov_r += t0

                            movi @a3, 0xFF000000

                            // Red channel
                            a0 := dp
                            a0 >>= 16
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_r]
                            t0 -= a0
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a0 <<= 16
                            a3 |= a0

                            // Green channel
                            a0 := dp
                            a0 >>= 8
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_g]
                            t0 -= a0
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a0 <<= 8
                            a3 |= a0

                            // Blue channel
                            a0 := dp
                            a0 &= 0xFF
                            a0 = mem16[a4 + a0 * 2]
                            t0 = mem64[stack + frame.ls_b]
                            t0 -= a0
                            t0 *= cov_r
                            t0 += 128
                            t0 >>>= 8
                            a0 += t0
                            if a0 <s 0 then
                                a0 = 0
                            elseif a0 >s 4095 then
                                a0 = 4095
                            end
                            a0 = mem8[a5 + a0]
                            a3 |= a0
                            mem32[d_ptr + px * 4] = a3:32
                        end
                        px += 1
                    end
                    t0 = mem64[stack + frame.py]
                    t0 += 1
                    mem64[stack + frame.py] = t0
                end
            end
        .done:
        end
        ret
    end

// ============================================================================
// Public API
// ============================================================================

// init(arg0=service, arg1=pack_ptr, arg2=pack_len, arg3=cache_ptr, arg4=cache_cap) -> ret0=err (0=OK)
// Strictly atomic: validates all inputs & pack structure (including CRC32C & all glyph outlines) before mutating Service!
init:
    do
        let a5 @ abi.arg5
        a5 = 0
        tail_invoke _init_impl
    end

// init_trusted(arg0=service, arg1=pack_ptr, arg2=pack_len, arg3=cache_ptr, arg4=cache_cap) -> ret0=err (0=OK)
// Fast path for OS-sealed RO Slot 4 fonts.glyf VMOs: validates header/directory/face/section bounds, skips CRC32C & outline walks.
init_trusted:
    do
        let a5 @ abi.arg5
        a5 = 1
        tail_invoke _init_impl
    end

// _init_impl(arg0=service, arg1=pack_ptr, arg2=pack_len, arg3=cache_ptr, arg4=cache_cap, arg5=trusted) -> ret0=err (0=OK)
_init_impl:
    do
        let svc_in @ abi.arg0, pack_in @ abi.arg1, plen_in @ abi.arg2, cache_in @ abi.arg3, ccap_in @ abi.arg4, trusted_in @ abi.arg5
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if pack_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if cache_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        movi @t0, MIN_CACHE_BYTES
        if ccap_in <u t0 then
            res = ERR_CACHE_TOO_SMALL
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, locals(meta: u8[144]), align 16
            let svc @ abi.s0, pack @ abi.s1, plen @ abi.s2, cache @ abi.s3, ccap @ abi.s4

            svc := svc_in
            pack := pack_in
            plen := plen_in
            cache := cache_in
            ccap := ccap_in

            a0 := pack
            a1 := plen
            addr_stack @a2, frame.meta
            a3 := trusted_in
            invoke _validate_pack
            if res ~= OK then
                goto .done
            end

            // Validation succeeded: atomically commit new primary pack & reset fallback/counters/cache
            t0 = 0
            mem64[svc + Service.fb_pack_ptr] = t0
            mem64[svc + Service.fb_pack_len] = t0
            mem32[svc + Service.fb_valid] = t0:32
            mem32[svc + Service.fb_num_faces] = t0:32
            mem32[svc + Service.fb_strings_off] = t0:32
            mem32[svc + Service.fb_strings_len] = t0:32
            mem32[svc + Service.hits] = t0:32
            mem32[svc + Service.misses] = t0:32
            mem32[svc + Service.outline_rasts] = t0:32
            mem32[svc + Service.msdf_rasts] = t0:32
            mem32[svc + Service.resets] = t0:32
            mem32[svc + Service.arena_pos] = t0:32
            mem32[svc + Service.lru_clock] = t0:32
            movi @t1, 0xFFFFFFFF
            mem32[svc + Service.msdf_cur_face] = t1:32
            mem32[svc + Service.msdf_cur_cid] = t1:32
            mem32[svc + Service.msdf_cur_len] = t0:32

            mem64[svc + Service.pack_ptr] = pack
            mem64[svc + Service.pack_len] = plen
            mem64[svc + Service.cache_ptr] = cache
            mem64[svc + Service.cache_cap] = ccap

            // Shared perceptual text contrast LUT from user/lib/gfx/color.asm (never embedded in .glyf)
            invoke color.contrast_lut_ptr
            mem64[svc + Service.cc_ptr] = res

            addr_stack @a1, frame.meta
            a2 = 0
            while a2 <u MAX_FACES do
                t0 := a1
                t0 += PackMeta.face_offs
                t1:32 = mem32[t0 + a2 * 4]
                t0 := svc
                t0 += Service.face_offs
                mem32[t0 + a2 * 4] = t1:32

                t0 := a1
                t0 += PackMeta.face_lens
                t1:32 = mem32[t0 + a2 * 4]
                t0 := svc
                t0 += Service.face_lens
                mem32[t0 + a2 * 4] = t1:32

                t1 = 0
                t0 := svc
                t0 += Service.fb_face_offs
                mem32[t0 + a2 * 4] = t1:32
                t0 := svc
                t0 += Service.fb_face_lens
                mem32[t0 + a2 * 4] = t1:32
                a2 += 1
            end

            t0:32 = mem32[a1 + PackMeta.num_faces]
            mem32[svc + Service.num_faces] = t0:32
            t0:32 = mem32[a1 + PackMeta.strings_off]
            mem32[svc + Service.strings_off] = t0:32
            t0:32 = mem32[a1 + PackMeta.strings_len]
            mem32[svc + Service.strings_len] = t0:32

            t0 := ccap
            movi @t1, OFF_ARENA
            t0 -= t1
            movi @t1, 0xFFFFFFFF
            if t0 >u t1 then
                t0 := t1
            end
            mem32[svc + Service.arena_cap] = t0:32

            a0 := svc
            invoke _clear_cache_slots

            t0 = 1
            mem32[svc + Service.valid] = t0:32
            res = OK
        .done:
        end
        ret
    end

// set_fallback(arg0=service, arg1=fb_pack_ptr, arg2=fb_pack_len) -> ret0=err (0=OK)
// Atomically validates & attaches a secondary read-only GLYF v2 fallback pack (or detaches if ptr==0 && len==0).
set_fallback:
    do
        let svc_in @ abi.arg0, pack_in @ abi.arg1, plen_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = ERR_NOT_INITIALIZED
            ret
        end

        if pack_in == 0 then
            if plen_in == 0 then
                t0 = 0
                mem64[svc_in + Service.fb_pack_ptr] = t0
                mem64[svc_in + Service.fb_pack_len] = t0
                mem32[svc_in + Service.fb_valid] = t0:32
                mem32[svc_in + Service.fb_num_faces] = t0:32
                mem32[svc_in + Service.fb_strings_off] = t0:32
                mem32[svc_in + Service.fb_strings_len] = t0:32
                frame save abi.lr, align 16
                    a0 := svc_in
                    invoke _clear_cache_slots
                end
                res = OK
                ret
            end
            res = ERR_INVALID_ARG
            ret
        end
        if plen_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, locals(meta: u8[144]), align 16
            let svc @ abi.s0, pack @ abi.s1, plen @ abi.s2

            svc := svc_in
            pack := pack_in
            plen := plen_in

            a0 := pack
            a1 := plen
            addr_stack @a2, frame.meta
            let a3 @ abi.arg3
            a3 = 0
            invoke _validate_pack
            if res ~= OK then
                goto .done
            end

            mem64[svc + Service.fb_pack_ptr] = pack
            mem64[svc + Service.fb_pack_len] = plen

            addr_stack @a1, frame.meta
            a2 = 0
            while a2 <u MAX_FACES do
                t0 := a1
                t0 += PackMeta.face_offs
                t1:32 = mem32[t0 + a2 * 4]
                t0 := svc
                t0 += Service.fb_face_offs
                mem32[t0 + a2 * 4] = t1:32

                t0 := a1
                t0 += PackMeta.face_lens
                t1:32 = mem32[t0 + a2 * 4]
                t0 := svc
                t0 += Service.fb_face_lens
                mem32[t0 + a2 * 4] = t1:32
                a2 += 1
            end

            t0:32 = mem32[a1 + PackMeta.num_faces]
            mem32[svc + Service.fb_num_faces] = t0:32
            t0:32 = mem32[a1 + PackMeta.strings_off]
            mem32[svc + Service.fb_strings_off] = t0:32
            t0:32 = mem32[a1 + PackMeta.strings_len]
            mem32[svc + Service.fb_strings_len] = t0:32

            t0 = 1
            mem32[svc + Service.fb_valid] = t0:32

            a0 := svc
            invoke _clear_cache_slots
            res = OK
        .done:
        end
        ret
    end

// resolve_face(arg0=service, arg1=role, arg2=weight, arg3=slant) -> ret0=face_idx (0xFFFFFFFF if uninitialized)
// Spec 16 §4: checks primary pack first; if no primary face matches `role` and a fallback pack is attached
// with a matching `role`, returns FACE_FALLBACK_BASE + fb_idx (16 .. 16 + fb_num_faces - 1).
resolve_face:
    do
        let svc_in @ abi.arg0, role_in @ abi.arg1, wt_in @ abi.arg2, slant_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, r_pen @ abi.ret1
        let t0 @ abi.t0

        if svc_in == 0 then
            movi @res, 0xFFFFFFFF
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            movi @res, 0xFFFFFFFF
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, align 16
            let svc @ abi.s0, role @ abi.s1, wt @ abi.s2, slant @ abi.s3, pri_idx @ abi.s4

            svc := svc_in
            role:32 := role_in:32
            wt:32 := wt_in:32
            slant:32 := slant_in:32

            a0 = mem64[svc + Service.pack_ptr]
            a1 := svc
            a1 += Service.face_offs
            a2:32 = mem32[svc + Service.num_faces]
            a3 := role
            a4 := wt
            a5 := slant
            invoke _resolve_face_in_pack
            pri_idx := res

            // If primary matched requested role (pen < 0x10000000), return primary index
            movi @t0, 0x10000000
            if r_pen <u t0 then
                res := pri_idx
                goto .done
            end

            // Spec 16 §4 Step 4: fall through to fallback pack if attached and it has a face matching role
            t0:32 = mem32[svc + Service.fb_valid]
            if t0 ~= 0 then
                a2:32 = mem32[svc + Service.fb_num_faces]
                if a2 ~= 0 then
                    a0 = mem64[svc + Service.fb_pack_ptr]
                    a1 := svc
                    a1 += Service.fb_face_offs
                    a3 := role
                    a4 := wt
                    a5 := slant
                    invoke _resolve_face_in_pack
                    movi @t0, 0x10000000
                    if r_pen <u t0 then
                        res += FACE_FALLBACK_BASE
                        goto .done
                    end
                end
            end

            res := pri_idx
        .done:
        end
        ret
    end

// face_info(arg0=service, arg1=face_idx, arg2=out_info) -> ret0=err (0=OK)
face_info:
    do
        let svc_in @ abi.arg0, face_in @ abi.arg1, out_in @ abi.arg2
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if out_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = ERR_NOT_INITIALIZED
            ret
        end
        face_in:32 := face_in:32
        if face_in >=u FACE_FALLBACK_BASE then
            t0:32 = mem32[svc_in + Service.fb_valid]
            if t0 == 0 then
                res = ERR_INVALID_FACE
                ret
            end
            t1 := face_in
            t1 -= FACE_FALLBACK_BASE
            t0:32 = mem32[svc_in + Service.fb_num_faces]
            if t1 >=u t0 then
                res = ERR_INVALID_FACE
                ret
            end
        else
            t0:32 = mem32[svc_in + Service.num_faces]
            if face_in >=u t0 then
                res = ERR_INVALID_FACE
                ret
            end
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, align 16
            let svc @ abi.s0, fb @ abi.s1, out_i @ abi.s2, str_base @ abi.s3

            svc := svc_in
            out_i := out_in

            if face_in >=u FACE_FALLBACK_BASE then
                str_base = mem64[svc + Service.fb_pack_ptr]
                t0:32 = mem32[svc + Service.fb_strings_off]
                str_base += t0
            else
                str_base = mem64[svc + Service.pack_ptr]
                t0:32 = mem32[svc + Service.strings_off]
                str_base += t0
            end

            a0 := svc
            a1 := face_in
            invoke _face_slice
            fb := res

            // family: off(+0), len(+4)
            a0 := fb
            a1 = 4
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.family_len] = res:32
            if res == 0 then
                t0 = 0
                mem64[out_i + FaceInfo.family_ptr] = t0
            else
                a0 := fb
                a1 = 0
                invoke math.read_le32_u
                res += str_base
                mem64[out_i + FaceInfo.family_ptr] = res
            end

            // style: off(+8), len(+6)
            a0 := fb
            a1 = 6
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.style_len] = res:32
            if res == 0 then
                t0 = 0
                mem64[out_i + FaceInfo.style_ptr] = t0
            else
                a0 := fb
                a1 = 8
                invoke math.read_le32_u
                res += str_base
                mem64[out_i + FaceInfo.style_ptr] = res
            end

            // license: off(+12), len(+16)
            a0 := fb
            a1 = 16
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.license_len] = res:32
            if res == 0 then
                t0 = 0
                mem64[out_i + FaceInfo.license_ptr] = t0
            else
                a0 := fb
                a1 = 12
                invoke math.read_le32_u
                res += str_base
                mem64[out_i + FaceInfo.license_ptr] = res
            end

            // role(+18), slant(+19), weight(+20), width_class(+22), kern_format(+23), upem(+24), flags(+46), glyph_count(+48)
            t0 = mem8[fb + 18]
            mem32[out_i + FaceInfo.role] = t0:32
            t0 = mem8[fb + 19]
            mem32[out_i + FaceInfo.slant] = t0:32

            a0 := fb
            a1 = 20
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.weight] = res:32

            t0 = mem8[fb + 22]
            mem32[out_i + FaceInfo.width_class] = t0:32
            t0 = mem8[fb + 23]
            mem32[out_i + FaceInfo.kern_format] = t0:32

            a0 := fb
            a1 = 24
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.upem] = res:32

            a0 := fb
            a1 = 46
            invoke math.read_le16_u
            mem32[out_i + FaceInfo.flags] = res:32

            a0 := fb
            a1 = 48
            invoke math.read_le32_u
            mem32[out_i + FaceInfo.glyph_count] = res:32

            t0 = 0
            mem32[out_i + FaceInfo._pad] = t0:32
            res = OK
        end
        ret
    end

// reset_cache(arg0=service)
reset_cache:
    do
        let svc @ abi.arg0
        if svc == 0 then
            ret
        end
        tail_invoke _clear_cache_slots
    end

// line_metrics(arg0=service, arg1=face, arg2=ppem_q6, arg3=out_metrics) -> ret0=err (0=OK)
line_metrics:
    do
        let svc_in @ abi.arg0, face_in @ abi.arg1, ppem_in @ abi.arg2, out_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1
        let res @ abi.ret0
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        if out_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = ERR_NOT_INITIALIZED
            ret
        end
        face_in:32 := face_in:32
        if face_in >=u FACE_FALLBACK_BASE then
            t0:32 = mem32[svc_in + Service.fb_valid]
            if t0 == 0 then
                res = ERR_INVALID_FACE
                ret
            end
            t1 := face_in
            t1 -= FACE_FALLBACK_BASE
            t0:32 = mem32[svc_in + Service.fb_num_faces]
            if t1 >=u t0 then
                res = ERR_INVALID_FACE
                ret
            end
        else
            t0:32 = mem32[svc_in + Service.num_faces]
            if face_in >=u t0 then
                res = ERR_INVALID_FACE
                ret
            end
        end
        ppem_in:32 := ppem_in:32
        if ppem_in == 0 then
            res = ERR_INVALID_ARG
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, align 16
            let fb @ abi.s0, out_m @ abi.s1, scale16 @ abi.s2, asc_px @ abi.s3, desc_px @ abi.s4, ppem @ abi.s5

            out_m := out_in
            ppem := ppem_in

            a0 := svc_in
            a1 := face_in
            invoke _face_slice
            fb := res

            // scale16 = (ppem_q6 << 16) / upem (+24)
            a0 := fb
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            a1 := res
            a0 := ppem
            a0 <<= 16
            invoke math.divide_unsigned_64
            scale16 := res

            // ascent_px = (((asc * scale16) >>> 16) + 32) >>> 6 (+26)
            a0 := fb
            a1 = 26
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            asc_px := res
            mem32[out_m + LineMetrics.ascent_px] = asc_px:32

            // descent_px = ((((-desc) * scale16) >>> 16) + 32) >>> 6 (+28)
            a0 := fb
            a1 = 28
            invoke math.read_le16_s
            res = -res
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            desc_px := res
            mem32[out_m + LineMetrics.descent_px] = desc_px:32

            // line_h_px = ascent_px + descent_px + lg_px (+30)
            a0 := fb
            a1 = 30
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            res += asc_px
            res += desc_px
            mem32[out_m + LineMetrics.line_h_px] = res:32

            // x_height = (((xh * scale16) >>> 16) + 40) >>> 6 (+32)
            a0 := fb
            a1 = 32
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 40
            res >>>= 6
            mem32[out_m + LineMetrics.x_height] = res:32

            // cap_height = (((cap * scale16) >>> 16) + 32) >>> 6 (+34)
            a0 := fb
            a1 = 34
            invoke math.read_le16_s
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            mem32[out_m + LineMetrics.cap_height] = res:32

            // mono_adv: reference advance of 'M' (cp 77) at glyphs_off (+60) + g_m * 24, clamped >= 4
            a0 := fb
            a1 = 77
            invoke _cmap_lookup
            asc_px := res           // g_m

            a0 := fb
            a1 = 60
            invoke math.read_le32_u
            t0 := asc_px
            asc_px <<= 4
            t0 <<= 3
            asc_px += t0
            a1 := res
            a1 += asc_px
            a0 := fb
            invoke math.read_le16_u
            res *= scale16
            res >>>= 16
            res += 32
            res >>>= 6
            if res <s 4 then
                res = 4
            end
            mem32[out_m + LineMetrics.mono_adv] = res:32
            res = OK
        end
        ret
    end

// measure_text(arg0=service, arg1=params, arg2=text_ptr, arg3=text_len) -> ret0=width_q6 (i32)
measure_text:
    do
        let svc_in @ abi.arg0, par_in @ abi.arg1, txt_in @ abi.arg2, len_in @ abi.arg3
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, adv @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if svc_in == 0 then
            res = 0
            ret
        end
        if par_in == 0 then
            res = 0
            ret
        end
        if txt_in == 0 then
            res = 0
            ret
        end
        if len_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[svc_in + Service.valid]
        if t0 == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[par_in + DrawParams.ppem_q6]
        if t0 == 0 then
            res = 0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(svc: u64, txt: u64, len: u64, face: u64, met_base: u64, pri_upem: u64, s16: u64, flags: u64, cell_w: u64, use_kern: u64, count_g: u64, ppem_q6: u64, fb_fb: u64, fb_met_base: u64, fb_upem: u64, snap_x: u64), align 16
            let fb @ abi.s0, pos @ abi.s1, pen_fu @ abi.s2, prev_g @ abi.s3, cur_g @ abi.s4, cp_r @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.txt] = txt_in
            mem64[stack + frame.len] = len_in
            mem64[stack + frame.ppem_q6] = t0
            t0:32 = mem32[par_in + DrawParams.flags]
            mem64[stack + frame.flags] = t0
            t1:32 = mem32[par_in + DrawParams.cell_w]
            t1 <<= 32
            t1 >>>= 32
            mem64[stack + frame.cell_w] = t1

            t1 = 1
            fb := t0
            movi @pos, FLAG_NO_KERN | FLAG_MONO_GRID
            fb &= pos
            if fb ~= 0 then
                t1 = 0
            end
            mem64[stack + frame.use_kern] = t1

            // Validate & normalize requested face (primary [0..num_faces) or fallback [16..16+fb_num_faces))
            t0:32 = mem32[par_in + DrawParams.face]
            if t0 >=u FACE_FALLBACK_BASE then
                t1:32 = mem32[svc_in + Service.fb_valid]
                if t1 == 0 then
                    t0 = 0
                else
                    pos := t0
                    pos -= FACE_FALLBACK_BASE
                    t1:32 = mem32[svc_in + Service.fb_num_faces]
                    if pos >=u t1 then
                        t0 = 0
                    end
                end
            else
                t1:32 = mem32[svc_in + Service.num_faces]
                if t0 >=u t1 then
                    t0 = 0
                end
            end
            mem64[stack + frame.face] = t0

            // Resolve face base
            a0 := svc_in
            a1 := t0
            invoke _face_slice
            fb := res

            // pri_upem (+24), s16 = (ppem_q6 << 16) / upem
            a0 := fb
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            mem64[stack + frame.pri_upem] = res
            a1 := res
            a0 = mem64[stack + frame.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res

            // glyphs_off (+60)
            a0 := fb
            a1 = 60
            invoke math.read_le32_u
            mem64[stack + frame.met_base] = res

            // Optional secondary fallback face resolution (only when drawing a primary face < FACE_FALLBACK_BASE)
            t0 = 0
            mem64[stack + frame.fb_fb] = t0
            mem64[stack + frame.fb_met_base] = t0
            mem64[stack + frame.fb_upem] = t0
            t1 = mem64[stack + frame.face]
            if t1 <u FACE_FALLBACK_BASE then
                a0 = mem64[stack + frame.svc]
                t0:32 = mem32[a0 + Service.fb_valid]
                if t0 ~= 0 then
                    a0 := fb
                    a1 = 20
                    invoke math.read_le16_u
                    a4 := res                   // weight
                    a3 = mem8[fb + 18]          // role
                    a5 = mem8[fb + 19]          // slant
                    t0 = mem64[stack + frame.svc]
                    a2:32 = mem32[t0 + Service.fb_num_faces]
                    a1 := t0
                    a1 += Service.fb_face_offs
                    a0 = mem64[t0 + Service.fb_pack_ptr]
                    invoke _resolve_face_in_pack
                    movi @t1, 0xFFFFFFFF
                    if res ~= t1 then
                        t0 = mem64[stack + frame.svc]
                        t1 := t0
                        t1 += Service.fb_face_offs
                        a1:32 = mem32[t1 + res * 4]
                        a0 = mem64[t0 + Service.fb_pack_ptr]
                        a0 += a1
                        mem64[stack + frame.fb_fb] = a0
                        a1 = 24
                        invoke math.read_le16_u
                        if res == 0 then
                            res = 1000
                        end
                        mem64[stack + frame.fb_upem] = res
                        a0 = mem64[stack + frame.fb_fb]
                        a1 = 60
                        invoke math.read_le32_u
                        mem64[stack + frame.fb_met_base] = res
                    end
                end
            end

            pen_fu = 0
            movi @prev_g, 0xFFFFFFFF
            pos = 0
            t0 = 0
            mem64[stack + frame.count_g] = t0
            // snap_x = 1 for hinted grayscale <= 20 ppem (matches draw_text integer pixel advances)
            a0 = mem64[stack + frame.flags]
            movi @a1, FLAG_LCD_RGB | FLAG_NO_HINT | FLAG_MONO_GRID
            a0 &= a1
            if a0 == 0 then
                a0 = mem64[stack + frame.ppem_q6]
                movi @a1, 20 * 64
                if a0 <=u a1 then
                    t0 = 1
                end
            end
            mem64[stack + frame.snap_x] = t0

            t0 = mem64[stack + frame.len]
            while pos <u t0 do
                a0 = mem64[stack + frame.txt]
                t1 = mem8[a0 + pos]
                if t1 == 0 then
                    break
                end
                a1 := pos
                a2 := t0
                invoke _decode_utf8
                cp_r := res
                pos += adv

                a0 := fb
                a1 := cp_r
                invoke _cmap_lookup
                cur_g := res

                // Transparent fallback on .notdef (cur_g == 0 && cp_r != 0)
                a2 = 0                      // use_fb = 0
                if cur_g == 0 then
                    if cp_r ~= 0 then
                        a0 = mem64[stack + frame.fb_fb]
                        if a0 ~= 0 then
                            a1 := cp_r
                            invoke _cmap_lookup
                            if res ~= 0 then
                                cur_g := res
                                a2 = 1
                            else
                                a2 = 0
                            end
                        end
                    end
                end

                t0 = mem64[stack + frame.flags]
                t0 &= FLAG_MONO_GRID
                if t0 ~= 0 then
                    t1 = mem64[stack + frame.count_g]
                    t1 += 1
                    mem64[stack + frame.count_g] = t1
                    movi @prev_g, 0xFFFFFFFF
                elseif a2 == 0 then
                    a3 = 0
                    t0 = mem64[stack + frame.use_kern]
                    if t0 ~= 0 then
                        movi @t1, 0xFFFFFFFF
                        if prev_g ~= t1 then
                            a0 := fb
                            a1 := prev_g
                            a2 := cur_g
                            invoke _kern_lookup
                            a3 := res
                        end
                    end
                    // Read GlyphEntry.advance_w at met_base + cur_g * 24
                    a0 := fb
                    a1 := cur_g
                    t0 := cur_g
                    a1 <<= 4
                    t0 <<= 3
                    a1 += t0
                    t0 = mem64[stack + frame.met_base]
                    a1 += t0
                    invoke math.read_le16_u
                    t0 = mem64[stack + frame.snap_x]
                    if t0 ~= 0 then
                        a1 := res           // preserve adv_fu across a0/res alias on aapcs64
                        t1 = mem64[stack + frame.s16]
                        a0 := a1
                        a0 += a3
                        a0 *= t1
                        movi @t0, 32768
                        a0 += t0
                        a0 >>>= 16
                        a0 += 32
                        a0 >>>= 6
                        a0 <<= 6
                        if a1 >u 0 then
                            if a0 <s 64 then
                                a0 = 64
                            end
                        end
                        pen_fu += a0
                    else
                        pen_fu += a3
                        pen_fu += res
                    end
                    prev_g := cur_g
                else
                    // Fallback glyph advance converted to primary upem
                    a0 = mem64[stack + frame.fb_fb]
                    a1 := cur_g
                    t0 := cur_g
                    a1 <<= 4
                    t0 <<= 3
                    a1 += t0
                    t0 = mem64[stack + frame.fb_met_base]
                    a1 += t0
                    invoke math.read_le16_u
                    t0 = mem64[stack + frame.pri_upem]
                    t1 = mem64[stack + frame.fb_upem]
                    if t0 ~= t1 then
                        a0 := res
                        a0 *= t0
                        a1 := t1
                        t0 := t1
                        t0 >>= 1
                        a0 += t0
                        invoke math.divide_unsigned_64
                    end
                    t0 = mem64[stack + frame.snap_x]
                    if t0 ~= 0 then
                        a1 := res           // preserve adv_fu across a0/res alias on aapcs64
                        t1 = mem64[stack + frame.s16]
                        a0 := a1
                        a0 *= t1
                        movi @t0, 32768
                        a0 += t0
                        a0 >>>= 16
                        a0 += 32
                        a0 >>>= 6
                        a0 <<= 6
                        if a1 >u 0 then
                            if a0 <s 64 then
                                a0 = 64
                            end
                        end
                        pen_fu += a0
                    else
                        pen_fu += res
                    end
                    movi @prev_g, 0xFFFFFFFF
                end
                t0 = mem64[stack + frame.len]
            end

            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_MONO_GRID
            if t0 ~= 0 then
                res = mem64[stack + frame.count_g]
                t1 = mem64[stack + frame.cell_w]
                res *= t1
                res <<= 6
            else
                t0 = mem64[stack + frame.snap_x]
                if t0 ~= 0 then
                    res := pen_fu
                else
                    t1 = mem64[stack + frame.s16]
                    res := pen_fu
                    res *= t1
                    res >>>= 16
                end
            end
        end
        ret
    end

// draw_text(arg0=service, arg1=surf, arg2=params, arg3=text_ptr, arg4=text_len) -> ret0=end_x_q6 (i32)
draw_text:
    do
        let svc_in @ abi.arg0, surf_in @ abi.arg1, par_in @ abi.arg2, txt_in @ abi.arg3, len_in @ abi.arg4
        let a0 @ abi.arg0, a1 @ abi.arg1, a2 @ abi.arg2, a3 @ abi.arg3, a4 @ abi.arg4, a5 @ abi.arg5
        let res @ abi.ret0, ret_b @ abi.ret1
        let t0 @ abi.t0, t1 @ abi.t1

        if par_in == 0 then
            res = 0
            ret
        end
        t0:32 = mem32[par_in + DrawParams.x_q6]
        t0 <<= 32
        t0 >>>= 32
        if svc_in == 0 then
            res := t0
            ret
        end
        if surf_in == 0 then
            res := t0
            ret
        end
        if txt_in == 0 then
            res := t0
            ret
        end
        if len_in == 0 then
            res := t0
            ret
        end
        t1:32 = mem32[svc_in + Service.valid]
        if t1 == 0 then
            res := t0
            ret
        end
        t1:32 = mem32[par_in + DrawParams.ppem_q6]
        if t1 == 0 then
            res := t0
            ret
        end

        frame save abi.lr, abi.s0, abi.s1, abi.s2, abi.s3, abi.s4, abi.s5, locals(req: u8[40], svc: u64, surf: u64, txt: u64, len: u64, face: u64, face_len: u64, ppem_q6: u64, x0_q6: u64, base_y: u64, fg_argb: u64, flags: u64, eff_flags: u64, cell_w: u64, pri_upem: u64, s16: u64, met_base: u64, mode: u64, use_kern: u64, cell_i: u64, cur_x_q6: u64, fb_fb: u64, fb_flen: u64, fb_ftag: u64, fb_met_base: u64, fb_upem: u64, use_fb: u64, snap_x: u64), align 16
            let fb @ abi.s0, pos @ abi.s1, pen_fu @ abi.s2, prev_g @ abi.s3, cur_g @ abi.s4, cp_r @ abi.s5

            mem64[stack + frame.svc] = svc_in
            mem64[stack + frame.surf] = surf_in
            mem64[stack + frame.txt] = txt_in
            mem64[stack + frame.len] = len_in
            mem64[stack + frame.x0_q6] = t0
            // Consistent with line_metrics & measure_text (no 8pt clamp -> 6pt Spec 16 §1 exact match!)
            mem64[stack + frame.ppem_q6] = t1

            // Validate & normalize requested face (primary [0..num_faces) or fallback [16..16+fb_num_faces))
            t0:32 = mem32[par_in + DrawParams.face]
            if t0 >=u FACE_FALLBACK_BASE then
                t1:32 = mem32[svc_in + Service.fb_valid]
                if t1 == 0 then
                    t0 = 0
                else
                    pos := t0
                    pos -= FACE_FALLBACK_BASE
                    t1:32 = mem32[svc_in + Service.fb_num_faces]
                    if pos >=u t1 then
                        t0 = 0
                    end
                end
            else
                t1:32 = mem32[svc_in + Service.num_faces]
                if t0 >=u t1 then
                    t0 = 0
                end
            end
            mem64[stack + frame.face] = t0
            t0:32 = mem32[par_in + DrawParams.base_y]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.base_y] = t0
            t0:32 = mem32[par_in + DrawParams.fg_argb]
            mem64[stack + frame.fg_argb] = t0
            t0:32 = mem32[par_in + DrawParams.flags]
            mem64[stack + frame.flags] = t0
            t0:32 = mem32[par_in + DrawParams.cell_w]
            t0 <<= 32
            t0 >>>= 32
            mem64[stack + frame.cell_w] = t0

            // Resolve validated face slice
            a0 := svc_in
            a1 = mem64[stack + frame.face]
            invoke _face_slice
            fb := res
            mem64[stack + frame.face_len] = ret_b

            // pri_upem (+24), s16 = (ppem_q6 << 16) / upem
            a0 := fb
            a1 = 24
            invoke math.read_le16_u
            if res == 0 then
                res = 1000
            end
            mem64[stack + frame.pri_upem] = res
            a1 := res
            a0 = mem64[stack + frame.ppem_q6]
            a0 <<= 16
            invoke math.divide_unsigned_64
            mem64[stack + frame.s16] = res

            // glyphs_off (+60)
            a0 := fb
            a1 = 60
            invoke math.read_le32_u
            mem64[stack + frame.met_base] = res

            // Optional secondary fallback face resolution (only when drawing a primary face < FACE_FALLBACK_BASE)
            t0 = 0
            mem64[stack + frame.fb_fb] = t0
            mem64[stack + frame.fb_flen] = t0
            mem64[stack + frame.fb_ftag] = t0
            mem64[stack + frame.fb_met_base] = t0
            mem64[stack + frame.fb_upem] = t0
            t1 = mem64[stack + frame.face]
            if t1 <u FACE_FALLBACK_BASE then
                a0 = mem64[stack + frame.svc]
                t0:32 = mem32[a0 + Service.fb_valid]
                if t0 ~= 0 then
                    a0 := fb
                    a1 = 20
                    invoke math.read_le16_u
                    a4 := res                   // weight
                    a3 = mem8[fb + 18]          // role
                    a5 = mem8[fb + 19]          // slant
                    t0 = mem64[stack + frame.svc]
                    a2:32 = mem32[t0 + Service.fb_num_faces]
                    a1 := t0
                    a1 += Service.fb_face_offs
                    a0 = mem64[t0 + Service.fb_pack_ptr]
                    invoke _resolve_face_in_pack
                    movi @t1, 0xFFFFFFFF
                    if res ~= t1 then
                        t0 := res
                        t0 |= FACE_FALLBACK_BASE
                        mem64[stack + frame.fb_ftag] = t0

                        t0 = mem64[stack + frame.svc]
                        t1 := t0
                        t1 += Service.fb_face_lens
                        a2:32 = mem32[t1 + res * 4]
                        mem64[stack + frame.fb_flen] = a2

                        t1 := t0
                        t1 += Service.fb_face_offs
                        a1:32 = mem32[t1 + res * 4]
                        a0 = mem64[t0 + Service.fb_pack_ptr]
                        a0 += a1
                        mem64[stack + frame.fb_fb] = a0

                        a1 = 24
                        invoke math.read_le16_u
                        if res == 0 then
                            res = 1000
                        end
                        mem64[stack + frame.fb_upem] = res

                        a0 = mem64[stack + frame.fb_fb]
                        a1 = 60
                        invoke math.read_le32_u
                        mem64[stack + frame.fb_met_base] = res
                    end
                end
            end

            // FLAG_TOP_Y: shift base_y down by rounded ascent (+26)
            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_TOP_Y
            if t0 ~= 0 then
                a0 := fb
                a1 = 26
                invoke math.read_le16_s
                t1 = mem64[stack + frame.s16]
                res *= t1
                res >>>= 16
                res += 32
                res >>>= 6
                t0 = mem64[stack + frame.base_y]
                t0 += res
                mem64[stack + frame.base_y] = t0
            end

            // Mode selection: grayscale AA default; opt-in LCD RGB only below 28 ppem & without FORCE_MSDF
            t0 = MODE_GRAY
            t1 = mem64[stack + frame.flags]
            a0 := t1
            a0 &= FLAG_LCD_RGB
            if a0 ~= 0 then
                a1 = mem64[stack + frame.ppem_q6]
                movi @a2, MSDF_THRESHOLD_Q6
                if a1 <u a2 then
                    a0 := t1
                    a0 &= FLAG_FORCE_MSDF
                    if a0 == 0 then
                        t0 = MODE_LCD_RGB
                    end
                end
            end
            mem64[stack + frame.mode] = t0

            // Kerning enable
            t0 = 1
            a0 := t1
            movi @a1, FLAG_NO_KERN | FLAG_MONO_GRID
            a0 &= a1
            if a0 ~= 0 then
                t0 = 0
            end
            mem64[stack + frame.use_kern] = t0

            // Polarity-aware optical stem darkening via color.to_linear12:
            // Light text (linear luma >= 1800) uses crisp un-darkened outlines!
            cur_g = mem64[stack + frame.fg_argb]
            a0 := cur_g
            a0 >>= 16
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 54
            res *= t0
            cp_r := res

            a0 := cur_g
            a0 >>= 8
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 183
            res *= t0
            cp_r += res

            a0 := cur_g
            a0 &= 0xFF
            invoke color.to_linear12
            t0 = 19
            res *= t0
            cp_r += res
            cp_r >>= 8

            t0 = mem64[stack + frame.flags]
            movi @t1, 1800
            if cp_r >=u t1 then
                t0 |= FLAG_NO_DARKEN
            end
            mem64[stack + frame.eff_flags] = t0

            // snap_x = 1 for hinted grayscale <= 20 ppem (FreeType-grade integer pixel advances & origins)
            t1 = 0
            a0 = mem64[stack + frame.mode]
            if a0 == MODE_GRAY then
                a0 = mem64[stack + frame.flags]
                movi @a1, FLAG_NO_HINT | FLAG_MONO_GRID
                a0 &= a1
                if a0 == 0 then
                    a0 = mem64[stack + frame.ppem_q6]
                    movi @a1, 20 * 64
                    if a0 <=u a1 then
                        t1 = 1
                    end
                end
            end
            mem64[stack + frame.snap_x] = t1

            // Pre-fill constant fields of stack-local RastRequest
            addr_stack @a0, frame.req
            t0 = mem64[stack + frame.ppem_q6]
            mem32[a0 + RastRequest.ppem_q6] = t0:32
            t0 = mem64[stack + frame.mode]
            mem32[a0 + RastRequest.mode] = t0:32
            t0 = mem64[stack + frame.eff_flags]
            mem32[a0 + RastRequest.flags] = t0:32

            pen_fu = 0
            movi @prev_g, 0xFFFFFFFF
            pos = 0
            t0 = 0
            mem64[stack + frame.cell_i] = t0

            t0 = mem64[stack + frame.len]
            while pos <u t0 do
                a0 = mem64[stack + frame.txt]
                t1 = mem8[a0 + pos]
                if t1 == 0 then
                    break
                end
                a1 := pos
                a2 := t0
                invoke _decode_utf8
                cp_r := res
                pos += ret_b

                a0 := fb
                a1 := cp_r
                invoke _cmap_lookup
                cur_g := res

                // Transparent fallback on .notdef (cur_g == 0 && cp_r != 0)
                t0 = 0
                if cur_g == 0 then
                    if cp_r ~= 0 then
                        a0 = mem64[stack + frame.fb_fb]
                        if a0 ~= 0 then
                            a1 := cp_r
                            invoke _cmap_lookup
                            if res ~= 0 then
                                cur_g := res
                                t0 = 1
                            else
                                t0 = 0
                            end
                        end
                    end
                end
                mem64[stack + frame.use_fb] = t0

                // Read adv_fu (in primary font units)
                if t0 == 0 then
                    a0 := fb
                    a1 := cur_g
                    t1 := cur_g
                    a1 <<= 4
                    t1 <<= 3
                    a1 += t1
                    t1 = mem64[stack + frame.met_base]
                    a1 += t1
                    invoke math.read_le16_u
                    a4 := res
                else
                    a0 = mem64[stack + frame.fb_fb]
                    a1 := cur_g
                    t1 := cur_g
                    a1 <<= 4
                    t1 <<= 3
                    a1 += t1
                    t1 = mem64[stack + frame.fb_met_base]
                    a1 += t1
                    invoke math.read_le16_u
                    t0 = mem64[stack + frame.pri_upem]
                    t1 = mem64[stack + frame.fb_upem]
                    if t0 ~= t1 then
                        a0 := res
                        a0 *= t0
                        a1 := t1
                        t0 := t1
                        t0 >>= 1
                        a0 += t0
                        invoke math.divide_unsigned_64
                    end
                    a4 := res
                end

                t0 = mem64[stack + frame.flags]
                t0 &= FLAG_MONO_GRID
                if t0 ~= 0 then
                    // Center glyph horizontally in cell_w without distorting aspect ratio
                    t1 = mem64[stack + frame.s16]
                    a4 *= t1
                    a4 >>>= 16      // adv_q6
                    a0 = mem64[stack + frame.cell_w]
                    a0 <<= 6        // cw_q6
                    a1 = mem64[stack + frame.cell_i]
                    t0 := a1
                    t0 += 1
                    mem64[stack + frame.cell_i] = t0
                    a1 *= a0
                    a0 -= a4
                    a0 >>>= 1
                    a1 += a0
                    t0 = mem64[stack + frame.x0_q6]
                    a1 += t0
                    mem64[stack + frame.cur_x_q6] = a1
                else
                    a3 = 0
                    t0 = mem64[stack + frame.use_fb]
                    if t0 == 0 then
                        t0 = mem64[stack + frame.use_kern]
                        if t0 ~= 0 then
                            movi @t1, 0xFFFFFFFF
                            if prev_g ~= t1 then
                                a0 := fb
                                a1 := prev_g
                                a2 := cur_g
                                mem64[stack + frame.cur_x_q6] = a4
                                invoke _kern_lookup
                                a3 := res
                                a4 = mem64[stack + frame.cur_x_q6]
                            end
                        end
                    end
                    t0 = mem64[stack + frame.snap_x]
                    if t0 ~= 0 then
                        // Integer-rounded kerning & per-glyph advance in 26.6 (pen_fu stores pen_q6)
                        t1 = mem64[stack + frame.s16]
                        a0 := a3
                        a0 *= t1
                        movi @t0, 32768
                        a0 += t0
                        a0 >>>= 16
                        a0 += 32
                        a0 >>>= 6
                        a0 <<= 6
                        pen_fu += a0
                        t0 = mem64[stack + frame.x0_q6]
                        t0 += pen_fu
                        mem64[stack + frame.cur_x_q6] = t0

                        a0 := a4
                        a0 *= t1
                        movi @t0, 32768
                        a0 += t0
                        a0 >>>= 16
                        a0 += 32
                        a0 >>>= 6
                        a0 <<= 6
                        if a4 >u 0 then
                            if a0 <s 64 then
                                a0 = 64
                            end
                        end
                        pen_fu += a0
                    else
                        pen_fu += a3
                        t0 := pen_fu
                        t1 = mem64[stack + frame.s16]
                        t0 *= t1
                        t0 >>>= 16
                        t1 = mem64[stack + frame.x0_q6]
                        t0 += t1
                        mem64[stack + frame.cur_x_q6] = t0
                        pen_fu += a4
                    end
                end

                if cp_r >u 32 then
                    // Snap to integer pixel X when hinted grayscale <= 20 ppem or FLAG_MONO_GRID; else 4 subpixel X phases
                    t0 = mem64[stack + frame.flags]
                    a0 := t0
                    a0 &= FLAG_MONO_GRID
                    if a0 == 0 then
                        t1 = mem64[stack + frame.mode]
                        if t1 == MODE_GRAY then
                            t1 := t0
                            t1 &= FLAG_NO_HINT
                            if t1 == 0 then
                                t0 = mem64[stack + frame.ppem_q6]
                                movi @t1, 20 * 64
                                if t0 <=u t1 then
                                    a0 = 1
                                end
                            end
                        end
                    end
                    if a0 ~= 0 then
                        a2 = 0      // phase = 0
                        a3 = mem64[stack + frame.cur_x_q6]
                        a3 += 32
                        a3 >>>= 6   // ox
                    else
                        t1 = mem64[stack + frame.cur_x_q6]
                        t1 += 8
                        a2 := t1
                        a2 >>>= 4
                        a2 &= 3     // phase
                        a3 := a2
                        a3 <<= 4
                        t1 -= a3
                        t1 >>>= 6
                        a3 := t1    // ox
                    end
                    mem64[stack + frame.cur_x_q6] = a3

                    addr_stack @a1, frame.req
                    t0 = mem64[stack + frame.use_fb]
                    if t0 == 0 then
                        mem64[a1 + RastRequest.fb] = fb
                        t0 = mem64[stack + frame.face_len]
                        mem32[a1 + RastRequest.face_len] = t0:32
                        t0 = mem64[stack + frame.face]
                        mem32[a1 + RastRequest.face] = t0:32
                    else
                        t0 = mem64[stack + frame.fb_fb]
                        mem64[a1 + RastRequest.fb] = t0
                        t0 = mem64[stack + frame.fb_flen]
                        mem32[a1 + RastRequest.face_len] = t0:32
                        t0 = mem64[stack + frame.fb_ftag]
                        mem32[a1 + RastRequest.face] = t0:32
                    end
                    mem32[a1 + RastRequest.pgid] = cur_g:32
                    mem32[a1 + RastRequest.phase] = a2:32
                    a0 = mem64[stack + frame.svc]
                    invoke _get_glyph_slot

                    t0 = mem16[res + CacheSlot.w]
                    if t0 ~= 0 then
                        // gx = ox + bear_x, gy = base_y - bear_y
                        a2 = mem16[res + CacheSlot.bear_x]
                        a2 <<= 48
                        a2 >>>= 48
                        t0 = mem64[stack + frame.cur_x_q6]
                        a2 += t0

                        a3 = mem16[res + CacheSlot.bear_y]
                        a3 <<= 48
                        a3 >>>= 48
                        t0 = mem64[stack + frame.base_y]
                        t0 -= a3
                        a3 := t0

                        a4 := res
                        a0 = mem64[stack + frame.svc]
                        a1 = mem64[stack + frame.surf]
                        a5 = mem64[stack + frame.fg_argb]
                        invoke _blit_glyph_linear
                    end
                end

                t0 = mem64[stack + frame.use_fb]
                if t0 == 0 then
                    prev_g := cur_g
                else
                    movi @prev_g, 0xFFFFFFFF
                end
                t0 = mem64[stack + frame.len]
            end

            // Return exact final pen X in 26.6 subpixels (end_x_q6)
            t0 = mem64[stack + frame.flags]
            t0 &= FLAG_MONO_GRID
            if t0 ~= 0 then
                res = mem64[stack + frame.cell_i]
                t1 = mem64[stack + frame.cell_w]
                res *= t1
                res <<= 6
                t1 = mem64[stack + frame.x0_q6]
                res += t1
            else
                t0 = mem64[stack + frame.snap_x]
                if t0 ~= 0 then
                    res := pen_fu
                    t1 = mem64[stack + frame.x0_q6]
                    res += t1
                else
                    t1 = mem64[stack + frame.s16]
                    res := pen_fu
                    res *= t1
                    res >>>= 16
                    t1 = mem64[stack + frame.x0_q6]
                    res += t1
                end
            end
        end
        ret
    end

// stats(arg0=service, arg1=out_stats)
stats:
    do
        let svc @ abi.arg0, out_s @ abi.arg1
        let t0 @ abi.t0

        if svc == 0 then
            ret
        end
        if out_s == 0 then
            ret
        end
        t0:32 = mem32[svc + Service.hits]
        mem32[out_s + Stats.hits] = t0:32
        t0:32 = mem32[svc + Service.misses]
        mem32[out_s + Stats.misses] = t0:32
        t0:32 = mem32[svc + Service.outline_rasts]
        mem32[out_s + Stats.outline_rasts] = t0:32
        t0:32 = mem32[svc + Service.msdf_rasts]
        mem32[out_s + Stats.msdf_rasts] = t0:32
        t0:32 = mem32[svc + Service.resets]
        mem32[out_s + Stats.resets] = t0:32
        t0:32 = mem32[svc + Service.arena_pos]
        mem32[out_s + Stats.arena_used] = t0:32
        ret
    end

end
