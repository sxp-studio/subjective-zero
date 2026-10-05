# Graph & Nodes

**Packages: SZCore (model) · SZRuntime (execution) · SZUI (editor).** This defines what a node
*is* on disk, the typed I/O contract and its UI, the two kinds of connections, and how split/
merge act on the graph.

## On-disk layout

State is portable JSON; node source is isolated per node so it's independently inspectable and
hot-reloadable.

```
MyProject.subz/
├─ project.json            // App/Project/Graph: nodes (by id), connections, viewport, target (+ web) - see STATE.md
├─ nodes/
│  ├─ n1/
│  │  ├─ node-contract.json
│  │  ├─ Node.swift          // the Mac source; Node.js sits beside it once built for the browser
│  │  └─ Card.swift          // optional: the node's controls (see below); Mac projects only
│  └─ n2/
│     ├─ node-contract.json
│     └─ Node.swift
├─ transcripts/            // chat transcript sidecars, one per scope (director.json / <node-id>.json) - see STATE.md
├─ attachments/            // durable chat-attachment copies (<attachment-id>/<filename>)
├─ media/                  // files a file-picker port points at (<uuid>/<filename>)
└─ .staging/               // staged agent/build writes, promoted on success (see STATE.md)
```

`project.json` references nodes by id and owns the connection list. Each node folder owns its
contract + source (+ an optional `Card.swift`). This "per-node `Node.swift` + `node-contract.json`"
shape keeps each node a self-contained, inspectable unit on disk.

