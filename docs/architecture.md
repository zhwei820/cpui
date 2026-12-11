# Architecture

For people changing CPUI itself: how the code is layered, the steps a frame takes from input to
pixels, and the conventions the parts rely on. The goals and the principles of the API are in the
[design document](design.md) and are not repeated here.

Code is named by symbol (`Context::run_passes`, `Tree::layout_widths`), not by line. Constants
are named too; their values are in the code.

## Map of the code

The workspace has two parts: `crates/` holds the framework published on crates.io, and `tools/`
holds development tools that are not published.

| Crate | Role | Depends on |
|---|---|---|
| `cpui-icons` | The icon set: line icons on a 24 × 24 grid, as plain geometry (lines, circles, arcs). `no_std`, no dependencies | Nothing |
| `cpui-render` | The renderer: font discovery and fallback, text shaping, glyph rasterization, CPU compositing, partial redraw, and presenting the pixels | `winit`, `harfrust`, `skrifa`, `zeno` and others |
| `cpui` | The framework: the frame model, widgets, layout, input, themes, windows, accessibility, platform integration | `cpui-render`, `cpui-icons`, `winit`, `accesskit` |
| `cpui-desktop` | Single instance: a later launch hands its arguments to the running one | `cpui` |
| `cpui-notify` | System notifications: send, replace, remove, and learn which one was clicked | `cpui` |

| Tool | Purpose |
|---|---|
| `tools/cpui-bench` | Offscreen frame times and, on macOS, a real window's memory, CPU and binary size, against the [performance budgets](performance.md); fails if one is exceeded |
| `tools/snapshots` | Draws example screens to `target/snapshots/*.png` for visual checks, and measures the catalog for the documentation site |
| `tools/site-live` | The catalog compiled to WebAssembly, as live examples on the documentation site |
| `tools/mobile-gallery` | The gallery as an iOS and an Android app, with the projects that package it |

Dependencies point one way: `cpui-icons` ← `cpui-render` ← `cpui` ← `cpui-desktop` /
`cpui-notify`. `cpui-render` knows nothing of widgets or layout; it only takes "draw this here"
calls. `cpui` re-exports some of its types (`Color`, `Rect`, `Frame`, `Font` and others), so
applications rarely depend on `cpui-render` directly.

The public API of `cpui` has two layers:

- **App**: `App`, `Ui`, the widgets, `Style` and `Theme`. Enough to write any interface.
- **Host**: `Context`, `Input`, `FrameOutput` and `Offscreen`, to drive frames in tests or from
  another event loop. The event loop behind `cpui::run` also drives `Context` only through this
  layer.

### Modules of `cpui`

| Module | Contents |
|---|---|
| `app` (`app/runner.rs`, `app/view.rs`, `app/touch.rs`) | The entry point `run`, `Options`, the event loop `Runner`, one window `View`, touch gestures |
| `context` (and `context/*`) | `Context`: interface state and the frame pipeline. Submodules by topic: `damage` (partial redraw), `focus` (keyboard focus), `pointer` (hover, clicks, drags, scroll routing), `text` (wrapping and selecting label text), `labels` (wrapped labels kept across passes), `images` (images drawn smaller than their bitmaps), `snap` (scroll snapping), `settings` (theme, appearance, locale and other settings), `touch` (touch text selection) |
| `ui` (and `ui/*`) | The `Ui` handle, one file per widget; `ui/widget.rs` defines `Response`, the `Widget` trait and `Element` |
| `element` | `Content`, what a layout node draws; `Cmd`, the commands `Ui::canvas` records |
| `layout` | The flex layout `Tree` |
| `paint` | Draws the layout tree into a `Frame` in preorder |
| `style`, `theme` | `Style` (layout and appearance) and `Theme` (design tokens) |
| `id` | Deriving `Id`s, and `FxHasher`, which does not allocate |
| `input`, `action` | One frame's `Input`; `Action`s and the `Keymap` |
| `edit`, `wrap`, `rich` | Editing by grapheme cluster and undo history; line wrapping without allocation, with the Chinese and Japanese rules; paragraphs of styled runs |
| `motion`, `inertia` | Durations and easing of transitions; the momentum of flings and wheel glides |
| `access` | Describes the interface as an AccessKit tree and performs the actions assistive technology requests |
| `window`, `clipboard`, `file_dialog`, `date`, `locale`, `i18n` | Window identity and requests, clipboard images, file dialogs, dates, the framework's own text, Fluent translations (`i18n` feature) |
| `platform` (and `platform/*`) | System features winit lacks, by platform |
| `offscreen`, `doctest` | Drawing without a window; the offscreen runner for documentation examples |

