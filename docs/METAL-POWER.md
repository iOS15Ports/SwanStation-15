# iOS Metal power review

Baseline **A** is `dev` at `b8cebfd`; **B** is the frontend on the
`opt/metal-power` review branch. References marked A use that revision's line numbers; other
references are to B. Estimates below describe work avoided, **not measured
watts, battery life or temperatures**. No core, defaults, settings UI or build
changes. The visual decision for the owner is the **1× drawable** below.

## Audit, ranked by expected benefit versus risk

`ios/main.mm:282` answers only `swanstation_GPU_Renderer=Metal` (A:256).
Missing variables select the caller's fallback (`src/libretro/libretro_options.c:26`,
`:38`): resolution scale 1 (`src/core/settings.c:150`), MSAA 1
(`src/libretro/libretro_host_interface.c:565`, `:577`). Only scale **0** would
auto-size to a window (`src/core/gpu_hw.c:40`). Metal uses those settings at
`src/core/gpu_hw_metal.c:211`, `:222`, `:233`. Expect native frames such as
320×240 and 640×480, not a guaranteed maximum: the core advertises up to
1024×512 at 1× (`src/libretro/libretro_host_interface.c:55`, `:339`). Use the
actual callback dimensions, not a game list, the AV base size or texture capacity.

| Rank / evidence | Waste or constraint | Action | Expected saving | Risk |
|---|---|---|---|---|
| 1. `ios/main.mm` A:161, A:189, B:144, B:179 | Retina-sized target for one linear upscale of a small picture | Copy the active rectangle 1:1 to an aspect-fit Metal sublayer; scale once in Core Animation | High, every new picture; ~98% fewer frontend target pixels at 320×240 on the example iPad | **Visual review**; compositor cost, sampling and mode-switch behavior need hardware |
| 2. `ios/main.mm` A:362, A:365, B:297, B:426, B:435 | One `retro_run` per requested 60 Hz tick, ignoring initial and updated FPS | Prefer the rounded core rate; pace by elapsed target time at the exact rate | High for PAL: 50 instead of 60 runs/s, 16.7% fewer than A (A did 20% extra); little for NTSC | Check cadence, game clock and audio, especially on fixed 60 Hz screens |
| 3. `ios/main.mm` A:277, B:203, B:304, B:454 | NULL still acquired, shaded, stored and presented a drawable | Present only pending work, at most once per link callback | One entire frontend submission per clean duplicate; zero benefit if all callbacks are fresh | Low with redraw invalidation; a static scene is not necessarily a NULL callback |
| 4. `ios/main.mm` A:365, B:327, B:340, B:457 | No explicit inactive/hidden gate; audio queue outlived the game | Pause link and audio, schedule queued GPU work on deactivation, dispose audio on close | No ongoing game ticks while paused; little extra where iOS already suspends the process | Check interruptions, overlays, resume and second launch |
| 5. `ios/main.mm` A:181, B:153, B:209 | Per-present descriptor and command buffer | Reuse the descriptor, detach its texture immediately, drain an autorelease pool per tick; retain normal one-shot command buffers | Small CPU/allocation saving, one descriptor per present | Low; no persistent drawable reference |
| 6. `ios/main.mm` A:184, B:154, B:215 | Clear covered both picture and bars; store needed for display | `DontCare` only because the triangle now covers the entire attachment; keep `Store` and `framebufferOnly` | Marginal beyond smaller stores; tile-based GPUs can clear cheaply without loading old pixels | Safe only with full coverage, no discard or blending; black bars now belong to the parent |
| 7. `ios/main.mm` A:167, A:233, B:190, B:253 | Software uploads assumed BGRA8 even for 16-bit rows; CPU replacement can race a GPU reader | Respect RGB565 or XRGB8888 and pitch; reuse a separate upload texture by size/format, wait for its last reader before overwriting | No native-path gain; 2 bytes/pixel for RGB565, no CPU conversion | Software only: wait can stall; check colors, row padding and throughput |
| 8. `ios/main.mm` A:139, B:144, B:207 | A smaller drawable pool might reduce memory, not rendering | Keep `maximumDrawableCount` at default 3 rather than 2 | No per-frame saving assumed; one 320×240 BGRA surface is only ~0.31 MB before padding | Two can block `nextDrawable` sooner and hurt cadence |
| 9. `ios/main.mm` A:143, B:156 | Runtime shader and pipeline compilation | Still once per Metal view, not per frame; no new build step | Startup only; no steady-state saving attributed | Test runtime MSL compilation on device |
| 10. `src/core/gpu_metal.c:447`, `:484`, `:1393`, `:1989`, `:2124` | Core creates per-pass descriptors and sometimes waits for VRAM reads, but batches commands, reuses growing images and already chooses clear vs discard | Leave upstream alone; readback supplies pixels to the emulated CPU, and core attachment sets vary | Unquantified; no demonstrated safe core win | High correctness risk compared with the frontend changes |

