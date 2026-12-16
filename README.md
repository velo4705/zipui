# ZiPUI

**Zi**g **CPU** **P**rocessing **U**ser **I**nterface - a zero-GPU, immediate-mode native UI framework in pure Zig.

ZiPUI paints into a flat `[]u32` framebuffer with a SIMD software rasterizer and blits it to a native window. There is no Vulkan, Metal, DirectX, OpenGL, SDL or GLFW anywhere in the stack. The Phase 1 Linux backend speaks the X11 wire protocol directly over the Unix socket, so the only thing between your UI code and the X server is Zig.

## Screenshots

| Studio, Midnight | Studio, Daylight |
| --- | --- |
| ![Studio in the Midnight theme](docs/gallery-dark.png) | ![Studio in the Daylight theme](docs/gallery-light.png) |
| **Studio, Nord** | **Studio, Paper** |
| ![Studio in the Nord theme](docs/gallery-nord.png) | ![Studio in the Paper theme](docs/gallery-paper.png) |

![Phase 1 demo](docs/basic.png)

![Calculator](docs/calculator.png)

## Status (Phase 1)

- [x] Software rasterizer: clipped solid fills, alpha blending, anti-aliased SDF rounded rectangles with borders, gradient fills (linear + radial), multi-lobe SDF drop shadows with top rim lights, LCD subpixel text
- [x] Dirty-rectangle tracking with merging, clipping and bounded coalescing
- [x] Parallel dirty-region rasterization: large regions split into horizontal bands across OS threads (4K full redraw p50 **4.7 ms** vs 10.1 ms serial)
- [x] Immediate-mode layout: `ui.row().padding(16).gap(8)`, columns, cards with auto height
- [x] Widget helpers: text, formatted text, button (4 variants, hover/press/click), single-line text input, badge, separator, spacer
- [x] Native X11 window + `PutImage` blitting, pure Zig, no libX11
- [x] Event-driven loop that blocks in `poll` (0% idle CPU), with a short tick only while hover/focus animations run
- [x] Per-frame arena reset with `.retain_capacity`
- [x] Pair kerning and eased 120-140 ms hover transitions that damage only the animated rectangle
- [x] Text selection (shift+arrows, drag), Ctrl+A/C/X/V through an optional platform clipboard, X11 `CLIPBOARD` selection ownership
- [x] Offscreen backend for CI/screenshots
- [x] Style gallery demo (`zig build run-gallery`) with **7 themes** and live switching
- [x] Calculator sample (`zig build run-calc`) with a tested expression evaluator
- [ ] Wayland / Win32 / Cocoa backends
- [ ] Glyph cache, text shaping, scrolling, IME, accessibility

Measured on the development machine with `ReleaseSmall`:

| Metric | example_basic | example_gallery (1200x900) |
| --- | --- | --- |
| Binary size | **535 KiB** | **557 KiB** (statically linked, stripped) |
| Resident memory | **~2.4 MiB** | **~9.5 MiB** (4.3 MiB framebuffer + 4.3 MiB cached background layer) |
| Idle CPU | **0 ticks over 3 s** | **0 ticks over 3 s** (sleeping in `poll`) |

The calculator (420x600) comes in at **571 KiB** and **~2.0 MiB RSS**, also with 0 idle CPU ticks.

## Stress test (100k rows, 4K, 100k frames)

`examples/stress.zig` is a torture app: a 100,000-row virtualized log grid with live
filtering, wheel/keyboard scrolling, theme switching and viewport resizes. It doubles
as a headless harness that prints CSV.

```sh
zig build run-stress                                  # interactive
ZIPUI_STRESS=endurance zig build run-stress            # 100,000 frames
ZIPUI_STRESS=4k zig build run-stress                   # 4K full-redraw
zig build run-stress-charts                           # docs/stress.png
```

Measured in `ReleaseFast` on this machine (`bench/stress_endurance.csv`,
`bench/stress_4k.csv`):

