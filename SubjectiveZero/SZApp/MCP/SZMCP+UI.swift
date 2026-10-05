// SPDX-License-Identifier: AGPL-3.0-only
// The `ui_*` MCP surface — user-equivalent graph edits (docs/MCP.md). These mirror what a user does
// in the Node Editor; both land here so headless agent runs and user actions share one path. The edits
// are thin arg-parsers over the named `SZStore` graph-edit ops (SZStore+GraphEdits.swift) — the same
// ops the SwiftUI editor calls, so user and agent edits ride one tested mutation path. The
// `ui_run` entry point routes to the host orchestrator. (TODO: route the edits through the
// Command/undo engine once undo/checkpoints ship.)
import Foundation
import SZAI
import SZCore
import SZUI   // SZNodeLayout.gridPitch/snapped — agent placement lands on the same grid as human input

extension SZHostBridge {
    nonisolated static var uiToolDefinitions: [[String: Any]] {
        [
            tool("ui_add_prompt_node", "Add a prompt node; returns its id and placed x/y. Omit x/y and pass `after` (the node it takes input from) to land one column right of that node; with neither it lands beside the whole graph. Give x/y only for a spot the user asked for. While snap-to-grid is on, the card's edges snap to the \(Int(SZNodeLayout.gridPitch))pt canvas grid; the echoed x/y center is the applied truth.",
                 properties: [
                    "prompt": ["type": "string", "description": "the node's logic prompt"],
                    "after": ["type": "string", "description": "id of the node this one reads from; the card lands beside it"],
                    "x": ["type": "number"], "y": ["type": "number"],
                 ]),
            tool("ui_add_source_node", "Add media SOURCE nodes reading files from disk — mirrors dragging them onto the canvas. Images become an `image-file` node, videos a `video-file` node, both with `path` pre-set; audio and other types are rejected. Cards stagger down-right from x/y (omit both to land one column left of the graph, where a source belongs) and the LAST takes the viewport, as a drop does. Rejects the whole call if any path is missing or isn't an image/video, so you never get a half-built graph.",
                 properties: [
                    "paths": ["type": "array", "items": ["type": "string"],
                              "description": "absolute paths to image/video files (≥1)"],
                    "x": ["type": "number"], "y": ["type": "number"],
                 ]),
            tool("ui_add_library_node", "Add a library node verbatim (see agent_library_index for ids, e.g. `corner-pin`, `checkerboard`) — mirrors placing one from the Library panel. Copies its Node.swift (and Card.swift, when the node ships controls of its own; open them with ui_set_node_controls) into the project, compiles, and returns the new node id with its `origin`. Pass `source` when the index line names a library. Placement as ui_add_prompt_node: omit x/y and pass `after` to land beside the node it reads from.",
                 properties: [
                    "library": ["type": "string", "description": "the library node id"],
                    "source": ["type": "string", "description": "which library (default: the first that has the id, built in first)"],
                    "after": ["type": "string", "description": "id of the node this one reads from; the card lands beside it"],
                    "x": ["type": "number"], "y": ["type": "number"],
                 ]),
            tool("ui_duplicate_node", "Copy a built node in this project: same code, card, ports and values, placed beside it unless x/y are given. The copy records where it came from, so agent_read_node shows both as copies of each other; returns the new node id with its `origin`.",
                 properties: [
                    "node": ["type": "string", "description": "node id (UUID) to copy"],
                    "x": ["type": "number"], "y": ["type": "number"],
                 ]),
            tool("ui_apply_to_copies", "Copy one node's code onto its copies (nodes placed from the same library entry or duplicated from one another; agent_read_node lists them under `copies`). Each copy keeps its own input values where the port still exists. Without `copies`, every copy still in sync is updated and one changed on its own is skipped and named; name `copies` to include such a node on purpose. Refused whole when a target is being built by another request. Returns {applied, skipped: [{node, reason}]}.",
                 properties: [
                    "node": ["type": "string", "description": "the node whose code to copy from (UUID)"],
                    "copies": ["type": "array", "items": ["type": "string"], "description": "node ids to update (default: every copy still in sync)"],
                 ]),
            tool("ui_save_to_library", "Save a built node into the user's own library (My Library) so it can be added to any project later, from the Library panel or with ui_add_library_node { source: \"mine\" }. A node that came from My Library updates its own entry. Returns {library, id, updated}.",
                 properties: [
                    "node": ["type": "string", "description": "node id (UUID)"],
                    "name": ["type": "string", "description": "the entry's name (default: the node's title)"],
                    "description": ["type": "string", "description": "one line on what it does (default: the node's summary)"],
                    "library": ["type": "string", "description": "which library to save into, from ui_create_library (default: the user's own, My Library)"],
                 ]),
            tool("ui_create_library", "Make a new, empty library the user can save nodes into and publish later. Give it a name, and the author and license if the user says who they are and how their nodes may be used (a library with neither cannot honestly be shared). It appears in the Library panel straight away, and `ui_save_to_library { library }` puts nodes in it. Returns {library, id, folder}.",
                 properties: [
                    "name": ["type": "string", "description": "what the library is called"],
                    "author": ["type": "string", "description": "who made it, a person or a project"],
                    "license": ["type": "string", "description": "an SPDX id like MIT or AGPL-3.0-only"],
                    "description": ["type": "string", "description": "one line on what it is for"],
                    "folder": ["type": "string", "description": "where to put it (default: beside the other libraries)"],
                 ]),
            tool("ui_add_library", "Add a library of nodes so the user can place them: a link to a repository (https://github.com/someone/their-nodes, or the owner/repo shorthand), or the path to a folder on this Mac. Fetching one runs its author's code on this Mac later, so only do this when the user asked for that library by name or link. Returns {library, id, nodes}.",
                 properties: [
                    "link": ["type": "string", "description": "a link to the library's repository"],
                    "folder": ["type": "string", "description": "a folder on this Mac, instead of a link"],
                 ]),
            tool("ui_connect", "Connect one node's output port to another's input port; returns the connection id. A data input holds at most one incoming connection — connecting to an occupied data input replaces the existing connection. Repeating an existing connection returns its id unchanged. Data edges must keep the graph acyclic: a data connection that would close a cycle is refused with {status: \"refused\", reason} naming the path — rewire or drop an edge instead. A flow (intent) edge is refused the same way when it would run in a circle, counting the arrows already drawn, since only one edge of a ring could ever be laid; nothing about ports refuses an arrow. A flow edge given an explicit fromPort/toPort naming a declared data port is PINNED to that slot (the user-drop-on-a-blue-dot semantics) — omit the ports for plain node-to-node intent.",
                 properties: [
                    "from": ["type": "string"], "fromPort": ["type": "string"],
                    "to": ["type": "string"], "toPort": ["type": "string"],
                    "kind": ["type": "string", "enum": ["data", "flow"]],
                 ]),
            tool("ui_disconnect", "Remove a connection by id.",
                 properties: ["connection": ["type": "string"]]),
            tool("ui_update_node", "Update a node's title / sfSymbol / prompt / summary (reflows its UI). While briefing, `complexity` (light | standard | heavy) is your one-word read of the implementation task — it may pick the model that implements it. Assess the task, not the node's importance; an unassessed node runs on the standard route.",
                 properties: [
                    "node": ["type": "string"],
                    "title": ["type": "string"], "sfSymbol": ["type": "string"],
                    "prompt": ["type": "string"], "summary": ["type": "string"],
                    "complexity": ["type": "string", "enum": ["light", "standard", "heavy"],
                                   "description": "your one-word read of the implementation task"],
                    "permissions": ["type": "array", "items": ["type": "string"],
                                    "description": "entitlements the node needs (camera, microphone, screenRecording)"],
                 ]),
            tool("ui_edit_ports", "Change a node's typed I/O. The ONLY way to add, retype, or remove a port — `ui_update_node` cannot touch the port surface. Omitted ports are left alone; removal is explicit, so you can never drop a control by forgetting to re-send it. `upsert` matches by name: re-sending a port rewrites its declaration (that is how you retype it, or move a slider's range) and keeps the value the port already holds, along with any control hint you leave out. `ui_set_input_default` is the only way to change a value. A retype, or withdrawing an `enum` option that is in use, drops the value and the reply lists it in `droppedValues`. Editing the surface of an already-implemented node marks it for rebuild (`needsRebuild`) and joins it to any run in flight — it keeps rendering its old build until its Coding Agent regenerates it. Data edges and the render endpoint that name a removed or retyped port are dropped. Every `upsert` entry is a whole port declaration, per the schema below: `default` is an object naming its type ({ \"type\": \"float\", \"value\": 0.5 }), never a bare value, and a slider's `min`/`max`/`step` live inside `ui`.",
                 properties: [
                    "node": ["type": "string"],
                    "inputs": portEditProperty("input"),
                    "outputs": portEditProperty("output"),
                 ]),
            tool("ui_move_node", "Move a node to a new canvas position; returns the applied x/y (while snap-to-grid is on, the card's edges snap to the \(Int(SZNodeLayout.gridPitch))pt canvas grid — the echoed x/y center is the applied truth).",
                 properties: [
                    "node": ["type": "string"],
                    "x": ["type": "number"], "y": ["type": "number"],
                 ]),
            tool("ui_remove_node", "Remove a node (and its connections) by id.",
                 properties: ["node": ["type": "string"]]),
            tool("ui_split_node", "Split a node into a linear pipeline of `pieces` prompt stages (default 2), reconciling contracts + wiring: external inputs feed the first stage, the last feeds external outputs (+ the render endpoint), stages are texture-connected between. The original node's source is fed to the stage agents to divide. Returns the new piece ids (first→last). Mirrors the editor's right-click Split. By default (`run`) the stages are staged hidden, implemented, then swapped in when the run commits — or rolled back if a stage fails. Pass `run:false` to apply the split immediately and leave drafts.",
                 properties: [
                    "node": ["type": "string"],
                    "pieces": ["type": "number", "description": "stage count (≥2, default 2)"],
                    "run": ["type": "boolean", "description": "auto-implement the stages (default true)"],
                    "instruction": ["type": "string", "description": "optional steer for HOW to divide it (\"a blur stage then a sharpen stage\") — pass the user's words; guidance for the stage agents, not the stages' prompt text"],
                 ]),
            tool("ui_merge_nodes", "Merge an adjacent, data-connected linear chain of nodes into one prompt node, reconciling external connections + the render endpoint (internal edges dropped). The constituents' sources are fed to the merge agent to fuse. Returns the merged node id. Mirrors the editor's Merge Selected. By default (`run`) the merged node is staged hidden, implemented, then swapped in when the run commits — or rolled back if it fails. Pass `run:false` to apply the merge immediately and leave a draft.",
                 properties: [
                    "nodes": ["type": "array", "items": ["type": "string"],
                              "description": "node ids forming a connected linear data chain (≥2)"],
                    "run": ["type": "boolean", "description": "auto-implement the merged node (default true)"],
                    "instruction": ["type": "string", "description": "optional steer for HOW to fuse them (\"favour performance\") — pass the user's words; guidance, not the merged node's prompt text"],
                 ]),
            tool("ui_tidy_graph", "Auto-layout the whole graph into clean left-to-right dependency columns (upstream nodes left of downstream), mirroring Graph ▸ Tidy Graph. Preserves the graph's overall midpoint. Takes no arguments; returns the applied `[node, x, y]` centers (empty if the graph has no nodes).",
                 properties: [:]),
            tool("ui_set_provider", "Set the active provider (and optionally its model / reasoning effort / fast mode) for new agent sessions (runs + a fresh Director Agent chat). The command-bus mirror of AI Settings > Providers (the global default envelope). NOTE: changing the provider resets all agent sessions (transcripts survive; each next message rebuilds context from its transcript) and is refused while a run or chat turn is in flight. The options apply to the provider being set and must be values it supports. Returns the resolved selection, plus `active_profile`: an active routing profile may still override this selection per graph position.",
                 properties: [
                    "provider": ["type": "string",
                                 "enum": SZProviderRegistry.shared.providers.map(\.id)],
                    "model": ["type": "string", "description": "one of the provider's models (omit = keep/default)"],
                    "reasoning_effort": ["type": "string", "description": "one of the provider's supported efforts (omit = keep/default; unsupported on claude)"],
                    "fast_mode": ["type": "boolean", "description": "toggle the provider's fast tier (omit = keep/default)"],
                 ], agentCallable: false),   // user-level setting; resets all sessions — not an agent action
            tool("ui_set_routing_profile", "Activate a saved model-routing profile by name, or turn routing off (omit `profile`, or send \"\"). A profile fills the agent graphs' declared model slots (each agent's kinds of work — planning, building by task grade, chat, message sorting) with provider/model choices, overriding the default selection per slot. Switches govern NEW conversations only: a live thread keeps the envelope that opened it. Refused while a run is in flight, and for a name that isn't a saved profile (the error lists the saved names). Echoes {active_profile}.",
                 properties: [
                    "profile": ["type": "string", "description": "a saved profile name; null/\"\"/omitted = Off"],
                 ]),
            tool("ui_routing_profiles", "The saved model-routing profiles: {profiles: [names], active_profile, env_pinned}. `env_pinned` is the profile SZ_MODEL_ROUTING pinned at launch (null when the variable is unset or is only the 0/1 switch); while pinned, the pin — not `active_profile` — governs new work."),
            tool("ui_run", "Schedule an implementation run over the current graph — a Coding Agent per pending node, with the active provider. `instruction` (optional) steers the run. Only a conversation turn may start work: a turn that is itself part of a run is refused, because that run already dispatches its own agents. To change work that is under way, message the node's agent with `ui_send_chat` instead. The task is scheduled, never started inline: it begins once your turn ends and once the nodes it needs are free, so finish your reply rather than waiting on it.",
                 properties: [
                    "instruction": ["type": "string", "description": "optional free-text steer for the run"],
                    "nodes": ["type": "array", "items": ["type": "string"],
                              "description": "optional node ids to SCOPE this task to. Naming them is what lets it run ALONGSIDE another task over different nodes; omit to take every pending node not already being built."],
                 ]),
            tool("ui_amend_task", "Fold more words into a SCHEDULED task that has not started yet — what a follow-up like \"actually blue, not red\" does to an ask still waiting its turn. `task_id` comes from the task list in your brief. The words are APPENDED (the task keeps what was already asked), because a later message usually refines an earlier one rather than replacing it. Returns {amended: true}, or {amended: false, reason} if the task already started (message its agents instead — that is a steer, not an amend) or no longer exists.",
                 properties: [
                    "task_id": ["type": "string", "description": "the scheduled task's id"],
                    "instruction": ["type": "string", "description": "the words to fold in"],
                 ]),
            tool("ui_cancel_task", "Drop a SCHEDULED task that has not started yet — how two asks become one (amend the survivor, then cancel the other) and how a request the user withdrew stops before it spends anything. Returns {cancelled: true}, or {cancelled: false, reason} if it already started or no longer exists.",
                 properties: ["task_id": ["type": "string", "description": "the scheduled task's id"]]),
            tool("ui_stop", "Stop in-flight work (mirrors the HUD Stop button). Without arguments it stops EVERY live run and leaves the scheduled queue standing. Pass `run` — a thread id from the RUNS list — to interrupt just that agent graph, leaving the others building. Returns {status: \"stopped\"} , or {status: \"not_running\"} if nothing matched.",
                 properties: ["run": ["type": "string", "description": "thread id of ONE run to interrupt; omit to stop all"]],
                 agentCallable: false),   // a Director calling it would cancel its own run
            tool("ui_send_chat", "Send a chat message to an agent. `scope` is a node id (chat that node's Coding Agent) or \"director\" (the Director Agent). Every accepted message returns a `message_id`; `status` is \"queued\" (enqueued — delivers as a real turn when the recipient is free; poll ui_message_status if you need the outcome), \"recorded\" (a mid-run steer, folded into the recipient's next prompt), or \"rejected\" (pre-flight refusal — the message will NOT deliver; `detail` says why). A fresh Director Agent chat uses the active provider; resuming continues on the session's own CLI.",
                 properties: [
                    "scope": ["type": "string", "description": "a node uuid, or \"director\" (default)"],
                    "message": ["type": "string"],
                 ]),
            tool("ui_message_status", "Delivery state of a message you sent (`message_id` from ui_send_chat): {state: queued|delivering|processed|failed, reason?}. `failed` carries the reason. Unknown ids (e.g. from before an app restart) return {state: \"unknown\"}. Poll between your own steps — the send never blocks.",
                 properties: ["message_id": ["type": "string"]]),
            tool("ui_set_input_default", "Set an unconnected input's default value (mirrors its slider/toggle/dropdown) — changes the live render. `value` is coerced to the port's declared type (number, bool, or array of numbers); numbers may be sent as JSON numbers or numeric strings (\"14\", \"[0.1, 0.2, 0.3, 1]\"). A slider port's value is clamped to its `ui.min/max` and snapped to `ui.step`, exactly as dragging the slider would; the returned `value` is the APPLIED one, which may differ from what you asked for. Setting a FILE port copies the file into the project shortly after this returns, so the port's value then changes to a project path — expected, not a failure, don't retry. A file that can't be read comes back as `warning`.",
                 properties: [
                    "node": ["type": "string"], "port": ["type": "string"],
                    "value": ["type": ["number", "boolean", "array", "string"],
                              "items": ["type": "number"],
                              "description": "number, bool, or array of numbers (per the port type); numeric strings are accepted"],
                 ]),
            tool("ui_toggle_display", "Toggle a node's texture output as the viewport render endpoint (mirrors clicking the node card's monitor icon) — switches the live viewport to that output. Pointing at the current endpoint clears it. `port` must be a `texture` output.",
                 properties: ["node": ["type": "string"], "port": ["type": "string"]]),
            tool("ui_set_node_body", "Set a generated node card's body region (between header and rows). `mode`: \"none\" (compact card) or \"preview\" (a live thumbnail of a texture output — `port` picks which, defaulting to the display-marked/first texture output). An unset body auto-previews a texture node; an explicit value pins the choice. `plugs: false` folds the card's port rows away (labels, controls and dots) so the body IS the card — the ports stay wired and connectable, and their edges land stacked on the body's edge. Geometry-affecting and persisted; echoes the applied body.",
                 properties: [
                    "node": ["type": "string"],
                    "mode": ["type": "string", "enum": ["none", "preview"]],
                    "port": ["type": "string", "description": "preview only: which texture output to show"],
                    "plugs": ["type": "boolean", "description": "false folds the port rows away (needs a preview to show instead)"],
                 ]),
            tool("ui_set_node_controls", "Open or close a node's Controls panel: the node's own Card.swift, shown in a panel of its own (mirrors the pill under the node card). The node folder must hold a Card.swift. Up to \(SZPanelKind.controls.maxInstances) Controls panels can be open at once. Returns {open, panel, title} where `panel` is the tile's token (e.g. \"controls:2\") while open, or {open:false, reason} when refused.",
                 properties: ["node": ["type": "string"], "open": ["type": "boolean"]], agentCallable: false),
            // The panel tools below are view/window navigation — no graph or render
            // effect — so they are withheld from agents (`agentCallable: false`); only the human
            // (and the `.full` test bus) drives the workspace layout.
            tool("ui_show_panel", "Show a top-level panel (mirrors its View-menu toggle) — reopens at its remembered spot; a popped-out panel docks back instead. Returns the resulting layout tree.",
                 properties: ["panel": Self.panelProperty], agentCallable: false),
            tool("ui_close_panel", "Close a top-level panel (mirrors its header ✕) — its split collapses and its spot is remembered; a popped-out panel's window closes and its record is dropped. Returns {closed:true, layout, popped_out_panels}. The last panel can't be closed, and a panel that isn't open can't either: both return {closed:false, reason, layout, popped_out_panels}.",
                 properties: ["panel": Self.panelProperty], agentCallable: false),
            tool("ui_move_panel", "Move a panel (mirrors dragging its header): with `onto`, an edge `zone` splits that panel with `panel` on that side and \"center\" swaps the two. Without `onto`, `panel` is pinned to that side of the WHOLE window, spanning it with everything else beside it. Returns the resulting layout tree.",
                 properties: [
                    "panel": Self.panelProperty,
                    "onto": Self.panelProperty,
                    "zone": ["type": "string", "enum": ["left", "right", "top", "bottom", "center"]],
                 ], agentCallable: false),
            tool("ui_clone_panel", "Clone a panel into a new tile beside it (a 50/50 split; mirrors the header's clone button — only the viewport is cloneable, up to \(SZPanelKind.viewport.maxInstances) tiles). Returns {cloned:true, id, layout, popped_out_panels} — `id` is the new tile's token (e.g. \"viewport:2\") — or {cloned:false, reason, layout, popped_out_panels}.",
                 properties: ["panel": Self.panelProperty], agentCallable: false),
            tool("ui_popout_panel", "Move a panel into its own floating window (mirrors the header's pop-out button — viewports only; the last tile can't pop out). Optional x/y/width/height place the window (AppKit screen coordinates, bottom-left origin); omitted, it opens exactly over its tile. Returns {popped_out:true, frame, layout, popped_out_panels} or {popped_out:false, reason, layout, popped_out_panels}.",
                 properties: [
                    "panel": Self.panelProperty,
                    "x": ["type": "number"], "y": ["type": "number"],
                    "width": ["type": "number"], "height": ["type": "number"],
                 ], agentCallable: false),
            tool("ui_dock_panel", "Dock a popped-out panel back into the main window as a tile. With `onto` + `zone` it lands on that edge of the target (the drag-to-dock path; edge zones only — a detached panel has nothing to swap with); omitted, it returns to its remembered spot (the dock-back button). Returns {docked:true, layout, popped_out_panels} or {docked:false, reason, layout, popped_out_panels}.",
                 properties: [
                    "panel": Self.panelProperty,
                    "onto": Self.panelProperty,
                    "zone": ["type": "string", "enum": ["left", "right", "top", "bottom"]],
                 ], agentCallable: false),
        ]
    }