**Targets.** `project.json` carries `target`, `native` or `web`; a file without the key is a Mac
project. A Mac project runs each node's `Node.swift`, compiled and rendered with Metal; a web
project runs its `Node.js`, an ES module drawn with three.js in a browser page, and its `web` block
pins the three.js version the nodes were written against (`SZProjectWeb.currentThreeVersion` is
what a new project gets; an existing project keeps its own). The contract, the port audit and the
accessor names are the same for both; only the source file and the runtime differ
([RUNTIME.md](RUNTIME.md#web-runtime)). A change to frame semantics or to the node kit lands on both
sides in the same change ([two backends, one contract](RUNTIME.md#two-backends-one-contract)).

**One source per platform, side by side.** A node folder keeps `Node.swift` beside `Node.js`, and
the target is switched in place from Settings ▸ Target Platform ([UI.md](UI.md#settings)): the
other platform's file stays where it is, so switching back needs nothing once both exist.
`SZNode.builtForTarget` says whether the folder has the active platform's file. It
is ephemeral, never written to `project.json`: read from disk at load
(`SZProjectIO.reconcileRebuildFlags`), after a promote and after a switch
(`SZHost.refreshTargetBuilds`). A built node without that file has the rebuild reason
`notBuiltForTarget`, wears the pill "Not built for this platform", counts as work for any run, and
is left out of the render graph: `SZGraph.renderable` keeps only the generated nodes built for the
target, the connections among them, and the endpoint if its node is one, so a missing file never
fails a load. `SZNode.libraryID` (with `librarySource`), persisted in `project.json`, records which
library node a placed node came from, so a switch copies the library's twin for the new platform
without an agent. Every other node goes to a conversion run: its coding agent is handed the other platform's source as a
reference, translates it first, regenerates from the prompt if a translation cannot work, and
answers `needsInput` with a reason when the platform cannot do it at all
([AGENT_GRAPHS.md](AGENT_GRAPHS.md)).

**A picked file is copied in.** Choosing or dropping a file for a `filePicker` port brings it into
`media/<uuid>/`, and the port stores the bundle-relative path (`media/<uuid>/IMG_2479.MOV`) rather
than wherever the file happened to live. That is what makes a `.subz` work on another machine, or
after being moved. The copy is a clone on APFS, so it is instant and costs no extra space on the
same disk; it happens off the main thread, and the node renders the original file until it lands.

**The rule for reading one** (`SZProjectMedia`): a file-picker value that is not absolute resolves
against the bundle; an absolute one is used as itself. The second branch is not a compatibility
shim - it is what lets a project written before this keep rendering, with no fixup pass. Resolution
happens where the runtime loads a graph, so `ctx.inputString` always hands a node a real absolute
path and node code never knows about any of it. Deleting a node leaves its media behind, like the
node's own folder; both are collected when the checkpoint layer ships.

## Node kinds

- **Prompt node (pre-gen):** an intent in natural language. Usually no typed ports yet (a
  wire-spawned node carries its one seeded port); shows its prompt and a pending state. This is
  what the user draws first.
- **Generated node (post-gen):** has a real contract (typed I/O), a title, and an SF Symbol.
  Produced by a coding agent. Its UI is a pure function of its contract.

A prompt node becomes a generated node when a coding agent writes its contract + source; the
node id is stable across that transition.

## Node contract (`node-contract.json`)

The contract is the single source of truth for a node's UI and for the runtime's I/O
enforcement. Illustrative shape:

```json
{
  "title": "Make Grayscale",
  "sfSymbol": "circle.lefthalf.filled",
  "summary": "Converts an input texture to luminance grayscale.",
  "inputs": [
    { "name": "input",  "type": "texture" },
    { "name": "amount", "type": "float", "ui": { "kind": "slider", "min": 0, "max": 1, "step": 0.01 }, "default": { "type": "float", "value": 1.0 } }
  ],
  "outputs": [
    { "name": "output", "type": "texture", "display": true }
  ]
}
```

- `title` + `sfSymbol` drive the node header in the editor.
- `inputs`/`outputs` declare typed ports; the runtime enforces that the node reads/writes only
  these ([RUNTIME.md](RUNTIME.md)).
- `display: true` on a texture output marks it as the current render endpoint candidate.
- **`ui`** is an object `{ "kind", "min"?, "max"?, "step"?, "fileTypes"? }` - `kind` ∈ `slider · field · colorWell · toggle · dropdown · filePicker`. `fileTypes` belongs to `filePicker` alone: the filename extensions the port accepts, lowercased and without a dot (`["mlpackage", "mlmodelc"]`). Declaring them does two things - the chooser offers only those files, and the host can say "that is a `.mlmodel`, this port takes `.mlpackage`" instead of the node quietly rendering black. One of them may name a *package* (a folder the Finder shows as one file); the match is on the extension, so it works whether or not anything on this Mac has registered that type. Leaving `fileTypes` out means any file. **`default`** is a *tagged* object `{ "type", "value" }` matching the port's type (e.g. `{"type":"float","value":1.0}`, `{"type":"colorRGB","value":[1,0,0]}`, `{"type":"enum","value":"warm"}`) - never a bare value. An `enum` also carries `options` as positional pairs `[["Label","value"], …]`. The complete per-type table (every `default`/`ui`/runtime read) is the canonical `node-contract` agent doc (`agent_docs_read`), kept in sync with `SZContract.swift`.

- **`card`** (optional) tells the host about the node's controls (`Card.swift`): see
  [Controls](#controls-cardswift).

## Controller nodes and derived bindings

A **binding source** is any node whose contract declares a string `mappings` input and a string
`lastKey` output (`SZNodeContract.isBindingSource`) — the shipped ones are `midi.macos` (USB MIDI CC)
and `osc-input` (OSC over wifi). Its `mappings` default is a JSON array of rows
`{"key", "port", "min", "max", "label"}`: `key` is the controller's own wire identity (MIDI
`"ch1/cc7"`, OSC `"/1/fader1"`), opaque to the host; each row is a float output named `port` on the
node INSTANCE's contract, emitting the control pre-scaled `min…max`. Node code is table-generic, so a
binding is pure graph state — `SZStore.commitDerivedBinding` / `removeDerivedBinding` update the
table default + the instance output + (optionally) a data edge in ONE transaction and deliberately do
not raise a rebuild. **Learn** reads the node's `lastEvent` (`[seq, value01]`) + `lastKey` outputs
(ABI v8 string channel) at ~30 Hz (`SZBindingLearnController`), elects the control the user moved
(`SZBindingLearnModel`: the control already moving at arm time is excluded until it settles), and
commits through `SZHost.commitBinding` — reached by the `binding_*` MCP tools and by the controller
card's `learn_arm` / `learn_commit` / `remove_binding` verbs.

## Controls (`Card.swift`)

A generated node MAY ship **controls**: a SwiftUI view, compiled at runtime like `Node.swift` and
shown in a panel of its own, the node's [Controls panel](UI.md#controls-panel). They are for
interactions the rows can't express, such as dragging corner handles over the output (the built-in
`corner-pin`), an XY pad or a curve. They are never for restyling a slider. They live in a panel
because a card is small and is itself dragged, so a handle inside it fights the node.

- **The node card is unchanged by them.** It stays generated from the contract: header, preview,
  rows. Inputs the controls own (`card.plumbing`) get no row; they stay wirable, and a wire into
  one lands on the left edge of the card's body.
- **The `card` block** in the contract is `{ "backdrop"?, "overscan"?, "plumbing"? }`. `backdrop`
  names the texture output drawn live under the controls. `overscan` leaves room around that
  picture, as a fraction of its size per side, so a handle can be dragged past the frame
  (corner-pin uses 0.25).
- **Data flow:** the controls read a snapshot of their node (contract, input values, wired inputs,
  render size, panel size, where the picture sits) and a lossy ~30 Hz stream of its float outputs.
  They write through two verbs: `live` on every drag tick (not saved) and `commit` on release
  (saved). Both land on the path a slider drag uses. Controls never see the graph, other nodes or
  Metal.
- **Build:** every node with a `Card.swift` is compiled when the project loads, so its panel opens
  without waiting. Saving the file hot-reloads it; a compile error keeps the last good build
  mounted and shows a warning chip.
- **Who writes it:** the user (right-click → **New Controls…** scaffolds a starter, opens the panel
  and the file) or an agent (`agent_write_node_staged { card }`, compile-checked with the node; the
  first one promoted opens the panel). Agents know the file as the node's "custom card" and are
  told it is off by default: only when the user asks for custom UI or no row can express the
  interaction. Their authoring reference is the `card-abi` agent doc; the runtime side is
  [RUNTIME.md](RUNTIME.md#controls).
- **A copy keeps its own file.** `Card.swift` is copied into the project when a library node is
  placed, so a node placed earlier keeps the controls it was placed with.
- **What is not in the graph:** which panels are open. That is per-machine app state, like the
  rest of the layout.

## I/O types and their UI

When an input is **unconnected** and its type has a compatible control, the editor shows that
control with a default value and sends edits to the node's runtime value.

| Type | UI when unconnected |
|---|---|
| `float` | text field, or slider (`min`, `max`, `step`) |
| `float2` / `float3` / `float4` | one text field per component |
| `float3x3` / `float4x4` | matrix of text fields (no default control beyond fields) |
| `colorRGB` / `colorRGBA` | color well (picker); convertible to/from `float3`/`float4` |
| `texture` (`MTLTexture`) | no inline control (must be connected, or sourced by a node) |
| `bool` | toggle |
| `enum` (string options, e.g. `["a","b"]`) | dropdown |
| `string` | text field, **or file picker** when the node marks it as a path (`ui.kind = filePicker`; the file is copied into the project and the port stores a bundle-relative path, but the node is still handed an absolute one) |
| `event` | no control; fires only when an upstream node triggers it |

Outputs use the same type set. **Texture outputs** additionally show a **display** icon: toggle
it to push that texture to the viewport. By default agents set `display` on the node most likely
to be the final output, but the user can toggle any texture output to preview it instead.

> **Why these types.** Colors (`colorRGB/RGBA`) stay distinct from `float3/4` because of their
> color-well UI and alpha-default conversion. A file path is just a `string` carrying a
> **file-picker** UI hint - there is no separate `file` type, which means one fewer runtime type
> and no lost capability. Numeric widening/narrowing and color↔float conversions are supported.

## Connections: flow vs data

Two distinct edge types - they are *not* always the same, and conflating them is a mistake
worth avoiding:

- **Flow** - drawing intent. Expresses "this leads to that" while the user drafts before contracts
  exist; it orders nothing at runtime and schedules nothing - the scheduler orders execution by
  **data** edges only (see [AGENT_ORCHESTRATION.md](AGENT_ORCHESTRATION.md)).
  - *Consumed as the pre-contract topology signal:* the procedural strategy drafts a contract-less
    drawn node's texture I/O from its flow edges (`SZGraph.draftContractsFromFlow`, contract-first
    authorship), and the LLM Director Agent reads flow as its who-feeds-whom signal on a
    not-yet-contracted graph. Laying the data edge along a flow arrow realizes and clears it.
- **Data** - a typed value flowing from a specific output port to a specific input port of a
  compatible type. This is what the runtime actually reads at execution time.

A data connection is only valid between **type-compatible** ports. The graph is a **strict DAG**;
frame feedback is expressed with the explicit **feedback node**, never a cycle
([RUNTIME.md](RUNTIME.md)).

Dropping a fresh data wire on empty canvas spawns a prompt node whose contract is pre-seeded with
one port of the dragged port's type (named `input`/`output` per the draft convention), so the data
edge lands typed and legal; the edge stays runtime-inert until the node is implemented (the
renderable subgraph only includes edges between generated nodes). Drafting never rewrites an
existing contract, but it does realize flow arrows into an already-contracted prompt node's unwired
texture inputs - and any arrow it can't realize (cycle, or no compatible texture port) is left as
visible intent and narrated, never silently dropped.

## Lifecycle

1. User adds a **prompt node** (flow-connected to neighbors).
2. Director Agent assigns a **coding agent**, which drafts `node-contract.json` (→ `ui_update_node`, UI
   reflows) and `Node.swift` (staged).
3. Runtime compiles + hot-reloads; node becomes **generated** and starts executing. The promote
   records a **build stamp** (the port surface + prompt the compile consumed); a built node reads
   *needs rebuild* only by derivation from it - `contractChanged` (surface off the stamp),
   `intentChanged` (prompt off the stamp) - or from the port audit (`sourceMismatch`: `Node.swift`
   names a port the contract doesn't declare, names a declared one off the wrong channel, or owns a
   live AV resource with no `setPaused`; never `ui`/defaults/formatting) - or from disk
   (`notBuiltForTarget`: no source file for the active platform, see Targets above). Nothing is
   latched: the next promote re-stamps and re-audits. Stamps are kept per platform
   (`SZNode.buildStamps`): a rebuild on this Mac moves the Mac stamp only, so the browser file is
   then behind the contract (`isStale(for:)`), the Target Platform pane says NEEDS BUILD for it, and
   the next switch converts it.
4. User iterates: edit defaults, draw data connections, chat with the node's agent, or split/merge.

## Copies and lineage

A node placed from a library or duplicated on the canvas is a **copy**: its own folder, source and
values, no link back. It keeps where it came from, in `project.json`: `libraryID` + `librarySource`
(the entry it was placed from; nil source is the built-in library, `"mine"` the user's own; a save
stamps these too), `copiedFrom` (the node it was duplicated from), and `copiedHash` (the source as
copied, so the live file tells an untouched copy from an edited one).

The rest is derived: nodes sharing a library entry, or the same first node in their `copiedFrom`
chain, are copies of each other; a copy is **in sync** while its source still hashes to
`copiedHash`. Agents read `origin`, `originChanged` and `copies` on `agent_read_node`, and the
Director's graph summary says `copy of "gaussian-blur" (2 other copies)`. **Apply to N Copies** (a
node's menu, `ui_apply_to_copies`) carries one copy's source, ports and card to its in-sync
siblings, keeping each one's own input values and leaving changed siblings alone. It writes the
current platform's file only; the other platform's build turns stale and a target switch regenerates
it. A sibling held by a run is refused until the run settles ([MCP.md](MCP.md)).

## Split / merge as graph transactions

Both are **host-owned, atomic transactions** ([STATE.md](STATE.md)); V1 is user-initiated.

- **Split** one node → a pipeline. The host adds the new nodes, drafts their contracts, and
  **rewires** connections: external inputs feed the first piece, the last piece feeds external
  outputs, and the pieces are data-connected in between. Affected pieces are then implemented by
  coding agents.
  - *Example:* "Make the MacBook camera grayscale" → **MacBook Camera** (`output: texture`) →
    **Make Grayscale** (`input: texture` → `output: texture`).
- **Merge** adjacent nodes → one node. The host removes the constituents, creates the merged
  node, and rewires external connections to it; a coding agent implements the merged node.

**Contract reconciliation:** after a split/merge, the host computes the new boundary contracts
(what the pieces must expose so external connections stay valid) and hands those to the coding
agents as the API contract to implement against. External type-compatibility is preserved by
construction so the rest of the graph keeps working.

## Test scenarios

- A prompt node with no contract renders as pending; adding a contract reflows it to typed ports.
- An unconnected `float` input shows a slider and feeds its default into `update()`.
- Splitting a single grayscale-camera node yields two type-compatible, data-connected nodes whose
  external wiring matches the original; one undo restores the original.
- Toggling `display` on a different texture output redirects the viewport without rebuilding.
