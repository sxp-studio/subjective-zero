# node-contract.json — the node contract schema

The contract is the **single source of truth** for a node's UI controls and the runtime's typed I/O.
You submit it as the `contract` object to `agent_write_node_staged`. Get it wrong and the compile step
rejects it (`{ok:false, errors}`) — it is never silently dropped.

## Top-level shape

```json
{
  "title":   "Plasma",
  "sfSymbol": "waveform.path",
  "summary": "One line describing what the node does.",
  "inputs":  [ <port>, ... ],
  "outputs": [ <port>, ... ],
  "permissions": [ "camera" ],       // optional; omit if none. Valid values: "camera", "microphone", "screenRecording".
  "card": { "backdrop": "output" }   // optional; ONLY if the node ships a Card.swift
}
```

`card` (all fields optional) tells the host about the node's custom card, which is shown in the node's
Controls panel: `backdrop` = a texture OUTPUT drawn live under the card, `overscan` = room left around that picture
(a fraction of its size per side, for handles dragged past the frame), `plumbing` = inputs the card
owns (they get no generated row on the node card). Omit the block entirely for a node without a `Card.swift`. See `agent_docs_read { "topic": "card-abi" }`.

## A port

```json
{
  "name": "amount",
  "type": "float",
  "ui":   { "kind": "slider", "min": 0, "max": 1, "step": 0.01 },   // inputs only; optional
  "default": { "type": "float", "value": 0.5 },                     // inputs only; optional
  "display": true,                                                  // texture OUTPUTS only — render-endpoint candidate
  "options": [ ["Add","add"], ["Screen","screen"] ]                // enum inputs only (see below)
}
```

- **`name`** is the user-facing card label AND the key the node reads/writes by — name it for what the
  port carries (`frequencyBuckets`, `tintColor`, `base`/`overlay`), never a generic `input2`. Plain
  `input`/`output` is fine only for a single-texture pass-through.
- **`type`** ∈ `texture · floatArray · float · float2 · float3 · float4 · float3x3 · float4x4 · colorRGB · colorRGBA · bool · enum · string · event`.
- **`ui`** is an **OBJECT**, never a string. `kind` ∈ `slider · field · colorWell · toggle · dropdown · filePicker` — **there is no `knob`**. `min` / `max` / `step` live **inside `ui`**, and only make sense for numeric kinds. `fileTypes` lives there too, for `filePicker` alone: the filename extensions the port accepts, lowercased, no dot — `"ui": {"kind":"filePicker","fileTypes":["mlpackage","mlmodelc"]}`. **Declare them whenever you know them.** They drive the chooser, they let a *package* (a folder macOS shows as one file, like `.mlpackage`) be picked at all, and they let the host tell the user "that is a `.mlmodel`, this port takes `.mlpackage`" instead of your node quietly rendering black. Leaving `fileTypes` out means any file.
- **`default`** (JSON key `"default"`) is a **tagged OBJECT** `{ "type", "value" }`, matching the port's type:
  - `float` → `{"type":"float","value":0.5}`; `bool` → `{"type":"bool","value":true}`
  - vectors / colors / matrices → a flat array: `{"type":"colorRGB","value":[1,0,0]}` (counts: float2→2 … float4x4→16, colorRGBA→4)
  - `enum` / `string` → `{"type":"enum","value":"add"}` / `{"type":"string","value":"hi"}`
  - `texture` has **no** by-value default.
- **`display`**: set `true` on the ONE texture output that feeds the viewport.
- **Non-texture outputs** (a `float`/vector analysis result, etc.) are declarable on `outputs` with their
  real type, exactly like inputs. When connected by a `.data` edge, the value **flows to the downstream
  node's input**: the producer emits it each frame with `ctx.setOutputFloats("port", values)` and the
  consumer reads it via `ctx.inputFloats` / `inputFloat` — see `node-abi` for the runtime side. (Covers the
  float family — `float·float2–4·colorRGB/RGBA·float3x3/4x4·bool`; an `enum`/`string` output is emitted
  with `ctx.setOutputString` and read downstream with `inputString`. Emit a `texture` for anything that
  must be **displayed** in the viewport.)
- **`floatArray`** carries a **variable-length** `[Float]` (audio PCM samples, an FFT spectrum, any series
  bigger than `float4x4`) over that same connected value channel. Like `texture` it is **connection-only**
  (no by-value `default`): the producer emits it with `ctx.setOutputFloats("port", array)` and the consumer
  reads it with `ctx.inputFloatArray("port")`. Use it for the capture→analysis seam (a microphone node's
  samples, an FFT node's magnitudes); use named `float` outputs for a handful of scalars (e.g. 10 frequency
  buckets).
- **`options`** (enum only): a list of **positional pairs** `["label","value"]` — `label` is shown in the dropdown, `value` is what the node switches on. A *dynamic* enum (e.g. a camera list) omits `options` and supplies them at runtime instead.

## Every supported type — `default` shape · typical `ui.kind` · how the node reads it