## The life of a frame

```text
System event (winit)
  │  View::input: turned into Input, added to ctx.input, redraw requested
  ▼
Runner::window_event(RedrawRequested) → Runner::frame → View::frame
  │
  ▼
Context::draw
  ├─ run_passes            build → layout, up to MAX_PASSES times, until stable
  │    └─ pass
  │         ├─ build                calls App::ui: the layout tree and the per-frame registers
  │         ├─ Tree::layout_widths  widths: content bottom-up, then space top-down
  │         ├─ wrap_texts           wraps text to those widths and writes back its height
  │         ├─ Tree::layout_heights heights, then positions (with scroll offsets)
  │         └─ after_layout         clips, layers, opacity; drops state no longer declared
  ├─ declare_hints         tells the renderer which opaque plain areas need no background fill
  ├─ declare_damage        compares each node with the last frame and declares what changed
  └─ Renderer::draw(paint) redraws only the changed areas
  ▼
FrameOutput
  │  applied by View: cursor, input method, clipboard, title, window size, open/close windows…
  │  with assistive technology on: Adapter::update_if_active(Context::accessibility)
  ▼
Runner::about_to_wait: the earliest wake time of all windows, else ControlFlow::Wait (idle)
```

The sections below follow this order.

## Building: `App::ui` and `Ui`

### Declaring places

Each widget method (`ui.button(…)`, `ui.text(…)`) returns a builder, usually an
`Element<W: Widget>`. Chained calls only change its settings. When a result is read (`.clicked()`,
`.response()`) or the statement ends, the `Element` is dropped, and only then is the widget placed
(`Element::place`). A `Container` is placed the same way: when its children closure is passed
(`.children(…)`) or when it is dropped. Builders live on the stack and allocate nothing.

Placing does two things:

1. It adds a node to the layout tree (`Ui::open` / `Ui::leaf` → `Tree::open` / `Tree::leaf`) and
   pushes a `Content` at the same index onto `Context::elements`, saying what the node draws: a
   box, text, an input, a checkbox, canvas commands, an image, a custom area and so on.
2. It registers the widget in the per-frame registers of `Context`: interactive widgets
   (`widgets`), focusable ones (`focusables`), scroll areas (`scrollers`), accessibility records
   (`access`) and others. `Context::build` clears these at its start and keeps their capacity.

### Why results are known at once

A widget's position comes from the **previous** pass's layout. The `hovered`, `clicked` and other
fields of a `Response` are computed from the rectangle kept from that pass (`Context::rects`) and
this frame's input, so they are known on the line that declares the widget. The cost: when a click
changes state that a widget declared earlier depends on, this pass is out of date. More passes fix
that, as described below.

### Widget ids

An `Id` is a 64-bit hash derived from **the parent's id, the widget's kind and its index among
widgets of that kind under the same parent** (`Ui::next_id`; the kinds are `Kind` in `ui.rs`).
Entering a container (`Ui::nested`) resets the indexes. So:

- The same structure gives the same ids each frame, which is how state is kept across frames.
- Indexes count per kind, so text shown only conditionally does not change the id of a button
  after it.
- Lists whose items are added or removed need `ui.key(k, …)` per item, or state follows the index
  to the wrong item.

### State the framework keeps

