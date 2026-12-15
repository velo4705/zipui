#!/usr/bin/env python3
"""Generate src/render/font.zig: an anti-aliased 16 px ASCII atlas.

This is a development-time tool. It drives the system FreeType shared library
through ctypes and needs a TrueType font on disk. The shipped framework does
not depend on either: font.zig contains the rasterized grayscale atlas.

Usage:
    FREETYPE_LIB=/path/to/libfreetype.so.6 \
    python3 tools/gen_font.py /run/host/fonts/NotoSans.ttf src/render/font.zig

Noto Sans is distributed under the SIL Open Font License 1.1 (see
third_party/Noto-OFL.txt).
"""

import ctypes
import os
import sys

c_long = ctypes.c_long
c_int = ctypes.c_int
c_uint = ctypes.c_uint
c_short = ctypes.c_short
c_ushort = ctypes.c_ushort
c_ubyte = ctypes.c_ubyte
c_char_p = ctypes.c_char_p
c_void_p = ctypes.c_void_p


class FT_Generic(ctypes.Structure):
    _fields_ = [("data", c_void_p), ("finalizer", c_void_p)]


class FT_BBox(ctypes.Structure):
    _fields_ = [("xMin", c_long), ("yMin", c_long), ("xMax", c_long), ("yMax", c_long)]


class FT_FaceRec(ctypes.Structure):
    _fields_ = [
        ("num_faces", c_long),
        ("face_index", c_long),
        ("face_flags", c_long),
        ("style_flags", c_long),
        ("num_glyphs", c_long),
        ("family_name", c_char_p),
        ("style_name", c_char_p),
        ("num_fixed_sizes", c_int),
        ("available_sizes", c_void_p),
        ("num_charmaps", c_int),
        ("charmaps", c_void_p),
        ("generic", FT_Generic),
        ("bbox", FT_BBox),
        ("units_per_EM", c_ushort),
        ("ascender", c_short),
        ("descender", c_short),
        ("height", c_short),
        ("max_advance_width", c_short),
        ("max_advance_height", c_short),
        ("underline_position", c_short),
        ("underline_thickness", c_short),
        ("glyph", c_void_p),
        ("size", c_void_p),
        ("charmap", c_void_p),
    ]


class FT_Vector(ctypes.Structure):
    _fields_ = [("x", c_long), ("y", c_long)]


class FT_Glyph_Metrics(ctypes.Structure):
    _fields_ = [
        ("width", c_long),
        ("height", c_long),
        ("horiBearingX", c_long),
        ("horiBearingY", c_long),
        ("horiAdvance", c_long),
        ("vertBearingX", c_long),
        ("vertBearingY", c_long),
        ("vertAdvance", c_long),
    ]


class FT_Bitmap(ctypes.Structure):
    _fields_ = [
        ("rows", c_uint),
        ("width", c_uint),
        ("pitch", c_int),
        ("buffer", ctypes.POINTER(c_ubyte)),
        ("num_grays", c_ushort),
        ("pixel_mode", c_ubyte),
        ("palette_mode", c_ubyte),
        ("palette", c_void_p),
    ]


class FT_GlyphSlotRec(ctypes.Structure):
    _fields_ = [
        ("library", c_void_p),
        ("face", c_void_p),
        ("next", c_void_p),
        ("glyph_index", c_uint),
        ("generic", FT_Generic),
        ("metrics", FT_Glyph_Metrics),
        ("linearHoriAdvance", c_long),
        ("linearVertAdvance", c_long),
        ("advance", FT_Vector),
        ("format", c_int),
        ("bitmap", FT_Bitmap),
        ("bitmap_left", c_int),
        ("bitmap_top", c_int),
    ]


FIRST = 32
LAST = 126
BASE_SIZE = 16
SIZES = [16, 32, 48]
ASCENT = 14
LINE_HEIGHT = 20