| `type` | example `default` (the whole `{type,value}` object) | typical `ui.kind` | read LIVE in `update(ctx)` |
|---|---|---|---|
| `float`     | `{"type":"float","value":0.5}`                       | `slider` / `field` | `ctx.inputFloat("name")` |
| `float2`    | `{"type":"float2","value":[0,0]}`                    | `field` | `ctx.inputFloats("name")` (2) |
| `float3`    | `{"type":"float3","value":[0,0,0]}`                  | `field` | `ctx.inputFloats("name")` (3) |
| `float4`    | `{"type":"float4","value":[0,0,0,0]}`                | `field` | `ctx.inputFloats("name")` (4) |
| `float3x3`  | `{"type":"float3x3","value":[1,0,0, 0,1,0, 0,0,1]}`  | `field` | `ctx.inputFloats("name")` (9) |
| `float4x4`  | `{"type":"float4x4","value":[…16…]}`                 | `field` | `ctx.inputFloats("name")` (16) |
| `colorRGB`  | `{"type":"colorRGB","value":[1,0,0]}`               | `colorWell` | `ctx.inputFloats("name")` (3) |
| `colorRGBA` | `{"type":"colorRGBA","value":[1,0,0,1]}`            | `colorWell` | `ctx.inputFloats("name")` (4) |
| `bool`      | `{"type":"bool","value":true}`                      | `toggle` | `ctx.inputBool("name")` |
| `enum`      | `{"type":"enum","value":"warm"}` + an `options` list | `dropdown` | `ctx.inputString("name")` (the chosen `value`) — emit with `ctx.setOutputString` |
| `string`    | `{"type":"string","value":"hi"}`                    | `field`, or `filePicker` for a path | `ctx.inputString("name")` — emit with `ctx.setOutputString` |
| `texture`   | — (no by-value default)                              | — | `ctx.inputTexture` / `ctx.outputTexture` (by id; input may be nil before a frame) |
| `floatArray`| — (no by-value default)                              | — | `ctx.inputFloatArray("name")` (connected; any length) — emit with `ctx.setOutputFloats("name", array)` |
| `event`     | — (no by-value default)                              | — | declared for the UI; **not delivered to the node yet** |

Notes: `min`/`max`/`step` (inside `ui`) only apply to `slider`/numeric kinds. `colorRGB/RGBA` are distinct
from `float3/4` purely by their color-well UI. **Never hardcode an input you declared** — read it live each
frame, or the user's control is a dead knob. Full runtime ABI: `agent_docs_read { "topic": "node-abi" }`.

**A `filePicker` port and the file it names.** The picked file is copied INTO the project, and the
contract stores a path relative to it (`media/<uuid>/IMG_2479.MOV`) so the project still works on
another machine. None of that changes your code: `ctx.inputString` hands you an **absolute** path,
every frame, exactly as before. Open it with `URL(fileURLWithPath:)` and never build a path yourself.
The default you write is a value, not a promise the file exists — if it cannot be read, the host says
so on the node, and `agent_read_node` reports it as `inputFileErrors`. To check a path before you
rely on it, use `agent_check_path`. That check is from outside, though: a file that is present,
readable and of the right kind can still be refused by the loader you hand it to, and only your code
sees that. Say so with `ctx.reportError` (see `agent_docs_read { "topic": "node-abi" }`); it reaches
`agent_read_node` as `nodeError`.

## What a promote keeps — the live contract merges with yours

`agent_compile_node` never replaces the live contract with yours; it **merges per port, by name**. A port that
is already live keeps its live `type`, `ui` and current `default` (that default is the user's slider value);
ports you add are appended; ports you omit are kept (removing a port is `ui_edit_ports`' job). So declare a
sensible `ui`/`default` for every scalar you add, and never worry about matching a range you were not shown —
you cannot overwrite the user's.

The same rule holds for `ui_edit_ports`: re-declaring a port rewrites its declaration and keeps the value the
port already holds, so widening a slider or adding an option never resets the render. Only
`ui_set_input_default` changes a value, and only a retype (or withdrawing an `enum` option that is in use)
drops one.

## What makes a built node "outdated" — the port audit and the build stamp

A built node reads **outdated / needs rebuild** for exactly one of three reasons — none of them authored state
you can edit. The two stamp comparisons are derived every read; the audit fault is a flag the host recomputes
from the live source at load, after every promote, after a hot reload and after a port edit.

- **`sourceMismatch`** — the port audit found a fault in `Node.swift`. Exactly two things raise it, and the
  `rebuildDetail` line says which: (a) the code reads or writes a port **name** the contract does not declare
  (`ctx.inputFloat("scale")` with no input `scale`; `ctx.setOutputFloat("level", …)` with no output `level`) —
  the audit compares the names your code passes to the `ctx` accessors against the names the contract declares,
  per direction, and looks at nothing else about them; (b) the node constructs a live AV resource (`AVPlayer`,
  `AVCaptureSession`, `AVAudioEngine`) without a `func setPaused(` to stop it, so a paused graph would keep
  playing. Nothing else is involved either way: `ui` ranges, `default` values, port order, `title`/`summary`,
  JSON formatting and byte-identical files can never cause or clear a mismatch. The same audit gates
  `agent_compile_node`: while it errors nothing is promoted and the reply quotes the offending lines
  (`{ok:false, errors}`); a declared port the code never touches is only a warning. A clean promote clears the
  state — there is nothing to reset and no point re-emitting an unchanged file.
- **`contractChanged`** — the contract's port surface (direction · name · type of every port) differs from the
  one the last promote compiled against (the build stamp). Benign: the node keeps rendering and the new ports
  are inert until you implement them. Cleared by a promote (the stamp is rewritten from what the compile saw)
  or by the surface moving back.
- **`intentChanged`** — the node's `prompt` differs from the brief its build was written to. Benign; cleared by
  a promote against the current prompt.

The audit fault outranks the two stamp comparisons. `agent_read_node` / `agent_read_graph` report the reason as
`rebuildReason` and, when there is one, the audit's lines (or the surface diff) as `rebuildDetail` — read those
instead of theorizing about the files. A mismatch is fixed by whatever that detail names: reconcile the port
name (declare the port the code needs, or drop that read/write — whichever keeps the node's behavior), or add
the missing `setPaused`. Then re-stage and compile.