The core's stand-in and Mac picture tests (`.github/workflows/metal.yml:43`,
`:49`, `:111`) do not exercise this UIKit frontend. No core tests or CI were
triggered for this frontend-only review.

## Owner decision: let the compositor perform the one linear scale

A renders an aspect-fit triangle into a 2388×1668 BGRA8 drawable. For 4:3,
the shaded viewport is **2224×1668 = 3,709,632** pixels; the stored target,
including 82-pixel bars on each side, is **3,983,184** pixels. The entire
target is not fragment-shaded. In B the Metal layer covers only the picture:

| Source / B drawable | Pixels per present | Fewer target pixels vs A | Nominal BGRA stores at 60 presents/s |
|---|---:|---:|---:|
| A, full screen | 3,983,184 | — | 956 MB/s |
| 320×240 | 76,800 | 98.1% | 18.4 MB/s |
| 640×480 | 307,200 | 92.3% | 73.7 MB/s |

These are `width × height × 4 × 60`, not DRAM counters. Compression, tiles,
compositing, scanout, panel brightness and the emulator itself still matter.
The compositor still produces a full-resolution screen. Do not add the table's
percentages to timing or duplicate savings.

`ios/main.mm:156` reads the texel under each destination pixel center, taking
RGB from the top-left active rectangle and writing opaque BGRA8. This also
avoids stretching stale padding after a switch down from a larger mode:
`dep/libretro-common/include/libretro_metal.h:38` specifies that rectangle and
`src/core/gpu_metal.c:1393` grows but does not shrink backing textures.
`ios/main.mm:179` centers `source × min(viewWidth/sourceWidth, viewHeight/sourceHeight)`
in points over opaque black. Layout and source changes refit without implicit
animation; touch controls remain full-resolution UIKit views. A 320×240 frame
thus still occupies 2224×1668 physical pixels in the example (6.95× per axis).
There is no source downsampling and no intermediate 2×/3× bilinear pass that
would filter twice. Core Animation is explicitly asked for linear filtering.

**Not a claim of pixel identity.** The compositor may differ from the original
Metal sampler in sample positions, color handling, rounding or edge treatment.
Changing the pool size in pixels on rapid mode switches may cause allocation
stalls. Reject the cap if fine text, dithering, scrolling, brightness or framing
regresses, or if composition offsets the saving. Reverting to a full-view Metal
viewport would also require restoring the black clear and linear sampling, not
just changing `drawableSize`.

## Redraw, ownership and timing

- A NULL callback means repeat, not black (`src/core/gpu_hw_metal.c:176`,
  `src/core/gpu_metal.c:1451`). Core Animation continues displaying the last
  presented contents. This says **nothing** about the contents of a newly
  acquired drawable. Never rely on its old pixels. Every non-NULL frame dirties
  the view, even if a texture pointer repeats. First frame, layout/rotation,
  window moves and resume require a present (`ios/main.mm:170`, `:304`, `:340`).
  Missing window, empty bounds, missing/wrong-sized drawable or failed encoder
  leaves work pending. A tick retries even with no video callback. Dirty clears
  after commit, not on receipt of a frame. Asynchronous GPU failures are not
  detected by this flag; validate with Metal API Validation.
- `0x7` is a **bitset** for indices 0, 1, 2, not a wrap mask. Keep modulo 3 on
  hardware handoffs, not on duplicate redraws (`ios/main.mm:233`, `:307`;
  `dep/libretro-common/include/libretro_metal.h:50`, `:63`, `:80`). `WaitSync`
  concerns **commit**, not GPU completion. The core commits before handoff,
  excludes its last shown image from reuse and tracks index turns
  (`src/core/gpu_metal.c:1363`, `:1468`). Both sides submit on the same queue
  (`ios/main.mm:274`). At most two runs precede the one presentation, before
  index wrap; only the latest picture is needed. A CPU upload is different:
  `replaceRegion` is not a queued draw, hence the software-only reader wait.
  The software host initially negotiates RGB565 (`src/libretro/libretro_host_display.c:39`,
  `:126`); unrelated formats are no longer silently accepted.
