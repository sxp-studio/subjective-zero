# Runtime

**Package: SZRuntime.** A lightweight rendering engine. It owns Metal and all GPU resources,
compiles and hot-reloads node modules, and schedules + executes the graph each frame. Kept
deliberately lean and **general** - a node graph is a structured sequence of compute, **not a
pure VFX texture-filter pipeline**. This is the Mac project's runtime; a web project runs in a
browser page instead ([Web runtime](#web-runtime) below).

## Host responsibilities

SZRuntime owns the things nodes must not own:

- **Metal device & command queue.** One `MTLDevice` and command queue for the app.
- **Resource allocation.** All `MTLBuffer`/`MTLTexture` allocation goes through the runtime's
  **asset manager**. Output textures live there and are referenced by id, so the UI can display
  them and downstream nodes can read them.
- **Viewport context.** Resolution, pixel format, the current drawable, time/frame.
- **Permissions.** Camera, microphone, etc. - requested and held by the runtime, surfaced to UI.
- **Build & hot reload.** swiftc compilation of node source and safe module swapping.
- **Scheduling & execution.** Topologically order the DAG and run nodes per frame; handle
  per-node failure without taking down the graph.

Nodes never create a device/queue or allocate raw GPU memory themselves - they request resources
from the context.

## Scope: primitives only - capabilities live in nodes

The runtime is deliberately **small** and stays that way. Its context exposes a fixed, minimal set of
primitives - **drawable, pixel format, device + per-frame command buffer (including pinning an object
to the frame's GPU lifetime, `holdUntilFrameCompletes`), viewport size, time/frame, and texture/buffer
allocation** - and nothing more. That is the ceiling.

**No speculative capabilities are baked into the runtime.** There is no generic "video texture", media
pipeline, audio engine, or effect framework inside SZRuntime. Anything domain-specific is a **node** -
ideally one adapted from the [node library](NODE_LIBRARY.md), not a runtime feature:

- The **camera** is a *library node* (`camera.macos`), not a runtime capability. The host grants the
  camera permission and provides the capture lifecycle the node needs; the runtime just hands the node
  a texture to fill. Image/file/video sources are nodes too.
- This is what keeps the runtime general (a node graph is a structured sequence of compute, not a fixed
  VFX filter chain) **and** small enough to stay correct. When in doubt, push capability into a node.

## Node module shape

A node is a `Node.swift` compiled into an isolated module plus its `node-contract.json`
([GRAPH_AND_NODES.md](GRAPH_AND_NODES.md)). The Swift entry points are intentionally tiny so hot
reload is reliable and the contract between host and node is stable:

```swift
// Illustrative - the exact ABI is host-owned and stable across nodes.
protocol SZNode {
    init()
    func setup(_ context: SZSetupContext)      // called on (re)load / when the compiler changes things
    func update(_ context: SZFrameContext)     // called once per frame
    func teardown()                            // called on reload / removal
    func setPaused(_ paused: Bool)             // optional (v7): the runtime paused / resumed
}
// ctx.reportError("…")  - (v9) why this node produced nothing; see the threading contract below
```

- **`setup()` / `teardown()`** bracket a module's life. They run on hot reload and whenever the
  graph compiler changes things (e.g. contract change, rewire).
- **`update(context)`** runs once per frame with the runtime context.
- **`setPaused(_:)`** carries the one transport event `update()` cannot: pause stops the schedule,
  so there is no frame in which to notice it. A resource running on its own (`AVPlayer`, capture session,
  audio engine) stops here, or a paused graph keeps playing audio over a frozen picture. Everything else
  stays in `update()` - a *rewind* needs no callback because `resetTimeline` renders a frame even while
  paused, which is how `video-file` catches it (a backward `ctx.time`). Named to mirror the host's own
  `SZRuntime.setPaused` that triggers it, so the flag never has to be inverted on the way across - the one
  mistake that would matter here, since node sources are agent-written and an inverted branch fails
  silently in the leaking direction. The runtime asserts it after `activate()` too, so a node set up or
  hot-reloaded while paused can't come up running. Called under the engine lock, serialized against
  frames - don't block.
  Frames also stop, with no signal, when nothing needs them (no viewport can show and no node-editor
  thumbnail is watched): the host's render drive (below) idles the loop - a node must not treat "no
  `update()` for a while" as anything but that.
- The **exported ABI is host-owned and stable** - node source is generated/regenerated freely,
  but the shape it must conform to does not drift.

### Threading contract *(behavioral change, 2026-07-03 - pre-dating nodes were authored under a main-thread `update()`)*

The runtime owns **one render loop** on a **dedicated render thread** (`SZRenderLoop`: a run loop
hosting one pacing `CADisplayLink`), not the main thread, so the editor UI can never starve frames.
Viewports don't drive it - they are *surfaces* the loop fans each frame out to (the host-designated
driver surface defines the render size and is presented on the loop thread; every other viewport
mirrors on its own queue). *When* the loop runs is one host decision (`SZHost+Viewports`): a visible
viewport's display link paces it; with no viewport showing, the main window's link (capped ~30 Hz)
paces it for the node editor's live thumbnails; with nothing to see it idles.

- **`update()` runs on the render thread**, every frame. Do NOT do blocking work in it (device I/O,
  session reconfiguration, file access) - a blocked `update()` drops viewport frames. Kick slow
  work to the node's own queue and hand results across with a thread-safe latest-value buffer
  (e.g. a lock-free triple buffer for streaming sources like a camera).
- **Pooled GPU resources are pinned via the ABI, not hand-rolled retention:** anything a pool can
  recycle while the GPU still reads it (a camera frame's `CVMetalTexture`/`CVPixelBuffer`) goes
  through `ctx.holdUntilFrameCompletes(…)` (ABI v6) - the runtime releases it after the frame's
  command buffer executes.
- **Non-texture outputs flow over value channels:** floats/vectors via `ctx.setOutputFloats` (ABI v5),
  `enum`/`string` via `ctx.setOutputString` (ABI v8). The host reads the last encoded frame's values
  (`readOutputFloats` / `readOutputString`) for card telemetry and controller learn.
- **A node says why it produced nothing** with `ctx.reportError("…")` (ABI v9) - the fault nothing outside
  the node can see: a file present, readable and of the declared kind that the loader still refuses, which
  the host's own path check (`SZFileInputAudit` → `SZNode.unreadableInputs`) cannot reach. The message
  describes one frame, so a node re-reports while the fault holds and the first quiet frame clears it; the
  runtime publishes only on a change (`setNodeErrorCallback` → `SZNode.runtimeError`), not per frame.
- **`setup()` / `teardown()` run on the main thread** (load/reload paths), serialized against
  frames - a frame never interleaves a half-swapped graph.
- **`dynamicOptions(for:)` may run CONCURRENTLY with `update()`** (it's called from the UI when a
  dropdown opens, off the render path, because enumerating devices can be slow). It must be safe
  to call while a frame renders: read shared node state through the same thread-safe handoff as
  above, or touch only framework-level state (e.g. an `AVCaptureDevice` discovery).

> **Why a lifecycle, not a flat entry point.** A single flat `render()` entry is simple, but it
> forces nodes to rebuild Metal pipeline state every frame (no pipeline caching). The **minimal
> lifecycle** avoids that: `setup()` builds pipelines / declares persistent resources **once**,
> `update()` runs per frame; `teardown()` is optional (default no-op). This is the smallest shape
> that buys pipeline caching while staying nearly as simple as a flat function.

### Reload-time state

Generated module state **resets across hot reload** in V1 (a node does not magically preserve
in-memory fields when its source is recompiled). Anything that must persist across reloads (e.g.
a feedback texture) is held by the runtime as a declared resource, not as a Swift field - so it
survives recompilation.

## Runtime context

`update()` receives a context that exposes only what a node legitimately needs:

- **Viewport:** resolution, pixel format, current drawable, frame index, time / delta-time.
- **Resources:** request/allocate `MTLTexture`/`MTLBuffer` from the asset manager by declared
  contract id; get the device and a command buffer/encoder for this frame.
- **Inputs:** typed values for each declared input (connected upstream output, or the user's
  default value when unconnected).
- **Outputs:** slots for each declared output the node must fill.

A node reads only its **declared** inputs and writes only its **declared** outputs - the runtime
enforces this against the contract, which keeps scheduling and inspection sound.

## Values & types (general, not VFX-only)

The runtime carries typed values so the graph can do more than image filtering. Built-in types
(mirrored by the contract + UI, see [GRAPH_AND_NODES.md](GRAPH_AND_NODES.md)):

`float` · `float2/3/4` · `float3x3/float4x4` · `texture` (`MTLTexture`) · `bool` · `enum`
(string-based) · `string` · `event` (a trigger; the receiving node gets a callback only when the
upstream node fires).

Textures are the only resource-heavy type and always live in the asset manager. The rest are
small value types passed by the scheduler.

## Scheduling

- The graph is a **strict DAG**. The scheduler topologically sorts nodes and executes them in
  dependency order each frame.
- **Flow vs data** connections are distinguished (see [GRAPH_AND_NODES.md](GRAPH_AND_NODES.md)):
  flow is the user's drawing intent and orders nothing here - the sort runs on **data** edges
  only, which are what carries typed runtime values. They are not always the same edge - preserve
  that distinction.
- **Feedback** (trails, persistence, anything needing last frame's output) is handled by a single
  explicit **feedback node**, not by cycles in the graph. The feedback node holds a
  runtime-owned texture that survives the frame boundary and hot reload. This keeps the scheduler
  a pure DAG and the runtime lean.
- **Render endpoint:** exactly one texture output is marked for display at a time (user-toggleable
  via the display icon). The runtime blits that texture to the viewport drawable.

## Build & hot reload

- Coding agents write `Node.swift` to a **staging** location ([STATE.md](STATE.md)).
- The runtime compiles staged source with **swiftc** into a loadable module, conforming to the
  host ABI.
- On success: `teardown()` the old module (if any), load the new one, `setup()`, resume the
  schedule. On failure: staging is discarded/kept for inspection; the live graph keeps running
  the previous good module; the error is surfaced as status.
- Hot reload is **per node** - recompiling one node does not rebuild the whole graph.
- Built modules are **content-addressed**: an artifact is filed under a per-node build dir by a key
  covering the source, the kit, the product and the machine's toolchain, in
  `~/Library/Caches/SubjectiveZero/NodeBuilds`. An unchanged node is a lookup, so reopening a
  project runs no swiftc at all, and a save that changed nothing does not reload the live module
  (which would restart whatever exclusive device it holds). The module name stays a fresh UUID per
  build on purpose: two nodes authored from identical source must not share mangled type metadata
  while co-resident. A toolchain upgrade changes the key, so everything rebuilds once.
- **Opening a project prepares off the main thread.** `prepareProject` compiles and dlopens the new
  nodes on a detached task under the shared swiftc gate, touching nothing live; `commit` installs
  the result synchronously and atomically, re-deriving the diff against the live graph so a reload
  landing in between cannot corrupt it. The previous project keeps rendering throughout. The
  synchronous `loadProject` stays for incremental edits, which compile at most one node.
- **The compiler is Apple's, and may be absent.** Every compile here runs `xcrun swiftc`, which
  needs the Xcode Command Line Tools (or Xcode). `SZToolchain.availability()` answers whether they
  are present from the filesystem alone, never through a tool shim (a shim on a Mac without the
  tools opens Apple's install dialog). The host probes at launch and refuses a Mac project's builds
  while they are missing ([UI.md](UI.md) has the surfaces); a browser project never needs the
  tools. To keep it that way, release builds ship the agent packs' decision steps **prebuilt**:
  `SubjectiveZero --prebuild-steps <dir>` compiles each shipped `Step.swift` into a universal,
  macOS 15 dylib named by a hash of its source, the step kit, the ABI version and the targets, into
  `Contents/PlugIns`. `SZStepRuntime` maps a bundled artifact whose name matches the scheduled
  source instead of compiling; an edited step misses and compiles as before.

## Controls

The runtime compiles three kinds of plugin with the one toolchain (`SZToolchain`: swiftc → dylib →
ad-hoc codesign, unique module names, `SZMappedDylib` for the dlopen motion) and the same shape -
a **C-flat ABI** across the `dlopen` boundary plus a **kit** (host-owned Swift source compiled INTO
each plugin) that gives the author an ergonomic surface:

```
SZRuntime/Nodes/   SZNodeABI · SZNodeKit · SZLoader        Node.swift  - the render graph
SZRuntime/Steps/   SZStepABI · SZStepKit · SZStepLoader    Step.swift  - agent-graph decision steps
SZRuntime/Cards/   SZCardABI · SZCardKit · SZCardModule    Card.swift  - a node's controls (UI)
```

A card module exports five symbols (`SZCardAPIVersion/Create/View/Update/Destroy`); the host owns a
`SZCardHostRaw` (verbs `live`/`commit`/`call`) and pushes two JSON channels in - `state` (the
node's scoped snapshot) and `telemetry` (its float/floatArray outputs, lossy). The kit's
`SZCardState` is an `ObservableObject` the author's SwiftUI view reads; the entry point is
`enum SZCardMain { static func make(_ state: SZCardState) -> AnyView }`. The app's
`SZCardHostController` mounts one module and one instance per node that has a `Card.swift`, at
project load, and the node's Controls panel shows that instance's view. Cards hot-reload per file like nodes; a red compile keeps
the last good instance mounted (keep-last-good) and surfaces the log. Card and step dylibs are
**never dlclose'd** (Darwin pins Swift metadata); each build is a fresh module, and swiftc
invocations are throttled by one gate shared with steps.

## Web runtime

A web project renders in one WKWebView instead of Metal: `SZApp/Web/SZWebRuntime.swift`, the
second implementation of `SZRenderBackend` (`SZCore/Runtime/SZRenderBackend.swift`), which the
host drives through `host.backend` for both targets. The page files live in
`SubjectiveZero/WebRuntime/` (`index.html`, `transport-wk.js`, `sz-runtime.js`), bundled as a
folder reference and served in-process over `subz://app/...` by `SZWebSchemeHandler`: runtime
files from the bundle, three.js from the library cache, node files from the `.subz`. No socket, no
server.

- **three.js is not vendored.** `SZWebLibraryStore` downloads the project's pinned version once
  from jsDelivr, checks its SHA-256 against a table in the app, and caches it under
  `~/Library/Application Support/SubjectiveZero/web-libraries/three/<version>/`. A version the app
  has no hashes for is refused; bumping the default means adding its hashes there.
- **The page mirrors the Mac scheduler.** Topological order comes from SZCore; one render target
  per `<node>:<port>` at the canvas's pixel size, so the graph fills the tile as on the Mac; data
  edges typed by the source port; the endpoint is blitted to
  the canvas. Nodes are ES modules loaded with `import(url)`; a hot reload bumps `?v=`. Node
  errors come back on the same error channel as ABI v9.
- **The compile gate** is a JavaScriptCore parse (`SZWebNodeCheck`) plus the page importing,
  constructing and running the staged module for a few frames; it waits for the page to come up
  and fails if it does not. Both halves sit behind `SZRenderBackend.checkNodeSource`, as swiftc does
  for a Mac node; `agent_view_frame` is `captureViewport`, a page snapshot ([MCP.md](MCP.md)).
- **Live inputs** are coalesced: the page reads once per frame, so the runtime sends one message
  per run-loop pass with the latest value of every port written since the last one.
- **Node thumbnails** come from `sz-previews.js` (`index.html` only, never the export). The host
  names the watched `<node>:<port>` keys through `SZRenderBackend.setWatchedPreviews`, the same call
  the Metal runtime gets. At most 15 times a second, after present, the page draws every watched
  target into one fixed 1024x576 atlas (rows flipped, swizzled to BGRA in the tile shader), reads it
  back without stalling and POSTs the bytes to `subz://app/previews`, one body per tick, so traffic
  is constant whatever the count. The layout (which key sits where) crosses the script bridge only
  when the set changes. `SZWebPreviewSink` row-copies each tile off the main thread into that key's
  double-buffered IOSurface pair and publishes `SZNodePreviewSurface`s, so the cards never learn
  which renderer drew them.
- **Recording** is the app's recorder fed by the page (`sz-record.js`, `index.html` only). While a
  take rolls the page holds the render size the take asks for (`engine.setRenderSize`, the mirror of
  the Mac's `renderSizeOverride`; `present()` aspect-fits, so a small tile shows a full-size take),
  and after every encode it draws the endpoint cropped into one output-size target with the
  thumbnails' flip-and-BGRA shader, reads it back without stalling (a ring of three buffers) and
  POSTs the raw bytes with the engine time to `subz://app/record`. `SZWebRuntime` hands each body to
  `SZLiveVideoRecorder.appendFrame`, the CPU twin of the Metal tap: the same PTS, decimation, audio
  and finish code writes both kinds of take. The page pre-applies the recorder's decimation rule so a
  30 fps take on a 60 or 120 Hz page posts half the bytes; the recorder re-applies it, so the file is
  the same either way. A stop waits for the page's report of what it sent, then the last bodies,
  then finishes the file. A page that dies mid-take comes back recording the same take (its clock
  restarts at 0, which the recorder takes as a reset); a page that loses its graphics context ends
  the take with what it holds, and the user's stop collects that file. Measured 2026-09-05: 1080p60 and 4K30 both
  deliver every frame with the main thread under 0.1 ms per body.
- **Switching in place.** Settings ▸ Target Platform flips the open project's target and brings the
  renderer up again on the same project through the one prepare-and-mount path a project open uses
  (`SZHost+Backend`): the Metal runtime always gets a prepare and commit (an empty graph for a web
  project), the page is mounted only for a web one, and node errors are heard only from the backend
  that renders now. Each node keeps one source per platform side by side; a node with no file for
  the new platform stays out of the render graph until the conversion run writes one
  ([GRAPH_AND_NODES.md](GRAPH_AND_NODES.md)).
- **What a renderer can do** beyond drawing (record, stream thumbnails, mount cards, clone the
  viewport, read a node's output back, export a web page) is declared once per backend in
  `SZBackendCapabilities`; the host and UI gate on those, never on the project's target. Today's
  web set says yes to recording, thumbnails and export, no to cards, clones and node readback. Also
  not there yet for a web project: the microphone, MIDI, OSC, system-audio and file nodes.

## Two backends, one contract

Both targets are the same app with a different renderer behind `host.backend`. Keep the split
straight:

- **Shared, written once.** The graph model, node contracts and the port audit, topological
  ordering, the by-value channel split (`SZPortType.valueChannel`), project IO and the `.subz`
  layout, the library catalog, the prompts (the ABI doc is picked per target at the one compose
  site, `SZAgentDocs.abiReference(for:)`), the MCP tools, the host's lifecycle through
  `SZRenderBackend` (load, reload, the compile gate, the capture, live inputs, endpoint, pause,
  rewind, the error sink, the thumbnail watch set and sink, the take's start, sound, stop and
  cancel, the capability set), the recorder and writer behind a take (`SZLiveVideoRecorder`,
  `SZVideoWriter`), the new-project flow and the in-place target switch.
- **Mirrored, because the language changes.** The per-frame scheduler (`SZScheduler.encodeFrame` and
  `sz-runtime.js` `encode()`), the record tap (`encodeCapture` on the frame's command buffer and
  `sz-record.js`, which also mirrors the recorder's decimation rule), the render-size hold of a take,
  the node kit surface (`SZNodeKit` and the page `ctx`, same accessor names), the two ABI docs
  (`node-abi.md` and `node-abi-web.md`, same skeleton), and each dual library node's two sources
  (`Node.swift` beside `Node.js`).
- **The rule.** A change to frame semantics (edge routing, seeds, the endpoint, pause, the error
  channel) or to the node kit surface lands in both implementations and both docs in the same
  change. The check is `SZAppTests/SZBackendParityTests`, which renders the same gradient graph on
  both backends and compares the frames.

## Failure handling

- A node that throws/crashes during `update()` is isolated: the runtime marks it failed, skips it
  (passing through or zeroing its declared outputs), and keeps the rest of the graph rendering so
  the user/agent can see and fix it.
- Build, agent, and runtime logs are all available from the app - diagnostics are survival tools,
  not polish.

## Test scenarios

- Compile + load a trivial node, render a solid color to the viewport.
- Hot-reload a node's source while running; old module torn down, new one set up, no flicker of
  the rest of the graph.
- Feedback node accumulates across frames and survives a hot reload of an unrelated node.
- A node that fails to compile leaves the previously running graph intact.
- An `event` input fires a downstream callback exactly once per upstream trigger.