    /// Every addressable tile token: bare kind strings for primaries, ":ordinal" for clones —
    /// "viewport:2" is exactly the tile titled "Viewport 2" (one vocabulary for users, agents, disk).
    private nonisolated static var panelTokens: [String] {
        SZPanelKind.allCases.flatMap { kind in
            (0..<kind.maxInstances).map { SZPanelID(kind, instance: $0).token }
        }
    }

    private nonisolated static var panelProperty: [String: Any] {
        ["type": "string", "enum": panelTokens,
         "description": "a panel — clones are instance-qualified (\"viewport:2\" = the tile titled Viewport 2)"]
    }

    /// One side of `ui_edit_ports`, with the port shape written out: this schema is the only
    /// documentation a caller gets, and `default` (a tagged object, not a bare value) and `ui`
    /// (where min/max/step live) are the two an agent guesses wrong.
    private nonisolated static func portEditProperty(_ side: String) -> [String: Any] {
        ["type": "object",
         "description": "the \(side) ports to change; omitted ports are left alone",
         "properties": [
            "upsert": ["type": "array", "items": portSchema,
                       "description": "ports to add or redeclare, matched by name"],
            "remove": ["type": "array", "items": ["type": "string"],
                       "description": "names of \(side) ports to drop"],
         ]]
    }