- ARC holds the borrowed source strongly (`ios/main.mm:230`); `set_texture(NULL)`
  withdraws it. A normal retained-reference command buffer keeps encoded
  resources alive through execution. The descriptor releases its attachment
  after encoder creation, the drawable stays local through `presentDrawable`,
  and the tick's pool drains after submission. Close invalidates the link,
  tears down the core before dropping the global view and disposes the queue.
- The CRTC computes the actual frequency (`src/core/gpu.c:333`); it is not
  always exactly 50 or 59.94. Startup and `SET_SYSTEM_AV_INFO` both matter
  (`src/libretro/libretro_host_interface.c:343`, `:350`, `:1670`). Prefer
  50 within 50–60 for nominal PAL, 60 for nominal NTSC. The OS can choose a
  different cadence. Accumulate `targetTimestamp` deltas times unrounded FPS;
  start with one immediate step plus half a frame for nearest-step rounding.
  On a 60 Hz panel 50 Hz entails five runs per six ticks on average, not
  slowing the game or generating extra audio. A repeated display interval is
  unavoidable there. Catch up at most two steps per callback, retain at most
  two steps of debt and rebase after gaps over 100 ms or resume. Sustained
  overload can still slow play; this is not a guarantee against OS throttling.
- Visibility and app activity must both be true. Resigning active pauses input
  polling, emulation, presentation and audio; a one-off shared-queue marker
  waits for scheduling, not GPU completion. Resume keeps queued audio and
  discards paused wall time. There is no per-frame GPU wait on native Metal.

## Checks and device A/B

Linux: reviewed the diff and checked ARC Objective-C++ syntax using Clang 23
targeting `arm64-apple-ios15.2` with temporary framework declarations and the
real libretro headers. That is **not** an Apple SDK build or MSL compilation.
API review: Core Animation filters/transactions and AudioQueue pause/dispose
date to iOS 2, link pause to 3.1, the Metal operations and B5G6R5 format to 8,
`targetTimestamp` to 10 and guarded `preferredFrameRateRange` to 15.0.
UIKit notifications, view callbacks and geometry helpers predate 15.2.
`ios/build.sh:11` targets 15.2 with ARC and unguarded-availability errors.
An isolated C++ check of the actual pacing and fit expressions covered 30,
48, 50, 60 and 120 Hz callbacks, missed ticks, rate changes, long gaps and
portrait/landscape resizes. At 60 Hz over 600 simulated seconds it counted
30,000 / 35,964 / 36,000 runs for 50 / 59.94 / 60 FPS. Not device results.

1. Build A and B with the same Xcode, SDK and release flags (`sh ios/build.sh`
   on a Mac). Check a validation build first: MSL and pipeline creation, Metal
   API Validation, resource lifetimes over repeated open/close, no GPU work
   after backgrounding. Disable diagnostics for power runs.
2. Use the same unplugged device, OS, brightness (auto off), volume, network,
   Low Power Mode setting, room temperature, orientation and starting charge
   range. Cool to the same nominal thermal state before each run. Use the same
   game, region, BIOS, save, scene and repeatable inputs or attract loop.
3. Warm up equally, then run **10 minutes** per build. Record start/end battery
   percent and drop in percentage points, thermal state at start/every minute/end
   (`ProcessInfo.thermalState`), time to serious/critical, core FPS, actual
   presents/s, missed intervals and game clock versus wall time. Count
   `retro_run` separately from display callbacks and presents. Repeat at least
   three paired runs, alternating A/B order. Compare medians; a one-point
   battery gauge change alone is weak evidence. Profile GPU time, attachment
   sizes, CPU time and compositor activity in separate matched Instruments runs.
4. Repeat for PAL and NTSC on 60 Hz and ProMotion if available. Check audio
   pitch, crackle, drift and input latency. Compare matched screenshots and
   motion at 320/384/512/640 widths, including 640→320, interlaced menus,
   both orientations and split view. Check black bars, colors, no stale edges,
   no animated stretching and no hitch on switches. Exercise software fallback
   separately, including red/blue test colors and padded rows.
5. Confirm a real NULL sequence in a trace (or inject repeats in a local
   diagnostic build). Verify no clean repeat acquires a drawable. Rotate,
   obscure/reveal, lock/unlock and background/foreground on that sequence;
   check immediate redraw, no blank picture, no catch-up burst, working audio
   and no running game while inactive. Check close/reopen. Do not merge on
   pixel counts alone: require acceptable visuals, timing and measured benefit.