Application data belongs to the application and is bound with `&mut`. Interface state (expanded,
open, scroll position, focus, transition progress, an input's undo history and so on) is kept by
`Context` in `IdMap`s keyed by `Id`. Most of these maps record the frame that last declared an
entry, and `Context::after_layout` drops entries not declared this frame with
`retain(|…, seen| seen == frame)`: once a widget is gone, so is its state. Dialogs are kept one
frame longer, as one may not be declared on the frame it opens.

`Ui::local` gives an application's own widgets the same mechanism.

### Scoped themes

`Ui::with_theme` builds a subtree with another theme. Building records the subtree's node range
(`ThemeScope`), and `Context::scope_nodes` marks each node with its scope. Painting reads only a
few colors from the theme (`paint::Ink`); everything else was written into `Style` while building.

## Passes until stable

`Context::run_passes` builds once, then again while the interface is not stable, up to
`MAX_PASSES` times. Not stable (`Context::unsettled`) means:

- input or an action changed state in this pass (`settle`);
- a layout must be redone, such as when a container's width differs from the one assumed while
  building, or a canvas changed size (`relayout`);
- the widget under the pointer changed (`hover_changed`);
- an action was just triggered (`triggering`). An action reports its button as clicked only in
  the next pass, so three passes are common.

Later passes (`Context::resume`) do not consume input again and do not advance transitions
(`dt = 0`); they recompute hover and rebuild. Still unstable at the limit, or with a theme still
fading, the frame sets `repaint` and continues in the next frame.

The result: a presented frame always matches the current state, and the effect of a click never
appears a frame late.

Some input must wait until a key's effect has been applied (`Input::hold_later` /
`release_held`), and assistive technology requests run one per pass (`apply_access_request`); both
add passes.

## Layout

`layout::Tree` stores the tree in **preorder** in a `Vec<Node>`: children follow their parent, and
a subtree is a contiguous range (`Node::end` is its end). Skipping a subtree and walking bottom-up
(in reverse) are both cheap, and the buffers are reused across frames.

The algorithm is a simplified flex layout, in two steps per axis:

1. **fit** (in reverse, bottom-up): each node's intrinsic size from its content and children.
2. **grow** (in order, top-down): the remaining space goes to children by their `Sizing` (`Fit`,
   `Grow` with a weight, `Fixed`, `Percent`), resolving minimum and maximum conflicts (`frozen`)
   and shrinkable text (`shrink`).

Widths come first (`Tree::layout_widths`). `Context::wrap_texts` then wraps text to those widths,
which gives its height. Heights and positions follow (`Tree::layout_heights` → `place`). Placing
applies scroll offsets in **whole physical pixels** (`Node::scroll`), so scrolled content covers
the same pixels, moved, and the renderer can move them instead of drawing them.

A node can also be:

- **floating** (`Node::float`, `Place::Below`/`Anchored`/`Center`/…): it takes no space in its
  parent, is placed by an anchor or the window, and flips to the other side when there is no room.
  Popovers, menus and tooltips float.
- **pinned** (`Node::pin`): it takes no space and does not scroll, as a scrollbar.
- **in wrapped lines**: a row that wraps breaks into lines (`break_lines`, `place_lines`).

Line wrapping itself (the `wrap` module) implements the Unicode line breaking algorithm with the
Chinese and Japanese rules, without allocation. Measuring and breaking text costs far more than its
layout, so `context::labels` keeps wrapped labels from the last pass by font and text, across
passes and frames.