def load_face(lib_path, font_path):
    ft = ctypes.CDLL(lib_path)
    ft.FT_Init_FreeType.argtypes = [ctypes.POINTER(c_void_p)]
    ft.FT_Init_FreeType.restype = c_int
    ft.FT_New_Face.argtypes = [c_void_p, c_char_p, c_long, ctypes.POINTER(ctypes.POINTER(FT_FaceRec))]
    ft.FT_New_Face.restype = c_int
    ft.FT_Set_Pixel_Sizes.argtypes = [ctypes.POINTER(FT_FaceRec), c_uint, c_uint]
    ft.FT_Set_Pixel_Sizes.restype = c_int
    ft.FT_Load_Char.argtypes = [ctypes.POINTER(FT_FaceRec), ctypes.c_ulong, ctypes.c_int32]
    ft.FT_Load_Char.restype = c_int
    ft.FT_Get_Char_Index.argtypes = [ctypes.POINTER(FT_FaceRec), ctypes.c_ulong]
    ft.FT_Get_Char_Index.restype = c_uint
    ft.FT_Get_Kerning.argtypes = [ctypes.POINTER(FT_FaceRec), c_uint, c_uint, c_uint, ctypes.POINTER(FT_Vector)]
    ft.FT_Get_Kerning.restype = c_int

    lib = c_void_p()
    assert ft.FT_Init_FreeType(ctypes.byref(lib)) == 0
    face = ctypes.POINTER(FT_FaceRec)()
    assert ft.FT_New_Face(lib, font_path.encode(), 0, ctypes.byref(face)) == 0
    return ft, face


# FT_LOAD_RENDER | FT_LOAD_TARGET_LCD: RGB subpixel coverage (3x horizontal).
LCD_LOAD = 4 | (3 << 16)


def render_glyphs(ft, face, size):
    assert ft.FT_Set_Pixel_Sizes(face, 0, size) == 0
    out = []
    for code in range(FIRST, LAST + 1):
        assert ft.FT_Load_Char(face, code, LCD_LOAD) == 0
        slot = ctypes.cast(face.contents.glyph, ctypes.POINTER(FT_GlyphSlotRec)).contents
        bm = slot.bitmap
        assert bm.pixel_mode == 5, bm.pixel_mode  # FT_PIXEL_MODE_LCD
        rows = []
        for r in range(bm.rows):
            start = r * bm.pitch
            rows.append(bytes(bm.buffer[start : start + bm.width]))
        out.append(
            {
                "char": chr(code),
                "w": bm.width // 3,
                "h": bm.rows,
                "left": slot.bitmap_left,
                "top": slot.bitmap_top,
                "advance": slot.advance.x >> 6,
                "rows": rows,
            }
        )
    return out


def compute_kerning(ft, face):
    """Pair kerning from the font's kern table, rounded to base-size pixels."""
    assert ft.FT_Set_Pixel_Sizes(face, 0, BASE_SIZE) == 0
    indices = [ft.FT_Get_Char_Index(face, code) for code in range(FIRST, LAST + 1)]
    table = []
    for left in indices:
        row = []
        for right in indices:
            vec = FT_Vector()
            if ft.FT_Get_Kerning(face, left, right, 0, ctypes.byref(vec)) == 0:
                row.append(max(-128, min(127, int(round(vec.x / 64)))))
            else:
                row.append(0)
        table.append(row)
    return table


def preview(glyphs, text):
    by_char = {g["char"]: g for g in glyphs}
    lines = [[] for _ in range(LINE_HEIGHT)]
    pen = 0
    for ch in text:
        g = by_char[ch]
        top = ASCENT - g["top"]
        for r, row in enumerate(g["rows"]):
            for c in range(g["w"]):
                v = (row[c * 3] + row[c * 3 + 1] + row[c * 3 + 2]) // 3
                if v > 16:
                    lines[top + r].append((pen + g["left"] + c, "#" if v > 140 else "+"))
        pen += g["advance"]
    width = max((x for line in lines for x, _ in line), default=0) + 1
    grid = [[" "] * width for _ in range(LINE_HEIGHT)]
    for y, line in enumerate(lines):
        for x, ch in line:
            grid[y][x] = ch
    for row in grid:
        print("".join(row))
    print()