| Torture case | Result |
| --- | --- |
| 100,000 rows, visible at 1200x900 | ~34 rows evaluated, 400 KiB match index |
| RSS over 100,000 frames | **5.8 MiB flat, drift 0.0 MiB** (min-max) |
| Scroll frame | **p50 0.40 ms, p99 2.68 ms** |
| Typing + 100k-row filter | **p50 18.7 ms, p99 20.2 ms** (filter scan alone ~15.9 ms) |
| Theme switch / resize | **p50 0.70 ms, p99 2.91 ms** |
| 4K (3840x2160) full redraw | **p50 4.71 ms, p99 7.27 ms, 33.4 MiB RSS** (8 raster threads) |

Dirty regions larger than 2M pixels are split into horizontal bands across up to 8
OS threads (`ZIPUI_THREADS=1` forces the serial path in the harness); band writes are
disjoint rows, so no locking is needed and output is pixel-identical to serial.
Frame times move run to run on shared hardware - the filter scan has measured
10-16 ms and the 4K redraw 4.7-6.2 ms - but RSS is flat across every run.

The UI pass stays sub-millisecond; the synchronous full-text scan of 100k rows is
what dominates typing frames. An index or a worker thread is the app's next move,
not a framework change.

### Memory and scaling formula

```
peak RAM  ~=  base runtime (1.5-2 MB)
          +  framebuffer (W * H * 4 bytes)
          +  font atlas (0.33 MiB)
          +  cached layers (optional, W * H * 4 each)
          +  application data
```

Measured points: 420x600 calculator **2.0 MiB**; 720x480 demo **2.4 MiB**;
1200x900 studio **9.5 MiB** (4.12 MiB framebuffer + 4.12 MiB background layer;
5.3 MiB without the layer); 3840x2160 **33.4 MiB** (31.6 MiB framebuffer).
Widget count and row count add almost nothing: the per-frame arena and the
virtualized layout mean 100,000 rows cost the UI no more memory than 30.

### Honest ceiling

- **Sweet spot:** IDEs, log/telemetry viewers, database clients, audio/MIDI tools,
  system monitors, local AI interfaces - tens of thousands of rows, large windows.
- **Out of scope:** 3D viewports, video editors, full-screen 4K particle canvases -
  those belong on a GPU.

## Build and run

Requires Zig 0.17.0 or newer.

```sh
zig build              # build the library and all examples
zig build run          # open the Phase 1 demo window
zig build run-gallery  # open the style gallery
zig build run-calc     # open the calculator
zig build test         # run unit tests
zig build -Doptimize=ReleaseSmall
```

Without a display (or with `ZIPUI_HEADLESS=1`) each demo renders exactly one frame offscreen and exits. `ZIPUI_DUMP=/tmp/frame.ppm` writes the last framebuffer as a PPM. The gallery accepts `ZIPUI_THEME=Nord` (any theme name or index) or `ZIPUI_LIGHT=1` to pick the palette, and `ZIPUI_SEARCH=card` to prefill the search field.

Controls: hover the buttons, click to increment the counter, press Esc or close the window to quit. In the gallery, the theme chips in the rail (or the theme button in the top bar) switch the whole theme with a single full repaint. The calculator accepts both clicks and the keyboard (digits, `+-*/()`, Enter for `=`, Backspace, Esc to clear).

## Designing a UI with it

Widgets are plain function calls on a `Context`, composed with layout scopes:

```zig
const root = ui.column(.{ .padding = .all(28), .gap = 14 });
defer root.end();

const header = ui.row(.{ .height = 28, .gap = 12, .cross_align = .center });
defer header.end();
_ = ui.text("ZiPUI Studio", .{ .scale = 2, .color = ui.theme.text });
_ = ui.spacerTo(150 + 12);
if (ui.button("Nord", .{ .min_width = 150, .variant = .secondary }).clicked) {
    ui.theme = Theme.nord;
    ui.invalidateAll();
}

const card = ui.card(.{ .width = 420, .padding = .all(20), .gap = 10 });
defer card.end();
_ = ui.text("Button variants", .{ .scale = 2 });
_ = ui.button("Primary", .{ .variant = .primary });
_ = ui.button("Danger", .{ .variant = .danger });
```