    /// A port declaration as `ui_edit_ports` reads it (`SZPort`). `default` is the value an
    /// unconnected input holds, tagged with its type so the JSON says what it carries.
    private nonisolated static var portSchema: [String: Any] {
        ["type": "object",
         "required": ["name", "type"],
         "properties": [
            "name": ["type": "string", "description": "the name the node's code reads this port by"],
            "type": ["type": "string", "enum": SZPortType.allCases.map(\.rawValue)],
            "default": [
                "type": "object",
                "required": ["type", "value"],
                "description": "the unconnected value, tagged with its type: { \"type\": \"float\", \"value\": 0.5 }. Never a bare number. `value` is a number for float and bool, a flat array of numbers for float2/3/4, colorRGB/colorRGBA and the matrices, a string for enum and string. texture, floatArray and event carry no default.",
                "properties": [
                    "type": ["type": "string", "enum": SZPortType.allCases.map(\.rawValue)],
                    "value": ["type": ["number", "boolean", "array", "string"],
                              "items": ["type": "number"],
                              "description": "the value itself, in the form the `type` above takes"],
                ],
            ],
            "ui": [
                "type": "object",
                "required": ["kind"],
                "description": "the control to show for an unconnected input, and where a slider's range lives: { \"kind\": \"slider\", \"min\": 0, \"max\": 1, \"step\": 0.01 }",
                "properties": [
                    "kind": ["type": "string", "enum": SZPortUIKind.allCases.map(\.rawValue)],
                    "min": ["type": "number"], "max": ["type": "number"], "step": ["type": "number"],
                    "fileTypes": ["type": "array", "items": ["type": "string"],
                                  "description": "filePicker only: accepted filename extensions, lower-case and without a dot"],
                ],
            ],
            "options": [
                "type": "array",
                "description": "enum ports only: the choices the dropdown offers, each a two-string pair "
                    + "[label, value]: [[\"Warm\", \"warm\"], [\"Cool\", \"cool\"]]. Never an object.",
                "items": ["type": "array", "minItems": 2, "maxItems": 2,
                          "items": ["type": "string"],
                          "description": "[what the dropdown shows, what the node's code switches on]"],
            ],
            "display": ["type": "boolean",
                        "description": "texture outputs only: offer this port as the viewport's render endpoint"],
         ]]
    }

    func handleUITool(name: String, arguments: [String: Any]) throws -> String? {
        switch name {
        case "ui_add_prompt_node": return try uiAddPromptNode(arguments)
        case "ui_add_source_node": return try uiAddSourceNode(arguments)
        case "ui_add_library_node": return try uiAddLibraryNode(arguments)
        case "ui_duplicate_node":  return try uiDuplicateNode(arguments)
        case "ui_apply_to_copies": return try uiApplyToCopies(arguments)
        case "ui_save_to_library": return try uiSaveToLibrary(arguments)
        case "ui_create_library":  return try uiCreateLibrary(arguments)
        case "ui_connect":         return try uiConnect(arguments)
        case "ui_disconnect":      return try uiDisconnect(arguments)
        case "ui_update_node":     return try uiUpdateNode(arguments)
        case "ui_edit_ports":      return try uiEditPorts(arguments)
        case "ui_move_node":       return try uiMoveNode(arguments)
        case "ui_remove_node":     return try uiRemoveNode(arguments)
        case "ui_split_node":      return try uiSplitNode(arguments)
        case "ui_merge_nodes":     return try uiMergeNodes(arguments)
        case "ui_tidy_graph":      return try uiTidyGraph()
        case "ui_set_provider":    return try uiSetProvider(arguments)
        case "ui_set_routing_profile": return try uiSetRoutingProfile(arguments)
        case "ui_routing_profiles": return uiRoutingProfiles()
        case "ui_run":             return uiRun(arguments)
        case "ui_amend_task":      return try uiAmendTask(arguments)
        case "ui_cancel_task":     return try uiCancelTask(arguments)
        case "ui_stop":            return try uiStop(arguments)
        case "ui_send_chat":       return try uiSendChat(arguments)
        case "ui_message_status":  return try uiMessageStatus(arguments)
        case "ui_set_input_default": return try uiSetInputDefault(arguments)
        case "ui_toggle_display":  return try uiToggleDisplay(arguments)
        case "ui_set_node_body":   return try uiSetNodeBody(arguments)
        case "ui_set_node_controls": return try uiSetNodeControls(arguments)
        case "ui_show_panel":      return try uiShowPanel(arguments)
        case "ui_close_panel":     return try uiClosePanel(arguments)
        case "ui_move_panel":      return try uiMovePanel(arguments)
        case "ui_clone_panel":     return try uiClonePanel(arguments)
        case "ui_popout_panel":    return try uiPopoutPanel(arguments)
        case "ui_dock_panel":      return try uiDockPanel(arguments)
        default: return nil
        }
    }

    /// Agent placements ride the same snap-to-grid pref as human drags (Graph ▸ Snap to Grid) — the
    /// grid is the canvas's shared spatial vocabulary, so both input paths land on one lattice. The
    /// anchor is the card's top-left edge (SZNodeLayout.snappedCenter), so the returned center can sit
    /// on half-cells — the handlers return the applied x/y so the agent's world model tracks the truth.
    private func placedPosition(x: Double, y: Double, cardSize: CGSize) -> SZPoint {
        guard host.snapToGrid else { return SZPoint(x: x, y: y) }
        let snapped = SZNodeLayout.snappedCenter(CGPoint(x: x, y: y), size: cardSize)
        return SZPoint(x: snapped.x, y: snapped.y)
    }

    /// The add handlers' shared placement: a given x/y wins per axis; the rest comes from `after`
    /// (beside the node it reads from), else beside the whole graph (left of it for a `source`).
    /// Agents never see node positions, so guessing x/y is the exception.
    private func placedPosition(_ arguments: [String: Any], cardSize: CGSize,
                                source: Bool = false) throws -> SZPoint {
        let graph = host.store.project?.graph ?? SZGraph()
        var center: CGPoint
        if let after = arguments.string("after") {
            guard let anchor = SZNodeID(uuidString: after).flatMap({ graph.node(id: $0) }) else {
                throw SZMCPError.message("`after` names no node in the graph: \(after)")
            }
            center = SZNodePlacement.after(anchor, size: cardSize, in: graph, previewsEnabled: host.livePreviews)
        } else {
            center = SZNodePlacement.beside(graph: graph, size: cardSize, previewsEnabled: host.livePreviews,
                                            source: source)
        }
        if let x = arguments.double("x") { center.x = x }
        if let y = arguments.double("y") { center.y = y }
        return placedPosition(x: center.x, y: center.y, cardSize: cardSize)
    }

    private func uiAddPromptNode(_ arguments: [String: Any]) throws -> String {
        let position = try placedPosition(arguments, cardSize: SZNodeLayout.promptCardSize)
        guard let id = host.store.addPromptNode(prompt: arguments.string("prompt"), position: position) else {
            throw SZMCPError.message("no project loaded")
        }
        host.noteRunCreatedWork([id])   // a node the fleet's own tooling adds mid-run joins the work set
        host.noteNodeAdded(id, origin: .agent)
        return SZJSONRPC.encode(["id": id.uuidString, "x": position.x, "y": position.y])
    }

