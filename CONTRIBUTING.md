# Contributing to ZiPUI

Bug reports, fixes, widgets, backends and benchmarks are all welcome. This file covers the practical parts: how to build, what the project optimizes for, and what a change needs before it lands.

## Ground rules

ZiPUI keeps a narrow design space on purpose.

- Pure Zig, no third-party dependencies. The only library linked is the host C runtime, where Zig's `std.Io` needs it.
- CPU rendering only. No GPU API, no SDL, no GLFW, no libX11.
- Event-driven. The app blocks in `poll` when nothing is happening; do not add a busy frame loop.
- No steady-state heap growth. Per-frame allocations come from the arena, which resets with `.retain_capacity`.

A change that needs a C library or a GPU belongs in a separate project.

## Setup

Zig 0.17.0 or newer.

```sh
zig build              # library plus every example
zig build test         # unit, golden-image and fuzz tests
zig build run-procs    # dogfood product app
zig build -Doptimize=ReleaseFast
```

With `DISPLAY` set the examples open an X11 window; otherwise they render one frame offscreen and exit. `ZIPUI_HEADLESS=1` forces the offscreen path and `ZIPUI_DUMP=/tmp/frame.ppm` writes the framebuffer.

## Where things live

| Path | What belongs there |
| --- | --- |
| `src/context.zig` | Layout, widgets, focus, animation, damage tracking |
| `src/render/rasterizer.zig` | CPU rasterization: fills, SDF shapes, gradients, text blitting |
| `src/render/font.zig` | Generated glyph atlas and metrics; regenerate with `tools/gen_font.py` |
| `src/render/dirty.zig` | Dirty-rectangle merging and clipping |
| `src/platform/` | Backends behind the `window.zig` facade |
| `src/app.zig` | Event loop, framebuffer, present |
| `examples/` | Runnable apps, including the process manager dogfood app |
| `bench/` | Microbenchmarks, harnesses and dashboard sources |
| `docs/` | Screenshots and generated dashboards |

The public surface is `src/root.zig`. Everything else is internal, and an app example should import only `"zipui"`.

## Tests

`zig build test` runs the library tests, the calculator tests, the golden-image tests and the 50,000-frame input fuzz test.

- Add a test for every behavior change, in the same file as the code or in `src/golden.zig` / `src/fuzz.zig`.
- Golden images (`src/golden.zig`) hash complete scenes. If an intentional visual change alters a hash, run the tests, copy the reported hash into the scene table, and say why in the commit message.
- The fuzz test uses a fixed seed so failures reproduce. Change the seed only when adding a new scenario.
- Performance claims need numbers. `zig build bench -Doptimize=ReleaseFast` covers raster microbenchmarks, `python3 bench/collect.py` refreshes `bench/results.csv`, and `ZIPUI_STRESS=endurance zig build run-stress` runs the stress harness. Commit the refreshed CSV when you publish a number.

## Style

- Run `zig fmt` on everything you touch: `zig fmt build.zig src examples bench tools`.
- Match the surrounding code: naming, error handling, and the way comments are written.
- Comments explain why, not what. The code already says what.
- Keep widgets allocation-free. If a widget must allocate, use the frame arena (`ctx.format` or `arena.allocator()`), never the general allocator.

## Pull requests

- One focused change per PR. Split a refactor from a behavior change.
- Include the commands you ran and their results, especially for performance work.
- Update the README when you change a published number, a build step or the public API.
- New public API needs doc comments on the declaration, since `src/root.zig` is the documentation an outside developer sees.

## Reporting bugs

Include the ZiPUI commit, Zig version, OS and desktop, what you expected, and what happened. A minimal reproduction helps. For performance problems, attach the CSV from the stress harness or a profile rather than a stopwatch impression.