## Architecture

```
examples/basic.zig
        |
        v
src/app.zig  ----------- event loop, framebuffer, dirty-region present
   |        |
   |        +--> src/platform/window.zig --+--> x11.zig    (X11 wire protocol)
   |                                      +--> headless.zig (offscreen)
   |
   v
src/context.zig  ------- immediate-mode layout + widgets + damage tracking
   |        |
   |        +--> src/render/font.zig
   |
   v
src/draw.zig  ---------- flat DrawCommand display list
   |
   v
src/render/rasterizer.zig  -- SIMD software rasterizer
   |
   v
src/render/dirty.zig  ------ damage merging/clipping
        |
        v
   framebuffer []u32  ---> PutImage ---> X server
```

### Pixel format

The canonical framebuffer is `0xAARRGGBB` in a `u32`, alpha in the high byte. The X11 backend converts to the server visual's channel masks at blit time, so the renderer never cares about BGRX vs RGBX.

### Dirty rectangles

Every widget reports a stable identity, its rectangle and a visual signature. When the rectangle moves or the signature changes (hover, counter text, ...), the old and new rectangles are unioned into a `DirtyRectTracker`. The app then replays the whole display list once per damaged region with the clip set to that region, and sends only those regions to the window. Static frames do no rasterization and no blitting at all. Widgets that disappear damage their old area on the next frame.

### Zero-allocation frames

The command list, layout stack and widget-state table are fixed or capacity-retained. Strings that only live for one frame are allocated from a `std.heap.ArenaAllocator` which is reset with `.retain_capacity` after every present. After warm-up a frame performs no heap allocations.

### CPU rasterizer

- Opaque fills: 8 pixels at a time as `@Vector(8, u32)` stores with scalar head/tail handling.
- Rounded rectangles: the rounded-box SDF is evaluated 8 pixel centers at a time with `@Vector(8, f32)` math (`@sqrt`, `@abs`, `@max`, `@min`); the resulting analytic coverage drives the AA blend, with optional vertical gradient fill, border and blurred drop shadow.
- Gradients: vertical two-stop linear fills reuse the SIMD span path; radial glows vectorize the distance field 8 pixels at a time.
- Text: an embedded multi-resolution (16/32/48 px) LCD-subpixel glyph atlas with pair kerning, sampled from the nearest native raster for the requested scale and blended per channel.
- Gradients: ordered 4x4 Bayer dithering before quantization removes banding from the subtle dark-mode fills.

## Platform layer

Phase 1 targets Linux/X11. `src/platform/x11.zig` implements the protocol subset directly: connection setup with MIT-MAGIC-COOKIE-1 auth, window/GC creation, atoms and window properties, keyboard mapping, `PutImage`, and the event packets for expose, resize, pointer, keyboard and close. The socket is waited on with `std.posix.poll`, so idle windows cost nothing.

`src/platform/window.zig` is the facade every other part of the framework uses. Win32, Cocoa and Wayland backends slot in there without touching the UI or render layers.

## Known Phase 1 limitations

- Layout is single-pass and intrinsic sizing is limited: containers auto-size along their main axis; the cross axis shrinks to content only for start/stretch alignment (centered children are positioned against the provisional extent).
- Text uses a multi-resolution Noto Sans LCD atlas (see `third_party/Noto-OFL.txt`): no runtime font files, glyph cache or shaping yet. Subpixel order is assumed RGB.
- Text input is single-line ASCII: no selection, clipboard, or IME yet. No scrolling or resize hints beyond what the WM does.
- Horizontal linear gradients rasterize one column at a time (the vertical path is the SIMD fast path).
- X11 only; no Wayland yet.