    /// Add media source nodes from files on disk — the `ui_*` mirror of dropping files on the canvas.
    /// Shares the drop's classifier + stagger (`SZMediaSource`) and its placement path
    /// (`host.createMediaNodes`), so a human drag and an agent call produce the same graph.
    ///
    /// Two things the drop gets for free and this must do itself: a dropped file always exists (the
    /// classifier reads the extension, never disk), and a stray type just bounces off the canvas. An agent
    /// hands us strings, so every path is validated before anything is created — a rejected call leaves the
    /// graph untouched rather than half-built.
    private func uiAddSourceNode(_ arguments: [String: Any]) throws -> String {
        let paths = arguments.stringList("paths")
        guard !paths.isEmpty else { throw SZMCPError.message("ui_add_source_node needs `paths`: ≥1 file path") }

        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                throw SZMCPError.message("no such file: \(url.path)")
            }
            guard SZMediaSource.libraryID(for: url) != nil else {
                throw SZMCPError.message(
                    "not an image or video: \(url.lastPathComponent) — no library node reads this file type")
            }
        }

        let origin = try placedPosition(arguments, cardSize: SZNodeLayout.promptCardSize, source: true)
        let specs = SZMediaSource.specs(for: urls, origin: origin)
        let created = host.createMediaNodes(specs, origin: .agent)
        guard created.count == specs.count else {   // a disk/compile failure part-way; the rest did land
            throw SZMCPError.message(
                "created \(created.count) of \(specs.count) source nodes — read the graph to see which")
        }

        host.noteRunCreatedWork(Set(created))   // added by the run's own tooling, so it joins its work set
        let nodes = zip(created, specs).map { id, spec -> [String: Any] in
            ["id": id.uuidString, "library": spec.libraryID, "x": spec.position.x, "y": spec.position.y]
        }
        let endpoint = host.store.project?.graph.renderEndpoint
        return SZJSONRPC.encode([
            "nodes": nodes,
            "endpoint": endpoint.map { ["node": $0.node.uuidString, "port": $0.port] } as Any,
        ])
    }

    /// Fence pre-check for the agent surface (SZHost+Fence.swift): throws the refusal naming the
    /// holder ("node 'Blur' is held by chat turn 'Blur'…") so an agent learns the real reason,
    /// instead of the host funnel's silent `false`. The funnels still guard (belt-and-braces).
    private func requireUnfenced(_ nodes: [SZNodeID]) throws {
        if let denial = host.fenceDenial(nodes: nodes, origin: .agent) {
            throw SZMCPError.message(denial)
        }
    }

    private func uiConnect(_ arguments: [String: Any]) throws -> String {
        guard let from = arguments.uuid("from"), let to = arguments.uuid("to") else {
            throw SZMCPError.message("ui_connect needs `from` and `to` node ids")
        }
        // Reject an unknown `kind` outright rather than silently coercing it to `.data`.
        let kindRaw = arguments.string("kind") ?? "data"
        guard let kind = SZConnectionKind(rawValue: kindRaw) else {
            throw SZMCPError.message("invalid kind '\(kindRaw)' — expected \"data\" or \"flow\"")
        }
        // Mid-run, refuse an edge onto a `.prompt` node that isn't the fleet's work — i.e. a node the user
        // added on the canvas during this run. It's theirs; the fleet must not wire it (a stray edge would
        // also mutate a real work node's derived port set). Generated endpoints and work-set nodes pass.
        if host.isRunning {
            for endpoint in [from, to] {
                if let node = host.store.project?.graph.node(id: endpoint),
                   node.kind == .prompt, !host.runWorkSet.contains(endpoint) {
                    throw SZMCPError.message("node \(endpoint) is not part of this run's work (a user draft) — cannot connect to it")
                }
            }
        }
        // Validate exactly as the canvas drag does — self-loop, output↔input side, kind match, port
        // existence, and (for data) equal port types — via SZGraphCanvasModel.canConnect. The MCP path was
        // the one connection caller that skipped it (store.connect trusts its callers by design).
        guard let graph = host.store.project?.graph else { throw SZMCPError.message("no project loaded") }
        guard let fromNode = graph.node(id: from) else { throw SZMCPError.message("no node \(from)") }
        guard let toNode = graph.node(id: to) else { throw SZMCPError.message("no node \(to)") }
        let fromPort = arguments.string("fromPort") ?? "output"
        let toPort = arguments.string("toPort") ?? "input"
        // Resolve each endpoint to a real socket. Flow sockets are portless (match on side+kind); data
        // sockets must name an existing contract port. A missing socket = an invalid/unknown port.
        // `connectableSockets`, not `sockets`: the latter is what the canvas draws, and a prompt card
        // draws no data dots until it's implemented. The Director's whole flow is to set a contract on a
        // draft node and then wire it — those ports exist the moment the contract lands.
        func resolveSocket(on node: SZNode, side: SZSocketSide, port: String) throws -> SZSocket {
            let match = SZGraphCanvasModel.connectableSockets(
                of: node, previewsEnabled: host.livePreviews).first {
                $0.side == side && $0.kind == kind && (kind == .flow || $0.port == port)
            }
            guard let socket = match else {
                throw SZMCPError.message("node \(node.id) has no \(kindRaw) \(side == .output ? "output" : "input") port '\(port)' — call agent_read_node to see its ports")
            }
            return socket
        }
        let src = try resolveSocket(on: fromNode, side: .output, port: fromPort)
        let dst = try resolveSocket(on: toNode, side: .input, port: toPort)
        // A cycle-closing data edge gets a structured refusal naming the path — a rule refusal the
        // agent should read and adapt to (cf. ui_run's `refused`), not a transport error. Checked
        // before `canConnect` (which also refuses cycles) so the reason isn't misreported as a type
        // mismatch. Judged as if the occupied target input's edge were already swapped out.
        if kind == .data {
            var probe = graph
            probe.connections.removeAll { $0.kind == .data && $0.to == SZPortRef(node: to, port: toPort) }
            if let path = probe.wouldCloseCycle(from: from, to: to) {
                let titles = path.map { graph.node(id: $0)?.title ?? $0.uuidString }.joined(separator: " → ")
                return SZJSONRPC.encode(["status": "refused",
                                         "reason": "would close a data cycle: \(titles)"])
            }
        }
        guard SZGraphCanvasModel.canConnect(src, dst, in: graph) else {
            if from == to { throw SZMCPError.message("cannot connect node \(from) to itself") }
            // An arrow is only ever refused for ringing; a data edge for its port types (its own cycle
            // case was answered above). Naming the wrong one sends the caller after the wrong fix.
            if kind == .flow, let path = graph.wouldCloseIntentCycle(from: from, to: to) {
                return SZJSONRPC.encode(["status": "refused",
                                         "reason": "the arrows would run in a circle: \(host.cyclePathDescription(path))"])
            }
            throw SZMCPError.message("incompatible \(kindRaw) connection \(fromNode.title):\(fromPort) → \(toNode.title):\(toPort) (port types differ)")
        }
        if kind == .data { try requireUnfenced([from, to]) }   // an arrow is open, see addConnection
        // A flow ref is the plain node-to-node marker unless the caller explicitly named a declared
        // data port — then the flow edge is pinned to that slot (`SZConnection.pinnedPort`), like a
        // canvas drop on a blue dot. The "output"/"input" defaults never pin.
        func ref(_ node: SZNode, side: SZSocketSide, port: String, explicit: Bool) -> SZPortRef {
            guard kind == .flow else { return SZPortRef(node: node.id, port: port) }
            let pins = explicit && SZGraphCanvasModel.portType(of: node, side: side, port: port) != nil
            return pins ? SZPortRef(node: node.id, port: port) : .flow(node: node.id)
        }
        // Through the host (not bare store.connect) so the new edge persists + reloads the runtime.
        let connection = host.addConnection(
            from: ref(fromNode, side: .output, port: fromPort, explicit: arguments.string("fromPort") != nil),
            to: ref(toNode, side: .input, port: toPort, explicit: arguments.string("toPort") != nil),
            kind: kind,
            origin: .agent
        )
        guard let connection else { throw SZMCPError.message("no project loaded") }
        return SZJSONRPC.encode(["id": connection.uuidString])
    }

    private func uiStop(_ arguments: [String: Any]) throws -> String {
        // One graph, addressed by the thread the runs list shows — the others keep building.
        // An id that does not parse is an error, never "no id": treating a truncated or misspelled
        // thread as an absent one turns "stop this build" into "stop every build", which is the
        // one mistake this tool must not make silently.
        if let raw = arguments.string("run") {
            guard let thread = UUID(uuidString: raw) else {
                throw SZMCPError.message("ui_stop: `run` must be a full thread uuid (got \(raw))")
            }
            return SZJSONRPC.encode(host.cancelRun(thread: thread)
                ? ["status": "stopped", "run": thread.uuidString]
                : ["status": "not_running", "reason": "no live run leads that thread"])
        }
        guard host.isRunning else { return SZJSONRPC.encode(["status": "not_running"]) }
        host.cancelRun()   // every live run + its coding agents; the scheduled queue stands
        return SZJSONRPC.encode(["status": "stopped"])
    }

    private func uiDisconnect(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("connection") else { throw SZMCPError.message("ui_disconnect needs `connection` id") }
        try requireUnfenced(host.connectionEndpoints(id))
        // Through the host (not bare store.disconnect) so the removal persists + reloads the runtime.
        return SZJSONRPC.encode(["removed": host.deleteConnection(id: id, origin: .agent)])
    }

    private func uiUpdateNode(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_update_node needs `node` id") }
        // Presentation + identity only. The port surface is `ui_edit_ports`' business: a whole-contract put here
        // silently dropped every port the caller failed to re-send.
        //
        // Reject the old shape loudly. A caller still sending `contract` (an agent whose session predates the
        // split, a stale prompt) would otherwise get `{updated: true}` for ports that were never written, and
        // only discover it when the run finds nothing to build.
        if arguments["contract"] != nil || arguments["inputs"] != nil || arguments["outputs"] != nil {
            throw SZMCPError.message(
                "ui_update_node no longer accepts `contract`/`inputs`/`outputs` — it cannot change a node's "
                + "ports. Use ui_edit_ports { node, inputs: { upsert: [...], remove: [...] }, outputs: {...} }, "
                + "which preserves the ports you don't mention.")
        }
        let permissions = try (arguments["permissions"] as? [String]).map { raw -> [SZEntitlement] in
            try raw.map {
                guard let e = SZEntitlement(rawValue: $0) else {
                    throw SZMCPError.message("unknown permission \"\($0)\", expected camera, microphone, or screenRecording")
                }
                return e
            }
        }
        // Validate the grade word up front, but record only after the mutation is accepted
        // below — a refused tool call must leave no side effect standing.
        let complexity = try arguments.string("complexity").map { word in
            guard SZRoutingProfile.grades.contains(word) else {
                throw SZMCPError.message(
                    "unknown complexity \"\(word)\" — expected light, standard, or heavy")
            }
            return word
        }
        // `requireUnfenced` first only for its richer refusal message (it names the holder and throws);
        // `updateNodeContent` is the authoritative gate and re-checks. The funnel also carries the
        // raised-rebuild join and the persist, shared with the editor's inline prompt commit.
        try requireUnfenced([id])
        let updated = host.updateNodeContent(
            id: id,
            title: arguments.displayText("title"),
            sfSymbol: arguments.string("sfSymbol"),
            prompt: arguments.string("prompt"),
            summary: arguments.displayText("summary"),
            permissions: permissions,
            origin: .agent
        )
        // nil = the fence refused. `requireUnfenced` above applies the identical predicate in the same
        // MainActor turn, so it always throws the richer message first — but they are kept distinct here
        // so that deleting the pre-check can never degrade into telling an agent the node doesn't exist.
        guard let result = updated else {
            throw SZMCPError.message(host.fenceDenial(nodes: [id], origin: .agent) ?? "node \(id) is locked")
        }
        guard result.found else { throw SZMCPError.message("no node \(id)") }
        // The grade never rides the node mutation — it is run-scoped host state, not node data
        // (persisting an orchestration hint onto the artifact graph is the P02 mistake).
        if let complexity { host.recordNodeGrade(id, complexity) }
        // A blank prompt node that `startRun` kept out of the work set becomes real work the instant the
        // Director gives it a prompt — join it to the run so the fleet builds it this pass, exactly as
        // `ui_edit_ports` and `ui_add_prompt_node` do. `result.raisedRebuild` covers only `.generated`
        // nodes, so without this a Director authoring a previously-excluded blank node during a run leaves
        // it authored-but-undispatched. Skip if already in the set — `noteRunCreatedWork` asserts a fresh,
        // uncontended claim.
        if !host.runWorkSet.contains(id),
           let node = host.store.project?.graph.node(id: id), node.kind == .prompt,
           node.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            host.noteRunCreatedWork([id])
        }
        // Report the node's state, not what this call changed (same terms as `ui_edit_ports`): a node
        // already awaiting a rebuild is still awaiting one.
        let stillNeedsRebuild = host.store.project?.graph.node(id: id)?.needsRebuild ?? result.raisedRebuild
        return SZJSONRPC.encode(["updated": true, "needsRebuild": stillNeedsRebuild])
    }

    /// The single path that mutates a node's typed I/O. Applies the delta, prunes what it invalidated, and —
    /// when the surface actually moved on a node that already has a build — marks it for rebuild and joins it
    /// to any run in flight, exactly as `ui_add_prompt_node` does for a node the fleet creates mid-run.
    /// Otherwise a Director port-edit during a run would raise work no one is scoped to pick up.
    private func uiEditPorts(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_edit_ports needs `node` id") }

        // A mis-shaped entry is answered in the app's own words: the decoder's text names Swift types
        // and a coding path, which is not the vocabulary the caller wrote the JSON in.
        func ports(_ side: String) throws -> (upsert: [SZPort], remove: [String]) {
            guard let obj = arguments.object(side) else { return ([], []) }
            var entries: [[String: Any]] = []
            if let raw = obj["upsert"] {
                guard let list = raw as? [[String: Any]] else {
                    throw SZMCPError.message(Self.portShapeRefusal("`\(side).upsert` is a list of port objects"))
                }
                entries = list
            }
            let upsert = try entries.enumerated().map { index, raw -> SZPort in
                let data = try JSONSerialization.data(withJSONObject: raw)
                do {
                    return try JSONDecoder().decode(SZPort.self, from: data)
                } catch {
                    throw SZMCPError.message(Self.portShapeRefusal(
                        Self.portProblem(error, entry: raw, side: side, index: index)))
                }
            }
            guard let rawRemove = obj["remove"] else { return (upsert, []) }
            guard let remove = rawRemove as? [String] else {
                throw SZMCPError.message(Self.portShapeRefusal("`\(side).remove` is a list of port names"))
            }
            return (upsert, remove)
        }
        // This tool declares a port surface; `ui_set_input_default` is how an agent sets a value. A
        // file-port `def` that does change a value here rides the same import tail as any committed
        // write (`applyPortValueChanges`), so a machine path never persists.
        let inputs = try ports("inputs"), outputs = try ports("outputs")
        let problems = inputs.upsert.compactMap(\.enumDefaultProblem)
        guard problems.isEmpty else { throw SZMCPError.message(problems.joined(separator: " ")) }
        let edit = SZStore.SZPortEdit(upsertInputs: inputs.upsert, removeInputs: inputs.remove,
                                      upsertOutputs: outputs.upsert, removeOutputs: outputs.remove)
        guard !edit.isEmpty else { throw SZMCPError.message("ui_edit_ports needs at least one upsert or remove") }

        try requireUnfenced([id])
        let result = host.store.editPorts(node: id, edit)
        guard result.found else { throw SZMCPError.message("no node \(id)") }
        host.noteMutation("edited ports", [host.mutationTitle(id)], origin: .agent)
        // The surface moving off the build stamp reads `.contractChanged`; only reading the live source can tell
        // whether the code is merely behind the new contract or now names ports that don't exist (dropping a
        // port the code reads leaves those reads resolving to nil every frame — a fault, not an unfinished
        // feature). Re-audit either way, so a fault a previous edit opened clears when this one closes it.
        host.classifyRebuild(node: id)
        if result.raisedRebuild { host.noteRunCreatedWork([id]) }
        // Through the host (not a bare store edit) so the new contract + the rebuild flag reach disk and the
        // runtime — otherwise a crash before the next run loses both. Safe because `kind` is untouched: a
        // reload re-renders the node rather than dropping it from `SZGraph.renderable`.
        host.persistGraphEditAndReload(action: "edit ports")
        // After the reload, whose reconcile deliberately keeps a live override: any value this edit moved has
        // to be pushed, or the node keeps rendering the one the card no longer shows.
        host.applyPortValueChanges(node: id, result.changedValues)

        // Report the node's state, not what this call changed: a node that was already awaiting a rebuild is
        // still awaiting one, and answering `needsRebuild: false` because *this* edit didn't raise the flag
        // would tell the Director its node is current when it is not.
        let stillNeedsRebuild = host.store.project?.graph.node(id: id)?.needsRebuild ?? result.raisedRebuild
        var response: [String: Any] = ["updated": true, "needsRebuild": stillNeedsRebuild,
                                       "raisedRebuild": result.raisedRebuild]
        if !result.droppedConnections.isEmpty {
            response["droppedConnections"] = result.droppedConnections.map(\.uuidString)
        }
        if result.clearedRenderEndpoint { response["clearedRenderEndpoint"] = true }
        // What the edit could not carry, said out loud: the agent can put the user's setting back, or say so.
        if !result.droppedValues.isEmpty { response["droppedValues"] = result.droppedValues }
        return SZJSONRPC.encode(response)
    }

    /// The one sentence a mis-shaped `ui_edit_ports` argument comes back as: what was wrong, then the
    /// shape a port takes, so the caller can send the call again without reading the schema twice.
    private static func portShapeRefusal(_ problem: String) -> String {
        """
        ui_edit_ports: \(problem). Nothing was changed.
        A port looks like:
          { "name": "mix", "type": "float",
            "ui": { "kind": "slider", "min": 0, "max": 1, "step": 0.01 },
            "default": { "type": "float", "value": 0.5 } }
        `default` is an object naming its type, never a bare value, and `min`, `max` and `step` live inside `ui`.
        """
    }

    /// What was wrong with one `upsert` entry, named by the port and the key the caller wrote.
    private static func portProblem(_ error: Error, entry: [String: Any], side: String, index: Int) -> String {
        let at = (entry["name"] as? String).map { "port `\($0)` in `\(side).upsert`" }
            ?? "`\(side).upsert[\(index)]`"
        guard let path = decodingKeyPath(error), let key = path.first else {
            return "could not read \(at)"
        }
        let expected: String
        // a texture or floatArray default faults on `default.type`, so the plain "tag your default" answer
        // would hand back the object shape the caller already wrote. Read the tag to tell the two apart.
        let defaultType = (entry["default"] as? [String: Any])?["type"] as? String
        switch key {
        case "default" where defaultType == "texture" || defaultType == "floatArray":
            expected = "a texture or floatArray port takes no default: it only ever carries a connection, "
                + "so leave `default` off"
        case "default":
            expected = "`default` is an object naming the value's type, like { \"type\": \"float\", \"value\": 0.5 }"
        case "ui":
            expected = "`ui` is an object, like { \"kind\": \"slider\", \"min\": 0, \"max\": 1 }"
        case "type":
            expected = "`type` is one of " + SZPortType.allCases.map(\.rawValue).joined(separator: ", ")
        case "name":
            expected = "`name` is the string the node's code reads the port by"
        case "options":
            expected = "`options` is a list of [label, value] string pairs on an `enum` port, "
                + "like [[\"Warm\", \"warm\"], [\"Cool\", \"cool\"]]"
        default:
            expected = "`\(path.joined(separator: "."))` is not part of a port"
        }
        return "could not read \(at): \(expected)"
    }

    /// The keys a `DecodingError` names, outermost first (`["default"]`, `["default", "value"]`).
    private static func decodingKeyPath(_ error: Error) -> [String]? {
        switch error as? DecodingError {
        case .keyNotFound(let key, let context): context.codingPath.map(\.stringValue) + [key.stringValue]
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            context.codingPath.map(\.stringValue)
        default: nil
        }
    }

    private func uiMoveNode(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_move_node needs `node` id") }
        guard let x = arguments.double("x"), let y = arguments.double("y") else {
            throw SZMCPError.message("ui_move_node needs `x` and `y`")
        }
        guard let node = host.store.project?.graph.node(id: id) else {
            throw SZMCPError.message("no node \(id)")
        }
        let position = placedPosition(x: x, y: y,
                                      cardSize: SZNodeLayout.size(of: node,
                                                                  previewsEnabled: host.livePreviews))
        guard host.store.moveNode(id: id, to: position) else {
            throw SZMCPError.message("no node \(id)")
        }
        return SZJSONRPC.encode(["moved": true, "x": position.x, "y": position.y])
    }

    private func uiRemoveNode(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_remove_node needs `node` id") }
        try requireUnfenced([id])
        // Through the host (not bare store.removeNode) so the node's chat artifacts are purged too.
        return SZJSONRPC.encode(["removed": host.deleteNode(id: id, origin: .agent)])
    }

    private func uiTidyGraph() throws -> String {
        guard host.store.project != nil else { throw SZMCPError.message("no project loaded") }
        let layout = host.tidyGraph()   // one transaction + persist; returns the applied centers
        let positions = layout.map { ["node": $0.key.uuidString, "x": $0.value.x, "y": $0.value.y] as [String: Any] }
        return SZJSONRPC.encode(["tidied": !layout.isEmpty, "positions": positions])
    }

    private func uiSplitNode(_ arguments: [String: Any]) throws -> String {
        guard let node = arguments.uuid("node") else { throw SZMCPError.message("ui_split_node needs `node` id") }
        let pieces = arguments.double("pieces").map { Int($0) } ?? 2
        let run = arguments["run"] as? Bool ?? true
        if run, host.hasStagedGraphOp {
            throw SZMCPError.message("a split/merge is already staged — it commits when the current run ends")
        }
        try requireUnfenced([node])
        guard let ids = host.splitNode(id: node, pieces: pieces, run: run,
                                       instruction: arguments.string("instruction")) else {
            throw SZMCPError.message("cannot split \(node) (missing node, pieces < 2, no project, or no run could start)")
        }
        // `staged` is the truth the caller needs: the pieces exist but are hidden, and the original still
        // renders, until the run commits them (or rolls them back). `running` is the live host state — a
        // staged op may have started a run or joined one already in flight.
        return SZJSONRPC.encode(["pieces": ids.map(\.uuidString), "staged": run, "running": host.isRunning])
    }

    private func uiMergeNodes(_ arguments: [String: Any]) throws -> String {
        let ids = arguments.uuidList("nodes")
        guard ids.count >= 2 else { throw SZMCPError.message("ui_merge_nodes needs `nodes`: ≥2 node ids") }
        let run = arguments["run"] as? Bool ?? true
        if run, host.hasStagedGraphOp {
            throw SZMCPError.message("a split/merge is already staged — it commits when the current run ends")
        }
        try requireUnfenced(ids)
        guard let merged = host.mergeNodes(ids: ids, run: run,
                                           instruction: arguments.string("instruction")) else {
            throw SZMCPError.message("cannot merge (the ids must form a connected linear data chain, or no run could start)")
        }
        return SZJSONRPC.encode(["merged": merged.uuidString, "staged": run, "running": host.isRunning])
    }

    private func uiSetProvider(_ arguments: [String: Any]) throws -> String {
        guard let provider = arguments.string("provider") else {
            throw SZMCPError.message("ui_set_provider needs `provider`")
        }
        // Provider first (a switch resets sessions and re-targets the option setters), then each
        // present option through the same intents the composer cluster uses.
        guard host.setActiveProvider(provider) else {
            let reason = if SZProviderRegistry.shared.provider(id: provider) == nil {
                "unknown provider \(provider)"
            } else if host.disabledProviderIDs.contains(provider) {
                "\(provider) is disabled — enable it in Agent Providers first"
            } else {
                "cannot switch provider while a run or chat turn is in flight"
            }
            throw SZMCPError.message(reason)
        }
        if let model = arguments.string("model"), !host.setActiveModel(model) {
            throw SZMCPError.message("\(provider) has no model \(model)")
        }
        if let effort = arguments.string("reasoning_effort"), !host.setActiveReasoningEffort(effort) {
            throw SZMCPError.message("\(provider) does not support reasoning effort \(effort)")
        }
        if let fast = arguments["fast_mode"] as? Bool, !host.setActiveFastMode(fast) {
            throw SZMCPError.message("\(provider) does not support fast mode")
        }
        // Echo the resolved selection, plus the active routing profile — a profile may override
        // this per graph position (the caller set the fallback, not what every turn runs).
        let resolved = host.resolvedGenerationSettings(for: host.activeProviderID)
        var response: [String: Any] = ["provider": host.activeProviderID,
                                       "model": resolved.model ?? "",
                                       "fast_mode": resolved.fastMode ?? false,
                                       "active_profile": Self.jsonNull(effectiveRoutingProfileName)]
        if let effort = resolved.reasoningEffort { response["reasoning_effort"] = effort }
        return SZJSONRPC.encode(response)
    }

    /// The saved-profile name app-state currently activates — a stale persisted name (its profile
    /// deleted elsewhere) reads as Off, matching `activeRoutingProfile`'s degrade rule.
    var effectiveRoutingProfileName: String? {
        host.routingProfiles.first { $0.name == host.activeRoutingProfileName }?.name
    }

    /// An optional string as its JSON payload value: the string, or JSON null.
    nonisolated static func jsonNull(_ value: String?) -> Any {
        if let value { return value }
        return NSNull()
    }

    /// Activate a profile (or Off) through the same host mutator as AI Settings, so the busy
    /// guard, persistence, and session affinity are the one shipped behavior.
    private func uiSetRoutingProfile(_ arguments: [String: Any]) throws -> String {
        // null strips to absent at dispatch, so null, "" and omitted all mean Off.
        let raw = arguments.string("profile")
        let name = (raw?.isEmpty ?? true) ? nil : raw
        if let name, !host.routingProfiles.contains(where: { $0.name == name }) {
            let saved = host.routingProfiles.map(\.name)
            throw SZMCPError.message("no routing profile named \"\(name)\" — saved profiles: "
                + (saved.isEmpty ? "(none)" : saved.joined(separator: ", ")))
        }
        guard host.setActiveRoutingProfile(name) else {
            throw SZMCPError.message(
                "cannot switch the routing profile while a run is in flight — live work keeps its models")
        }
        return SZJSONRPC.encode(["active_profile": Self.jsonNull(effectiveRoutingProfileName)])
    }

    private func uiRoutingProfiles() -> String {
        SZJSONRPC.encode([
            "profiles": host.routingProfiles.map(\.name),
            "active_profile": Self.jsonNull(effectiveRoutingProfileName),
            "env_pinned": Self.jsonNull(Self.envPinnedRoutingProfileName),
        ])
    }

    /// The profile SZ_MODEL_ROUTING pins by name — nil when unset or when the value is only the
    /// 0/1 switch (kill / app-state governs).
    static var envPinnedRoutingProfileName: String? {
        switch SZHost.modelRoutingEnv {
        case nil, "0", "1": nil
        case .some(let name): name
        }
    }

    private func uiRun(_ arguments: [String: Any]) -> String {
        let instruction = arguments.string("instruction") ?? ""
        // Naming nodes scopes the task to them — the only way two asks can be concurrent.
        let nodes = Set((arguments["nodes"] as? [Any] ?? [])
            .compactMap { ($0 as? String).flatMap(UUID.init(uuidString:)) })
        // A turn inside a run may not schedule another: its run already dispatches a fleet off
        // its own edges, so this asks for work under way. Keyed on the caller's claim, so it
        // covers every agent on every provider without naming one. Blind spot, shared with the
        // mutation fence: a turn that fell back to the standing agent bus (no free port for its
        // own listener) carries no claim, and is not caught here.
        if let run = host.activeRun(for: SZToolCaller.claim) {
            let held = run.workSet.count
            return SZJSONRPC.encode([
                "status": "refused",
                "reason": "your turn is already inside a run over \(held) node(s), which dispatches "
                    + "its own agents. To steer that work, send the node's agent a message with "
                    + "ui_send_chat.",
            ])
        }
        // Not gated on "something is already running" — that is the whole point: an ask over
        // other nodes starts alongside. Only a claim it cannot get makes it wait, and that is
        // `startRun`'s own verdict below.
        // Called from the Director Agent's own streaming chat turn: starting now would race that
        // turn on the same transcript (deliver's one-in-flight-marker-per-scope invariant), so the
        // run is minted — the door's `requestBuild` lane, one home for supersede + narration —
        // and admitted at the pump's head when that turn's claim frees.
        if host.chatInFlight.contains(SZChatScope.directorKey) {
            host.mintRun(instruction: instruction, nodes: nodes)
            return SZJSONRPC.encode(["status": "queued",
                                     "detail": "the run starts when your current turn ends"])
        }
        // The start's own answer, not `isRunning`: with several runs live, another one being in
        // flight says nothing about whether this ask started.
        // `narrateContention: false` — the `.waiting` branch below mints the ask, so the transient
        // "wait for it to finish, then build again" line would be advice to do what just happened
        // automatically, immediately contradicted by the queue's own line.
        switch host.startRun(instruction: instruction, nodes: nodes,
                             narrateContention: false) {   // returns immediately
        case .started: break
        case .waiting:
            // A transient claim holds what it needs — schedule it rather than lose it.
            host.mintRun(instruction: instruction, nodes: nodes)
            return SZJSONRPC.encode(["status": "queued", "position": host.pendingTasks.count,
                                     "detail": host.status])
        case .refused:
            return SZJSONRPC.encode(["status": "refused", "reason": host.status])
        }
        return SZJSONRPC.encode(["status": "started", "provider": host.activeProviderID])
    }

    private func uiAmendTask(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.string("task_id").flatMap(UUID.init(uuidString:)) else {
            throw SZMCPError.message("ui_amend_task needs a `task_id` (a uuid)")
        }
        guard let instruction = arguments.string("instruction"),
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SZMCPError.message("ui_amend_task needs a non-empty `instruction`")
        }
        guard host.amendTask(id, with: instruction) else {
            return SZJSONRPC.encode(["amended": false, "reason": Self.taskGoneReason(id, host: host)])
        }
        return SZJSONRPC.encode(["amended": true])
    }

    private func uiCancelTask(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.string("task_id").flatMap(UUID.init(uuidString:)) else {
            throw SZMCPError.message("ui_cancel_task needs a `task_id` (a uuid)")
        }
        guard host.withdrawTask(id) else {
            return SZJSONRPC.encode(["cancelled": false, "reason": Self.taskGoneReason(id, host: host)])
        }
        return SZJSONRPC.encode(["cancelled": true])
    }

    /// Why a task could not be amended or cancelled — a running task is a different situation from
    /// one that never existed, and saying which is what tells the caller what to do instead.
    private static func taskGoneReason(_ id: UUID, host: SZHost) -> String {
        host.activeRuns[id] != nil
            ? "that task is already running — message its agents to steer it"
            : "no scheduled task with that id"
    }

    private func uiSendChat(_ arguments: [String: Any]) throws -> String {
        guard let message = arguments.string("message"),
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SZMCPError.message("ui_send_chat needs a non-empty `message`")
        }
        let scope = try chatScope(arguments, tool: "ui_send_chat")
        // One entry point with the GUI composer (`SZHost.sendChat`); `.agent` origin routes a mid-run
        // message to the steer record paths instead of the user flow. Every enqueued/recorded message
        // carries its id so the caller can poll `ui_message_status`.
        switch host.sendChat(scope: scope, message: message, origin: .agent) {
        case .rejected:
            // A pre-flight refusal (provider/host not ready, dead mention) — the message will not
            // deliver. The old wire meaning of "sent" was "a turn started"; answering that here
            // would tell the caller a dropped message succeeded.
            return SZJSONRPC.encode(["status": "rejected", "scope": scope.key,
                                     "detail": "not deliverable — \(host.status)"])
        case .queued(let id):
            return SZJSONRPC.encode(["status": "queued", "message_id": id.uuidString, "scope": scope.key])
        case .recordedForReconcile(let id):
            return SZJSONRPC.encode(["status": "recorded", "message_id": id.uuidString, "scope": scope.key])
        }
    }

    /// Poll a sent message's delivery state — the MCP-shaped ack (handlers are synchronous and must
    /// never block; the in-process `awaitProcessed` is the real primitive, for in-process callers
    /// like the future behavior-tree engine). Answers from the live queue + the bounded tombstone
    /// list; a message from before a restart is honestly `unknown`.
    private func uiMessageStatus(_ arguments: [String: Any]) throws -> String {
        guard let raw = arguments.string("message_id"), let id = UUID(uuidString: raw) else {
            throw SZMCPError.message("ui_message_status needs `message_id` (a uuid from ui_send_chat)")
        }
        guard let envelope = host.mailbox.envelope(for: id) else {
            return SZJSONRPC.encode(["state": "unknown",
                                     "detail": "no record of that message (it may predate an app restart)"])
        }
        var response: [String: Any] = ["state": envelope.state.rawValue]
        if let reason = envelope.failureReason { response["reason"] = reason }
        return SZJSONRPC.encode(response)
    }

    private func uiSetInputDefault(_ arguments: [String: Any]) throws -> String {
        guard let node = arguments.uuid("node") else { throw SZMCPError.message("ui_set_input_default needs `node`") }
        guard let port = arguments.string("port") else { throw SZMCPError.message("ui_set_input_default needs `port`") }
        guard let portModel = host.store.project?.graph.node(id: node)?.contract?.inputs.first(where: { $0.name == port }) else {
            throw SZMCPError.message("no input port \(port) on node \(node)")
        }
        let value = try Self.portValue(portModel.type, from: arguments["value"])
        try requireUnfenced([node])
        // The host clamps a slider port to its declared range, exactly as the slider does. Echo the
        // applied value (like ui_move_node echoes the snapped x/y) so the agent's world model tracks
        // the truth instead of the value it asked for.
        let applied = host.setInputDefault(node: node, port: port, value: value, origin: .agent)
        var response: [String: Any] = ["set": port]
        if let json = Self.jsonValue(applied) { response["value"] = json }
        // A file that can't be read would otherwise be discovered as a black node several turns later.
        if let reason = host.store.project?.graph.node(id: node)?.unreadableInputs[port] {
            response["warning"] = reason
        }
        return SZJSONRPC.encode(response)
    }

    /// A port value as its natural JSON type — mirrors `portValue`'s coercion in reverse. Taken off the
    /// enum rather than `SZPortValue.floats`, which narrows to `Float` (echoing 1.2 as 1.2000000476…)
    /// and flattens a bool to 1/0.
    static func jsonValue(_ value: SZPortValue) -> Any? {
        switch value {
        case .float(let v): v
        case .bool(let b): b
        case .float2(let a), .float3(let a), .float4(let a),
             .colorRGB(let a), .colorRGBA(let a), .float3x3(let a), .float4x4(let a): a
        case .enumeration(let s), .string(let s): s
        case .event: nil
        }
    }

    private func uiToggleDisplay(_ arguments: [String: Any]) throws -> String {
        guard let node = arguments.uuid("node") else { throw SZMCPError.message("ui_toggle_display needs `node`") }
        guard let port = arguments.string("port") else { throw SZMCPError.message("ui_toggle_display needs `port`") }
        // Reject what the node card can't offer: the monitor icon renders for a `texture` output and
        // nothing else (SZNodeView.outputRow) — note it does not require `display: true`, which only
        // picks the run's default endpoint. `store.setRenderEndpoint` enforces the same rule but merely
        // returns false, and `toggleDisplay` then hands back the unchanged endpoint — indistinguishable
        // from a legitimate clear. Reject here so `{endpoint: null}` can only ever mean "cleared".
        let outputs = host.store.project?.graph.node(id: node)?.contract?.outputs
        guard let outputPort = outputs?.first(where: { $0.name == port }), outputPort.type == .texture else {
            throw SZMCPError.message("node \(node) has no texture output port '\(port)' — call agent_read_node to see its ports")
        }
        // A staged split/merge piece isn't on the canvas: the editor strips it from the drawn graph and from
        // hit-testing (`SZNodeEditorPanel.contentGraph` / `nodeHit`), so its monitor icon cannot be clicked.
        // The Director, which reads the raw graph, otherwise "helpfully" parks the viewport on the unbuilt
        // final stage — a black viewport for the whole run, and a dangling endpoint if the op rolls back.
        // The host reveals the pieces and repoints the endpoint itself, at commit.
        guard !host.hiddenPieces.contains(node) else {
            throw SZMCPError.message(
                "node \(node) is a staged split/merge piece, hidden until the operation commits — "
                + "the host moves the render endpoint to it then; leave the endpoint where it is")
        }
        try requireUnfenced([node])
        let endpoint = host.toggleDisplay(node: node, port: port, origin: .agent)
        if let endpoint, endpoint.node == node, endpoint.port == port {
            return SZJSONRPC.encode(["endpoint": port])
        }
        return SZJSONRPC.encode(["endpoint": NSNull()])
    }

    private func uiSetNodeBody(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_set_node_body needs `node` id") }
        guard let modeRaw = arguments.string("mode"), let mode = SZNodeBodyMode(rawValue: modeRaw) else {
            throw SZMCPError.message("ui_set_node_body needs `mode` ∈ {none, preview}")
        }
        // The same host op as the card's photo toggle — one
        // resolve+apply choreography (validation, store write, stale thumb drop, persist,
        // watch-set refresh) for human and agent edits. Its errors are the agent's guidance.
        try requireUnfenced([id])
        let body: SZNodeBody
        do {
            body = try host.applyNodeBody(
                node: id, mode: mode, port: arguments.string("port"), plugs: arguments["plugs"] as? Bool, origin: .agent)
        } catch {
            throw SZMCPError.message(String(describing: error))
        }

        var applied: [String: Any] = ["mode": body.mode.rawValue]
        if let plugs = body.plugs { applied["plugs"] = plugs }
        if let previewPort = body.previewPort { applied["previewPort"] = previewPort }
        return SZJSONRPC.encode(["body": applied])
    }

    private func uiSetNodeControls(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_set_node_controls needs `node` id") }
        guard let open = arguments["open"] as? Bool else { throw SZMCPError.message("ui_set_node_controls needs `open` (bool)") }
        if open {
            guard host.openControls(node: id) else {
                return SZJSONRPC.encode(["open": false, "reason": host.status])
            }
        } else {
            host.closeControls(node: id)
        }
        guard let panel = host.controlsPanel(for: id) else { return SZJSONRPC.encode(["open": false]) }
        return SZJSONRPC.encode(["open": true, "panel": panel.token, "title": host.panelTitle(panel)])
    }

    /// Place a library node into the graph — the Library panel's path, exposed so a test drive (and an
    /// agent that wants a shipped node verbatim, e.g. `corner-pin`) can place one without authoring it.
    private func uiAddLibraryNode(_ arguments: [String: Any]) throws -> String {
        guard let library = arguments.string("library"), SZHost.isLibraryID(library) else {
            throw SZMCPError.message("ui_add_library_node needs `library` (a library node id, e.g. corner-pin)")
        }
        let position = try placedPosition(arguments, cardSize: SZNodeLayout.promptCardSize)
        let wanted = try librarySource(arguments, key: "source", tool: "ui_add_library_node")
        guard let found = host.libraryFolder(id: library, library: wanted) else {
            throw SZMCPError.message("no library node \(library)")
        }
        let id = try host.placeLibraryItem(.library(source: found.source, id: library), position: position, origin: .agent)
        // This library has no source for the open project's platform, so what landed is the other
        // platform's copy and a run is translating it. Say so: the caller would otherwise read the
        // ordinary reply as "built and ready" and start wiring a node that cannot run yet.
        var extra: [String: Any] = ["library": library]
        if host.portingNodes.contains(id) {
            extra["porting"] = true
            extra["note"] = "\(host.mutationTitle(id)) doesn't run \(host.projectTarget.placeName) yet. "
                + "A run is writing that version now; it cannot render until that finishes."
        }
        return placedNodeResponse(id, extra: extra)
    }

    /// Copy a node already in the project, beside it unless placed: the Duplicate command's path.
    private func uiDuplicateNode(_ arguments: [String: Any]) throws -> String {
        guard let source = arguments.uuid("node") else { throw SZMCPError.message("ui_duplicate_node needs `node` (UUID)") }
        var position: SZPoint?
        if let x = arguments.double("x"), let y = arguments.double("y") { position = SZPoint(x: x, y: y) }
        let id = try host.duplicateNode(source, at: position, origin: .agent)
        return placedNodeResponse(id, extra: [:])
    }

    /// The reply to a placement: the new id, its body mode and lineage, plus the caller's own fields.
    private func placedNodeResponse(_ id: SZNodeID, extra: [String: Any]) -> String {
        host.noteRunCreatedWork([id])   // added by the run's own tooling, so it joins its work set
        var response: [String: Any] = ["node": id.uuidString]
        response.merge(extra) { _, new in new }
        if let body = host.store.project?.graph.node(id: id)?.body { response["body"] = body.mode.rawValue }
        if let lineage = host.lineage(of: id) { response.merge(lineageJSON(lineage)) { _, new in new } }
        return SZJSONRPC.encode(response)
    }

    /// Copy one node's code onto its copies (SZHost+Lineage).
    private func uiApplyToCopies(_ arguments: [String: Any]) throws -> String {
        guard let source = arguments.uuid("node") else { throw SZMCPError.message("ui_apply_to_copies needs `node` (UUID)") }
        var targets: [SZNodeID]?
        if let raw = arguments["copies"] as? [Any] {
            targets = try raw.map { item in
                guard let id = (item as? String).flatMap(SZNodeID.init(uuidString:)) else {
                    throw SZMCPError.message("ui_apply_to_copies `copies` must be node ids (UUID)")
                }
                return id
            }
        }
        let result = try host.applyNodeToCopies(source: source, to: targets, origin: .agent)
        return SZJSONRPC.encode([
            "applied": result.applied.map(\.uuidString),
            "skipped": result.skipped.map { ["node": $0.0.uuidString, "reason": $0.1] },
        ])
    }

    /// Save a node into a library the user can write to, My Library by default (SZHost+LibrarySave);
    /// the fence is checked inside the host call.
    private func uiSaveToLibrary(_ arguments: [String: Any]) throws -> String {
        guard let id = arguments.uuid("node") else { throw SZMCPError.message("ui_save_to_library needs `node` (UUID)") }
        guard host.store.project?.graph.node(id: id) != nil else { throw SZMCPError.message("no node \(id)") }
        let into = arguments.trimmed("library").map { SZLibrarySourceID(rawValue: $0) }
        let preview = host.saveToLibraryPreview(node: id, into: into ?? .mine)
        let ref = try host.saveNodeToLibrary(node: id, name: arguments.trimmed("name") ?? preview.name,
                                             line: arguments.trimmed("description") ?? preview.line,
                                             into: into, origin: .agent)
        guard case .library(let source, let entryID) = ref else { throw SZMCPError.message("save failed") }
        return SZJSONRPC.encode(["library": host.libraryName(source), "id": entryID, "updated": preview.updates])
    }

    /// Make a new, empty library (SZHost+LibrarySources).
    func uiCreateLibrary(_ arguments: [String: Any]) throws -> String {
        guard let name = arguments.trimmed("name") else { throw SZMCPError.message("ui_create_library needs `name`") }
        let folder = arguments.trimmed("folder").map { URL(filePath: ($0 as NSString).expandingTildeInPath) }
        let library = try host.createLibrary(name: name, author: arguments.trimmed("author"), license: arguments.trimmed("license"),
                                             description: arguments.trimmed("description"), at: folder)
        return SZJSONRPC.encode(["library": library.name, "id": library.key, "folder": library.origin])
    }

    /// Add a library from a link or a folder (SZHost+LibrarySources).
    func uiAddLibrary(_ arguments: [String: Any]) async throws -> String {
        let library: SZAddedLibrary
        if let folder = arguments.trimmed("folder") {
            library = try host.addLibraryFolder(at: URL(filePath: (folder as NSString).expandingTildeInPath))
        } else if let link = arguments.trimmed("link") {
            library = try await host.addLibraryLink(link)
        } else {
            throw SZMCPError.message("ui_add_library needs `link` or `folder`")
        }
        return SZJSONRPC.encode(["library": library.name, "id": library.key,
                                 "nodes": host.addedLibraryCount(library.key)])
    }

    /// Coerce a JSON `value` to the port's declared type. Numbers arrive as JSON numbers or as numeric
    /// strings ("14", "true", "[0.1, 0.2]") — MCP clients serialise a loosely-typed argument as text.
    static func portValue(_ type: SZPortType, from raw: Any?) throws -> SZPortValue {
        func got() -> String {
            switch raw {
            case nil: "nothing"
            case let s as String: "\"\(s)\""
            case let v?: "\(v)"
            }
        }
        // A numeric string is parsed with the JSON number grammar, not `Double(_:)` — which also accepts
        // "nan", "inf" and hex floats ("0x1p3"). And whatever the form, the value must be finite: a NaN
        // compares false against every bound, so it survives the slider's clamp and lands in the runtime's
        // uniform buffer as a black frame nobody can trace back to a tool call.
        func finite(_ value: Double?) -> Double? { (value?.isFinite ?? false) ? value : nil }
        func number() throws -> Double {
            if let n = raw as? NSNumber, let d = finite(n.doubleValue) { return d }
            if let s = raw as? String, let d = finite(Self.jsonNumber(s)) { return d }
            throw SZMCPError.message("value must be a finite number (got \(got()))")
        }
        func array(_ count: Int) throws -> [Double] {
            var elements: [Any]? = raw as? [Any]
            if elements == nil, let s = raw as? String, let data = s.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                elements = parsed as? [Any]
            }
            let numbers = elements?.compactMap { finite(($0 as? NSNumber)?.doubleValue) }
            // One refusal for every way the array can be wrong (missing, mistyped entry, wrong arity), and
            // like the others it names what the agent sent — a count would answer a question nobody asked.
            guard let numbers, numbers.count == elements?.count, numbers.count == count else {
                throw SZMCPError.message("value must be an array of \(count) finite numbers (got \(got()))")
            }
            return numbers
        }
        func string() throws -> String {
            guard let s = raw as? String else { throw SZMCPError.message("value must be a string (got \(got()))") }
            return s
        }
        switch type {
        case .float: return .float(try number())
        case .bool:
            if let n = raw as? NSNumber { return .bool(n.boolValue) }
            if let s = raw as? String {
                switch s.trimmingCharacters(in: .whitespaces).lowercased() {
                case "true", "1": return .bool(true)
                case "false", "0": return .bool(false)
                default: break
                }
            }
            throw SZMCPError.message("value must be a bool (got \(got()))")
        case .float2: return .float2(try array(2))
        case .float3: return .float3(try array(3))
        case .float4: return .float4(try array(4))
        case .colorRGB: return .colorRGB(try array(3))
        case .colorRGBA: return .colorRGBA(try array(4))
        case .float3x3: return .float3x3(try array(9))
        case .float4x4: return .float4x4(try array(16))
        case .enumeration: return .enumeration(try string())
        case .string: return .string(try string())
        case .event: return .event
        case .texture, .floatArray: throw SZMCPError.message("\(type.rawValue) inputs have no default value")
        }
    }

    /// A numeric string read with the JSON number grammar — the same one the array form parses with, so
    /// "14" / " 0.6 " / "1e3" pass while "nan", "inf", "0x1p3" and "14x" do not. The leading-character
    /// guard keeps JSON's other literals out: `true` would otherwise parse as the number 1.
    private static func jsonNumber(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "-" || first.isNumber else { return nil }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8),
                                                            options: [.fragmentsAllowed]) else { return nil }
        return (parsed as? NSNumber)?.doubleValue
    }

    private func uiShowPanel(_ arguments: [String: Any]) throws -> String {
        host.showPanel(try panelIDArgument(arguments, key: "panel"))
        return panelLayoutJSON()
    }

    private func uiClosePanel(_ arguments: [String: Any]) throws -> String {
        let id = try panelIDArgument(arguments, key: "panel")
        // The close no-ops on the last panel and on one that isn't open (tile or pop-out). Report
        // what happened rather than echoing a layout that silently didn't change.
        guard host.panelLayout.contains(id) || host.isPoppedOut(id) else {
            return refusedPanelOp("closed", "the \(id.token) panel isn't open")
        }
        host.closePanel(id)
        guard !host.panelLayout.contains(id) && !host.isPoppedOut(id) else {
            return refusedPanelOp("closed", "the last panel can't be closed")
        }
        return SZJSONRPC.encode(["closed": true, "layout": panelLayoutObject(),
                                 "popped_out_panels": poppedOutTokens()])
    }

    private func uiMovePanel(_ arguments: [String: Any]) throws -> String {
        let panel = try panelIDArgument(arguments, key: "panel")
        guard let zone = arguments.string("zone").flatMap(SZPanelDropZone.init(rawValue:)) else {
            throw SZMCPError.message("`zone` must be one of: left, right, top, bottom, center")
        }
        if arguments["onto"] != nil {
            host.movePanel(panel, onto: try panelIDArgument(arguments, key: "onto"), zone: zone)
        } else {
            guard zone != .center else {
                throw SZMCPError.message("`zone` can't be \"center\" without `onto`"
                    + " (a swap is between two panels)")
            }
            host.pinPanel(panel, to: zone)
        }
        return panelLayoutJSON()
    }

    private func uiClonePanel(_ arguments: [String: Any]) throws -> String {
        let source = try panelIDArgument(arguments, key: "panel")
        // Diagnose the refusal precisely — the gates mirror canClonePanel's, spelled out so the
        // caller learns which one bit.
        guard source.kind.isCloneable else {
            return refusedPanelOp("cloned", "\(source.kind.rawValue) isn't cloneable")
        }
        guard host.panelLayout.contains(source) else {
            return refusedPanelOp("cloned", "the \(source.token) panel isn't open")
        }
        guard let clone = host.clonePanel(source) else {
            return refusedPanelOp("cloned",
                                  "all \(source.kind.maxInstances) \(source.kind.rawValue) tiles already exist")
        }
        return SZJSONRPC.encode(["cloned": true, "id": clone.token, "layout": panelLayoutObject(),
                                 "popped_out_panels": poppedOutTokens()])
    }

    private func uiPopoutPanel(_ arguments: [String: Any]) throws -> String {
        let id = try panelIDArgument(arguments, key: "panel")
        guard SZHost.popoutAllowedKinds.contains(id.kind) else {
            return refusedPanelOp("popped_out", "\(id.kind.rawValue) panels can't pop out")
        }
        guard !host.isPoppedOut(id) else {
            return refusedPanelOp("popped_out", "the \(id.token) panel is already popped out")
        }
        guard host.panelLayout.contains(id) else {
            return refusedPanelOp("popped_out", "the \(id.token) panel isn't open")
        }
        guard host.panelLayout.presentIDs.count > 1 else {
            return refusedPanelOp("popped_out", "the last panel can't pop out")
        }
        var frame: NSRect?
        if let x = arguments.double("x"), let y = arguments.double("y"),
           let width = arguments.double("width"), let height = arguments.double("height") {
            frame = NSRect(x: x, y: y, width: width, height: height)
        }
        host.popOutPanel(id, frame: frame)
        let applied = host.poppedOutPanels[id]
        return SZJSONRPC.encode(["popped_out": true,
                                 "frame": ["x": applied?.x ?? 0, "y": applied?.y ?? 0,
                                           "width": applied?.width ?? 0, "height": applied?.height ?? 0],
                                 "layout": panelLayoutObject(),
                                 "popped_out_panels": poppedOutTokens()])
    }

    private func uiDockPanel(_ arguments: [String: Any]) throws -> String {
        let id = try panelIDArgument(arguments, key: "panel")
        guard host.isPoppedOut(id) else {
            return refusedPanelOp("docked", "the \(id.token) panel isn't popped out")
        }
        let onto = arguments.string("onto")
        let zone = arguments.string("zone")
        if onto != nil || zone != nil {
            // The explicit-target (drag-to-dock) path: both args or neither.
            let target = try panelIDArgument(arguments, key: "onto")
            guard let zone = zone.flatMap(SZPanelDropZone.init(rawValue:)), zone != .center else {
                throw SZMCPError.message("`zone` must be one of: left, right, top, bottom"
                    + " (docking only splits — a detached panel has nothing to swap with)")
            }
            guard host.panelLayout.contains(target) else {
                return refusedPanelOp("docked", "the \(target.token) panel isn't open to dock onto")
            }
            host.dockPanel(id, onto: target, zone: zone)
        } else {
            host.dockPanel(id)
        }
        return SZJSONRPC.encode(["docked": true, "layout": panelLayoutObject(),
                                 "popped_out_panels": poppedOutTokens()])
    }

    /// A structured panel-op refusal: `{<verb>: false, reason, layout, popped_out_panels}`.
    /// The token array is deliberately not named "popped_out": that is ui_popout_panel's verb key,
    /// and a dictionary literal with a duplicate key traps at runtime.
    private func refusedPanelOp(_ verb: String, _ reason: String) -> String {
        SZJSONRPC.encode([verb: false, "reason": reason, "layout": panelLayoutObject(),
                          "popped_out_panels": poppedOutTokens()])
    }

    private func panelIDArgument(_ arguments: [String: Any], key: String) throws -> SZPanelID {
        guard let id = arguments.string(key).flatMap(SZPanelID.init(token:)) else {
            throw SZMCPError.message("`\(key)` must be one of: "
                + Self.panelTokens.joined(separator: ", "))
        }
        return id
    }

    /// The popped-out panels as tokens, sorted for stable assertions.
    private func poppedOutTokens() -> [String] {
        host.poppedOutPanels.keys.sorted().map(\.token)
    }

    /// The layout tree after a panel op — lets a closed-loop test assert the exact resulting shape.
    private func panelLayoutJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(host.panelLayout.root),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    /// The same tree as a JSON object, for nesting inside a response body.
    private func panelLayoutObject() -> Any {
        guard let data = try? JSONEncoder().encode(host.panelLayout.root),
              let object = try? JSONSerialization.jsonObject(with: data) else { return [:] as [String: Any] }
        return object
    }
}