def emit_zig(atlases, kerning, family, out_path):
    base_glyphs = atlases[0][1]

    lines = []
    lines.append(f"//! Anti-aliased bitmap font atlas ({BASE_SIZE} px Noto Sans, ASCII 32..126).")
    lines.append("//! Generated by tools/gen_font.py; see third_party/Noto-OFL.txt.")
    lines.append("//! Three raster sizes let large text stay crisp instead of being upscaled.")
    lines.append("//! Each glyph is LCD subpixel coverage (RGB); the rasterizer blends per channel.")
    lines.append("")
    lines.append('const std = @import("std");')
    lines.append("")
    lines.append("pub const first_char: u8 = 32;")
    lines.append("pub const last_char: u8 = 126;")
    lines.append(f"pub const base_size: u8 = {BASE_SIZE};")
    lines.append(f"pub const family_name: []const u8 = {family!r};")
    lines.append("/// Distance from the top of a line box to the baseline.")
    lines.append(f"pub const ascent: u8 = {ASCENT};")
    lines.append(f"pub const descent: u8 = {LINE_HEIGHT - ASCENT};")
    lines.append(f"pub const line_height: u8 = {LINE_HEIGHT};")
    lines.append("")
    lines.append("pub const Glyph = struct {")
    lines.append("    width: u8,")
    lines.append("    height: u8,")
    lines.append("    bearing_x: i8,")
    lines.append("    bearing_y: i8,")
    lines.append("    advance: u8,")
    lines.append("    offset: u32,")
    lines.append("};")
    lines.append("")
    lines.append("pub const Atlas = struct {")
    lines.append("    /// Nominal raster size in pixels.")
    lines.append("    size: u8,")
    lines.append("    glyphs: []const Glyph,")
    lines.append("    /// RGB subpixel coverage, 3 bytes per pixel.")
    lines.append("    pixels: []const u8,")
    lines.append("};")
    lines.append("")

    blob_names = []
    for size, glyphs in atlases:
        blob = bytearray()
        offsets = []
        for g in glyphs:
            offsets.append(len(blob))
            for row in g["rows"]:
                blob.extend(row)
        lines.append(f"const glyphs_{size}: [95]Glyph = .{{")
        for g, offset in zip(glyphs, offsets):
            label = "space" if g["char"] == " " else repr(g["char"])
            lines.append(
                "    .{ .width = %d, .height = %d, .bearing_x = %d, .bearing_y = %d, .advance = %d, .offset = %d }, // %s"
                % (g["w"], g["h"], g["left"], g["top"], g["advance"], offset, label)
            )
        lines.append("};")
        lines.append("")
        lines.append(f"const pixels_{size}: [{len(blob)}]u8 = .{{")
        for i in range(0, len(blob), 24):
            chunk = blob[i : i + 24]
            lines.append("    " + " ".join("0x%02x," % b for b in chunk))
        lines.append("};")
        lines.append("")
        blob_names.append((size, len(blob)))

    lines.append("pub const atlases = [_]Atlas{")
    for size, _ in blob_names:
        lines.append(f"    .{{ .size = {size}, .glyphs = &glyphs_{size}, .pixels = &pixels_{size} }},")
    lines.append("};")
    lines.append("")
    lines.append("/// Base metrics (advances and bearings) always come from the 16 px atlas,")
    lines.append("/// so layout does not shift when a larger raster is selected.")
    lines.append("pub fn glyphIn(a: *const Atlas, ch: u8) Glyph {")
    lines.append("    if (ch < first_char or ch > last_char) return a.glyphs['?' - first_char];")
    lines.append("    return a.glyphs[ch - first_char];")
    lines.append("}")
    lines.append("")
    lines.append("pub fn glyph(ch: u8) Glyph {")
    lines.append("    return glyphIn(&atlases[0], ch);")
    lines.append("}")
    lines.append("")
    lines.append("/// Picks the largest raster that does not exceed the requested pixel size.")
    lines.append("pub fn atlasForScale(scale: u8) *const Atlas {")
    lines.append("    const target: u32 = @as(u32, @max(1, scale)) * base_size;")
    lines.append("    var best: usize = 0;")
    lines.append("    for (atlases, 0..) |a, i| {")
    lines.append("        if (a.size <= target) best = i;")
    lines.append("    }")
    lines.append("    return &atlases[best];")
    lines.append("}")
    lines.append("")
    lines.append("/// Pair kerning from the font's kern table, in base-size pixels.")
    lines.append("pub const kerning: [95][95]i8 = .{")
    for row in kerning:
        lines.append("    .{ " + ", ".join(str(v) for v in row) + " },")
    lines.append("};")
    lines.append("")
    lines.append("pub fn kern(left: u8, right: u8) i8 {")
    lines.append("    if (left < first_char or left > last_char or right < first_char or right > last_char) return 0;")
    lines.append("    return kerning[left - first_char][right - first_char];")
    lines.append("}")
    lines.append("")
    lines.append("pub fn coverage(a: *const Atlas, g: Glyph, x: u32, y: u32) [3]u8 {")
    lines.append("    if (x >= g.width or y >= g.height) return .{ 0, 0, 0 };")
    lines.append("    const i = g.offset + (y * g.width + x) * 3;")
    lines.append("    return .{ a.pixels[i], a.pixels[i + 1], a.pixels[i + 2] };")
    lines.append("}")
    lines.append("")
    lines.append("/// Extent of a (possibly multi-line) string at an integer scale.")
    lines.append("pub fn measure(text: []const u8, scale: u8) struct { w: f32, h: f32 } {")
    lines.append("    const s: u32 = @max(1, scale);")
    lines.append("    var max_cols: u32 = 0;")
    lines.append("    var cols: u32 = 0;")
    lines.append("    var lines: u32 = 1;")
    lines.append("    for (text) |ch| {")
    lines.append("        if (ch == '\\n') {")
    lines.append("            max_cols = @max(max_cols, cols);")
    lines.append("            cols = 0;")
    lines.append("            lines += 1;")
    lines.append("        } else {")
    lines.append("            cols += glyph(ch).advance;")
    lines.append("        }")
    lines.append("    }")
    lines.append("    max_cols = @max(max_cols, cols);")
    lines.append("    return .{")
    lines.append("        .w = @floatFromInt(max_cols * s),")
    lines.append("        .h = @floatFromInt(lines * line_height * s),")
    lines.append("    };")
    lines.append("}")
    lines.append("")
    lines.append('test "every atlas covers printable ASCII" {')
    lines.append("    for (atlases) |a| {")
    lines.append("        var code: u8 = first_char;")
    lines.append("        while (code <= last_char) : (code += 1) {")
    lines.append("            const g = a.glyphs[code - first_char];")
    lines.append("            if (code != ' ') {")
    lines.append("                var any = false;")
    lines.append("                var i: u32 = 0;")
    lines.append("                while (i < @as(u32, g.width) * g.height) : (i += 1) {")
    lines.append("                    if (a.pixels[g.offset + i] != 0) any = true;")
    lines.append("                }")
    lines.append("                try std.testing.expect(any);")
    lines.append("            }")
    lines.append("        }")
    lines.append("    }")
    lines.append("}")
    lines.append("")
    lines.append('test "atlas selection follows the scale" {')
    lines.append("    try std.testing.expectEqual(@as(u8, 16), atlasForScale(1).size);")
    lines.append("    try std.testing.expectEqual(@as(u8, 32), atlasForScale(2).size);")
    lines.append("    try std.testing.expectEqual(@as(u8, 48), atlasForScale(3).size);")
    lines.append("    try std.testing.expectEqual(@as(u8, 48), atlasForScale(9).size);")
    lines.append("}")
    lines.append("")
    lines.append('test "measure scales linearly" {')
    lines.append('    const one = measure("AB", 1);')
    lines.append('    const two = measure("AB", 3);')
    lines.append("    try std.testing.expectEqual(one.w * 3, two.w);")
    lines.append("    try std.testing.expectEqual(one.h * 3, two.h);")
    lines.append("}")

    with open(out_path, "w") as f:
        f.write("\n".join(lines) + "\n")
    total = sum(n for _, n in blob_names)
    print(f"wrote {out_path}: {len(atlases)} atlases {[s for s, _ in atlases]}, {total} coverage bytes")


def main():
    lib = os.environ.get("FREETYPE_LIB", "libfreetype.so.6")
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    font_path, out_path = sys.argv[1], sys.argv[2]
    ft, face = load_face(lib, font_path)
    atlases = [(size, render_glyphs(ft, face, size)) for size in SIZES]
    kerning = compute_kerning(ft, face)
    family = face.contents.family_name.decode() if face.contents.family_name else "Unknown"
    preview(atlases[0][1], "ZiPUI Gallery 0123")
    preview(atlases[0][1], "The quick brown fox jumps!")
    emit_zig(atlases, kerning, family, out_path)


if __name__ == "__main__":
    main()