A virtual list (`Ui::list`, a table's body) builds only the visible rows: the previous frame's
scroll position and row heights give the visible range, and only those rows run the application's
closure. With rows of different heights, `ui/list/rows.rs` keeps their heights and holds a row in
view still as the rows above it change.

## Painting

`paint::paint` hands the opaque plain backgrounds (base rects) to the renderer, then paints the
layers from lowest to highest. `Context::after_layout` assigns the layers:

- the root and ordinary nodes take their parent's layer and clip;
- each floating node opens a new layer, stacked in declaration order and free of the parent's clip;
- a node with `Style::clip` narrows the clip to its rectangle (also in physical pixels,
  `clips_px`);
- opacity multiplies down the tree (`opacities`).

`paint_range` walks one layer in preorder. Invisible nodes are skipped, and an invisible clipping
container is skipped with its subtree. A clipping container with rounded corners goes through
`paint_rounded_clip`. Other nodes are drawn by `paint_node` from their `Content`: background,
border, shadow, text, control shapes, canvas commands and so on. Nodes in a scroll area draw
through `Frame::shifted` at their unscrolled position plus the whole-pixel offset, so that they
line up with moved pixels.

`Ui::canvas` records draw commands as `Cmd`s while building and replays them while painting; the
commands take part in the comparison below, so an unchanged canvas is not redrawn. `Ui::custom_area`
instead calls `App::paint` while painting, with the `Frame` itself. With partial redraw, it may run
several times in a frame, so it only draws and never changes state.

## Partial redraw

This is why CPUI costs nothing while idle and only a local cost on a change. It has two sides.

**The framework** (`context/damage.rs`):

- `Context::declare_damage` computes a `Paint` per node: where it paints (`ink`), a hash of what it
  paints (`look`), and a hash of what and where (`hash`). It compares each with the node at the
  same index in the last frame; where `hash` differs, the old and the new rectangle are declared
  damaged (`Renderer::damage_next_frame`). A change of theme, window size or scale redraws the
  whole window.
- When only the content of one scroll area moved, by whole pixels, and moving its pixels pays
  better than drawing them (when much of it is shadows, say), only the move is declared
  (`moved_area` / `declare_moved` → `Renderer::scroll_next_frame`). The renderer copies the pixels
  and draws only the strip uncovered.
- `Context::declare_hints` finds opaque plain backgrounds without corners or borders, filled with
  the window background as base rects (`base_next_frame`), or the largest opaque canvas, which the
  background fill can skip (`cover_next_frame`).

**The renderer** (`renderer` in `cpui-render`):

- Declared damage merges into a `Region`, which holds at most `region::MAX` disjoint rectangles in
  a fixed array and allocates nothing; beyond that it merges the pair whose union grows least.
- A buffer of the swap chain has an age: it may have missed the last few frames. `Renderer` keeps
  the changes of the last `HISTORY` frames, and `plan` merges what a buffer missed to draw it
  together. An unknown or too old age, damage beyond `PARTIAL_LIMIT` tenths of the window, or a
  change of size, scale, background or fonts redraws the whole frame.
- A partial redraw runs the paint closure once per damaged rectangle, with the canvas limited to
  it and its background filled first.
- With empty damage, nothing invalidated and the presenter keeping the last frame, the frame is
  skipped and nothing is drawn.

## The renderer: `cpui-render`

The renderer is immediate mode: no scene graph, no layer tree. Each frame the caller gives
`Renderer::draw` a closure that calls drawing methods on a `Frame`, and pixels are written straight
into the target buffer in call order.

| Module | Contents |
|---|---|
| `renderer` | `Renderer`, `FontSystem`, `Snapshot`; the frame loop, damage planning, offscreen targets |
| `draw/frame` | The public `Frame`: logical to physical pixels, the clip, opacity and shift stack (`within`, `within_rounded`, `with_opacity`, `shifted`), rectangles, paths, gradients, strokes, shadows, text |
| `draw/frame/effects` | Capturing and restoring pixels (`Capture`), fades, the wallpaper layer |
| `draw/frame/cells` | Text in a monospaced grid (terminal-like interfaces), with emoji sequences and ligatures |
| `draw/canvas` | `Canvas`: the physical pixel buffer, with fills, blending, shadows and glyph blits; `wide` holds span loops with an AVX2 version chosen at run time |
| `region`, `cache`, `parallel` | Damaged regions; the two-generation cache `Generations` and the stroke mask cache; the row-band thread pool |
| `vector`, `gradient`, `geometry`, `color` | Paths (rasterized by `zeno`), gradients, `Rect`/`Corners`, `Color` |
| `png` | Its own PNG decoder (emoji bitmaps, images) and encoder (clipboard) |
| `present` | Hands the buffer to the system, one backend per platform |
| `text` | Fonts, shaping, rasterization; see below |

Some points:

- **Colors and coordinates**: colors are non-premultiplied sRGB `0xAARRGGBB`. `Frame` takes logical
  pixels and multiplies them by `Renderer::scale` (system scale times the app's zoom).
- **Shadows** are not blurred: a smooth falloff of the signed distance to the rounded rectangle
  computes them analytically, and they can skip pixels opaque content covers (`Covered`).
- **Threads**: a process-wide pool (`parallel`) is created on first use, with at most
  `MAX_THREADS` threads counting the caller. It runs one job at a time, split into row bands, and
  only when the redrawn area reaches `PARALLEL_PIXELS`. Glyphs are queued (`Pending`) and blended in
  parallel bands at `Frame::flush`, when the queue fills, or before anything overlapping them is
  drawn (`settle`), which keeps the drawing order.
- **No allocation**: `Region` is a fixed array; `Scratch`, `VectorScratch` and the layer buffers
  are reused once they have grown.

### Text

- **Font discovery and fallback** (`text/font`, `font_path`, `font/candidates/*`): font files are
  memory-mapped on demand. A font slot is one font at one weight. A family's fallback chain is its
  primary font, the fonts listed after it, the related font kind, then the platform's fallbacks. A
  character none of them has is looked up with the system: CoreText on macOS and iOS, fontconfig
  on Linux (loaded with dlopen, with fixed paths when it is missing), the system `fonts.xml` on
  Android, fonts by Unicode range on Windows. After repeated misses in a block, the system is no
  longer asked for it. Chinese, Japanese and Korean glyph forms follow the app's language, then the
  user's locale.
- **Shaping** (`text/line`, `shaper`): complex text (bidirectional, or needing shaping) is split
  with `unicode-bidi` and shaped with harfrust. Simple left-to-right text (digits, punctuation,
  CJK, emoji) is laid out character by character, through the advance cache and ASCII fast paths.
  `squeeze` compresses Chinese and Japanese punctuation.
- **Rasterization** (`text/glyphs`): skrifa gives outlines (optionally autohinted, vertically
  only) and zeno rasterizes them into masks. Horizontal positions are in quarter pixels;
  full-width characters and emoji snap to whole pixels. Subpixel antialiasing rasterizes at three
  times the width and applies an LCD filter. Missing bold and italic styles are synthesized by
  emboldening and slanting. Color glyphs come from COLR v0 layers or sbix/CBDT bitmaps.
- **Caches**: glyph bitmaps, shaped lines, shaped words and others are two-generation caches
  (`cache::Generations`). When the new generation exceeds its limit, the generations rotate at the
  start of a frame, and an entry used again from the old generation moves to the new one. What is
  used stays; what is not drops out after two rotations, with no access time kept per entry.
- **Threads**: `FontSystem` is an `Rc<RefCell<…>>` and stays on the thread that created it. The
  windows on that thread share it.

### Presentation

Each backend module provides a type named `Presenter`, chosen by `cfg` in `present.rs`, with the
same methods (`frame`, `resize`, `retains`, `purgeable_at`, `make_idle_purgeable`,
`set_occluded` and others). It reports each buffer's age for damage planning.

| Platform | Backend |
|---|---|
| macOS, iOS | Draws straight into an `IOSurface` shown as the contents of a dedicated `CALayer`, with no copy. At most `MAX_SURFACES`; when all are busy it waits briefly, then skips the frame (`FrameOutput::drawn` is false) |
| Android | Its own buffer, locking the `ANativeWindow` with dirty bounds so only the changed part is copied |
| Windows, Linux and others | `softbuffer`, with `present_with_damage` where the system keeps the rest of the window. Transparent windows use a layered window on Windows (`UpdateLayeredWindow`) and buffers of their own (`wl_shm`) on Wayland |
| Browser | Only the painted rectangles, with `putImageData` |

After a while idle, presentation buffers are released or marked purgeable (`purgeable_at` /
`make_idle_purgeable`, run on time by `View::poll` even without a frame), and sooner when the
window is covered or in the background. This is why idle memory stays close to a bare window's.

## The event loop and windows

`cpui::run` creates the winit event loop, and `app::runner::Runner` implements
`ApplicationHandler`:

- Each window is an `app::view::View` with its own `Context` (interface state is per window) and a
  `Surface`: the winit window, the `Renderer`, the platform state `Native` and the AccessKit
  adapter. On mobile the `Surface` is destroyed on suspend and rebuilt on resume.
- There is one application object `A: App`, shared by all windows, and one glyph cache
  (`FontSystem`).
- `View::input` turns winit events into `Input` fields (pointer, keys, text, input method, wheel,
  pinch, dropped files and so on) and requests a redraw.
- After a window draws, `Runner::frame` handles what affects other windows: theme, appearance,
  locale, text size and zoom are synced to every window; input in this window redraws the others,
  as it may have changed state they show; requests to open, close or hide windows go to
  `Runner::apply`, followed by `App::update`.
- `App::update` runs at startup, when a `Waker` wakes the app and after a window closes, even with
  no window open, so that a tray app can read what other threads sent it. `Waker` sends
  `Event::Wake` through the `EventLoopProxy`.
- `Runner::about_to_wait` takes the earliest wake time from each window's `View::poll`
  (transitions, tooltip delays, buffer release, long presses and so on); without one it sets
  `ControlFlow::Wait` and the process sleeps.
- With a platform frame clock (`platform::FrameClock`: `CADisplayLink` on Apple platforms, the
  Choreographer on Android, a `DwmFlush` thread on Windows), transitions follow the display's
  refresh; otherwise a timer drives them.

The `CPUI_TRACE` environment variable logs events and, per frame, whether it drew, the damaged area
and whether it asked to repaint, to stderr, to find needless redraws.

## The platform layer

The `platform` module adds the system features winit lacks. It is not a trait but a set of
`pub(crate)` free functions that pick a backend with `#[cfg]` inside (`platform/apple`, `windows`,
`linux`, `android`, `web`); the event loop calls only this layer.

| Feature | Implementation |
|---|---|
| Light or dark appearance | Linux reads `color-scheme` from the XDG desktop portal and watches it; Windows reads and watches the registry; Android through JNI; Apple platforms and the browser through winit |
| Text size and font settings | The portal (GNOME keys) on Wayland, XSETTINGS and `Xft.*` resources on X11, the registry and `SPI_GETFONTSMOOTHING*` on Windows, the system text size on Android and iOS |
| Clipboard | `NSPasteboard`/`UIPasteboard` on Apple platforms; Win32 on Windows; on Linux only the X11 `CLIPBOARD` (through XWayland on Wayland), served by a background thread; text only on Android and in the browser |
| File dialogs | `NSOpenPanel`/`NSSavePanel` on macOS; the common dialogs on a separate thread on Windows; on Linux the portal's `FileChooser`, else `zenity` or `kdialog`. Results come back to the window through the event loop proxy, and the app reads them in a later frame |
| Title bar | On macOS, the buttons of an integrated title bar and what a double click does; on Windows, hit testing of an own title bar's maximize button (for Snap Layouts) and the sizing frame of a window without decorations |
| Other | Precision touchpads on Windows (Direct Manipulation), the application badge (Dock, taskbar overlay icon), screen layout, the local date |

D-Bus on Linux is a minimal client written here (`platform/linux/dbus.rs`): the portal needs only a
few calls and signals, too few for a library.

## Accessibility

While building, widgets push their role, label, states, value and so on onto `Context::access`
(strings go into the shared `strings` buffer, referred to by range). Only while assistive
technology is active does `View::frame` call `Context::accessibility`, through
`accesskit_winit::Adapter::update_if_active`, to build the full AccessKit tree from these records:
a record's parent is its nearest ancestor in the layout tree with a record; content under a modal
dialog is hidden; roles that speak for their children, such as buttons, do not expose them.

Actions from assistive technology (click, focus, set value, step) are queued in `access_requests`
and performed one per pass.

Integration tests use this tree too: the test driver finds widgets by role and label and clicks
their center.

## Companion crates

- **`cpui-desktop`**: on Unix, a lock file and a Unix domain socket (in a private
  `XDG_RUNTIME_DIR`, else a temporary directory with mode 0700); on Windows, a named pipe per user
  that rejects remote clients; on mobile and in the browser, always held. A later launch sends its
  working directory and arguments in a length-prefixed format of its own and exits once
  acknowledged. In the running instance a background thread receives them and wakes the app
  through a `cpui::Waker`; the app takes them in `App::update`.
- **`cpui-notify`**: `UNUserNotificationCenter` on Apple platforms (inside an app bundle), WinRT
  toasts on Windows (with a registered AUMID), `org.freedesktop.Notifications` through zbus on
  Linux. Every click goes through one shared queue that wakes the `Waker`; the app takes them with
  `clicked()`.
- **`cpui-icons`**: icons are plain geometry; the `icons!` macro generates `IconName` with keywords
  and categories. The `std` feature only adds SVG output. `cpui` draws them as strokes, snapped to
  the pixel grid.

## Tests and tools

- **Unit tests** sit next to their module in `module/tests.rs`.
- **Behavior tests** are in `crates/cpui/tests/integration/`, built as one test program. The
  `Driver` in `common.rs` runs an application offscreen with `Offscreen` and `Context` (with
  transitions off), finds widgets through the accessibility tree, and clicks, presses keys and
  types by writing `ctx.input`.
- **Tests that change process-wide state** are files of their own: `tests/i18n.rs` (translations
  are process-wide) and `tests/zero_alloc.rs` (a counting allocator asserts that a settled frame
  allocates nothing).
- **Documentation examples** all run as tests: interface examples run offscreen for two frames
  with `cpui::doctest::show`, and the guides in `docs/` compile as doc tests through the `guides`
  module of `lib.rs`, with `include_str!`.
- For drawing and layout changes, run `cargo run -p cpui-snapshots` and look at the images; for
  code that runs every frame, run `cpui-bench`. The full list of checks is in the
  [contributing guide](../.github/CONTRIBUTING.md); the `Makefile` has the common entry points.

## Conventions to keep when changing code

- **A settled frame allocates nothing.** Per-frame collections live in `Context` and are cleared
  and reused each frame; text goes into the reused `strings` buffer and is referred to by
  `Range<u32>`; hashing uses `FxHasher`, which does not allocate. Treat new per-frame data the same
  way; `tests/zero_alloc.rs` catches violations.
- **Node indexes line up.** `Context::elements`, `clips`, `layers`, `opacities`, `paints` and
  others correspond one to one with `tree.nodes`. Add nodes only through `Ui::open` / `Ui::leaf`.
- **Building may repeat.** `App::ui` can run several times in a frame. Requests with effects
  (opening a window, copying, the title and so on) are only recorded in `Context` and sent once,
  through `FrameOutput`, at the end of the frame, and only when they change (as `Shown` does).
- **Declaring keeps state.** State kept by `Id` is dropped at the end of the first frame that does
  not declare it; add a new state map to the cleanup in `after_layout`.
- **What is painted must compare.** Everything that affects pixels must enter the hash of `Paint`
  (`context/damage.rs`), or a change to it is not redrawn.
- **Scrolling is by whole physical pixels**, so scrolled pixels can be moved and clips move with
  content by whole pixels.
- **`unsafe` is denied by default.** A platform module that needs it allows it at the top with
  `#![allow(unsafe_code)]` and a reason, and every `unsafe` block has a `// SAFETY:` comment.
- **Dependencies cost.** Executable size is a budget: a new dependency needs a reason, and versions
  are declared once in `[workspace.dependencies]` in the root `Cargo.toml`.
