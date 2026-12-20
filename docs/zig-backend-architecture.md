# Zig Backend Architecture

Status: the Zig 0.17.1 sidecar implements the private adapter protocol and an initial independent
LSP surface: lifecycle, incremental UTF-16 document sync, diagnostics, local workspace scanning,
document symbols, definition/declaration, references, highlights, hover, completion, signature help,
prepare-rename/rename, folding ranges, resource links, native-symbol metadata and a basic experimental
document-formatting request. Godot 3.6.2 and 4.5.1
API catalogs are embedded in the binary and published through Godot's `gdscript/capabilities`
notification after initialization. This is not yet feature-complete parity with Godot's GDScript
language server: full expression parsing, generation-specific validation, type inference, engine-equivalent
diagnostics and editor integration are still incomplete. The standalone executable runs without Node.js
or Godot. The extension's TypeScript adapter and providers remain part of the VS Code integration;
Windows and Linux x64 sidecars are included by the packaging configuration.
Workspace symbol queries and global completions answer from the sidecar when it is available,
the adapter exposes `parse` as an
opt-in call, and the status dashboard reports the native counters. The default `local` mode runs the
TypeScript semantic service over the bundled engine API catalog without connecting to Godot; the
semantic providers prefer the existing TypeScript analysis path and use native same-document and
cross-file workspace queries to fill supported gaps before their engine fallback.

This document is the contract for moving the GDScript analysis core into a native Zig 0.17.1 process.
It defines the process lifecycle, the wire protocol, the offset model, the failure semantics and the
migration order. Anything not stated here is out of scope for the current phase.

## Scope and non-goals

The extension keeps a thin TypeScript adapter because VS Code APIs (providers, webviews, debugger
sessions, configuration, extension lifecycle) are a JavaScript surface. Zig owns the algorithms that
walk GDScript source: lexing, parsing, semantic indexing and queries. Its standalone formatter is an
experimental lexical-spacing prototype, separate from the extension's TextMate-based formatter.

The first slice deliberately did not change user-visible behaviour. The symbol mirror keeps that
property: no configuration key is added, no default changes, the returned symbol order is the same
order the TypeScript index produced, and the Godot language server remains the fallback for semantics
the local model cannot establish safely. The TypeScript lexer, parser and symbol index stay in place
as the reference implementation and as the fallback path.

The standalone formatter tracks string state across lines and leaves multiline literal lines unchanged,
including trailing whitespace, blank lines, comments and CRLF within the literal. It recognizes string
prefixes, node paths and numeric exponents, then re-lexes each changed line to reject token-changing
spacing. An opening parenthesis keeps the space of a preceding assignment or binary operator
(`var grouped=(1+2)*3` becomes `var grouped = (1 + 2) * 3`) while keywords and callable names stay
attached, and `%` after an operand remains modulo instead of being read as unique-node shorthand.
LSP formatting requires valid `tabSize` and `insertSpaces`; optional `insertFinalNewline` and
`trimFinalNewlines` control final newlines, and `trimTrailingWhitespace` trims only outside multiline
literals. Existing final-newline state is preserved by default. `tabSize` and `insertSpaces` also
drive reindentation: the formatter derives each statement's level from the source's own indentation
stack (an increase opens a suite, a decrease closes one), writes spaces or tabs for that level, and
keeps continuation lines inside open brackets and multiline literals verbatim. Standalone comments
can close a level but never open one, and conflict-marker lines are left untouched.

Standalone formatting also wraps long calls with at least two arguments. Optional LSP formatting
properties `maxLineLength` (default 100, clamped to 40–240) and `continuationIndentLevel` (default 1,
clamped to 1–4) control this layout; supplied values must be integers. Width uses UTF-16 columns and
the client's tab stops. A growing delimiter stack separates arguments without splitting nested
calls, arrays, dictionaries or strings. The opening line, every argument line and the closing suffix
must fit; otherwise that candidate stays unchanged. Trailing commas, expression suffixes, CRLF and
the final-newline state are preserved. Comments, lambdas, declarations, inline control suites,
explicit continuations and malformed delimiter ranges are excluded. Existing multiline layouts
remain verbatim, so applying formatting twice yields the same result. These are standalone protocol
options; the extension's registered formatter continues to use its TextMate implementation.

Still outside the implemented scope:

- full Godot language-server parity: engine-aware type checking, complete formatter parity (it
  normalizes token spacing, suite indentation and eligible multi-argument calls but not the full
  TextMate line-wrapping rules or Godot editor style),
  general scene and resource parsing, debug protocol
  and the Godot LSP bridge. Code lens, color presentation and Godot 4 save-wait requests answer with
  the same empty results as the official handlers, so they are no longer open gaps;
- persistent state or caches on disk. The project root is scanned once at `initialized` and individual
  files are refreshed from file notifications; there is no background project scanner;
- code signing, Marketplace signing, and packaged builds for platforms other than Windows x64 and
  Linux x64;
- multi-workspace hosting. The design target is one sidecar per workspace folder to keep the failure
  domain small; the current adapter owns one process per adapter instance and does not pool processes
  across workspaces.

## Why a sidecar

The analysis core is CPU-bound and allocation-heavy. Running it in the extension host ties every parse
to the single JavaScript thread that also serves the editor UI, and a crash takes the extension down
with it. A separate process gives the core its own thread, its own arena allocators and a hard failure
boundary: if the sidecar dies, the adapter restarts it and the TypeScript path answers until the new
process is healthy.

The sidecar is a local child process, never a network service. It binds no port, opens no socket and
expects no inbound connection.

## Process model

```text
VS Code extension host (TypeScript)
        |
        |  stdin  : Content-Length framed JSON-RPC request
        |  stdout : Content-Length framed JSON-RPC response
        |  stderr : human-readable diagnostics only
        v
neo-godot-backend (Zig 0.17.1, one process per adapter instance)
```

One long-lived process per adapter instance. The extension creates one adapter during activation and
warms it with `start()`, which spawns the process and completes the handshake without sending a user
request. Keeping it warm means the first workspace symbol query and the dashboard both see the same
process. The process stays alive for the lifetime of the adapter and stops on extension deactivation.
If the binary is missing or incompatible, activation still succeeds and the TypeScript path answers.
The design target is one process per workspace folder; adapters are not pooled across workspaces yet.
The process is spawned with `stdio: ["pipe", "pipe", "pipe"]` so the extension host controls all
three streams.

Rules that follow from the transport:

- stdout carries protocol frames and nothing else. A stray `print` corrupts the stream, so the backend
  never logs to stdout; diagnostics go to stderr and are surfaced through the extension output
  channel.
- stdin EOF means the adapter is gone; the backend exits with code 0 without emitting an error frame.
- stderr is best-effort. The adapter drains it so a chatty child cannot block on a full pipe, but the
  protocol contract never depends on it.

### Lifecycle

1. The adapter resolves the executable, spawns it and attaches stream readers.
2. The adapter sends `health` and waits with a bounded timeout. Any response that does not advertise a
   compatible `protocolVersion` marks the backend unusable for this session.
3. Requests are multiplexed by id. The adapter may have many in flight; the backend answers in
   completion order.
4. `$/cancelRequest` is a notification. The standalone session records the target id (bounded to 64
   pending entries) and answers that request with `-32800` if it has not been dispatched yet; the
   adapter still drops the pending promise locally so a cancelled request never resolves a provider.
5. On deactivation the adapter sends `shutdown`, waits briefly for the response, then sends `exit`
   semantics by closing stdin. If the process has not exited after a short grace period it is killed.
6. If the process exits unexpectedly, every pending request rejects with a single `backend exited`
   error, the adapter marks the backend unavailable, and the next request attempts one respawn.

Restarts are bounded: a crash loop that exceeds the retry budget disables the sidecar for the rest of
the session and leaves the TypeScript path in charge. The adapter never spawns from inside a tight
retry loop without a delay.

### Version handshake

`health` is the only mandatory method. It returns:

```json
{
  "protocolVersion": 1,
  "backendVersion": "0.3.0",
  "zigVersion": "0.17.1",
  "capabilities": ["lex", "parse", "symbols", "status", "documents", "declarations", "references", "rename", "highlights", "definition", "hover", "signatureHelp", "completion"]
}
```

The adapter treats `protocolVersion` as exact-match for now: mixing 1 with 2 is a protocol error, not a
negotiation. `capabilities` lets a newer backend advertise methods the adapter may call conditionally,
so adding a method does not require a protocol bump. `zigVersion` is informational; the compiler that
built the binary is recorded in CI, not inferred at runtime.

`parse` is advertised by every current build and requires no state. `symbols` is advertised only by a
process that owns a workspace symbol store, which is every process spawned by `src/main.zig`. `status`
is advertised only by a process that owns a metrics registry, which is again every process spawned by
`src/main.zig`. The capability list stays `["lex", "parse"]` for a stateless server, so a test or an
embedder that runs the request path without a store cannot be told to call `symbols/*` or `status`.
Capabilities are recorded during the handshake and cleared when that process exits, so a restarted
sidecar is re-interrogated instead of inheriting the previous answer.

The `documents` capability and its query capabilities are advertised only when the server owns a
resident document store. `src/main.zig` creates this store; stateless handlers advertise none of these
methods. Each optional query checks its capability after startup, so older binaries remain usable.

The adapter records `parse` but still requires only `lex` to accept a handshake. `parse()` checks the
recorded capability after startup and rejects with `Zig backend does not advertise the parse
capability.` instead of sending a request that an older binary would answer with `-32601`. A backend
from before 0.3.0 therefore keeps serving `lex` while the caller falls back to `parseGDScript`.

## Framing

Messages use the language-server header format: ASCII headers, a blank line, then a UTF-8 JSON body.

```text
Content-Length: 42\r\n
\r\n
{"jsonrpc":"2.0","id":1,"method":"health"}
```

Rules:

- `Content-Length` is required and byte-exact. It counts body bytes, not characters.
- Header names are matched case-insensitively. Unknown headers are ignored for forward compatibility.
- Both `\r\n` and `\n` terminate header lines and the blank separator line; writers always emit `\r\n`.
- A frame body may be at most 16 MiB (`16 * 1024 * 1024`). A larger `Content-Length` is a framing
  error: emit one structured error and close.
- A missing or non-numeric `Content-Length`, or a header block over 8 KiB, is a framing error. There is
  no way to resynchronise a stream whose length is unknown, so the process exits.
- A framing error is reported as JSON-RPC parse error `-32700` with `id: null`, then the process exits.
- Multiple frames may arrive in one read and one frame may span many reads; the reader must not assume
  that a read boundary aligns with a frame boundary.
- Each response is written and flushed before the reader blocks again. Batching would add latency for
  no throughput gain on small messages.

## Message shape

Requests follow JSON-RPC 2.0. The `jsonrpc` field is emitted as `"2.0"` on every message and accepted on
input; a missing version is tolerated for local adapters but never produced by us.

Request:

```json
{"jsonrpc":"2.0","id":7,"method":"lex","params":{"sourceBase64":"...","encoding":"utf16le"}}
```

Success:

```json
{"jsonrpc":"2.0","id":7,"result":{"tokens":[]}}
```

Error:

```json
{"jsonrpc":"2.0","id":7,"error":{"code":-32602,"message":"invalid params","data":{"detail":"unknown encoding"}}}
```

Error codes are the JSON-RPC set:

| Code | Meaning |
| --- | --- |
| `-32700` | parse error: body is not JSON |
| `-32600` | invalid request: wrong shape, missing method, bad id type |
| `-32601` | unknown method |
| `-32602` | invalid params: missing field, wrong type, bad base64, unknown encoding |
| `-32603` | internal error: allocation failure or an unexpected backend fault |

An error carries the request id when the id could be read; a parse error with no recoverable id uses
`null`. Notifications (no `id`) are never answered, including when they fail.

### Request ids

Ids are strings or numbers as produced by the adapter; the backend echoes them verbatim. The adapter
generates monotonically increasing integers, so number ids are the normal case and string ids exist
only because the protocol permits them. Ids are scoped to a connection; a respawn invalidates every
pending id.

## UTF-16 offset contract

VS Code positions are UTF-16 code units, not code points and not bytes. The backend must produce the
same numbers as JavaScript `String.prototype.length` and `slice`. Two consequences shape the wire
format:

1. Source text crosses the boundary as base64 of UTF-16LE code units. Passing UTF-8 would force a
   conversion that can silently change offsets for non-BMP text and isolated surrogates.
2. Token values come back the same way (`valueBase64`), so the adapter can rebuild the exact JavaScript
   string, including lone surrogates, without a lossy JSON decode.

The JSON envelope is never used to carry GDScript text or token values directly. Metadata such as
methods, ids and error codes is plain ASCII JSON.

Every offset in a token (`start`, `end`, `character`) counts UTF-16 code units. `line` is zero-based and
is not affected by CRLF: a CRLF pair is one newline token and advances the line by one.

Surrogate pairs occupy two code units. The lexer never decodes them; it copies code units, which is why
the Zig implementation stores the decoded source as `[]const u16` and mirrors the JavaScript slicing
rules exactly.

## The `lex` method

`lex` is a differential-tested reimplementation of `src/analyzer/lexer.ts`. Its contract is the token
stream that the existing parser consumes, including quirks that the parser relies on. It is not a
cleaner lexer and must not "fix" observable token shapes.

Params:

```json
{"sourceBase64":"<base64 of UTF-16LE code units>","encoding":"utf16le"}
```

Result:

```json
{"tokens":[{"kind":"identifier","valueBase64":"...","start":0,"end":4,"line":0,"character":0,"indent":0}]}
```

Kind is one of `identifier`, `number`, `string`, `operator`, `punctuation`, `newline`, `eof`.

Behavioural requirements, all inherited from the TypeScript lexer:

- identifiers start with `_`, `A-Z` or `a-z` and continue with those plus digits;
- numbers start with a digit, or with `.` followed by a digit, and continue with identifier
  characters or `.`; a sign directly after `e`/`E` stays inside the token (`4e+5`), so `..`
  and repeated decimal points remain part of one token rather than a range operator;
- `#` starts a comment that runs to the next CR or LF and produces no token;
- CRLF and bare LF/CR each produce one `newline` token valued `"\n"`;
- leading spaces and tabs on a line advance both `indent` and `character`; other whitespace advances
  only `character`;
- three-character operators are tried before two-character ones;
- `\` inside a string escapes the next code unit, including a quote or a newline;
- an unescaped CR or LF ends a string without consuming it;
- an unknown code unit is consumed silently;
- the final token is `eof` with an empty value and `start == end == source length`;
- the whitespace `indent` of the current line is copied to every token, and to `eof`.

The last point has a sharp edge worth stating: a backslash at the very end of a string consumes two code
units, so `end` and `character` can run past the source length. The token value is still clipped to the
source. The Zig implementation reproduces the numeric overshoot because the TypeScript parser asserts on
token positions and the two implementations must agree before any provider switch.

## The `parse` method

`parse` is a differential-tested reimplementation of `src/analyzer/parser.ts`, which stays the contract
and the fallback. It covers the declaration level of that parser: the top-level cursor, nested classes,
enums, annotations, parameters, `extends`, function body ranges and the diagnostics the TypeScript
implementation reports. It is not an expression Pratt parser, and it does not add an AST the TypeScript
model lacks.

Params:

```json
{"sourceBase64":"<base64 of UTF-16LE code units>","encoding":"utf16le"}
```

Result:

```json
{
  "strings": ["<base64 of UTF-16LE code units>", "..."],
  "ast": {
    "kind": "script",
    "range": {"start": {"offset": 0, "line": 0, "character": 0}, "end": {"offset": 0, "line": 0, "character": 0}},
    "declarations": []
  },
  "diagnostics": []
}
```

The response keeps text out of the JSON body. Every string field in `ast` is an index into `strings`,
and each table entry is base64 of UTF-16LE code units, so lone surrogates and non-BMP text survive the
round trip unchanged. The table is a compact index over the request's UTF-16 units; it does not dedupe.
Diagnostic messages are interned after all AST fields, and `diagnostics[i].message` is the index of the
i-th appended message rather than an index the AST could collide with. `diagnostics[i].severity` is
always `error`, matching every diagnostic the TypeScript parser produces.

Optional fields are explicit. `name`, `type`, `value`, `defaultValue`, `returnType`, `extendsName` and
`members[i].value` are `null` when the TypeScript node has no such property value, and `bodyRange` is
`null` for a function without an indented body. Enum declarations use `"kind":"enum"`; anonymous enums
still carry a `nameOffset` field set to `null`. Every declaration other than `extends` carries
`nameOffset`, and `extends` omits the field entirely, so the adapter can reject a response that adds a
key the TypeScript AST would not have.

The adapter rebuilds the JavaScript object with the same key set, including keys whose value is
`undefined`, which keeps `assert.deepEqual` against `parseGDScript` exact. A response with a missing
field, an out-of-range string index, or an unrecognised kind rejects with
`Zig backend returned a malformed parse result.`; it never throws out of the promise chain.
Class children are decoded breadth-first with a growable frontier, avoiding recursive JavaScript
calls. Parsing, document symbol collection, AST encoding and response decoding use allocator-backed
or heap-backed iterative walks, so class depth is bounded by available memory and the LSP frame
limit rather than a fixed nesting count or the main thread's native stack. The TypeScript reference
parser remains the fallback for other providers and may still reach its own runtime recursion limit
on deeply nested input; the opt-in Zig parse path does not call it.

The AST encoder uses fresh `std.json.Stringify` instances for individual declarations and ranges,
and writes the declaration arrays through `beginWriteRaw`. This preserves string-table order and
wire fields without recursive subtree calls. Parser, protocol and document-store tests cover 1100
levels, while the process-level adapter test accepts 1101 levels and then successfully handles
another request. A 300-level differential case matches the TypeScript parser.

`parse` is opt-in. No provider calls it yet, and the default analysis path remains the TypeScript
parser, so a native bug can cost at most the caller that asked for it.

## The `symbols` family

`symbols/*` is the first provider integration. The sidecar keeps a compact copy of the workspace symbol
table so a query returns an ordered id vector instead of symbol objects, and the extension host never
flattens, filters and sorts the whole index on its own thread.

`src/index/symbol_index.ts` stays authoritative. It owns the `IndexedSymbol` objects, the provider
payloads and the observable order. The native store only answers "which ids match, in what order"; the
TypeScript mirror maps those ids back to the objects the index already holds.

### Methods

| Method | Params | Result |
| --- | --- | --- |
| `symbols/digest` | none | `{"revision":N,"files":F,"symbols":S}` |
| `symbols/ingest` | `{"revision":N,"files":[{"uri":"...","symbols":[{"name":"...","start":0,"end":5}]}]}` | `{"revision":N,"files":[{"uri":"...","idsBase64":"..."}]}` |
| `symbols/remove` | `{"revision":N,"uri":"..."}` | `{"revision":N}` |
| `symbols/query` | `{"revision":N,"query":"..."}` | `{"revision":N,"idsBase64":"..."}` |
| `symbols/clear` | `{"revision":N}` | `{"revision":N}` |

`ingest` replaces every symbol of each named file and leaves other files alone. Ids in the result are
listed in input order, so the caller can pair the i-th id with the i-th symbol it sent without a second
key on the wire. An empty `symbols` array removes that file's symbols while keeping the file known.

Ids are stored as unsigned 32-bit integers and cross the boundary as standard base64 of little-endian
u32 words. The adapter decodes them into a `Uint32Array`, which is compact enough to compare and index
without allocating one object per symbol.

### Revisions

The store carries one revision per sidecar process. Every mutation (`ingest`, `remove`, `clear`) must
send a revision strictly greater than the revision the store currently holds, and a query must name the
current revision exactly. A mutation that does not advance returns `-32602` with `"stale revision"` and
leaves the table untouched; a query against an older or newer revision fails the same way.

The revision exists because the store is shared by every client connected to one sidecar process: two
clients both counting from zero would let a table rebuilt for one workspace overwrite a newer one. The
mirror therefore reads `symbols/digest` before it rebuilds and starts from
`max(server revision, tracked revision) + 1`, retries once from a fresh resync when a mutation loses a
race, and drops a query result whose revision changed while the request was in flight.

### Input restrictions

`uri` and `name` must be printable ASCII (`0x20` to `0x7e`). A control byte or a non-ASCII byte is
rejected with `-32602` and the table is left alone. This keeps the native comparator exact: ASCII case
folding and the punctuation table below cover the whole input domain, so no locale data can change the
order inside the store.

### Ordering

`workspaceSymbols(query)` in the TypeScript index sorts with `Intl.Collator`, and that order is visible
in the Quick Pick list and in the completion list. The native comparator reproduces it for printable
ASCII:

1. punctuation ordered as `` _-,;:!?.'"()[]{}@*/\&#%`^+<=>|~$ ``, then `0`-`9`, then letters with both
   cases sharing one primary rank;
2. shorter prefix first when one string is a prefix of the other;
3. lowercase before uppercase at the first differing position;
4. the remaining code unit order.

Ties on name fall back to `uri`, then `start`, then the id, which makes the order total. Matching is a
case-insensitive substring test on the ASCII-folded name; an empty query matches every symbol.

ICU data differs between hosts, so `src/index/ascii_collation.ts` compares the host `Intl.Collator`
with the native comparator on a probe set before the fast path is enabled. A host that disagrees, for
example `tr-TR` where `I` and `i` do not match, keeps the TypeScript path for the session. The probe
runs once and is cached.

### Mirror lifecycle

`src/index/zig_symbol_mirror.ts` sits between `LanguageService` and the sidecar:

- it observes `upsert`, `remove` and `clear` from the language service and debounces one flush per 16 ms;
- a flush packs files into requests of at most 2048 files and about 8 MiB of estimated JSON, measured as
  48 bytes plus the name length per symbol and 32 bytes plus the uri length per file, which is an upper
  bound for printable ASCII;
- more than 64 individual removals trigger one resync instead of one request per uri;
- a resync reads the digest, clears the table at a newer revision, ingests every file in batches and
  then verifies `files` and `symbols` against the snapshot before marking the copy synchronized;
- an edit that arrives while a request is in flight keeps its newer stamp and is sent again next round,
  and a single file larger than one request disables the mirror instead of truncating it;
- the mirror stores the symbols `SymbolIndex` captured, so a body edit that shifts a declaration leaves
  the mirrored range unchanged until the next API change, which is what the index answers with.

The mirror answers `undefined` whenever it cannot prove the native table matches the index: binary
missing, capability absent, host collation disagreeing, non-ASCII name or uri, oversized file, a failed
flush, or a query that exceeded the 150 ms budget. Every caller then uses the synchronous TypeScript
index, which is what produced the answer before this change.

Cached query results are only served while no upsert or removal is pending, because the native table
lags the index by up to one flush. The cache holds 128 entries and is cleared on every table change, so
it cannot grow with the size of the workspace.

### Consumers

- `WorkspaceSymbolProvider` returns a promise only when a mirror is attached; without one it still
  answers synchronously from the index.
- Global completion (`prefix` without a preceding `.` or `(`) queries the mirror for the current word and
  passes the ordered table into `SemanticQueryEngine.getCompletionsWithWorkspace`. Member completions skip
  the mirror entirely. A count check on workspace names replaces the previous linear `some` scan per
  builtin.

The completion path deliberately does not write the semantic cache from a mirrored result. That cache is
keyed by the synchronous index state, and a table one flush behind would poison it for later requests.

## The `status` method

`status` reports what the sidecar has done since it started. It carries no parameters and returns the
build versions, the process uptime and one counter row per instrumented module:

```json
{
  "backendVersion": "0.3.0",
  "zigVersion": "0.17.1",
  "protocolVersion": 1,
  "uptimeMs": 48213,
  "scratch": { "lastBytes": 2048, "peakBytes": 4096 },
  "modules": [
    { "name": "request", "label": "Request (end to end)", "driver": "zig", "requests": 12, "meanMicros": 214, "maxMicros": 1900 },
    { "name": "lexer", "label": "Lexer", "driver": "zig", "requests": 9, "meanMicros": 120, "maxMicros": 640 },
    { "name": "parser", "label": "Parser", "driver": "zig", "requests": 3, "meanMicros": 480, "maxMicros": 1200 },
    { "name": "symbols", "label": "Symbol Index", "driver": "zig", "requests": 0, "meanMicros": 0, "maxMicros": 0 }
  ]
}
```

`name` is the stable wire identifier, `label` is display text the dashboard renders, and `driver` names
the language that executes the module. Modules are always emitted in the fixed order above, so a
consumer can index the array instead of searching it. `requests` is the number of completed calls;
`meanMicros` and `maxMicros` describe their duration, and both are zero before the first call.

The `request` row measures the whole dispatch of a frame, excluding framing, and is recorded before the
method runs; the per-module rows measure only their own section. That split keeps an unaccounted method
visible in the totals instead of vanishing from the table.

`scratch.lastBytes` is the retained capacity of the transaction arena after the most recent request and
`scratch.peakBytes` is the largest value it ever reached. The arena is reset, not freed, between
requests, so the last value is the steady-state working set of the heaviest recent call and the peak
shows what a single large document once needed.

Counters live in a `Registry` created once in `src/main.zig` and passed down through `runWithStore`. A
server built without a registry answers `status` with `-32601` and does not advertise the capability,
so the adapter checks `capabilities.status` before sending the request. That check runs after
`withProcess` has spawned the sidecar and completed its handshake, because a fresh adapter has not seen
any capability yet. Nothing is persisted: a respawn starts from zero, and the dashboard states that by
showing the process uptime next to the counters.

The dashboard itself is a plain webview (`neoGodotTools.showBackendStatus`) with no framework: the
extension host calls `status()` on `ready` and `refresh` and forwards the parsed result. The panel owns
no process; it observes the adapter created in `activate()`, which also serves the symbol mirror. The
counters therefore describe the work the extension is doing, and closing the tab cannot shut down the
backend under the language service.

The same document renders a static technology map from `src/dashboard/tech_stack.ts`. It names the
language or runtime behind the extension host, analysis pipeline, native sidecar, webviews, LSP bridge,
debugger, grammars and build tooling, and remains visible when `status` fails. The README carries the
same table for readers outside the editor.

## Cancellation

`$/cancelRequest` carries `{"id": <target>}`. The standalone session stores pending target ids
(bounded, deduplicated by text) and, when that id is dispatched later, answers `-32800` instead of
running the method. `lex`, `parse` and every `symbols/*` call are synchronous and short, so in practice
a request usually completes before its cancel arrives and a stored id is either consumed by a later
request with the same id or discarded at shutdown. The adapter removes the pending entry and stops
waiting; the late response is dropped by id, which keeps the connection usable.
The mirror adds its own budget on top: a query gives the flush 150 ms and falls back to the TypeScript
index when that expires, so a stuck sidecar delays one keystroke at most.

Because requests run sequentially, real preemption of a running method is not implemented yet:
cooperative cancellation between work units would need a concurrent dispatcher.

## Snapshots and versioning

Nothing semantic is persisted in this slice; the symbol table lives in the sidecar's process memory and
is lost on exit. It is rebuilt from the TypeScript snapshot after a restart. When document snapshots
arrive as source text, the rule is:

- the adapter sends the full text plus a monotonically increasing document version for the file;
- the backend keeps an in-memory snapshot keyed by version and rejects a stale write instead of
  applying it;
- queries name the version they were resolved against, so a provider can discard a result computed for
  an older buffer;
- snapshots are dropped on shutdown and are never written to disk.

This matches the existing TypeScript index, which already guards against stale asynchronous reads by
preferring newer in-memory state.

## Godot LSP fallback

The default `neoGodotTools.languageServer.mode` is `local`. Activation creates the local semantic
service and the optional Zig sidecar, without constructing a Godot connection manager, starting a
reconnect timer, probing a Godot executable or launching a headless editor. `hybrid` is an explicit
compatibility option for Godot diagnostics, native API documentation, shader intelligence and semantic
fallbacks. Changing the mode requires reloading the extension.

Decision (2026-12-08): make engine independence an activation boundary rather than replacing each
fallback with a second transport. Keeping automatic TCP connection would retain startup work and
executable prompts even after localizing providers. Removing the bridge entirely would discard
useful optional engine features before the local catalog and analyzer cover them. The existing
fallback objects return immediately when no engine client exists. The local parser publishes its
own syntax diagnostics from indexed snapshots; these are not engine type-checking diagnostics.

GDScript inferred type hints now consume the cached lexer and local type index instead of requesting
`documentSymbol` followed by one `hover` for each untyped declaration. Unknown types are omitted.
The accepting edit inserts the type between `:` and `=`, retaining qualified names and typed
container arguments. A document version/source check rejects stale results. Index publication
coalesces hint refreshes, including dependency edits. This removes network requests; it is not a
measured claim about end-to-end latency. Moving this provider to Zig before native bindings exist
would duplicate the semantic model and add serialization to the hot path.

### Local engine API catalog

Engine metadata no longer requires a running Godot editor. `src/language/engine_api/data/godot4.json`
and `godot3.json` are generated from the official Godot documentation XML at pinned source trees:
Godot 4.5.1 (`f62fdbde15035c5576dad93e586201f4d41ef0cb`, 1,006 classes, 22,708 members) and Godot
3.6.2 (`3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8`, 714 classes, 12,744 members). `EngineApi` exposes
classes, own members, inherited members and global-scope symbols; native symbols use
`gdscript://engine/<version>/<encoded-class>[/<encoded-member>]`. Regenerate the data with
`pnpm exec ts-node tools/generate_engine_api.ts`, which reads `api.github.com` and
`raw.githubusercontent.com`. Builtin documentation, native member ownership and definition targets
resolve against this catalog in `local` mode.

### Remaining engine-backed features

With mode `local`, no Godot connection exists, so these paths answer locally where the catalog covers
the symbol and otherwise return nothing:

- native symbol documentation for classes or symbols absent from the catalog (`providers/documentation.ts`, `providers/definition.ts`);
- Godot type-checking diagnostics and shader intelligence, available only in `hybrid`;
- fallback completion, hover, definition, references, rename and signature help when the local
  semantic result is not exact (`src/fallback/`);
- resource inspector and scene property editor engine queries (`src/resource_inspector/`, `src/scene_tools/`).

Definition navigation is fully local for the covered engine version: catalog classes, own and
inherited members, and project declarations resolve without an engine request. Project declarations
win over engine members of the same name, and the owner class reported for an inherited member is the
class that declares it.

This is a local VS Code language service with an optional Zig analysis process and a separate
standard-LSP mode. The standalone mode is useful for protocol-compatible editing but is not yet a
complete replacement for Godot's language server. Engine type-checking diagnostics, shader analysis
and the provider paths that still request `textDocument/nativeSymbol` for classes or symbols absent
from the catalog remain gaps in standalone coverage.

## Security and trust

The backend is spawned from an extension-controlled path, not from `$PATH`, and it never evaluates
GDScript. It parses text. Frame length limits bound memory per message. Standard-LSP mode reads local
`.gd` files below the workspace root for its initial index; it does not write project files or contact
a Godot process. Engine API catalogs are bundled at build time, so runtime network access is not needed.

The packaged binary is resolved relative to the extension install directory, with development-only
fallback candidates that point at the build output. An environment override
(`NEO_GODOT_TOOLS_ZIG_BACKEND`) exists for development and CI only; an untrusted workspace setting must
never choose the executable path.

## Packaging and release matrix

The binaries are built from source in CI and by `npm run build:backend` locally. They are not committed.

| Platform | Target | Artifact |
| --- | --- | --- |
| Windows x64 | `x86_64-windows` | `backend/zig-out/bin/neo-godot-backend.exe` |
| Linux x64 | `x86_64-linux` | `backend/zig-out/bin/neo-godot-backend` |

Unsupported platforms fall back to the TypeScript implementation; the extension must not fail to
activate because a binary is missing. Both x64 binaries ship in one VSIX so the same package covers
Windows and Linux. `.vscodeignore` whitelists only
`backend/zig-out/bin/neo-godot-backend` and `backend/zig-out/bin/neo-godot-backend.exe`, and
`tools/verify_vsix.sh` rejects backend sources, build metadata, compiler caches, debug symbols and a
non-executable Linux binary. CI builds both targets before packaging; the release workflow rebuilds
them before it packages the VSIX.

The release VSIX is packaged on Linux. `@vscode/vsce` passes no mode of its own to the zip writer, which
falls back to the file mode on disk. A Windows checkout has no executable bit for a Linux binary, so an
archive packaged there records `0666` and the sidecar cannot start after install. The CI and release
workflows therefore build on Ubuntu, run `chmod +x` on `zig-out/bin/neo-godot-backend`, and verify the
resulting entry with `tools/verify_vsix.sh`. A VSIX built on Windows is a local debugging artifact only.

## Rollback

The sidecar is additive. Removing the spawn, or setting the feature off, returns the extension to the
TypeScript lexer and the TypeScript symbol index with no data migration, because the backend owns no
durable state. The mirror can also be detached on its own: `LanguageService.getWorkspaceSymbolsAsync`
returns the index answer when no mirror is attached, and the workspace symbol provider goes back to
answering synchronously. Each migration step is separately revertible, so a bad parser step can be
reverted without touching the protocol layer or the symbol contract.

## Differential testing

Equivalence is proven against the TypeScript implementation, not against expectations written twice.

`src/backend/zig_backend.test.ts` spawns the real binary and compares `lex` output with `lexGDScript` on:

- ordinary declarations and indented bodies;
- LF, CRLF and mixed line endings, including trailing newlines;
- tabs versus spaces and mixed indentation;
- non-ASCII comments and identifiers outside the ASCII ranges;
- non-BMP characters and lone surrogate pairs in strings and comments;
- escape sequences, unterminated strings and a trailing backslash;
- three-character and two-character operators, plus unknown characters;
- empty input and whitespace-only input.

The comparison is structural: every field of every token must match, so a change in `indent`, `line` or
`character` fails the build. Tests `skip` when the binary is absent so a plain `npm run test:unit` works
on a fresh checkout; CI runs a separate enforced step after building the binary, where a missing binary
is a failure rather than a skip.

`src/backend/zig_backend_parse.test.ts` does the same for `parse`: it compares the whole `ast` and
`diagnostics` object with `parseGDScript` for top-level declarations, nested classes and enums,
annotations, static functions and static variables, anonymous enums, an inner class with `extends`, CRLF and mixed line
endings, non-ASCII text and lone surrogates, malformed declarations, function bodies that must not leak
declarations, and empty or whitespace-only input. It also checks that the adapter's `parse` capability
starts false and turns true after the handshake, that four concurrent parse requests keep their
results separate, that `parse` rejects after shutdown, that a 100-level nested class chain matches
`parseGDScript`, and that 300 levels reject with the documented detail while the next request still
succeeds on the same process. The Windows CI job compiles `tsconfig.test.json` and runs both
differential files against the native binary with the backend required.

`src/backend/zig_backend_references.test.ts` compares `documents/references` with
`SemanticQueryEngine.getReferences` at every offset of several fixtures and for both
`includeDeclaration` values, including inherited `self`/`super` member access. Exact TypeScript answers
must match. When the TypeScript index is not exact, native answers may extend it but must satisfy the
same-document name and range invariants described below.

`src/index/zig_symbol_mirror.test.ts` tests the mirror twice. A stub backend covers the refusal paths:
missing capability, a sidecar that will not start, a digest that does not match the snapshot, a flush
that exceeds the budget, and a non-ASCII name that arrives after the table was built. With the real
binary it also compares the native answer with `symbolIndex.workspaceSymbols` for a name set that covers
punctuation, digits and case, checks duplicate names across files fall back to uri order, follows an
upsert and a removal, rebuilds after `clear`, and runs two mirrors against one process to prove the stale
revision resync works.

Zig unit tests cover the lexer in isolation, the framing layer with in-memory readers, the store
comparator and revision guard, the `symbols/*` handlers and the store-backed server loop. They run
through `src/tests.zig`, which imports every module so the `test` blocks are reachable; testing
`src/main.zig` directly would run zero tests.

## Performance gates

The sidecar only earns its place if it beats the current path without hurting latency.

- Lexing p50 for a 1 MiB script must be at least as fast as the TypeScript lexer on the same machine.
- End-to-end round-trip overhead for a small request must stay under 1 ms p50 locally once the process
  is warm; process startup is measured separately and is amortised by the long-lived process.
- A frame copy budget: source crosses the boundary once as base64 and is decoded once. No additional
  full-text copies per token.
- No unbounded growth: pending requests, per-document snapshots, the mirror's pending maps and its query
  cache are bounded, and cancellation frees a pending entry immediately.
- A workspace query must beat the TypeScript index once the table is synchronized, and must not slow the
  first query of a session beyond the 150 ms budget.

Measured on the development machine (Windows x64, ReleaseSafe build) with a generated workspace of 5,000
files and 30,000 symbols, through the wired provider path with the mirror attached:

| Measurement | TypeScript index | Zig mirror |
| --- | --- | --- |
| `workspaceSymbols("")`, cached | 16.4-16.8 ms p50 | 0.01-0.02 ms p50 |
| `workspaceSymbols("get")`, cached | 2.1-2.2 ms p50 | about 0.01 ms p50 |
| First touch over 40 distinct needles | 2.09 ms p50 / 3.06 ms p95 | 1.51 ms p50 / 2.48 ms p95 |
| Global empty-prefix completion | 22.6-23.6 ms p50 / 25.1-27.1 ms p95 | 5.1-5.8 ms p50 / 6.6-8.3 ms p95 |

Index build for that workspace takes 204-225 ms and the first native sync 158-161 ms, paid once when the
mirror is attached. The first touch of a needle that is not cached costs one IPC round trip, measured at
1.2-1.4 ms locally; repeated queries are served from the 128-entry cache. These numbers describe this
machine and are not a CI gate.

`tools/profile_native_parse.ts` measures `parse` end to end against `parseGDScript` on the same process.
It reports the startup plus first parse separately, then p50 and p95 for each corpus after a warmup,
using 40 samples and 10 warmup iterations by default. Run it with `npx ts-node
tools/profile_native_parse.ts` after `npm run build:backend`, and override the counts with
`PROFILE_ITERATIONS` and `PROFILE_WARMUP`. It first asserts that the native result deep-equals the
TypeScript result for every corpus entry, so a benchmark run cannot hide a fidelity regression.

Measured on the development machine (Windows x64, Node v26.13.0, ReleaseSafe build):

| Corpus | UTF-16 units | TypeScript p50 / p95 | Native p50 / p95 | TypeScript / native p50 |
| --- | ---: | --- | --- | ---: |
| typical-script | 379 | 0.0391 / 0.0543 ms | 0.2685 / 0.3627 ms | 0.15x |
| generated-64 | 8,570 | 0.2165 / 0.2804 ms | 1.0753 / 1.3978 ms | 0.20x |
| generated-512 | 70,250 | 1.5133 / 2.4764 ms | 7.7835 / 9.7167 ms | 0.19x |
| generated-2048 | 286,410 | 15.4178 / 24.0241 ms | 26.642 / 37.7805 ms | 0.58x |

Startup plus the first parse took 93.9 ms, which the long-lived process pays once. The steady-state
result is the important one: the native path is 1.7x to 6.9x slower end to end than the TypeScript
parser. The parse itself is not the bottleneck; base64 encoding, the framed round trip, JSON
serialisation of the AST and decoding it back into a JavaScript object dominate. The native parser
therefore does not meet the performance gate, and no default analysis path calls it. It earns its
place only as opt-in groundwork until the protocol carries a compact AST, or a caller can amortise
the round trip over work that stays in the sidecar.

The gate for wiring this path into a provider is explicit: native `parse` must reach the same p50 as
`parseGDScript` for every corpus entry, measured by `tools/profile_native_parse.ts` on the same host
and process. Until that holds, the adapter stays opt-in and the TypeScript parser remains the only
analysis path.

These measurements come from Node 26 on one host and are not a CI gate; CI runs Node 22.x and only
checks that the differential suite passes. The direction of the result is not sensitive to that
difference, because the cost is on the wire rather than in the parser.

## Resident documents and outline queries

The resident-document boundary keeps UTF-16 source, the declaration AST and a flat outline in the
existing Zig sidecar. `documents/symbols` atomically synchronizes a document and queries its outline;
it accepts either a full `sourceBase64`, one UTF-16 offset edit with `baseVersion`, or a version-only
cache lookup. Repeated queries do not parse or transfer source. An edit invalidates the whole
declaration parse for now; this is document-level caching, not an incremental parser.

Each URI owns one arena per revision. Replacements are built before publication, stale versions and
invalid edit bounds leave the previous revision intact, and `documents/close` releases the arena.
Documents and their source units are held in growable maps with no fixed count or byte ceiling; only
the `usize` arithmetic for the running source total is checked, so an impossible overflow reports
`CapacityExceeded` instead of wrapping. It is process-local and needs no Godot runtime,
database or second process. The adapter serializes operations per URI, sends prefix/suffix text
deltas, and forgets synchronization state after a failed request or process replacement. Cancellation
does not interrupt a published synchronization; the provider discards superseded answers instead.
After a failed synchronization the adapter also closes the native document, so a reset editor version can
resynchronize from a full snapshot instead of staying stale.

### Declaration index decision

`documents/declarations` adds a lazy per-revision hash index keyed by parent container and exact
UTF-16 name. It returns indices into the same flat outline, preserving source order and avoiding a
second copy of declaration data. The adapter exposes this as an optional `declarations` capability
and maps validated indices back to cached symbols; older sidecars remain usable. Queries require the
exact synchronized version, and edits discard the index with the replaced arena. This is currently a
native query primitive and differential-test boundary, not a provider migration: an operation must
show a user-facing benefit after RPC cost before it replaces TypeScript behavior.

The request is `{uri, version, parent, nameBase64?}`: `parent: null` selects the script, and an
integer selects a class or named enum by its flat outline position. An omitted name lists direct
declarations in that container; an empty name matches only an empty name, and matching is case
sensitive. The response is `{version, indices}` in ascending source order. A missing document,
stale revision, malformed UTF-16LE base64 or invalid container returns `-32602`. An older binary
without the store returns `-32601` and does not advertise `declarations` in `health`.

The client synchronizes and queries within one per-URI queue operation, preventing an edit or close
from changing the revision between those steps. It validates response versions, index bounds,
ordering and container/name membership before reusing cached symbol objects. Names stay UTF-16LE
on the wire, including lone surrogate code units. The parser still accepts the same ASCII identifiers
as the TypeScript lexer; this index does not independently expand identifier syntax.

The alternatives are a linear scan of every cached outline for each query, or a full semantic binding
index now. A scan has no construction cost and remains suitable for small host-side queries; the
lazy hash index pays for one construction only when the resident document is queried and gives the
native pipeline a reusable container lookup. Full binding would additionally require local scopes,
inheritance and reference resolution, so this boundary retains TypeScript authority for those
features. Hash tables add memory per queried revision, and edits still rebuild the whole document
rather than incrementally updating the index.

Verification covers source-order duplicates, class/enum containers, exact UTF-16 keys, allocation
failures, malformed protocol inputs, revision invalidation and close/reopen behavior. TypeScript
differential tests compare queries with `collectSymbols`, the producer of `IndexedFile.symbols`,
including repeated nested class names, anonymous enums and incomplete source. These tests establish
query parity, not a performance claim or a complete standalone LSP.

The response contains only flat outline entries with parent indices, ranges and UTF-16 encoded names
and display details. Neither function bodies nor the full AST cross this boundary. The existing
TypeScript analysis still owns other semantic features and is the fallback for unsupported binaries
or failed native requests. Outline parity and end-to-end measurements determine provider rollout;
the existing full-AST parse performance gate remains in force.

### Native references

`documents/references` answers a reference query for one offset in a resident document from the
native binding engine in `backend/src/references.zig`, the Zig port of the scope model in
`src/index/bindings.ts`. The request is `{uri, version, offset, includeDeclaration}`; the response is
`{version, resolved, references}` where each reference carries a UTF-16LE `nameBase64` and a range.
A missing document, stale version or malformed field returns `-32602`, and an older binary without
the handler returns `-32601` because it does not advertise `references` in `health`.

Resolution walks the innermost enclosing scope, binds parameters and `var`/`const` locals inside
function scopes, and resolves member chains through the class symbols of the same document:
`self.member`, `super.member` (through the declared base class), `.member`, `Type.member` and
`Type.new().member`. Enum symbols are containers as well, so `Mode.UP` and bare enum members resolve
in the scope that owns the enum. The engine is deliberately single-document, so cross-file references still
belong to the TypeScript workspace index and the adapter treats a native answer as complete only
within one file. When the offset does not name a resolvable binding the response has
`resolved: false` and an empty list instead of an error.

Nested declaration lookup and scope construction use growable explicit frame stacks rather than
native recursion. This keeps deeply nested class declarations from consuming the process stack;
the regression suite exercises 2,048 nested classes. Stack growth is bounded by available memory,
and allocation failures still propagate from scope construction as ordinary allocator errors.

`src/backend/zig_backend_references.test.ts` is the differential boundary: it queries every UTF-16
offset with both `includeDeclaration` values against `SemanticQueryEngine.getReferences` on fixtures
covering locals, member access through inheritance and `super`, enums, shadowing and non-BMP text.
Where the TypeScript result is exact the name and range sets must match. Where it is not exact the
native answer may extend the index, but every reference must share the token's name and, when
declarations are included, cover the queried offset. Scope parity is the gate for provider rollout;
it is not a performance claim or a complete standalone LSP.

The references provider is wired through `LanguageService.getReferences`: an exact TypeScript
answer still wins, and otherwise the native answer is queried when the adapter advertises
`references`. Native locations are merged with the Godot LSP fallback (deduplicated by uri and
range), so the single-document native result fills same-file gaps without discarding cross-file
locations from the engine. A rejected native query only removes that contribution; the fallback
still answers. `src/language/service.test.ts` covers the native contribution, the merge and the
capability gate with a stub backend.

### Native rename

`documents/rename` plans a same-document rename for the binding under an offset. The request is
`{uri, version, offset, newName}` and the response is `{version, resolved, edits}`, where each edit
carries a UTF-16LE `newNameBase64` and the range to replace. The sidecar resolves the binding with
the same reference engine as `documents/references` (declaration included), rejects a `newName`
that cannot spell a GDScript identifier (`rename.isValidIdentifier` in `backend/src/rename.zig`),
and returns `resolved: false` with no edits when the token does not resolve. A missing document,
stale version or malformed field returns `-32602`; an older binary without the handler returns
`-32601` because it does not advertise `rename` in `health`.

Identifier validation follows the selected generation. Godot 3 accepts ASCII letters, digits and
`_` after a non-digit start, matching its tokenizer's `_is_text_char`. Godot 4 decodes UTF-8
codepoints and requires `XID_Start` for the first codepoint and `XID_Continue` for the rest, using
ranges generated from Godot 4.5.1 `core/string/char_range.inc` (Unicode 16.0.0) in
`backend/src/unicode_identifiers.zig`. Each generation also rejects its own reserved words,
including words only one generation treats as keywords (`onready`, `export`, `sync` in Godot 3;
`await`, `namespace`, `trait`, `when` in Godot 4). Godot's own rename implementation does not
reject keywords; this backend is intentionally stricter so a rename cannot produce unparsable
code. Invalid UTF-8 is never an identifier.

`LanguageService.getRenameEdits` keeps the workspace binding index and the Godot LSP rename first,
because only those can edit every file in a multi-file rename. When the engine fallback returns no
edit, `workspaceRenameEdits` asks the Zig workspace index for the references of the identifier under
the cursor (declaration included). It builds a `WorkspaceEdit` from those locations only when the
index reports `resolved: true` and one returned range covers the cursor in the queried document;
an unresolved answer or a hit set that does not include the cursor is treated as "no native
answer" instead of renaming unrelated occurrences. After that, `nativeRenameEdits` calls
`renameDocument` and turns each UTF-16 range into a same-document `WorkspaceEdit`. A missing
`rename` capability, stale version, dead sidecar or unresolved token
simply removes the native edit. `prepareRename` is answered locally from the identifier under the
cursor, so the editor can show the placeholder before the asynchronous native query.
`src/language/service.test.ts` covers the native edit construction, the engine-first ordering, the
capability gate and the prepare range; `src/language/service_workspace.test.ts` covers the
cross-file edit and the unresolved/unrelated rejection. `src/backend/zig_backend_rename.test.ts` is the
differential boundary: every UTF-16 offset is renamed and compared against
`SemanticQueryEngine.getReferences(..., includeDeclaration: true)` where the TypeScript result is
exact; a native answer that extends the index must include the queried offset, and every edit must
carry the requested name. Identifiers that cannot be GDScript names are rejected.
`LanguageService` uses the same generation split for the editor-side quick check:
`/[A-Za-z_][A-Za-z0-9_]*/` for Godot 3 and `\p{XID_Start}\p{XID_Continue}*` for Godot 4. The
JavaScript Unicode version may trail Godot's embedded release, so the Zig backend remains the
authority for the final decision.

### Native highlights

`documents/highlights` answers a same-document occurrence query for one offset: the request is
`{uri, version, offset}` and the response is `{version, resolved, highlights}` where each highlight
carries only a range. It reuses the binding engine in `backend/src/references.zig` with the
declaration included, because a highlight for a binding always covers its declaration and every
resolved use. A missing document, stale version or malformed field returns `-32602`, and an older
binary without the handler returns `-32601` because it does not advertise `highlights` in `health`.

The provider is wired through `LanguageService.getDocumentHighlights`: an exact TypeScript answer
from the semantic index wins, and otherwise the native answer is queried when the adapter advertises
`highlights`. There is no Godot LSP fallback because highlights never cross file boundaries; a
missing capability or a rejected native query simply returns no highlights.
`src/backend/zig_backend_highlights.test.ts` is the differential boundary: it queries every UTF-16
offset against `SemanticQueryEngine.getReferences(..., includeDeclaration: true)` on the same
fixtures as the references test. Exact TypeScript results must match; a native answer that extends
the index must stay inside the document and include the queried offset.

### Native definition

`documents/definition` answers a declaration query for one offset from the same binding engine. The
request is `{uri, version, offset}` and the response is `{version, resolved, definition}`, where
`definition` is `null` or `{nameBase64, range}` pointing at the declaration's name token. A missing
document, stale version or malformed field returns `-32602`, and an older binary without the handler
returns `-32601` because it does not advertise `definition` in `health`.

Resolution reuses the token bindings computed for references, so parameters, locals, class members
and enum members all point back at their declaring identifier. The provider is wired through
`LanguageService.getNativeDefinition`: it runs after the local semantic definition and before the
engine documentation fallback, so a same-document declaration the TypeScript index cannot resolve
still wins over a builtin page with the same name. `src/backend/zig_backend_definition.test.ts` is
the differential boundary: it queries every UTF-16 offset against
`SemanticQueryEngine.getDefinition`. Exact local TypeScript answers must match the native name and
declaration offset; where the index is not exact the native engine may still answer, but the
declaration must stay inside the document.

### Native hover

`documents/hover` answers an outline-metadata query for one offset from the same binding engine. The
request is `{uri, version, offset}` and the response is `{version, resolved, hover}`, where `hover` is
`null` or `{nameBase64, detailBase64, documentationBase64, kind, range}`. `detail` comes from the declaration's outline
metadata (for example `int` for a typed variable), `kind` is the outline kind, and `documentationBase64`
contains contiguous preceding `##` comment lines with their markers and one optional following space removed.
Blank lines detach documentation. The adapter treats the field as optional when talking to an older sidecar,
then renders the text below the declaration signature. A missing document, stale version or
malformed field returns `-32602`, and an older binary without the handler returns `-32601` because it
does not advertise `hover` in `health`.

Resolution reuses the token bindings computed for references, so parameters, locals, class members
and enum members all report the metadata of their declaring identifier. The provider is wired
through `LanguageService.getNativeHover`: it runs after the local semantic hover and before the
engine fallback, so a same-document declaration the TypeScript index cannot resolve still gets a
native hover instead of an empty one. `src/backend/zig_backend_hover.test.ts` is the differential
boundary: it queries every UTF-16 offset against `SemanticQueryEngine.getHover`. Exact local
TypeScript answers must match the native name and be covered by the native range; where the index is
not exact the native engine may still answer, but the declaration must stay inside the document.

### Native signature help

`documents/signatureHelp` answers the call signature under one offset. The request is
`{uri, version, offset}` and the response is `{version, resolved, signature}`, where `signature` is
`null` or `{labelBase64, parameters, activeParameter, returnTypeBase64}`. Each parameter label and the
return type are UTF-16LE base64 because JSON strings cannot carry unpaired surrogates. A missing
document, stale version or malformed field returns `-32602`, and an older binary without the handler
returns `-32601` because it does not advertise `signatureHelp` in `health`.

Resolution walks the innermost open call at the offset, keeps the outer named call across grouping
parentheses, and resolves the callee through the same bindings as references. The callee must resolve
to a function declaration in the same document; the label uses the display format of
`functionSignature` (`name(a: int, b: bool) -> void`) and the active parameter counts top-level
separators, clamped to the last parameter exactly like `LanguageService.getSignatureHelp`. The
provider order in `src/providers/signature_help.ts` is local semantic answer, native answer, then the
Godot LSP fallback, so a same-document function the TypeScript index cannot resolve still gets a
parameter list in `local` mode. `src/backend/zig_backend_signature.test.ts` is the differential
boundary: it queries every UTF-16 offset against `LanguageService.getSignatureHelp` and requires
identical labels, parameter labels and active parameter wherever the local answer is defined; where
it is not, the native answer may extend the index but must stay coherent.

### Native completion decision

`documents/completion` returns same-document candidates from the resident binding engine. The request
is `{uri, version, offset}` and the response is `{version, resolved, completions}`; each candidate is
`{nameBase64, detailBase64, kind}`. Names and details are UTF-16LE base64. A missing document, stale
version or invalid offset returns `-32602`. A server without the document store does not advertise
`completion` and returns `-32601` for the method. The client serializes synchronization and the query
in the same per-URI queue and validates the response version before exposing candidates.

Without a receiver, candidates come from visible bindings in innermost-to-outermost scope order,
deduplicated by name. A member receiver resolves same-document classes, inherited `self`/`super`
members, constructor chains and enum containers through the existing reference engine. Derived
members win over inherited names. Filtering uses the whole identifier containing the cursor,
including its suffix when the cursor is at the start or middle, matching the TypeScript completion
contract. Outline metadata supplies the candidate kind and detail; an empty detail falls back to the
name, including untyped variables and `class_name` declarations.

The chosen integration keeps `getCompletionsAsync` first, then tries `getNativeCompletions`, then
the Godot fallback. Native empty results, missing capabilities, cancellation and rejected requests
leave the fallback available. Replacing the host completion list would avoid duplicate analysis, but
would also discard workspace and bundled engine API candidates that this single-document engine
does not own. Keeping the query as an adapter-only primitive would avoid provider exposure, but would
leave supported local gaps unanswered. This limited fallback reuses the existing sidecar and binding
model while retaining host authority for complete workspace semantics. Binding reconstruction and RPC
still cost time; no completion latency improvement is claimed without an end-to-end benchmark.

`src/backend/zig_backend_completion.test.ts` queries every UTF-16 offset in fixtures containing locals,
members, inheritance, enums and non-BMP strings. When the host supplies candidates, each native name
must belong to that list. Explicit nonempty expectations cover locals and inherited members so an
empty implementation cannot pass. Zig regressions cover full-identifier filtering at the start and
middle of a token and nonempty display details. Client and service tests cover response versions,
malformed fields, UTF-16 details, capability gating, cancellation and empty or failed queries.
Run `npm run build:backend` before requiring the binary in `npm run test:unit`; `zig build test` runs
unit tests but does not refresh the installed executable used by TypeScript differential tests.

Keyword and annotation candidates come from `src/language_completions.zig` and the versioned data in
`src/language_completions.json`. The lists are editor completion data transcribed from pinned Godot
commits (3.6.2 `3cd3caab`, 4.5.1 `f62fdbde`), not a full parser context model. Godot 3 completes plain
keywords only and has no annotation completion. Godot 4 completes plain and spaced keywords, appending
a space for keywords the editor writes with trailing whitespace, and completes annotation names after
`@`, appending `(` when the annotation takes arguments. Argument value completion inside `@annotation(`
comes from `src/annotation_arguments.zig` and the versioned rules in `src/annotation_arguments.json`,
transcribed from `_find_annotation_arguments` in Godot 4.5.1 `modules/gdscript/gdscript_editor.cpp`
(pin `f62fdbde`). Godot 3.6.2 has no annotation argument completion. The context scanner reuses the
lexer, matches delimiters with an allocator-backed stack that grows with the source, counts commas at
the annotation's own call level and only accepts a cursor inside `@name(`. It replaces the whole
current identifier or quoted string through a standard `textEdit` range, so an existing closing quote
is not duplicated.

Static candidates cover `export_range` (`or_greater`, `or_less`, `hide_slider`), `export_exp_easing`,
`rpc` flags, the nondeprecated `warning_ignore*` warning names, and `export_custom` property hints and
usage flags from the embedded engine catalog. `export_node_path` offers native and workspace global
script types that descend from `Node`. The remaining limits are intentional: editor-theme icon
completion for `export_tool_button`, a full annotation signature model, runtime-exposed or custom
modules, and triple-quoted or escaped string prefixes are not handled. Comment tokens and offsets
inside unterminated strings produce no language candidates, and member access keeps the
receiver-based path unchanged. Candidate kinds are keyword (14) and annotation (1); the context
logic is unit-tested in Zig and the generation differences are also covered end to end by
`lsp_process.test.ts` for both profiles.

### Completion items and resolve

`completionItem/resolve` accepts an item without a `textDocument` parameter. Each candidate emitted
by the server adds a `data` object holding the origin declaration
(`uri`, document `version`, UTF-16 `offset` and a Wyhash fingerprint of the source) plus the request
`context`. Resolution re-reads the origin, and only fills `documentation` when the URI, version,
fingerprint, declaration offset and item label all still match; a stale item after an edit, a closed
document or a same-version re-open with different text keeps the client's fields unchanged. Engine
catalog candidates carry `native_class` and `symbol_name` instead and resolve from the embedded
catalog. The response copies every client field and replaces only `documentation` or `insertText`.

Both profiles also accept Godot's smart-resolve string IDs in `data`: `Class::member`,
`res://script.gd::member` and `res://script.gd::Inner::member`. Native members resolve from the
selected generation's catalog, including inherited members. Script paths resolve only against
already indexed or opened files; `file://` URIs are accepted as an additional form. Open buffers
take precedence over indexed disk content. The separator follows Godot's nonempty `::` parts:
the first part is the owner, the last is the member, and a second part names the inner class when
there are three or more parts. Unknown owners, missing inner classes, ambiguous declarations and
paths outside the project preserve the client item. As in Godot, the ID determines the member;
the display label need not equal it. These IDs carry no source revision, so they resolve against
current content instead of applying the object form's stale-origin checks. No file is loaded solely
for resolution. The server keeps emitting revision-checked object data; it does not expose Godot's
editor `enable_smart_resolve` setting or append unrelated member suggestions.

Insertion text follows the two generations' editor behavior. A signal item completed after a `(`
trigger becomes a quoted label in both generations; a method item is unquoted only in Godot 4 when a
`'` or `"` trigger quoted it. The signal label uses the project editor setting
`text_editor/completion/use_single_quotes` from `project.godot` (`false` by default, so double
quotes), and like Godot's `String::quote` it only wraps the label without escaping embedded quotes.
Both generations advertise `.`, `$`, `'` and `"` completion triggers, like
the official servers. A malformed `label` returns `-32602`; an item without usable `data` is returned
unchanged.

### Limits and sparse responses

The document count and aggregate source storage grow with allocator capacity. A replacement is
checked for `usize` overflow before it is built and its storage is reclaimed by `documents/close`. The first request for a URI sends the whole source; later requests send a
prefix/suffix edit (`start`, `end`, `textBase64`) against `baseVersion`. A repeated version with
identical text is served from the cache without parsing.

The response always carries `version`. It carries `symbols` (the full flat outline) unless the
request's `baseVersion` matches the stored base revision and the changed entries are at most half of
the outline; only then it carries `baseVersion` and `changes` as `{index, symbol}` pairs. A
structural change that alters the entry count has no base for index deltas and therefore returns a
full outline. Names and details are base64-encoded UTF-16LE because JSON strings cannot carry
unpaired surrogates.

The workspace index has no entry-count or aggregate source-count ceiling: file, scene, resource-header
and resource-UID maps grow with allocator capacity, and `workspace/updateBatch` no longer rejects
batches by file count. Both the editor document store and workspace index reject only `usize` size
overflow before allocating; operating-system allocation failure remains an ordinary allocator error.
These stores have independent lifetimes and accounting.

### Measurements

`tools/profile_native_documents.ts` compares the ReleaseSafe sidecar with the TypeScript outline on
Windows and Node 26, 20 iterations after 5 warmups, p50/p95 in milliseconds:

| declarations | UTF-16 units | full AST RPC | cached outline | native edit | TypeScript edit | native insertion | TypeScript insertion |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 575 | 0.21/0.27 | 0.00/0.01 | 0.10/0.18 | 0.09/0.11 | 0.14/0.20 | 0.04/0.06 |
| 64 | 8,591 | 1.25/1.43 | 0.00/0.00 | 0.41/0.75 | 0.29/0.34 | 0.83/1.00 | 0.24/0.27 |
| 512 | 70,271 | 8.82/10.34 | 0.00/0.00 | 2.41/5.72 | 2.02/3.69 | 5.15/5.50 | 1.92/3.11 |
| 2,048 | 286,431 | 34.48/54.47 | 0.00/0.00 | 7.10/17.28 | 16.35/22.75 | 23.60/27.46 | 13.76/22.09 |

Cached outline queries are effectively free, and a native edit wins clearly on a large document
(7.1 ms against 16.4 ms at 2,048 declarations). For small documents the JSON-RPC round trip
dominates, and insertions stay slower than local TypeScript because every edit still reparses the
whole document in Zig and ships symbol deltas. That is why provider use stays behind
`neoGodotTools.experimental.nativeDocumentSymbols` and falls back to TypeScript.

The folding-range provider is the exception: `documents/foldingRange` returns the outline
regions of one synchronized document version (a block ending at column zero folds to its
last content line), and the provider uses it whenever the sidecar advertises the
`foldingRange` capability, falling back to the TypeScript outline with the same boundary
rule. Folded ranges carry no kind from the native path, so VS Code treats them as syntax
regions rather than comment or import folds.

## Migration order

### Workspace semantic index decision

This slice owns source-backed workspace declarations and reference links in Zig. The host sends
file updates and removals with a monotonically increasing workspace revision; queries must name that
exact revision. This store is separate from the editor-document cache and the symbol mirror.

The private protocol exposes `workspace/updateBatch` for batched workspace updates. The host sends
only files whose contents changed since the last successful sync, plus removals, so an edit to one
script does not resend every indexed script. The request takes
`{revision, files: [{uri, encoding: "utf16le", sourceBase64}]}`; each file consumes one revision in
input order (`revision + i`), and the response carries the last revision written. The batch is
validated in full before any file is stored, so a duplicate URI, unsupported encoding, or invalid
base64 rejects the request without leaving a partial index. An empty `files` array is a no-op that
echoes `revision`. Single-file `workspace/update`, `workspace/remove` and `workspace/clear` remain for
incremental changes.

Workspace file, scene, resource-header and resource-UID maps grow with allocator capacity and do not
impose an entry-count ceiling. Expanded scene graphs (root nodes, inherited branches, instances and
overlays) grow with the scene arena the same way, so a scene with more than eight thousand nodes
still resolves every path. Workspace and editor-document source storage also grows with the allocator;
an update is rejected only when the resulting `usize` length would overflow or allocation fails.

Zig parses changed files and caches their lexical bindings. Linking resolves unique `class_name`
declarations, named inheritance and explicit class/member access, rejecting ambiguous class names.
Lookup data (class names, script paths, autoloads) and the reverse reference graph are built in two
stages: definition, completion and native-context queries only need lookup data, while references
and rename also need the reverse graph, which is built lazily on their first query and reused until
the next change. File replacement/removal invalidates both stages; unchanged sources (including a
no-op resend) only advance the revision and keep the parsed bindings. This is whole-index
invalidation, not dependency-level updates: editing one declaration still rebuilds the reference
graph on the next reference query. Dynamic receivers and engine-owned types keep the host path.

Reusing the symbol mirror would leave declaration identity and reference resolution owned by
TypeScript. Replacing all semantic providers at once would discard the existing differential oracle.
This slice therefore adds independent workspace definition/reference RPCs and tests them against the
TypeScript semantic engine. Provider priority stays TypeScript first until end-to-end measurements
cover synchronization, linking and RPC decoding, with exact-result comparisons before timing.

`src/language/zig_workspace_bridge.ts` keeps the mirror in step with the TypeScript file index. A
sync serializes behind any in-flight sync, reserves its whole revision range before dispatching
(even when the batch fails part-way), and sends only changed sources when the prior snapshot is known
to match a successful backend revision. After a failure or timeout it sends the complete incoming
snapshot again and retains the conservative URI union, so a later sync retries every uncertain file
and deletion. It commits the exact file mirror and source snapshot only on full success. Queries wait
for pending sync, require the
exact ready revision and generation, forward cancellation, and reject results that cross a
concurrent sync. The bridge's timeout (default 2 s) bounds tests and keeps a wedged sidecar from
blocking the provider. `ZigWorkspaceLocation` keeps the full identifier range; the service converts
offsets with open-buffer text when it matches the indexed snapshot and with the snapshot otherwise,
so CRLF and non-BMP UTF-16 positions stay correct.

Provider routing is unchanged in priority: an exact TypeScript answer wins; otherwise definition
tries the native same-document query and then the workspace query; references merge the workspace
native, same-document native and Godot fallback locations, deduplicated. Workspace queries fill
gaps only, and an unavailable query clears the cached sync so the next request retries.

#### Workspace semantic index measurements

`tools/profile_workspace_index.ts` measures the end-to-end path for each side on a synthetic
workspace of `Type{N}` files, a `Base` parent and one caller file with typed-parameter member writes.
Zig synchronization measures mirror updates and parsing. Its separate query measurements use a warm,
linked index and include RPC framing and decoding; the link pass occurs during validation or warmup.
TypeScript numbers separate the file/symbol/binding index rebuild from warm `SemanticQueryEngine`
calls. The combined measurements below include synchronization/rebuild and the first definition
query, including Zig's lookup pass after an update. Two of them are worth reading carefully:
`Zig sync + definition` resends every file, and because unchanged sources are no-ops the Zig index
stays warm, so the figure is close to a pure query. `Zig incremental sync + definition` sends only
the edited caller file (a tail comment), which invalidates the index and forces a rebuild; it is the
honest cost of editing one file today and is consistently higher than the full-resend figure.
Before timing each size, the tool requires exact TypeScript confidence and compares the complete
definition and reference location sets (URI and UTF-16 offset), including declarations. A mismatch
fails the run instead of reporting timings for different results. `verifiedResults` records the
location counts alongside the measurements.
The figures below were refreshed on Windows with Node 26.14.0 using 20 iterations after 5 warmups,
with a ReleaseSafe Zig build.
They measure the current private adapter path, not the separate standard-LSP process or VS Code UI.
The corpus is synthetic and the incremental case edits only a tail comment; these figures do not
measure multi-file edits in a real project or establish editor responsiveness.

| files | Zig sync p50 | Zig definition p50 | Zig references p50 | TS rebuild p50 | TS definition p50 | TS references p50 |
| ----: | -----------: | -----------------: | -----------------: | -------------: | ----------------: | ----------------: |
|    10 |    0.123 ms |    0.057 ms |    0.047 ms |    0.271 ms |    0.002 ms |    0.001 ms |
|    66 |    0.204 ms |    0.045 ms |    0.065 ms |    1.416 ms |    0.002 ms |    0.001 ms |
|   258 |    0.714 ms |    0.046 ms |    0.052 ms |    5.746 ms |    0.003 ms |    0.001 ms |

| files | Zig full resend + first definition p50 / p95 | Zig incremental edit + first definition p50 / p95 | TS rebuild + first definition p50 / p95 | TS incremental edit + definition p50 / p95 |
| ----: | ----------------------------------------: | -------------------------------------------------: | -------------------------------------: | -------------------------------------------: |
|    10 | 0.136 / 0.189 ms | 0.164 / 0.276 ms | 0.235 / 0.310 ms | 0.150 / 0.298 ms |
|    66 | 0.268 / 1.239 ms | 0.473 / 0.619 ms | 1.222 / 2.978 ms | 0.755 / 1.925 ms |
|   258 | 0.731 / 0.955 ms | 2.559 / 3.092 ms | 5.553 / 10.883 ms | 2.944 / 4.789 ms |

The mirror is sent as one `workspace/updateBatch` request per revision instead of one
`workspace/update` per file. That removed the per-file RPC overhead from synchronization: Zig sync is
faster than the TypeScript index rebuild at every measured size. The two-stage split keeps warm
definition/reference queries at tens of microseconds, and an incremental edit plus query still beats
a TypeScript rebuild plus query at every measured size (258 files: 2.56 vs 5.55 ms p50). Against the
TypeScript incremental edit path the result is mixed: Zig wins at 66 and 258 files but is slightly
slower at 10 files, and single-run variance is high at small sizes, so this does not establish a
routing change. Conclusion for pure queries is unchanged: no query switches to Zig-first. A
cross-file definition or reference still costs tens of microseconds of RPC
round trip in Zig, while the in-process TypeScript engine answers in single-digit microseconds once
its index exists. The Zig workspace index is a differentially verified fallback that answers
cross-file queries when TypeScript cannot, while provider priority remains TypeScript first.

Each step lands only after the previous one is differentially verified and can be reverted on its own.

```text
1. protocol and process management   <- shipped
2. lexer                            <- shipped
3. workspace symbol mirror          <- shipped
4. parser and AST                   <- shipped as opt-in
5. engine API catalog and local semantic queries <- implemented
6. resident-document queries and provider gap filling <- implemented, including workspace-native cross-file queries
7. formatter
8. scene and resource parsing
9. debug protocol
10. Godot LSP bridge
```

## Standalone Zig LSP status

The process now accepts standard LSP 3.17 JSON-RPC lifecycle messages (`initialize`, `initialized`,
`shutdown`, `exit`), tracks signed 32-bit document versions without confusing them with the private
adapter's monotonic revisions, negotiates UTF-16 positions and incremental sync notifications, and
returns protocol-shaped standard locations, edits, symbols and diagnostics. A project root supplied as
`rootUri`/`workspaceFolders` is scanned for `.gd` scripts, `.tscn`/`.escn`/`.scn` scenes and `.tres`/`.res`
resource metadata at `initialized`;
hidden directories, `node_modules` and directories containing a `.gdignore` file are skipped. Open script buffers replace disk snapshots and
closing a buffer reloads its disk version. Local file URIs only are accepted for scanning; the sidecar
does not contact a Godot process.

The current native LSP handlers cover `textDocument/documentSymbol`, `definition`, `declaration`,
`references`, `documentHighlight`, `hover`, `completion`, `completionItem/resolve`, `signatureHelp`, `prepareRename`, `rename`,
`foldingRange`, `documentLink`, `semanticTokens/full` and the custom `nativeSymbol`, plus `workspace/symbol`. Diagnostics are
emitted on open/change/save/close from the native declaration parser, generation-specific lexical
checks and bounded typed-return validation. Workspace
symbol/reference/definition/rename use the native workspace
index when it resolves a binding. It links global `class_name` declarations, named or path-based
inheritance, typed script receivers, literal `preload`/`load` script aliases and variables initialized
with an indexed script's `.new()`. Scripts without `class_name` can supply inherited members.
Definitions on a script-path string open the indexed target. A resource-path string passed to a
literal asset-loading call opens the indexed scene or resource file at its start; unindexed assets,
non-literal arguments and shadowed loader names stay unresolved. Signature help can follow a resolved
cross-file function. These links rebuild lazily after an indexed file changes or disappears. Duplicate
global class names are left unresolved; inheritance and initializer traversal are bounded.
Postfix script member chains also follow explicit method return annotations and typed or inferred
properties to indexed scripts. For an unannotated method, a bounded control-flow walk collects
reachable explicit returns and infers a result only when every supported path returns and every
collected value resolves to the same script or native value. It handles indented `if`/`elif`/`else`
suites, sequential statements and loop bodies; loops may execute zero times. It ignores unreachable
statements after a `return` and excludes nested function/lambda bodies. A `break` or `continue`
ends only its own branch: later branches and statements after the loop still participate, while a
`break` outside a loop leaves the suite unresolved. Multiline
headers/expressions, comments, semicolons and CRLF are supported. Indented `match` suites contribute
return coverage when an unguarded `_` branch makes them exhaustive and all branches return. Godot 4
`when` guards do not make a wildcard exhaustive. A compound header accepts a one-line suite
(`if flag: return Node.new()`, `for item in items: pass`), including after a match pattern
(`_: if flag: return Node.new()`), and `;` separates statements of the same suite. Inline
`elif`/`else` branches continue the same chain, and an inline suite may open a further suite. Binding
Godot 4's standalone `var name` pattern is recognized as an exhaustive match branch for control-flow
and missing-return analysis. Its captured value is not inferred, so functions containing such a
binding remain unknown to inferred-return lookup; Godot 3 rejects the pattern. Godot 3 gives match
branches their own `continue` target, so a match-level `continue` conservatively prevents a complete
result. Mixed or unresolved returns, bare returns and implicit fallthrough remain unknown. The walk's
statement budget grows with the token count of the analyzed body (`min_statement_budget`, a 65,536
floor, in `control_flow.zig`), so a long function is not truncated at a fixed ceiling. Suite
nesting runs on an allocator-backed frame stack, so it grows with the source and available memory
instead of a fixed depth. Return positions, statement delimiter stacks and suite frames grow with
the allocator rather than stopping at 128 returns or 32 delimiter pairs; allocation
failures propagate and partial storage is released. This does not expand expression inference's
separate recursion budget. Nested class declarations are visited through an allocator-backed frame
stack rather than recursive descent, so a 1,100-level nested class still reports the missing return
at the leaf function instead of exhausting the native stack. Supported typed
non-void functions with incomplete return coverage publish `godot3/missing-return` or
`godot4/missing-return`; Godot 4's `_init` exception follows its analyzer. Unsupported suites do not
produce speculative missing-return diagnostics. This is not a general control-flow graph or an
engine-equivalent expression analyzer. Definitions, references, rename, completion, hover and signature
help share resolved ownership, including for `factory.make().health`, grouped results and variables
initialized from a supported method call. Return aliases resolve in the method's declaring file.
Unsupported initializer expressions and locally shadowed callable names do not acquire an owner.
The scanner also reads the root `project.godot` `[autoload]` section and project-contained `.tscn`/`.escn`/`.scn`
node metadata. Entries whose value starts with
`*` contribute global singleton names in both profiles; entries without `*` do not. Script autoloads
resolve members, completion, hover and signature help through the same native script index, including
inherited members. A global-name definition opens its indexed script, or the configuration entry when
no indexed script is available. Scene autoloads resolve root `script = ExtResource(...)` assignments
and follow bounded root-scene `instance = ExtResource(...)` inheritance
when the derived root has no script override. References distinguish separate autoload names pointing to one script;
renaming an autoload updates its key in `project.godot` plus its script uses, while renaming a member
updates that member across aliases. Local bindings shadow autoloads; a conflicting global `class_name`
and autoload name is left unresolved by the workspace index. Scene autoload names and root-script
members are indexed; Godot 3 numeric and Godot 4 string external-resource identifiers are supported.
In Godot 4 metadata, a registered `uid://` reference takes precedence over the paired text path,
matching the engine's resource loader: scene header UIDs, `ext_resource` UIDs and `uid://` script
paths resolve through a UID registry fed by scene headers and `.gd.uid` sidecars. Unregistered UIDs
fall back to the path. Duplicate UIDs across files are ambiguous and left unresolved. Godot 3 has no
UID system, so its profile ignores `uid://` literals and resolves only text paths.
An explicit root script override (including `null` or an unresolved resource) blocks script fallback to a base scene.
Scene inheritance is expanded dependency-first with an allocator-backed frame stack, avoiding native recursion even for deep instance chains. Its cycle/depth guard still grows with indexed source size (one step per source unit, with a 64-step floor); regression tests cover 1,024 nested scenes in both Godot profiles.

For scripts attached at one or more indexed scene locations, a node-path query must resolve consistently at every attachment before the workspace returns a semantic owner. The workspace resolves relative descendants in
`$Panel/Label`, `$"Named Node"`, `get_node("Panel/Label")` and `self.get_node_or_null("Panel/Label")`.
`get_node` and `get_node_or_null` arguments also accept `.`, `..` parent traversal and the selected
profile's `NodePath` prefix: Godot 4 writes `^"Path"` and Godot 3 writes `@"Path"`, the prefix must be
glued to the string, and the other generation's prefix, `&` (a StringName) or a space between them is
not a path. An argument formed by adding plain string literals and
`const NAME = <string expression>` constants is folded to its static path, and `%` formatting folds
when its base and every argument are provable (`"Panel/%s" % NAME`, one array element per placeholder,
`%%` for a literal percent), with `+` binding looser than `%`. Supported directives are `%s` (string,
boolean as `true`/`false` on Godot 4 and `True`/`False` on Godot 3, or integer in decimal), `%c` (a character), `%d`, `%o`, `%x`, `%X` (integer in decimal, octal or
hexadecimal), `%f` (a float, only when its requested precision is exactly representable) and, on
Godot 4, `%u` (unsigned decimal). Flags (`-`, `+`, `0`, and `u` on Godot 4), field width and precision
are applied with the engine's `String::sprintf` rules; integer arguments may be optionally signed
literals or visible, unchanged class/function-body constants initialized by one integer literal, and
float arguments may be literals. Their spelling follows the selected Godot generation's literal
syntax. `%v`, a dynamic width/precision (`*`), unsupported directives, mismatched argument counts and
unprovable arguments stay unproven. A class constant, or a
function-local constant declared at the function body indent before the use, is followed when it is in
the same file and is never reassigned. Static receiver queries select the nearest preceding
`const` or `var` declaration before checking its value: a local constant shadows a class constant,
while an unknown initializer or a local variable blocks fallback to the class constant. Typed and
`:=` constant initializers use the same rule. Cross-file definition regressions exercise both
engine profiles and verify the selected script, plus conservative results for unknown values and
constants outside the query's function or suite. A function-local `var` holding the same provable string is
followed too, as long as it is still in scope and never reassigned; the nearest declaration of a name
wins, so a local `var` shadows an outer constant. A constant from another function, one declared inside a branch
or loop body (whose suite may not run), a constant declared later and any reassigned name stay
unproven, as do class members and other runtime-computed paths. NodePath string literals are decoded
with the same escape rules as ordinary GDScript strings (the common single-character escapes,
`\u`/`\U` scalars, raw strings and a line continuation), so a node named `Café` resolves from
`get_node("Panel/Caf\u00e9")`; an unknown escape, a lone surrogate or an unrepresentable character
stays unproven instead of being guessed. The quotes themselves are not NodePath syntax: the engine
splits the decoded string on `/`, so a segment keeps any quotes that survive in the string.
String decoding also handles a literal at source offset zero without reading a nonexistent prefix;
this matters for standalone condition and expression analysis as well as ordinary document queries.
Simple and compound assignments, including `%=` string formatting assignment, invalidate a folded
value so later path queries do not reuse its earlier value.
Godot 4 resolves the bare `%UniqueName` shorthand against unique nodes in the current owner scope.
Both profiles resolve a `%UniqueName` segment inside a NodePath string (`get_node("%Unique")`, `$"%Unique"`),
matching Godot 3.6's unique-name lookup in `Node.get_node_or_null` as well as Godot 4's.
Both profiles resolve quoted `/root/Name` paths for configured singleton autoloads, even when the
calling script has no direct scene attachment.
Chained receivers are followed too: `$Panel.get_node("Marker")`,
`get_node("Panel").get_node("Child")` and `self.get_node("Panel").get_node_or_null("Child")`
collect the leading atom (`$Path`, `%Unique`, a NodePath literal or `self`) and every following
`get_node`/`get_node_or_null` call with `receiver_expression.SceneChain`, then follow each segment
against the merged static/dynamic scene graph. A path argument uses the same static path folding as a
direct `get_node` call, a call with no atom starts at the querying script's own node, and a segment
that names a script member overriding `get_node` (or a local shadowing it) stays unproven. The
completion candidate list is filtered against every attachment with each attachment's graph built
once.
Path expressions fold literal and constant concatenation plus supported `%` formatting on an
explicit growable work stack. Intermediate folded strings and format arguments live in a
request-scoped arena, so deeply nested constant chains do not recurse on the native stack or retain
per-step allocations after the fold. Resolution still stops at the shared workspace budget, which
grows with indexed source size to bound cyclic constant and cross-file references.
For a dynamic `get_children()[0]` or `get_children()[-1]` expression, the index also infers a
script/native type when the merged scene graph proves exactly one direct child and the analysis
contains no internal children. With one child both endpoints select it, so the first and last index
are equally provable. `get_child(0)` and, in Godot 4, `get_child(-1)` infer the same way; the
optional `include_internal` argument is accepted only as the default `false`, and Godot 3 rejects
negative indexes like the engine's `ERR_FAIL_INDEX_V`. Multiple possible children, an internal
child, an unknown attachment, a shadowed method or local, a runtime index, or a different index
stays at the catalog's general element type. This does not infer child order: the unique-child
proof makes ordering irrelevant. Godot 4's `Node[]` result carries the element type;
Godot 3's `get_children()` returns an untyped `Array`, so only `get_child` is inferred there.
Constant integer endpoint expressions use the same growable literal-key evaluator as container
subscripts, so grouping and integer operators can be folded without native recursion. Overflow,
division by zero, bindings and runtime-valued indexes remain unresolved rather than narrowing the
child type. The result supplies the node's native type and indexed external script members to completion, hover,
signature help and cross-file definition, reference and rename queries. Local or script declarations with
the same name as a lookup method suppress the special inference. Node paths and resource literals of any
length are converted into allocator-backed buffers from a graph containing all parsed child records per scene; text scenes are no longer silently truncated at 8,192 nodes, and node paths are not capped at 1,024 bytes either: parent chains and inherited branches of any length are joined in the scene arena. Static `parent` and `owner` paths are normalized segment by segment: `.` segments are dropped and `..` pops the previous segment, so a node with `parent="Sub/.."` is recorded at the scene root; a path escaping the scene root is not indexed, and a node whose owner path escapes keeps no unique-name scope. The reverse script-attachment lookup
is cached separately from script text and refreshed when scene or UID metadata changes.

Text scene metadata includes static instance and inherited subtrees, explicit script overrides, owner and unique-name flags, and embedded GDScript resources. Text-scene values (arrays, dictionaries, typed `Array[...]`/`Dictionary[...]` containers, constructor arguments and `&`/`^` prefixes) are parsed with an explicit, growable frame stack instead of recursion, so nesting depth is bounded by the source length and available memory rather than a fixed limit; malformed unbalanced input still reports `InvalidScene`. Binary `.scn` files are decoded from Godot 3/4 `RSRC` PackedScene bundles within the supported Variant subset, including external resource references, inline names, UID flags, NodePath values, packed arrays and embedded GDScript resources. Godot 3 `Image` variants are skipped through their declared payload for every encoding (empty, raw, lossless, lossy and unknown non-empty tags, which the engine also reads as compressed payloads and only fails to unpack); the raw header's format version only affects pixel interpretation, so no format is rejected. This is deliberately more tolerant than the 3.6 loader, which returns a parse error for a raw format version above 0. Binary resource strings follow the engines' UTF-8 behavior by skipping a leading BOM and stopping at the first NUL. Bundled scene versions newer than the profile's PackedScene format (Godot 3: 2; Godot 4: 3) are rejected as unsupported. Node records are bounded by the available serialized array rather than a fixed node-count limit. Godot 3 files may store `real_t` as single or double precision (`use_real64` in the header); `Color`, `PoolRealArray` and `PoolColorArray` are decoded at the file's `real_t` width, matching the engine's `get_real()` reads. Internal PackedScene resources are indexed under `<scene-uri>#<resource-id>` and expanded for instance and inheritance lookup, using legacy numeric IDs in Godot 3 and named table indices in Godot 4. Only outer scenes contribute direct script attachment origins; embedded scripts shared by internal scenes are owned by the outer scene and refreshed or removed with it.

Compressed `RSCC` containers support Godot's five block modes: FastLZ (0), zlib (1), zstd (2), gzip (3) and Brotli (4). FastLZ levels 1/2 use a bounds-checked Zig decoder, including overlapping matches, extended lengths, far distances and Godot's 16-byte padding for short blocks. Brotli uses the pinned MIT-licensed pure Zig `brotli.zig` decoder at `4b3e56f6404023e80bb6c75e5e3a0a9096a65dbb`; no C library or engine process is required. This avoids maintaining a second Brotli implementation while preserving a Zig-only build. Output and block sizes remain bounded by the existing 64 MiB scene limit; Brotli additionally caps its ring buffer at 16 MiB. The adapter checks the decoder bit reader for unconsumed bytes because this dependency's successful streaming return does not update its input slice. Variant kinds are decoded across both generations, including the Godot-only `Image` type of Godot 3, empty `Callable`/`Signal` payloads; an unknown kind is rejected as unsupported instead of being misread. Nested arrays and dictionaries are decoded with an explicit, growable container stack rather than recursion, so nesting is bounded only by the source length and available memory instead of a fixed depth.

Node-path string completion lists the static graph for every attachment, intersects multi-attachment
results, supports `..` traversal, quoting and `%UniqueName` segments, and appends nodes from statically
provable runtime construction. The walk recognizes inline or later single assignment of a constructor
to a local, followed by `child.name = "..."` or the native `child.set_name("...")`, and then
`add_child(child)` or `parent.add_child(child)`. Untyped local aliases declared with `var alias = child`
or `var alias := child` can rename and attach the same node or act as its parent. The analysis tracks
alias chains by the original constructor and rejects reassignment, unknown mutations and duplicate
attachments through any binding. A rename after attachment remains provable: the node keeps its
parent and only the final path segment changes, unless the binding is a path alias, the new path is
already owned by another node, or a node still lives under the old path; those cases stay
conservative instead of producing a stale path. Renaming through `name = "..."` is only taken as a
node rename while the constructed script does not intercept the property: a script member `name`
(including its setter) or a `_set` override handles the assignment itself, matching
`GDScriptInstance::set` in both engine generations, so the node stays unproven instead of being
attached under a guessed path. The same check applies to `set_name(...)` when the script declares its
own `set_name`. Godot 4's `&"..."` StringName prefix is accepted before the argument; Godot 3 has no
StringName literal (`&` is the bitwise operator there), so the prefix is only recognized in Godot 4.
The statically named `call_deferred("set_name", value)` and `set_deferred("name", value)` forms
also update the tracked path when `value` folds to a valid node name; computed names and other
deferred methods remain unknown. Godot 4 also accepts `&"…"` StringName literals as the method
or property selector for these operations and the supported deferred `add_child`, `remove_child`
and `reparent` calls. Godot 3 continues to require plain quoted selectors.
The name argument folds like a path argument: plain string literals, class constants, in-scope
unreassigned locals joined by `+`, and `%` formatting with provable string or integer arguments all
name the node. A folded name that is empty or contains a path separator or another character the
engine rejects as a node name stays unproven. An explicit local type must match the constructed script type or an indexed native
ancestor; the ancestor walk is cycle-safe and bounded by the catalog size, accepts ancestors above
`Node` (such as `Object`), and still requires the constructed value itself to be a `Node` because
`add_child` does. An annotation is read with the full type syntax, so a qualified name or a Godot 4
container such as `Array[Node]` or `Dictionary[String, Array[Control]]` is parsed instead of
stopping the walk; a container annotation is still a mismatch for an attached node, but unrelated
statements after it stay analyzable. Nested container types are parsed with a growable explicit
frame stack rather than native recursion, so annotation depth is limited by available memory and
source size, not the call stack. Within a directly enclosing `if` suite, the walk can follow
earlier statements when each condition is `true`.
Godot 4's `child.reparent(new_parent)`, `child.reparent(new_parent, <literal bool>)`,
`child.reparent.call_deferred(new_parent)` and
`child.call_deferred("reparent", new_parent[, <proven bool>])` move an
already attached, explicitly named child: the child keeps its name and only its parent path
changes, so `$Panel/Name` resolves after the call. The new parent follows the same rules as an
`add_child` parent (a literal `$Path` or `get_node(...)` expression, a local attached by this walk,
or a helper parameter bound to a scene path); `keep_global_transform` only affects the transform and
is accepted when it is a literal or another statically provable boolean local/helper binding.
An unresolved or non-boolean expression stays conservative. Parent and child paths are normalized (`./` and `../`)
before they are compared. Descendants attached earlier move with the subtree and are rebased, a move
onto an existing sibling path, under the node itself or under one of its descendants is rejected,
and a node that is not attached, has no explicit name, or carries a readable-name suffix stays
unproven. A `%Unique` parent or a `%Unique` descendant is also unproven, because its final path is
only known once the scene owner is resolved. Godot 3 has no `reparent`, so the call there keeps the
analysis conservative.
Godot 4's `add_sibling(child)` and `receiver.add_sibling(child)` are also tracked when the
receiver is the script's current node, a literal `$NodePath`, or a locally proven dynamic node.
The new node keeps its explicit name and is attached under the receiver's proven parent path; the
optional readable-name flag must be a literal boolean. This proves path lookup only and does not
model sibling order or `get_child(index)`. Godot 3 and unresolved receivers remain conservative.
`remove_child(child)` (also `self.remove_child(child)`,
`$Panel.remove_child(child)`, `remove_child.call_deferred(child)`,
`$Panel.remove_child.call_deferred(child)`, `call_deferred("remove_child", child)` and
`$Panel.call_deferred("remove_child", child)`) detaches a proven child
and its attached descendants: their paths stop resolving, while the bindings keep their identity
and can be attached again under the same name; reattaching a named parent restores proven paths for
its named descendants. The dynamic graph retains parent links while a subtree is detached, so
freeing a detached parent invalidates its descendants too. A `$Path`
receiver must match the child's current parent, since the engine returns an error otherwise and the
graph stays unchanged. `child.free()`
destroys the node and its subtree immediately, so a freed binding never produces a path again, even
when a later `add_child` names it; bindings to attached descendants are invalidated as well.
`queue_free()` is deferred to the end of the frame, so the node
may still exist afterwards; it stays unmodeled and keeps the analysis conservative.
The walk continues across recognized built-in frame-sync statements, allowing a statically proven
construction and attachment later in the same method to participate in path completion and
cross-file member resolution. Suspensions around unknown expressions stay conservative because
user code may mutate the node graph before resuming.
An `if` whose condition provably cannot hold (`false`, `"a" == "b"`, `"a" != "a"`, `not true`) is
skipped instead, so a node attached only in that dead suite is not proven and the path resolves to no
receiver. A lone name in a factory condition is decided when it has a provable scalar value: a
factory parameter or helper binding folded at the call site (`wrapper(node, false)`), a local
declared or reassigned from a literal, or a same-file `const` with a literal initializer. Scalar
arguments and local values also fold `+`, `-`, `*`, `/` and numeric `%` over proven
integers/floats using GDScript precedence; integer division truncates toward zero, and a mixed or
floating operation produces a float. Unary `+` and `-` also apply to folded expressions and scalar
bindings (for example, `-(1 + 2)`); integer overflow, division or remainder by zero, the minimum
signed integer divided or reduced modulo `-1`, and non-finite float results remain unknown. The
arithmetic fold runs on an explicit task stack, so a long operand chain is bounded by its source
tokens rather than a fixed nesting budget or the native call stack. The same fold decides a
condition's numeric truthiness (`if 1 + 1:`) and the operands of numeric comparisons
(`1 + 2 == 3`). Integer bitwise `&`, `|`, `^`, shifts `<<`, `>>` and unary `~` also fold when
their operands are integers; shifts require a non-negative left operand and a count in `0..63`.
Unsupported operands or shift values stay undecided. `and` / `or` chains are decided with
short-circuiting and GDScript precedence (`and` binds
tighter than `or`): a false `and` operand or a true `or` operand fixes the result even when the other
side is a runtime value, while a chain with no deciding literal stays undecided. The chain is folded
with an explicit heap-allocated frame stack, not native recursion, so a long chain or deeply nested
`not (...)` grouping is bounded by its source tokens instead of the call stack. A lone literal is
decided by the engine's truthiness: `null`, an empty string and a zero integer or float are false,
while every other number or string is true. Comparisons of two literals use their values, not their
spelling: integers fold through the selected generation's literal rules (`0x10` is `16`, `0b101` is
`5`), an int/float pair compares by numeric value (`1 == 1.0`), and strings compare after escape
decoding (`"a" == "\u0061"`). Literal string membership (`"anel" in "Panel"`), membership in
literal arrays of comparable strings, booleans and numbers, and membership by comparable literal
keys in literal dictionaries can also decide a condition; Lua-style string keys such as
`{unit = true}` are recognized alongside `{"unit": true}`. A container with an unprovable key or
array element remains undecided. `not in` negates a proven membership result.
Equality across an int/float pair is only claimed when the integer is
exactly representable as an `f64`, and a number compared with a string stays undecided, since the
engine's cross-type ordering is not modeled. A bound name participates on both sides: a factory
parameter, helper binding or local holding an integer or float compares like the literal it holds.
Godot 4's `!` negation is accepted; Godot 3 has no such
operator and leaves the condition undecided. An `elif` is evaluated only when every earlier branch is provably false, and
an `else` is followed only in that case too; when an earlier branch is provably taken, later `elif`
and `else` suites are dead and their attachments are discarded. Nested suites are tracked with one
indent-managed frame per open `if`/`elif`/`else` chain, so a provably true branch can contain further
branches. A condition that cannot be decided is walked so that statements inside it are still
analyzed, but a later statement after the chain is no longer trusted and the receiver falls back to
`Node`; an unresolved condition never proves that a branch ran. A query inside the undecided branch
itself keeps the baseline behavior and can still resolve the attachment made there, because that
attachment exists whenever the query line is reached. Dot segments in a dynamic attachment path
(`panel.add_child(child)` under `get_node("./Panel")` or `Panel/../Panel`) are normalized against the
querying script's origin before the attached node is joined, so they resolve even when the named
parent is a dynamically attached node rather than a static one.
Indented `match` suites share the same chain state: each pattern header is a branch, `_` and `var name`
are catch-alls, and a `when` guard is decided only when it is a literal (`_ when true` is exhaustive,
`_ when flag` is not). A wildcard inside a compound pattern such as `[_, name]` is not a catch-all, and
a later wildcard is not trusted while an earlier pattern may still match. Godot 4's inline match
suites (`match x: 1: add_child(child)`) run under the same branch rules, with the statement after
the colon walked only when the branch can run. Godot 3 match-level `continue` remains unsupported.
Block `for name in <iterable>:` and `while <condition>:` headers open a loop frame. The body is walked
once, and the loop is settled only when that pass left the tracked graph unchanged: a node created,
attached or renamed in the body could be reached again on a later pass, so a loop that changes the
graph is treated like an undecided branch and a later statement falls back to `Node`. A provably
false `while` condition skips the body as dead. Integer `range(stop)`, `range(start, stop)`
and `range(start, stop, step)` forms are classified when their arguments are integer literals or
unreassigned integer bindings with a provable scalar value, including factory/helper parameters. Empty
ranges skip the body, and ranges with exactly one iteration bind the loop variable to its sole
integer value while walking the body, so comparisons against that value can settle conditional
attachments. Literal array iterables are classified the same way: `[]` skips the body, a
single-element array binds its element when it is a provable scalar (integer, float, boolean or an
unescaped string literal), and longer arrays bind the loop variable when every element folds to
the same provable scalar, since each pass then sees an identical value and branch conditions
decide the same way; arrays with differing or unprovable elements stay conservative.
The binding is removed when the loop suite closes. Single-iteration ranges also
preserve a single explicit attachment;
ranges that may repeat and runtime iterables retain the conservative loop rule. A query inside the loop body still resolves
attachments made above it, since they exist whenever the query line is reached. Loops in a factory or
attachment helper follow the same rule, so a helper whose loop attaches nodes stays unproven.
The constructor may also be a statically named scene: `preload("res://child.tscn").instantiate()` in
Godot 4 and `.instance()` in Godot 3 resolve the preloaded scene's root node, so its native type and
attached script become the dynamic node's type. A static literal
`load("res://child.tscn").instantiate()` / `.instance()` is accepted the same way; computed
`load(path)` receivers, unresolved or missing scene roots and roots without a known native type
remain unproven. The scene path literal is decoded like any other string literal before lookup, so
escapes such as `preload("res://child\u0020scene.tscn")` name the same file as their plain spelling;
an unknown escape or a lone surrogate still leaves the path unproven. The same static
`preload(...)` / `load(...)` instantiation expression also types an
ordinary assignment such as `var node = preload("res://child.tscn").instantiate()`, so member
queries on `node` resolve against the scene root's script and native type without requiring an
`add_child`.
Leaving any such suite invalidates the conditional attachment proof.
Class-level `var` and `@onready var` members initialized from a node path (`$Child`, `%Unique`,
`$"../Inherited"`, `get_node("...")`) are path aliases: they can act as the parent of
`parent.add_child(child)`, but they never enter the dynamic graph as new nodes. Function locals with the
same name shadow those members, and rebinding an alias to a constructor or attaching a node through it
turns the binding into a real dynamic node. A path whose parent cannot be followed statically, such as
`$RuntimeParent/Nested` before the parent is attached, stays relative to the script's node and is
resolved against the merged static and dynamic graph.
Member initializers are walked as if they ran before every method, so a member initialized with
`preload(...).new()` or `.instantiate()` can be renamed and attached in any method; a member
initializer that cannot be modeled is rolled back without leaving calls or attachments behind.
The parent of `add_child` may also be a literal expression written directly in the statement:
`$Panel.add_child(child)`, `get_node("Panel").add_child(child)`,
`get_node(NodePath("Panel")).add_child(child)` (including a wrapped static expression),
`get_node("Panel/" + "Nested").add_child(child)`, `self.get_node("Panel").add_child(child)`
and Godot 4's `%Unique.add_child(child)` attach to that path when the whole statement is the call.
The second `add_child` argument is accepted only as a literal `true` or `false` for the readable-name
flag, and Godot 4's third argument only as a literal internal mode (`0`/`1`/`2`,
`INTERNAL_MODE_DISABLED`/`_FRONT`/`_BACK`, optionally qualified as `Node.…`); a dynamic boolean or
mode is not modeled unless a helper parameter is bound to a statically known integer value (or a
statically known default); only `0`, `1` and `2` are accepted. An internal child is still reachable by name through `get_node`/`$`, since the
engine keeps every child in the node's name table and only `get_child`/`get_children` skip internal
ones, so the internal mode does not change the provable path; Godot 3 has no such parameter.
PackedScene does not serialize the internal flag, so static scene graphs cannot and need not
distinguish it. With `true` the engine runs `_generate_serial_child_name`: trailing
digits are stripped, then the name is retried with `2`, `3`, … (the configured separator sits between
the base and the number, and a stripped number is incremented with decimal carry, `9` -> `10`) until
no sibling uses it. The analysis records the requested path and the workspace index resolves the
final suffix against the merged scene graph, reading the separator from
`editor/naming/node_name_num_separator` (Godot 4) or `node/name_num_separator` (Godot 3) in the
project file (`0` none, `1` space, `2` `_`, `3` `-`). Without `true` a colliding name gets the
engine's global `@Name@N` counter, which is not statically known, so the attachment stays unproven.
The readable-name flag may be a boolean literal or a helper parameter bound to a statically known
boolean argument/default; other expressions stay unproven. `call_deferred("add_child", child)` and
`call_deferred("add_child", child, <proven bool>[, <literal internal mode>])` attach the same way, including through a literal parent such as
`$Panel.call_deferred(...)`. A chained parent such as `$Panel.get_node("Marker")` or
`get_node("Panel").get_node("Marker")` resolves to the same path before the child is joined, so
`$Panel.get_node("Marker").add_child(child)` attaches under `Panel/Marker`. A `get_node` or
`get_node_or_null` argument formed by adding plain string literals and
`const NAME = <string expression>` constants is folded to its static path. String formatting is
folded too when both sides are provable: `"Panel/%s" % NAME` substitutes a string argument (or one
element of an array literal per placeholder), `%%` is a literal percent, and `+` binds looser than `%`
(`"Panel/" + "%s" % NAME`). Supported `%s` arguments include strings, booleans (`true`/`false`, or
`True`/`False` under Godot 3's Variant-to-String rules),
integers in decimal and floats whose Variant-to-String output is exact at the engine's default
precision; boolean arguments also fold from literals and visible, unchanged boolean constants. `%d`, `%o`,
`%x`, `%X`, `%c` (string, integer, or finite float truncated to a valid character code) and `%f`
(float only at an exactly representable precision), plus `%u` on Godot 4;
numeric arguments may be signed or unsigned integer literals, float literals, visible, unchanged
integer constants initialized by one integer literal, or visible, unchanged constants bound to
one finite float literal (with an inferred type or an explicit `float` annotation). A shadowing
parameter or variable prevents the workspace from using the outer float constant. Flags, width and
precision follow the engine's `String::sprintf`. Godot 4 counts Unicode code points for `%s` and
`%c` field widths, including non-BMP characters represented by two UTF-16 units in the backend;
combining characters count separately. Godot 3 uses platform-dependent `wchar_t` strings, so a
non-BMP string needing padding stays unproven, while unpadded strings and BMP padding still fold.
The folded result uses a growable allocator-backed buffer with no fixed 64 KiB ceiling; only
allocation failure or `usize` overflow keeps a supported width unproven. Regression tests cover
left/right padding, a 99,999-unit padded result and workspace definition lookup through a padded path.
`%c` truncates finite float arguments toward zero
before applying Godot 3's byte or Godot 4's Unicode scalar range. `%s` float arguments fold only when
their decimal expansion needs no rounding (six fractional places in Godot 3, fourteen in Godot 4 for
magnitudes through ten); other values remain unproven. `%v`, a `*` width/precision, other directives,
argument count mismatches and unprovable arguments keep the path unproven instead of guessing. A class constant, or a
function-local constant declared before the use whose enclosing suite is still open, is followed when
it is in the same file and is never reassigned. A typed constant and Godot 4's `:=` inferred constant
fold like an untyped one, and a fully parenthesized expression folds like its content. A constant from
another function, one declared later, a constant whose branch or loop suite has closed, and any
reassigned name stay unproven, as do class members and other runtime-computed paths. A function-local
`var` initialized with a provable string expression also folds when declared at the function-body
indent and never assigned again before the use; declarations inside branches or loops, class-level
variables and values with runtime initializers stay unproven. The nearest declaration of a name wins.
Redundant grouping parentheses and `NodePath(...)` wrappers are
peeled iteratively in both the workspace path fold and the dynamic-scene fold, so their nesting
depth does not consume native call stack; regression tests check 1,000-level paths in both Godot
profiles, including a helper-bound segment and the conservative result when a wrapper is incomplete
or its binding is missing. A path concatenated from many `+` segments is folded iteratively too, so
its length is bounded by the source rather than by the lookup budget; a regression test folds 100
segments under a 64-token budget in both Godot profiles. Dynamic-scene path aliases
also follow declaration initializers iteratively, consuming one lookup-budget step
per alias while preserving visibility, shadowing, reassignment and helper-binding
checks. Tests cover 1,500-link class-constant and local-variable chains, including
`NodePath(...)` wrappers, in both Godot profiles; a 100-link chain fits a 128-step
budget and an exhausted budget returns an unproven path. Dynamic-scene `%`
chains also fold iteratively from left to right; only nested operands consume
additional lookup depth. Tests cover more than 100 consecutive substitutions
under a 64-step budget in both profiles, including left associativity with a
nested format operand and rejection of incomplete or unresolved operands.
Grouping parentheses and `NodePath(...)` around a format operand are peeled
iteratively, and a lone string, helper binding, path-prefixed literal or
constant alias folds without spending an extra lookup step, so a nested
`"%s" % ("%s" % ...)` argument chain is limited by the source-derived budget
rather than by one recursion per level. The dynamic-scene path folder walks its
tasks on an explicit stack, so nested `+`, `%` and formatting operands do not
consume native call stack: their depth is bounded by the source-derived lookup
budget and by memory, not by a fixed frame count. Tests verify a 256-level
nested formatting argument chain in both Godot profiles. Known escapes are
decoded and an unknown escape stays unproven. The method name
must be a quoted `add_child` literal and the child a plain local node or a provable inline
construction; a computed method name, a computed argument or any other deferred method stays
unproven. An inline construction (`add_child(preload("res://widget.gd").new())`) is proven like a
`var` initializer, but it has no name of its own: unless the script named it first, the attachment
does not produce a path and the call stays unproven.
A fully parenthesized construction folds like its content
(`attach((preload("res://widget.gd").new()))`), the same rule path arguments already follow. The
wrappers are stripped iteratively, so their supported depth grows with the tokenized source rather
than stopping at a fixed nesting cap; a partial wrap such as `(a) + (b)` is not a single
construction and stays unproven.
Godot 4's `add_child.call_deferred(child)` and
`$Panel.add_child.call_deferred(child, <proven bool>)` method forms are equivalent and follow the
same conservative argument rules (the flag may be a literal or a helper-bound value); unproven
flags and non-`add_child` methods remain unproven.
Top-level attachment helpers and factories can contribute recursively when
every traversed step stays explicit; attachment helpers may also be inherited from a base script in
the same project tree, and factories are followed across inherited scripts the same way: the factory
body is read in its owning file while its arguments are evaluated in the caller. A factory may take plain parameters (an optional
`: Type` annotation, including a qualified name or a Godot 4 typed container such as
`Array[Node]` or `Dictionary[String, Node]`) and, in Godot 4, one trailing rest parameter
(`...name`, optionally annotated the same way but never with a default).
Without a rest parameter it is called with at most one argument per parameter:
each argument is resolved in the caller first and bound to the parameter name, so pass-through
chains such as `wrap(node)` → `forward(node)` → `return node` keep the constructed node's type. A
parameter may have a default; when the argument is omitted, the default is evaluated in the
declaring file as a constant and bound like an argument. A default that is a `const` name declared
earlier in the same file and never reassigned is evaluated at its declaration, so
`const WIDGET = preload("res://widget.gd").new()` works as a default; a constant declared later, a
constant hidden in another scope or a reassigned name binds nothing. A supported scalar default expression
(for example `enabled = 1 + 1`) or a statically folded string default is evaluated in the declaring file;
the scalar can decide a branch, and a string can provide a helper's dynamic node name,
while a literal `null` default, or any default
that is not a provable construction or scalar, binds no constructor, so the factory stays provable only when
its return path does not depend on it. Passing a literal `null` also binds no constructor, and
defaults never see the caller's parameter bindings. An argument after an omitted parameter,
literals and side effects stay unproven, and extra arguments stay unproven without a rest parameter.
The rest parameter collects the remaining arguments into an array: it binds no constructor, and
the factory stays provable only when every collected argument is a literal `null` or a provable
construction. Godot 3 has no rest parameter in user functions, so `...` there leaves the factory
unproven. A factory body may bind locals from
provable constructions before its return: `var result = node`, an annotated
`var result: Node = node`, `var alias := result` and reassigning a known local all extend the
parameter bindings. A `var` or reassignment whose value is only a provable scalar (a boolean,
integer, float or string literal, or a name with a scalar binding) is tracked too, so it can decide a later
condition even though it never stands for a node. The first unconditional
`return <local or construction>` ends it. Statements
after that return are unreachable and do not invalidate the inferred construction, including in
factories declared in inherited scripts. A reassigned
local keeps its latest provable value, while a reassignment that is not itself a provable
construction invalidates the factory. An `if`/`elif`/`else` chain is followed too: every branch
that can run must return a value, and every returned value must be the same provable construction
(shared across the whole factory body, so a non-exhaustive chain can still be completed by a later
`return` of the same construction). A literal condition decides its branch, so the other branch is
dead and skipped; an exhaustive chain whose branches all return ends the body. A lone name is also
decided when its scalar value is provable, from a factory parameter, a helper binding, a literal
local or a same-file constant. Factory suites and branch chains use a growing stack of frames
instead of recursive descent with a 256-level cutoff. Nesting still consumes the source-derived
walk budget. Each chain records the length of the binding list on entry. Assignments append a
new binding; truncating to that length before the next branch restores the original values
without copying the enclosing scope at every level. Bindings after a
chain are merged across the paths that continue past it: a name keeps its construction only when
every continuing path (including the implicit path where no branch ran) agrees, and otherwise becomes
unknown. An inline suite (`if flag: result = node`) follows the same merge. A branch that can
fall through with a different construction, returns a different construction, or contains an
unprovable statement keeps the factory unproven. Any other
reachable statement in the factory body, including a method call or an assignment to an
unknown name, keeps the factory unproven. An unconditional `return` in a helper body ends the walk at that level, so statements after it never invalidate the graph established before it. Deferred, non-dominating conditional, multiply assigned,
owner-relative or otherwise unprovable graph changes do not produce concrete dynamic nodes. A lookup affected by
incomplete dynamic analysis exposes the conservative `Node` API without derived members or new path
completion candidates. This fallback applies to the receiver type and does not establish node existence.
An attachment helper such as `func attach(child): add_child(child)` follows the same parameter rules:
each supplied argument must be a plain local node, a provable inline construction
(`attach(preload("res://widget.gd").new())`), a literal `null` or a literal node path in the
caller, it is bound to the parameter as a local of the helper body, and the helper's `add_child` then
attaches it. An inline construction is read in the caller and becomes a fresh dynamic node, so a
helper that names it (`child.name = "Widget"`) still attaches it; an argument that is neither a local
nor a provable construction stays unproven. An argument that folds to a string or integer scalar is
bound as a value too, so `func attach(child, label): child.name = label` called as
`attach(made, NAME + "Node")` names the node with the caller's `NAME`, and a `%` placeholder in the
helper body can reuse an integer argument. A parameter shadows a class constant of the same name,
and the argument expression is folded in the caller's file, not the helper's. Omitted trailing parameters use their declared defaults exactly like factories: a
provable construction default is bound as a new local, a literal scalar default (such as
`enabled = true`), a supported scalar expression such as `enabled = 1 + 1`, or a statically folded string default keeps its value for the helper body; strings can name attached nodes, and scalar values can decide branches. A literal `null`
or an unprovable default binds nothing, and a parameter without a default leaves the helper unproven.
Helper bodies follow the same `if`/`elif`/`else` suite tracking as the caller: a proven branch
is followed, a dead branch is skipped, and an undecidable chain keeps subsequent queries
unproven. Explicit scalar arguments override defaults; reassignment remains conservative.
Regression cases cover both Godot generations, boolean and numeric defaults, folded arithmetic defaults, explicit
overrides, dead branches, unknown defaults, and reassignment. A default evaluated
while an enclosing factory is active restores that factory's parameter bindings afterwards. A helper
declared in an inherited script is
followed across files; method lookup returns the most derived declaration, so a subclass override is
what gets walked, and a helper outside the queried file's project tree is ignored. Recursive helpers
stop at the ancestor cycle check, which is keyed by `(file, function)` across scripts, and leave the
node unattached.
A helper argument may also be a literal node path such as `$Panel`,
`get_node("Panel")` or Godot 4's `%Unique`: `func attach_to(parent, child): parent.add_child(child)`
called as `attach_to($Panel, made)` attaches the node under that existing scene node. The path is
carried on the parameter binding only; it never becomes a dynamic node itself. A bare parameter
argument forwards that binding to another helper, which can attach with `target.add_child(child)`
or `target.call_deferred("add_child", child)`. A plain string is not a node receiver. Rebinding the
parameter or passing a runtime-computed parent stays unproven. If the helper calls bare
`add_child(child)`, the unused parent argument does not change where the child is attached.
The local walk grows its node, member, call, factory-parameter and helper-frame storage with the
available memory. Attachment helper calls suspend the caller's cursor and open suites in an
allocator-backed frame; on return, the caller resumes with its own bindings. An active set of
`(file, function)` origins rejects cycles without rejecting later calls to a helper that already
returned. Both helper and factory expansion use a source-derived lookup budget (`token_budget`,
one step per indexed source unit) instead of a fixed call-depth cap. The helper walk no longer
consumes native stack space per call: regression coverage walks 12,000 helper frames, then checks
caller resumption and conservative cycle handling. The lookup budget does not cap the factory
branch-suite frame stack, whose nesting remains bounded by source size.
Nested declaration lookup follows containing class scopes iteratively; a 1,100-level regression test
ensures supported parser nesting does not recurse through native lookup frames. A 256-call factory
chain regression resolves the constructed node, confirming the call budget is not a fixed depth cap.
Token origins carry their file, so a node constructed or annotated inside an inherited helper is
typed against that helper's script. In Godot 3 a dynamic parent path keeps `%Name` segments only
inside a path string (`get_node("%Name")`, `$"%Name"`); the bare `%Name` shorthand is Godot 4
only, matching the engine's grammar. Unknown side effects, duplicate names,
shadowed attachment methods and non-Node constructors invalidate it. Embedded scripts are indexed under
`<scene-uri>#<subresource-id>` with ranges relative to the decoded script source.
Standalone clients can use the experimental `gdscript/embeddedScript` request with
`{ textDocument: { uri } }` to obtain `{ text }` for a definition target or `null` for a missing target.
The source is read-only and comes from the owning resource. Document sync notifications cannot
replace it, formatting returns no edits, and rename is unavailable when its edits would include
an embedded script. In the extension, `src/language/embedded_scripts.ts` registers a
`neo-godot-embedded` text document content provider that reads the source from the sidecar and
refreshes open documents when their owner is re-indexed. The definition provider is registered for
that scheme, so go-to-definition opens the read-only script with ranges relative to the extracted
source.

The official editor instantiates scenes and resolves against a live completion owner. Godot 3.6.2's
[`_guess_expression_type`](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/gdscript_editor.cpp#L814)
evaluates a constant node lookup on that owner. Godot 4.5.1's
[`_get_subscript_type`](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/gdscript_editor.cpp#L3245)
handles the `GET_NODE` expression with `get_node_or_null`. Zig uses the indexed static scene graph for both
profiles and only infers dynamic nodes when construction and attachment are locally explicit and
unambiguous: a node built with a Node constructor and then attached by `add_child` is followed, including
calls to top-level functions that attach it, in the same file or inherited from a base script, recursively
and with per-scope local bindings and ancestor loops bounded. Cross-file factories and attachments that depend on
runtime conditions outside the active suite leave receivers at `Node`; owner-relative names and
member path aliases resolve through the same graph when they are statically followable. Both pinned `scene/main/node.cpp`
implementations bind `set_name` as a native method, accepting `String` in 3.6.2 and `StringName` in 4.5.1.
The binary decoder follows the pinned
[`3.6.2` resource reader](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/core/io/resource_format_binary.cpp),
[`4.5.1` resource reader](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/core/io/resource_format_binary.cpp),
their `scene/resources/packed_scene.cpp` bundle layouts, and
[`4.5.1` compressed-file blocks](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/core/io/file_access_compressed.cpp).
Owner-scope lookup follows `get_node_or_null` in the pinned `scene/main/node.cpp` for both generations.
See [scene fixtures](../test_fixtures/scene_semantics/README.md) for the binary generators and exact engine provenance.

Project-setting parsing accepts the usual quoted paths, JSON-compatible string escapes, quoted identifier
keys, semicolon comments, UTF-8 BOM and CRLF. Duplicate valid keys take their last value; malformed
entries are skipped. This is a focused autoload reader, not a general Godot Variant configuration
parser. Project settings, scripts, scenes, resources and `.uid` sidecars have no fixed byte ceiling:
each contained file is read up to the size it reported, so memory grows with the file instead of
stopping at a configured limit, and a file that grows between the stat and the read is rejected
rather than silently truncated. All of them use the same contained-file, no-symlink loading as script
scanning.
For literal `preload` and `load` calls, text `.tres` and binary `.res` files contribute the declared
native resource type to member queries, and a definition query on that string opens the indexed
scene or resource file. The main resource's external `script` property also exposes
members of an indexed GDScript when its native base is compatible with the resource type. Godot 4
resolves registered external script UIDs before falling back to the declared path. Missing scripts,
incompatible bases and unsupported property encodings fall back to the native resource type.
The reader treats Godot 4's `script_class` header as descriptive metadata and follows the actual
attachment. It also indexes a main resource's `script` when it points to an internal `GDScript`
sub-resource, retaining the source at `<resource-uri>#<sub-resource-id>` for definition and semantic
lookup. The text reader preserves literal line breaks in quoted `script/source` values and decodes
Godot Variant string escapes. Text `.tres` and binary `.res` paths share this model, and changing or
deleting a watched resource refreshes or removes its virtual script. The value of the definition
range is relative to the extracted GDScript source. Resource headers also retain external dependency
paths and UIDs, exposed through `workspace_index.Store.resourceDependencies`. Inline subresources remain
part of their owning resource rather than project files. General Variant values and resource instantiation remain
outside this path. Binary support follows the pinned Godot 3.6.2 and 4.5.1 reader's internal resource
index/ID convention. The process tests use compressed `.res` fixtures saved and reloaded by each
official release, with both external and internal script attachments.
`workspace/didChangeWatchedFiles` creation/change/deletion events refresh script, scene, resource and UID
metadata. In the extension's mirror mode (`workspaceMode: "mirror"` in `initializationOptions`), script
source is owned by the TypeScript file index and pushed through `workspace/updateBatch`; a watched
script event therefore refreshes only its UID and resource metadata, and the `**/*.gd` watcher
forwards one event to both halves so the mirrored source and the UID-keyed metadata cannot drift.
Standalone clients that let the sidecar read scripts from disk refresh the script source itself.
Changes to indexed scripts and open-buffer overlays invalidate autoload member links. Non-script
metadata comes from disk, so clients must send file notifications after initialization to refresh it.

Native engine completion, hover and signature help also follow the workspace's bounded receiver model.
Named and path-based script inheritance reach the native base class; script autoloads, literal script
aliases, explicit parameter/variable type annotations and `.new()` initializers carry that type into
member queries. Script declarations take precedence over catalog members. A scene autoload without an
indexed root script can still expose its root native type, following base-scene metadata even when a
derived scene sets `script = null`. The selected catalog must contain that type. Local bindings shadow
autoload and native class names; unresolved receivers, ambiguous script classes and inheritance cycles
do not fall back to a guessed native class. Scripts with no explicit base use `Reference` in Godot 3
and `RefCounted` in Godot 4. A bounded expression tree follows postfix chains, operators and
conditionals, and additionally follows native method
return types and property types from the selected catalog: `get_tree().root`,
`self.get_node(path).get_parent()` and `(Node.new()).get_tree()` carry their result type into
completion, hover and signature help. Explicit script method return annotations and script property
types also contribute to these chains, including inherited methods and literal script aliases resolved
in the declaring file. An unannotated script method without a supported, consistent explicit return
stays unresolved even when an engine method shares its name. Variables initialized with these expressions retain that type;
grouping and balanced nested call arguments are supported. Script declarations and local bindings
block same-name native method fallback, including through inferred aliases. Types are the catalog's
declared results for the generic native chain: a plain `Node`-typed expression is not refined by a node path.
A literal `$Path` or `get_node` scene receiver is resolved separately by the workspace scene graph, which
does supply the attached script and native type. The tree's node, entry and delimiter
storage grows with the expression. Postfix parsing and workspace value resolution use allocator-backed
stacks for member, call and subscript chains, so chain length does not consume the recursive lookup
budget. Tests cover 256 repeated calls, properties, casts and subscripts, plus an inferred alias of a
cross-file script method chain under both engine profiles. Unknown bases and shadowed methods retain
their conservative behavior. Groups, operators, containers and postfix chains are parsed by an
allocator-backed frame machine, so expression nesting is bounded by memory rather than the native
call stack; tests exercise 1000 nested groups, 600 unary operators, nested containers and await
chains. Recursive cross-file lookups still share a safety budget because they recurse through
workspace resolution: one step per indexed source unit, with the historical 64-step floor
(`receiver_expression.max_nesting_depth`) for small workspaces, so long inheritance or nested
initializer chains in large projects resolve while a cyclic or pathological one stops. Operator
and conditional chains inside one expression also resolve on the frame stack instead of recursing:
each pending operand is a frame, and postfix suffixes are suspended per operand so `(a + b).c`
applies `.c` to the sum, not to `a`. A regression test resolves a 4000-term flat `+` chain. The class
inheritance walks behind member lookup and native base lookup are iterative with cycle detection, so a
script that extends itself (directly or through a cycle) terminates at the budget instead of
overflowing the stack. Direct local value aliases are followed iteratively with an active-binding
set, so long initializer chains do not consume native stack; a regression test resolves 2,048 aliases.
Calls from a return expression to another script function suspend the expression's operands and
postfix suffixes while an allocator-backed function frame evaluates the callee. A regression test
resolves 2,048 functions with alternating bare and `self` calls. Return annotations still take
precedence; without one, every reachable return must resolve to the same value type. Function frames
track active declarations by file and offset, so direct and cross-file call cycles stay unresolved
while independent calls can infer the same function again. When a postfix chain selects elements
from literals in its current expression tree, selection reuses that tree and suspends the remaining
suffixes on the same evaluation stack. A regression test covers 512 alternating dictionary member
and array subscript accesses. Direct `self.member` value aliases are folded by the same iterative binding
walk as bare aliases, so long chains of class members do not consume the native stack. Non-alias
member/value initializer lookups now suspend the current expression and evaluate the declaration
initializer on the same allocator-backed expression stack. Active declaration tracking stops
non-alias initializer cycles; regression tests resolve 1,024 unary-operator initializers under both
Godot profiles and keep a cyclic pair unresolved. Literal member and subscript lookups
across expression trees suspend the current expression
and evaluate the selected element on the same allocator-backed stack as script returns. Subscript string
keys are decoded in the caller's expression tree before selecting from the declaring literal. A regression
test follows 1,024 separate dictionary initializers through escaped and concatenated keys, resumes a
method suffix on the result, and checks that a missing key stays unresolved. Built-in constructor checks
also evaluate their arguments on this stack under the shared resolution budget. Nested bare built-in constructor calls contribute their
declared result type directly instead of recursively revalidating the entire nested expression tree;
the outer constructor still applies its overload checks, while unsupported argument expressions remain
unknown. Other built-in constructor checks fail closed when the shared budget is exhausted, leaving the
expression unresolved instead of assuming its arguments are valid. A regression test verifies that a
32-level nested `Vector2` constructor chain retains its result type for a following member lookup.
Another regression exercises 2,048 nested `Vector2` arguments with intervening `.length()` calls and
512 dictionary-member lookups that each resolve through a separate literal expression tree.
Constant value resolution tracks active declarations as well, so direct and cross-file
initializer cycles stop at the repeated declaration instead of consuming the full workspace budget.
Scene inheritance expansion uses its own allocator-backed frame stack and cycle detection, with a
workspace-sized budget. Native base results are cached per script owner for the lifetime of an index
generation: found bases and settled misses are reused, while a walk that stopped only because the
budget ran out is not cached. Indexed edits, removals and profile changes clear the
cache with the rest of the lookup state, so a long inheritance chain is walked once per owner instead
of once per query. Walks over the bundled engine catalog (member lookup, assignments, completions and
annotation bases) share `engine_api.ancestors`, which is bounded by the catalog size instead of a
fixed link count, so a deep native chain is not truncated while a cyclic one still terminates.
In the Godot 4.5 profile, single-line `Array[T]` and
`Dictionary[K, V]` annotations retain an element reference separately from the container type, and
typed dictionaries also keep their key reference.
`children.size()` uses `Array`, while `children[0]` uses `T`; dictionary subscripts use the value
type `V`, not the key type `K`. A dictionary's attribute-style access (`dict.name`) is also an
element lookup in the engine, so it yields `V` when `K` is `String`, `StringName` or untyped; a
provably incompatible key type (`int`, a script class) resolves nothing, matching the engine's
invalid-index error rather than guessing. This applies to parameter/variable/property annotations, explicit
script return annotations and aliases initialized from these values. Supported inferred script returns
and script element aliases resolve
in the annotation's declaring file, so a factory's `Array[Result]` can refer to its own literal
`preload` alias across files. Definitions, references, rename, completion, hover and signature help
then share the indexed element owner. File edits, removal and profile changes invalidate these links.
Catalog results encoded as `Node[]`, such as Godot 4's `Node.get_children()`, also retain their
element type through subscripts and inferred aliases. Godot 3's untyped `Array` result does not
provide that information, and its profile does not infer from Godot 4 typed-container annotations.
In Godot 4, the editor's behavior-aware inference also returns the element type from typed array
`front`, `back`, `get`, `max`, `min`, `pick_random`, `pop_at`, `pop_back` and `pop_front` calls. The
Zig index follows those results for annotation- and catalog-derived elements. Script element owners
also resolve in workspace queries that do not load the native API catalog, so definitions, references
and rename share the same result. Godot 3 keeps the catalog's declared return types.
Typed dictionaries are a Godot 4.4+ feature; the 4.x catalog/profile here targets 4.5.1, not every
earlier 4.x minor release. Container arguments are annotations themselves, so nested annotations such as
`Array[Array[Node]]`, `Dictionary[String, Array[Control]]` and
`Array[Dictionary[String, Array[Control]]]` keep every level's key and element owner. They are read
with an explicit frame stack that grows with the source, so there is no fixed nesting cap and no
native recursion to exhaust. Complex element type expressions, untyped containers without a
supported literal origin, unknown elements and `Variant` elements do not produce an element owner. A
subscript on a scalar script receiver has no element owner. Declared element types propagate
independently of index expressions, dictionary keys or container literal contents. Outside the
typed-array methods listed above, container methods declared to return `Variant` leave the element
unresolved. A regression follows a 1,024-level typed `Array` annotation through the matching
`front()` chain to a `Control` member, so both annotation parsing and workspace queries are covered
beyond shallow nested-container examples. Literal dictionary selection recognizes `null` as a stable key alongside integer,
finite floating-point, boolean and decoded string keys in both Godot profiles; computed or otherwise
unsupported key expressions remain unresolved. Constant numeric key expressions fold too: unary sign,
integer and mixed integer/floating-point `+ - * /` (with division by zero and non-finite results rejected),
so `{-1.5: 10}[-1.5]` and `{1.5 + 0.5: 10}[2.0]` resolve while `{1: 10}[0.5 + 0.5]` does not.
Floating-point keys compare only with another statically identical floating-point key; cross-type
numeric key equivalence is not inferred.
For Godot 3 `Pool*Array` and Godot 4 `Packed*Array`,
the catalog type determines the subscript result. For example, `String.split(",")[0]` on a string
instance yields `String` under either profile, and `PackedVector4Array` yields `Vector4` in 4.5.
Known scalar builtin subscripts also propagate stable result types: vectors and quaternions yield
their scalar component type, `Rect2`/`Transform2D` yield `Vector2`, and `AABB`/`Basis` yield
`Vector3`. Godot 4 adds the corresponding integer vector and `Rect2i` results plus `Vector4`;
index-dependent results such as `Color` and `Transform3D` remain unresolved. Godot 3's editor
completion guesses these through runtime `Variant` values instead of the static 4.x analyzer rules.

Both profiles also retain the contents of bounded array and dictionary literals. Empty literals expose
`Array` / `Dictionary` members. A known integer subscript selects the corresponding array
expression, including heterogeneous arrays: `[Control.new(), Vector2()][1].length()` uses `Vector2`.
Negative array indices follow Godot's runtime semantics and count from the end, so `[10, 20][-1]`
selects `20`; out-of-range indices stay unresolved.
Dictionary subscripts select an exact string, integer or Boolean key; Lua-style dictionary entries
also support point access, such as `{unit = Control.new()}.unit.show()`. Nested literals, inferred
variable aliases, indexed script properties and supported inferred method returns preserve the
literal's declaring file and token range. All member queries use that origin, so a returned script
element can resolve definitions, references, rename, completion, hover and signatures across files.
Origins are rebuilt from the current index on each query; edits and removal invalidate links.

This is expression selection, not homogeneous-element generic inference or runtime evaluation.
Literal-origin selection currently applies to inferred values; an explicit untyped `Array` or
`Dictionary` annotation supplies only its declared container type. Integer keys accept bounded signed
64-bit values with decimal, hexadecimal or binary digits and valid separators. Constant integer keys
also fold `+`, `-`, `*`, `/`, `%`, `&`, `|` and `^`, and unary `~`, over those literals and signed
operands, so `[10, 20][0 + 1]`, `[10, 20][~(-2)]` and `{3 & 1: value}[0 | 1]` select their entries.
`<<` and `>>` fold only where both engine generations define the Variant operation: a
non-negative left operand and a shift count in `0..63`. A negative operand or count, or a count of
64 or more, stays unresolved rather than guessing at undefined native behavior.
Overflow, division by zero and the minimum signed integer divided or reduced modulo `-1` stay
unresolved instead of crashing the sidecar. These keys preserve cross-file definitions and completion
ownership, with links invalidated on edits or removal. Quoted string keys are
decoded with the engine tokenizer's escape rules (`\n`, `\t`, `\u`/`\U`
scalars, Godot 3's `\/`, Godot 4 raw `r"..."` strings, line continuations and
triple-quoted multiline literals) and preserve UTF-16, so `{'na\nme': 1}['na\u000ame']`
selects its entry. String literals joined by `+` are folded with an explicit heap stack, so
`{"ab": value}["a" + ("b")]` and `{"a" + "b": value}["ab"]` select the same key without
relying on native recursion depth. A concatenation containing a non-string expression remains
unresolved. `StringName`, `NodePath`, unknown escapes, lone surrogates and
dynamic indices remain unresolved. A dictionary with an unknown key or
duplicate matching keys also stays unresolved. The expression tree and entry storage grow with the
expression, while recursion is bounded by the workspace resolution budget. Distinct literal origins in return branches do not
merge into a generic element type. Typed-container annotations continue to use their declared element
type independently of the index or literal contents.

Literal selection tracks direct declaration aliases and visible writes within the same file. If a
tracked binding is reassigned, written through a subscript or member, or used as the receiver of a
known mutating method such as `append`, `clear` or `merge`, the original literal stops providing
element types while `Array` or `Dictionary` stays available. This check is flow-insensitive: even a
conditional write or one after the query invalidates that origin. Independent literals and read-only
calls such as `size()` do not invalidate element types. Edits rebuild the write index. The check does
not trace arbitrary assignments, runtime aliases, or effects of calls through unknown functions.

Explicit `as` expressions also contribute their target type: `(value as Control).show()` and
`var typed := value as Result` feed the same query model as annotations. Targets can be indexed
global script classes, native catalog types, literal `const Alias = preload(...)` script aliases,
constant aliases of those types, or the supported 4.5 container annotations. Constant type alias
chains are followed iteratively, so long chains do not consume the native call stack; a 200-link
script alias chain is covered by the workspace regression suite. Type names resolve in
the declaring file; local bindings, autoload instances and constants initialized with `.new()` are
not accepted as type names. Script edits and removal invalidate cast member links. This type-name
distinction also applies to annotations and container elements. Casts propagate the declared target
without checking source/target compatibility, so an unknown or dynamically typed operand does not
block a known target. Complex operand syntax still needs the bounded expression parser; casts do
not make unsupported operators parseable. Qualified nested types and arbitrary resource types
remain unresolved.

Bare calls to built-in value constructors now carry the selected catalog's type, for example
`Vector2(1, 2).length()`, `String(value).length()` and `Dictionary().size()`. The explicit builtin
set excludes engine object classes: `Node()` does not stand in for `Node.new()`. Generation-specific
constructors such as `PoolVector2Array` versus `PackedVector2Array`, and Godot 4's `StringName`,
only resolve when present in the selected catalog. Bare global utility calls propagate their
declared return type from `@GDScript` / `@GlobalScope`, so `str(value).length()` resolves while
`Variant` and `void` results do not. Local bindings and script members block these fallbacks;
untyped script functions never inherit a same-name builtin's return type.

Constructor argument lists are validated against the selected catalog's overloads when every
argument has a known inferred type: an argument is accepted only when it converts to the parameter
type, using `can_convert_strict` for Godot 4 and the looser `can_convert` for Godot 3. Godot 4
constructor signatures come from the official class XML (`<constructors>`), parsed by
`tools/generate_engine_api.ts` into `src/language/engine_api/data/godot4.json` and embedded through
`backend/src/engine_api.zig`; Godot 3 still derives them from same-named `@GDScript` members.
Generic `Array[T]` and `Dictionary[K, V]` arguments convert as their base container type, since
element types are checked when a value is read back rather than by the constructor overload.
Built-in types without explicit constructors accept zero or one argument, where the single argument
must be the same type in both generations, or merely convertible in Godot 3. Arguments are never
evaluated: if any argument type is unknown, the check stays conservative and rejects only an argument
count that no overload accepts.

Ordinary closed quoted strings (including triple quotes), booleans, unsigned decimal/binary/hex
integer tokens and supported decimal float tokens provide scalar result types. Numeric spelling
is checked before propagation; malformed numeric tokens and unclosed strings remain unresolved.
The generation-specific rules live in `backend/src/container_literal.zig` (`numberKind`): Godot 3
skips `_` anywhere, accepts only lowercase `x`/`b` prefixes and requires the final character to be a
digit, while Godot 4 rejects adjacent underscores, underscores after a prefix or decimal point and
valueless exponents but allows a trailing underscore and uppercase prefixes. The same function
decides integer versus float, so a spelling is never accepted with the wrong scalar kind.
`floatLiteral` then strips `_` into a 128-byte stack buffer backed by the caller's allocator
(`std.heap.BufferFirstAllocator`), so a valid token of any length parses while short ones never
allocate.
The shared lexer tokenizes signed exponents, leading decimal points and (Godot 4) trailing decimal
points, decimal exponents accept either `e` or `E` (including a signed exponent such as `1E+3`),
and the scalar rules accept the spellings each generation's engine accepts (`10.` is a Godot 4
float but not a Godot 3 number). Unary signs are parsed as operators independently of
literal tokens. A string token directly preceded by `^`, `&`, `@` or `r` keeps that prefix as part
of one value: Godot 4 infers `NodePath`, `StringName` and `String`, while Godot 3 infers `NodePath`
only for `@` and leaves the other prefixes unproven. `null` does not imply a native receiver. These
literal rules only determine result types; they do not evaluate values or replace parser
diagnostics.
Unary, binary and conditional expressions extend these literals with a precedence-climbing Pratt
parser: `or`/`and`/`not`, comparisons and `in`, bit operations, `+ - * / %`, sign, `**`, `is` and
`as`, plus `a if cond else b`. Scalar results follow Godot's operator tables for the supported
operand pairs: `**` is int for int operands and float otherwise in Godot 4 but always null in Godot
3, int division stays int, and string concatenation and `%` are typed. Godot 3 concatenates
`String` with `String` or `NodePath`, while Godot 4 concatenates any `String`/`StringName` pair into
`String`. Formatting with `%` accepts a `String` left operand in both generations and additionally
`StringName` in Godot 4. Integer `~` and `^` preserve
their tokens in both the Zig and TypeScript lexers. Versioned Variant signature tables also propagate
vector, quaternion, color, basis and transform results. For example, `Transform2D() * Vector2(...)`
yields `Vector2` in both profiles, but the reversed product resolves only in Godot 4. Godot 4 integer
vectors multiplied or divided by a float yield their floating vector counterpart. Godot 3 `Quat`
accepts right-hand float scaling; Godot 4 `Quaternion` also accepts integer and scalar-left products.
Unary `+Color` resolves only in Godot 4, while `-Color` resolves in both. Unsupported pairs such as
transform addition, transform unary signs, quaternion-by-quaternion division and projection scaling
remain unknown rather than inheriting an operand type. Same-type packed arrays concatenate to their
own packed type for Godot 3 `Pool*Array` and Godot 4 `Packed*Array`; mixed arrays and cross-generation
array types remain unknown. These results flow through cross-file factory
returns and initializer aliases; edits invalidate those links. These are bounded result rules, not
operand compatibility diagnostics. Logical, type-test and membership operators do not validate operands.
`await` is a prefix operator bound like Godot's `PREC_AWAIT`: in Godot 4 the result is the awaited
operand's type, except that awaiting a `Signal` stays unknown because a signal's payload is not
part of its type. Godot 3 has no `await`; its `yield(...)` expression is parsed for structure but
stays unknown, matching the 3.x analyzer's "yield can return anything".
Equality and inequality infer `bool` for registered Variant combinations, including typed objects,
literal `null`, mixed numbers and matching pool/packed types. Godot 3 registers `DEFAULT_OP_STR_NULL`
for both `String` and `NodePath`, each accepting either as the right operand, so `String`/`NodePath`
equality works in both directions (`NodePath` derives from `String`); Godot 4 allows
`String`/`StringName`. Dynamic values and unsupported pairs stay unresolved.
Ordering comparisons likewise follow each generation's registered operators rather than a single
shared table: `bool` supports only `<` and `>`; `String` (and Godot 4 `StringName`) supports all four
operators; `Array` supports all four in Godot 4 but only `<` and `>` in Godot 3; packed arrays support
only `<` and `>` in Godot 3; `RID` supports all four in both; and `Object` comparison exists only in
Godot 3. Godot 3 dispatches ordered comparison on the left operand, so only `String < NodePath` and
`String <= NodePath` are registered; the corresponding `>` and `>=` crash Godot 3.6.2, so they stay
unresolved instead of being marked valid, and a `NodePath` left operand never orders.
Membership (`in`) also infers `bool` only for registered combinations. Both generations accept any
key or element type against `Dictionary` and `Array`. Godot 4 registers `String`/`StringName` in
`String`/`StringName`, property names (`String`/`StringName`) in `Object`, and element lookups in
packed arrays: numbers in every numeric packed array, `String`/`StringName` in
`PackedStringArray`, and `Vector2`/`Vector3`/`Color`/`Vector4` in their matching packed arrays.
Godot 3's `Variant::in` accepts only `String` in `String`, any index type in `Object`, numbers in
`PoolByteArray`/`PoolIntArray`/`PoolRealArray`, `String` in `PoolStringArray`, and
`Vector2`/`Vector3`/`Color` in their matching pool arrays. Other pairs stay unresolved.
Logical `xor` is modeled separately from `^`: Godot 3 booleanizes all Variant operands, while Godot 4
registers `Nil` against `bool`, `int`, `float` and `Object`, plus pairs among `bool`, `int`, `float`
and `Object` (including statically known engine object classes). `Nil xor Nil` and other unsupported
Godot 4 pairs stay unresolved. `^` remains integer bitwise XOR in both generations.
Godot 4's content-test form `x not in y` parses as `not (x in y)`: the `not` token shares `in`'s
`PREC_CONTENT_TEST` precedence, so a preceding higher-precedence operator (for example the sum in
`1 + 2 not in items`) is grouped first, and the membership rules above apply unchanged before the
logical negation. The receiver tree keeps the `not` unary wrapping the `in` binary, spanning the
whole content test from the left operand. Godot 3's parser rejects the form (`Expected ')'
in expression`), so it only ever occurs in Godot 4 sources.
A conditional resolves when both branches resolve to the same value, and otherwise keeps the
wider branch type when one branch's plain native type is an ancestor of the other's, matching the
engine's ternary reduction in both generations (`Button.new() if flag else Control.new()` is
`Control`, while unrelated types such as `Node` and `Resource` stay `Variant`). Branches carrying
script types do not widen this way, since two unrelated scripts are `Variant` in the engine.
Dynamic or `Variant` results, mixed-branch
conditionals, unresolved operators and malformed groups stay unresolved. This receiver model
evaluates no calls or arguments. Its only script-body return
inference is the bounded, same-result explicit-return rule described above; it does not infer the
implicit native receiver inside `static func` bodies of classes without a `self` context.

Inner classes are scoped lexically. The implicit `self` receiver belongs to the innermost class whose
declared range contains the token, so sibling or outer classes with identical spans cannot shadow it.
An `extends` name is first matched against class members visible from the current class scope
outward, then against global `class_name` registrations and autoloads. `class A extends B` therefore
follows the nearest `B`, including an inner class of the same name as an outer one, and chain
resolution is bounded by the workspace resolution budget (one step per source unit with a 64-step
floor). Ambiguous duplicate declarations and inheritance cycles stay
unresolved instead of picking an arbitrary candidate.

For branchless code with several returns, the bounded walk stops after the first reachable return;
later unreachable returns do not change its type. Across reachable branches, inference requires all
collected returns to agree. Missing or disagreeing branch results stay unknown.

The LSP diagnostics path now adds a conservative engine-aware assignment check. It reports only
explicitly typed variables and constants whose initializer is a recognized literal, embedded engine
constructor, global engine function, or a fully known chain of engine members. Member calls and
properties are resolved iteratively through the selected engine catalog, including inherited members
and grouped expressions such as `(Vector2(...).normalized()).x`; the type of a constructor prefix is
never treated as the type of a larger expression if an operator, subscript, unknown call, or
unresolved member intervenes. Typed function parameters with default values use the same check. It
uses the selected engine catalog for inheritance and accepts integer to floating point promotion and `null`
for object classes. Literal `Array[T]` and `Dictionary[K, V]` initializers are checked element by
element (and key by key), including nested containers, with an explicit work stack so nesting is
bounded by the source rather than a fixed depth; entries whose type cannot be proven are skipped.
Float literals are recognized in every form the tokenizer accepts: a decimal point on either side
of the digits (`.5`, `1.`) and a signed exponent (`1e3`, `-2.5E+4`), so a float assigned to an `int`
is reported instead of staying silent. A plain integer without a point or exponent is still `int`.
Functions with an explicit return annotation now use the same high-confidence check for each
standalone `return` expression in their body. A recognized literal or complete engine expression
that is incompatible with the annotation reports `godot/type-incompatible-return`; dynamic calls,
locals and other unresolved expressions remain unknown so they can be diagnosed by the official
server. `null` continues to be accepted for object return types, and `int` to `float` promotion
is shared with variable and parameter checks. Return scanning follows lexer tokens rather than only
line starts, so inline suites (`if ready: return value`) and semicolon-separated returns are checked
with the same expression inference; strings containing the word `return` are ignored. The reported
range covers the return statement through its expression.
Global engine functions of the embedded catalog resolve to their declared return type
(`len("text")` is `int`, `char(65)` is `String`), except `Variant` and `void` results and names the
script itself declares, which would shadow the global function. Member methods with `Variant` or
`void` results, overloaded members with conflicting return types, and unknown members remain
unresolved. Calls through user code, aliases, untyped containers and other expressions remain
unresolved so the official server can provide the richer diagnosis without speculative native
errors. This is an incremental type-checking slice, not a replacement for the engine analyzer.

This index remains an initial semantic model rather than an engine type checker: dynamic calls,
arbitrary initializer expressions, inherited type details and unopened-project
syntax-error detail do not provide Godot compiler parity. The
completion/hover/signature API fallback uses the embedded catalog and the receiver inference described
above, not full GDScript type inference. Never advertise this as an exact replacement for the engine.

`documentLink` reports string literals that resolve to an existing file inside the project, for
both relative paths and `res://` paths. Paths escaping the root and symlinks below the configured root
are not followed. The link target is the literal's decoded value: escapes (`\n`, `\t`, `\u00e9`,
and Godot 4's `\U01F600`), triple-quoted strings and Godot 4 `r"..."` raw strings (where `\` is
literal) are decoded the way the engine tokenizer decodes them, while `&"..."`, `^"..."` and
`@"..."` prefixed literals are skipped. Godot 4 also continues a string across a line break after a
`\` escape (the escaped newline adds no character); Godot 3 rejects it, so a multi-line literal only
links in the Godot 4 profile. A triple-quoted literal containing a real newline inside its path has
no valid path and therefore produces no link in either profile. The reported range follows each
generation's server: Godot 3 spans the decoded value's length, Godot 4 spans the whole string token
(including a raw `r` prefix), covering both lines of a continued token. A lone escaped carriage
return is not a continuation; Godot 3 rejects the escape and Godot 4's tokenizer keeps a degenerate
value, so neither profile links it. `res://` literals resolve against the project root in both
profiles. A relative literal follows each official `update_document_links`: Godot 3 first looks it up
as written from the project root and otherwise joins it to the script's directory, while Godot 4
joins it to that directory and simplifies `.` and `..` first, so a name that exists in both places
links to the script-local file in the Godot 4 profile and to the root file in the Godot 3 profile. The
scanner excludes hidden directories and `node_modules` from semantic indexing;
directories that contain a `.gdignore` file are skipped too, matching the official servers' project scan;
resource links may still target existing files there. Signature help falls back from script bindings to
the embedded engine catalog. `nativeSymbol` returns catalog metadata for a native class or one of its
members, including inherited members. Details follow the official `gdscript_workspace.cpp` shape:
`<Native> class X extends Y` for a class, `const Class.name: Enum` for a constant, `var Class.name:
Type` for a property, and `func Class.name(name: Type = default, ...) -> ret` for methods, signals and
constructors. Method-like symbols carry one `Variable` child per parameter (`detail` is the parameter
type), constructors of the class are appended as `Constructor` children, and the engine data's
constant values are omitted because the catalog does not record them. Enum children are kept as
`enum Class.Name` anchors for the documentation panel even though the official server does not emit
them. Its source ranges are zero because native source files are not indexed; it does not send
Godot's editor-inspection notification.

Godot 3.6 and 4.x share the JSON-RPC/LSP envelope, UTF-16 positions and open/change/close lifecycle;
their language/API models differ. The backend selects catalog 3.6.2 or 4.5.1 from
`initializationOptions.godotVersion` (default 4.x). Catalog symbols are generation-specific: for
example Godot 3 exposes `Spatial` and `yield`, while Godot 4 exposes `Node3D` and removes `yield`.
The declaration parser accepts common syntax plus Godot 3 legacy declaration modifiers such as
`export`, `onready` and `remote`; it is not yet a generation-validating GDScript parser. The checked-in
Godot source comparison shows that 3.6 registers standard document queries and binds
`completionItem/resolve`, but does not bind standard references or prepare-rename; 4.5 also binds
references, prepare-rename and registers
`textDocument/willSaveWaitUntil`. Both generations bind `workspace/didDeleteFiles` and
`textDocument/colorPresentation`, and both register custom `textDocument/nativeSymbol` and publish
`gdscript/capabilities`. This backend currently supports standard references and prepare-rename in
both profiles. It refreshes the workspace index from `workspace/didDeleteFiles` and
`workspace/didChangeWatchedFiles` when a client sends them. When the client advertises
`workspace.didChangeWatchedFiles.dynamicRegistration` and provides a valid local workspace root,
the standalone server registers `project.godot`, `.gd`, `.tscn`, `.escn`, `.scn`, `.tres` and `.res` watchers.
Godot 4 additionally registers `.gd.uid` changes. This registration is a standalone-server extension. Neither pinned Godot
server actively registers watched files. The server consumes only the matching registration response,
including client rejection, and duplicate `initialized` notifications do not register twice. Godot 3
returns document symbols as flat `SymbolInformation` entries
with `containerName`; Godot 4 returns hierarchical `DocumentSymbol` entries with identifier-level
`selectionRange` and nested `children`. The standalone backend emits the matching shape for each
generation from one internal outline. Godot's own `codeLens` and `colorPresentation` handlers return empty
arrays; the backend answers both with empty arrays too, so the responses match without removing editor
features. Godot 4's `willSaveWaitUntil` clears a
loaded script's editor cache rather than formatting it. The backend advertises and answers
`willSaveWaitUntil` in the Godot 4 profile with an empty edit list, since it has no editor cache to
clear; the Godot 3 profile rejects it as unsupported. After the first valid `initialized` notification,
both profiles publish `gdscript/capabilities` with `params.native_classes`, an array of `{name,
inherits}` entries matching the official schema. The data comes from the selected embedded catalog,
not a running editor's ClassDB or installed engine modules. Premature or duplicate `initialized`
notifications do not publish it. Standard LSP clients may ignore this Godot extension notification.

| Area | Godot 3.6 profile | Godot 4.5 profile | Standalone Zig behavior |
| --- | --- | --- | --- |
| Engine API | `Spatial`, `yield`, 3.x signatures | `Node3D`, `await`, 4.x signatures | Embedded 3.6.2 / 4.5.1 catalogs selected at initialization |
| Implicit script base | `Reference` | `RefCounted` | Generation-specific native base for scripts and nested classes without an explicit `extends`; nested `extends` resolves unique same-file or workspace `class_name` bases, with ambiguous and cyclic chains unresolved |
| Native expression results | `SceneTree.root: Viewport`, `Control.rect_position: Vector2` | `SceneTree.root: Window`, `Control.position: Vector2` | Postfix method/property chains use the selected catalog's declared result types; wrong-generation properties stay unresolved |
| Container and builtin subscripts | Untyped `Array` / `Dictionary`; `Pool*Array`; literal-expression and runtime-value completion guesses | `Array[T]`, `Dictionary[K, V]` (4.4+); `get_children(): Node[]` in the catalog; `Packed*Array`; typed-array element-return methods; literal-expression and analyzer-defined scalar results | Both profiles select literal elements by known array index or dictionary key, including negative array indices and folded integer, finite float, null, boolean and decoded string keys, preserving inferred aliases and cross-file origins. Fixed pool/packed and typed-container elements plus stable scalar results are inferred; Godot 4 typed-array accessors return their element. A `get_children()` endpoint subscript or `get_child(<endpoint>)` call on the scene root narrows to the sole proven direct child of the attached scene; several children, internal children, a shadowed method or a runtime index stay unresolved. Dynamic keys, cross-type numeric key equivalence, untyped containers without a supported origin and mutation analysis remain unresolved. |
| Casts and value constructors | Cast target type; `Quat`, `Pool*Array` builtins | Cast target type; `Quaternion`, `Packed*Array`, `StringName` builtins | Bounded `as` targets, scalar literals, builtin constructors and catalog-declared utility results share query inference; argument and cast compatibility validation remains incomplete |
| Operator result types | No `**`; `Quat` float scaling; no inverse vector/transform product or unary `+Color` | `**`; integer vector/float promotion; inverse vector/transform products; unary `+Color` | Versioned Variant signatures for scalar and supported math types; invalid or unsupported pairs stay unresolved. Result propagation does not replace operator validation. |
| Declaration syntax | `export(...)`, `onready`, RPC modifiers; `static func` only | `@export`, `@onready`, `@rpc`; `static func` and `static var` | Shared declaration parser accepts both and records `static` on functions and variables; generation diagnostics report `static var` under Godot 3 as `godot3/static-var` and flag the other generation's forms |
| Generation diagnostics | Legacy declaration keywords, `yield`, `@"..."` NodePath | Annotations, `await`, raw strings, `^"..."` NodePath, `static var` | High-confidence lexer rules: Godot 4 reports legacy modifiers, top-level `tool`, `yield` and `@"..."`; Godot 3 reports `@annotation`, `r"..."`, `await` and `static var`, with `godot3/*` and `godot4/*` codes. Not a full GDScript validator. |
| References / prepare rename | Not bound by the official 3.6 server | Bound by the official 4.5 server | Implemented in both profiles using the native index |
| Completion keywords / annotations | Plain keywords; no annotations | Plain and spaced keywords; `@annotation` names and argument values | Versioned editor lists from pinned commits. Godot 4 appends a space to spaced keywords and `(` to annotations with arguments; annotation arguments complete static slots, warning names, property hints/usage flags and Node-descendant script types through a quote-safe `textEdit`. Editor-theme icon arguments and a full annotation signature model are not implemented. Member completion keeps the receiver path. |
| Completion item resolve | Registered; quoted signal labels on a `(` trigger; no quote-trigger unquoting | Registered; quoted signal labels on a `(` trigger; unquotes a method label when a quote trigger already quoted it | Both resolve revision-checked object origins and Godot's native/script/inner-class string symbol IDs from current indexed content. Client fields are preserved and signal labels are quoted with the project's `text_editor/completion/use_single_quotes` preference. The editor's smart-resolve suggestion toggle remains unsupported. |
| Script method results | Godot 3.6 parser validates return coverage; editor completion also uses expression/native metadata | Godot 4.5 analyzer resolves expressions and control flow with a richer semantic model | Explicit annotations take priority; bounded return-flow analysis requires all supported paths to return the same resolved value. Nested-class `self`, implicit native context and receiver inference use the innermost class base in both profiles. Mixed, unresolved, implicit fallthrough and unsupported suites remain unknown; typed missing-return diagnostics follow each generation's message. |
| Script paths | Resource paths and relative strings | Resource paths, simplified relative strings and `uid://` | Project-contained, literal paths to indexed scripts; Godot 4 resolves registered `uid://` references (scene headers, `ext_resource` UIDs, `.gd.uid` sidecars) with text-path fallback, while Godot 3 ignores UIDs |
| Native symbols | Custom `textDocument/nativeSymbol` | Same custom method | Catalog metadata in the official detail/children shape, plus enum anchors; no running editor side effects |
| Native class capabilities | `initialized` publishes `gdscript/capabilities` | Same notification and `{name, inherits}` schema | Published once from the selected embedded catalog; no runtime ClassDB or editor plugins |
| Document links | Content range for resolved path | Official parser uses the token range | Content range in the Godot 3 profile and the full string-token range in the Godot 4 profile, matching each official parser; escape, triple-quote, raw-prefix and Godot 4 line-continuation decoding as described above. Godot 3 multi-line ranges are not observable because a real newline cannot form a valid path |
| Document symbols | Flat `SymbolInformation` with `containerName` | Hierarchical `DocumentSymbol` with `selectionRange` and `children` | Generation-specific LSP shape from the shared outline |
| Save preparation | No `willSaveWaitUntil` binding | Clears loaded script editor cache | Godot 4 advertises and returns no edits (no editor cache to clear); Godot 3 rejects it |
| Formatting | Not an LSP method in the official server | Not an LSP method in the official server | The standalone server experimentally offers lexical token spacing, suite reindentation from `tabSize`/`insertSpaces`, and eligible multi-argument call wrapping with `maxLineLength`/`continuationIndentLevel`. Multiline literals, prefixes (`r`, `&`, `^`, `@`), node paths and comments are preserved; it handles `trimTrailingWhitespace`, `insertFinalNewline` and `trimFinalNewlines`. Existing continuation lines inside open brackets keep their alignment. Other TextMate wrapping rules and Godot editor formatting remain outside this handler. |
| Code lens / color presentation | Official handlers return empty arrays | Official handlers return empty arrays | Explicit requests return empty arrays. Provider capabilities are omitted. |
| Semantic tokens | Official server does not register the standard request | Official server does not register the standard request | `initialize` advertises a `nodePath`/`parameter` legend with full-document requests. The backend lexes the open document and emits UTF-16-relative LSP tokens for string literals passed to `get_node`, `has_node`, `find_node`, `get_node_or_null` and `has_node_and_resource`, and for identifiers the native binding engine resolves to a function parameter, including the declaration. This mirrors the extension's `semantic_tokens.ts` scope; other token categories, modifiers, range and delta requests are not implemented. |
| Workspace changes | Custom delete notification | Custom delete notification | Delete and watched-file changes update the index; conditional dynamic watchers cover project config, scripts and scenes; Godot 4 also watches UID sidecars; open buffers take precedence |
| Autoload globals | `autoload/` project settings; `*` enables a singleton global | `AutoloadInfo.is_singleton`; completion and lookup use project metadata | Root `project.godot` globals, indexed script members and bounded text/embedded-binary scene root script/inheritance |
| Scene node receivers | Editor resolves against its scene owner and accepts `@"…"` NodePath literals | Editor `GetNodeNode` plus unique names and `^"…"` NodePath literals | `$Path`, `%Unique`, literal `get_node` and chained `get_node`/`get_node_or_null` receivers from direct text or binary scene attachments, intersected across multiple attachments, with `..`, instance/inheritance subtrees and the selected NodePath prefix |

The remaining compiler-level work is a full expression AST and generation-aware semantic analysis
beyond the bounded Pratt/postfix tree, including complete script/resource types, return inference beyond
the bounded same-result branch analysis, remaining operator signatures, nonliteral computed container keys,
general mutation tracking beyond visible literal-origin writes, and matching diagnostics.
Concrete types for deferred, conditional or cross-file runtime graph changes and Variant encodings outside the
supported subset remain outside the scene scan. Uncertain dynamic lookups use the conservative `Node` fallback described above. Multi-root
projects, concurrent/preemptive request cancellation and the official
editor integration notifications other than the catalog capability publication also remain outside the current standalone contract. Parser diagnostics
describe declaration errors only, not every invalid GDScript program. Generation diagnostics add
high-confidence lexer-level checks for the documented cross-generation forms; typed-return checks
cover the bounded suites described above. Neither is a substitute for the engine's analyzer. Passing protocol and differential
tests below establishes the covered cases, not full equivalence with either Godot engine.

Reference implementations: Godot
[`3.6-stable` `gdscript_language_protocol.cpp`](https://github.com/godotengine/godot/blob/3.6-stable/modules/gdscript/language_server/gdscript_language_protocol.cpp)
and [`4.5-stable` protocol](https://github.com/godotengine/godot/blob/4.5-stable/modules/gdscript/language_server/gdscript_language_protocol.cpp),
plus the pinned
[`3.6.2` text document](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/language_server/gdscript_text_document.cpp)
and [`4.5.1` text document](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/language_server/gdscript_text_document.cpp),
the smart-resolve IDs in
[`3.6.2` extend parser](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/language_server/gdscript_extend_parser.cpp)
and [`4.5.1` extend parser](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/language_server/gdscript_extend_parser.cpp),
their `gdscript_workspace.cpp`, and
`scene/resources/resource_format_text.cpp` files.
The native class capability notification follows `initialized` in the pinned protocol sources and
the schemas in [`3.6.2` `lsp.hpp`](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/language_server/lsp.hpp)
and [`4.5.1` `godot_lsp.h`](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/language_server/godot_lsp.h).
Return-flow rules were checked against pinned
[`3.6.2` parser](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/gdscript_parser.cpp)
and [`4.5.1` analyzer](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/gdscript_analyzer.cpp).
Operator signatures were checked against the pinned
[`3.6.2` Variant operators](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/core/variant_op.cpp)
and [`4.5.1` Variant operators](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/core/variant/variant_op.cpp).
Autoload completion and lookup follow the singleton distinction in
[`3.6-stable` `gdscript_editor.cpp`](https://github.com/godotengine/godot/blob/3.6-stable/modules/gdscript/gdscript_editor.cpp)
and [`4.5-stable` `gdscript_editor.cpp`](https://github.com/godotengine/godot/blob/4.5-stable/modules/gdscript/gdscript_editor.cpp).
The official lookup also attempts a same-basename `.gd` for a scene autoload; this backend does not
guess a scene's script from its filename. Both editor implementations walk script base classes and
use `get_instance_base_type()` to reach native members. The standalone index follows the same
script-to-native relationship for its supported static receivers; its catalog replaces runtime
ClassDB lookup and cannot provide runtime object inspection.
Both editor implementations also infer native method/property results from native metadata. The
3.6 editor uses `ClassDB::get_property_list` and a property's getter `MethodBind::get_return_info()`;
the 4.5 editor's `_guess_expression_type` separates call and attribute nodes and delegates to
`_guess_method_return_type_from_base` and `_guess_identifier_type_from_base`. The Zig postfix tree
follows these static dependencies using embedded return/property types. It does not reproduce
runtime getter inspection or Godot 4's behavior-specific inference (such as `duplicate` preserving a
derived receiver type). The
[`4.5-stable` `gdscript_analyzer.cpp`](https://github.com/godotengine/godot/blob/4.5-stable/modules/gdscript/gdscript_analyzer.cpp)
tracks array element and dictionary key/value types separately and rejects nested typed containers.
The Zig index instead follows nested element/value annotations for the static annotations described
above; the 3.6 profile keeps its untyped-container behavior. This does not reproduce the analyzer's
type compatibility checks or its expression reduction.
Typed array accessor methods (`front`, `back`, `get` and the other supported endpoint methods)
resolve their element annotation under the same workspace depth budget as the surrounding
expression. An exhausted or cyclic lookup therefore stays unknown instead of restarting at depth
zero.
Godot 3's `OP_INDEX` editor branch uses Variant lookup and its default-value fallback. The
[3.6 Variant implementation](https://github.com/godotengine/godot/blob/3.6-stable/core/variant_op.cpp)
defines pool-array values. Godot 4.5's `reduce_subscript` lists packed-array result types explicitly.
Zig propagates the corresponding element types without evaluating index values.
For literal containers, the pinned
[`3.6.2` editor](https://github.com/godotengine/godot/blob/3cd3caab6779a7f3ec3bbeb9f200db50c735cfc8/modules/gdscript/gdscript_editor.cpp)
and [`4.5.1` editor](https://github.com/godotengine/godot/blob/f62fdbde15035c5576dad93e586201f4d41ef0cb/modules/gdscript/gdscript_editor.cpp)
`_guess_expression_type` paths select the matching array/dictionary expression from a direct literal
or an assigned expression. Zig follows that static relationship for the bounded keys above.
The 4.5.1 analyzer's `reduce_array` and `reduce_dictionary` start with their builtin container types;
the literal-selection path does not infer an `Array[T]` merely because all its elements have one type.
Godot 4.5.1's editor also explicitly simulates element-returning typed-array methods in
`_guess_expression_type`; Zig uses that method list for the typed-array result rule above. Workspace
queries can resolve script elements without loading the API catalog, while native result types still
require that catalog. Godot 3 retains its untyped-array behavior.
For scalar results, the 3.6 editor's `TYPE_CONSTANT` case uses `_type_from_variant`, its
`TYPE_CAST` case selects the cast node datatype after guessing the operand, and builtin `OP_CALL`
uses the builtin type or function return metadata. The 4.5 editor similarly handles `LITERAL` and
`CAST`; the analyzer's `reduce_call` selects builtin constructor types, while `reduce_cast`
selects the target type and separately validates conversions. Zig mirrors these static result
sources for the bounded syntax above. It does not execute constant calls, perform Variant
conversion checks or require successful source-type inference before exposing a cast target.

The standalone session is exercised by `zig build test`; build the release executable with
`zig build -Doptimize=ReleaseSafe` from `backend/`. The process speaks the standard LSP over
stdin/stdout: launch it directly, send `initialize` with `rootUri` (or `workspaceFolders`) and
optionally `initializationOptions.godotVersion` (`"3.6.2"` or `"4.5.1"`), then `initialized`, the
document notifications, and finally `shutdown` followed by `exit`. `src/backend/lsp_process.test.ts`
drives the real executable for both generations, including disk scanning, UTF-16 edits,
cross-file queries, script and scene autoload/member resolution, autoload/member rename separation,
resource UID resolution and invalidation, plus member definition through external and embedded scripts attached to
text resources and engine-generated compressed binary resources,
configuration/scene deletion and reload, static scene node receivers, native receiver inference, method/property result chains,
text and binary scene semantics for both generations (multi-attachment intersections, `..`, `%Unique`, instances,
inheritance, embedded scripts, provable runtime nodes and node-path completion),
watched scene deletion/recreation invalidation,
script return annotations, consistent unannotated return bodies, property types, typed-container elements,
literal container selection and origin invalidation, and method shadowing across buffer edits, generation-specific native type
availability, cast and constant type aliases, builtin constructor/utility result chains, literal
receivers, local shadowing and script overlays. The existing VS Code extension adapter still uses
the private protocol and TypeScript semantic service by default. Switching providers to prefer the
independent LSP needs process-level VS Code client wiring, differential coverage against Godot 3 and 4,
and end-to-end performance results; no Zig-first performance claim is made yet.

Debugging is a separate TypeScript DAP implementation in the extension; the Zig process is a
language server and does not speak the debug protocol. Both debug sessions resolve `res://` against
the project that owns the configured directory (the nearest `project.godot`, so a nested 3.x or 4.x
project inside a larger workspace is not resolved against the workspace root), keep absolute engine
paths, and drop relative engine paths and `res://` paths that escape the project instead of
fabricating a file. Breakpoint registration, stack-frame sources and error output share that one
mapping.

The symbol mirror went first because it needs no parser: the TypeScript index already owns the symbol
objects, so the native side only has to reproduce the ordering contract for names it receives. The
full-AST parser stage remains an adapter capability: its measured round trip is slower than calling
`parseGDScript` locally. Resident documents now support an experimental outline provider and native
same-document semantic contributions. They fill gaps after the host answer rather than replacing the
workspace index. The resident workspace semantic index now exists and supplies cross-file
definition/reference fallbacks, so the remaining blockers for moving complete providers into Zig are
compiler/semantic parity (expression validation, inference, resources and scenes) and end-to-end
measurements that justify the RPC cost.

## Repository layout

```text
backend/
  build.zig          native build graph and test step
  build.zig.zon      package metadata, minimum Zig version
  src/main.zig       entry point, stdio wiring
  src/protocol.zig   framing and JSON-RPC message handling
  src/server.zig     store-backed stdio loop and request metrics
  src/metrics.zig    per-module counters and scratch arena accounting for status
  src/lexer.zig      UTF-16 GDScript tokenizer
  src/parser.zig     declaration parser matching src/analyzer/parser.ts
  src/document_store.zig resident UTF-16 documents, outline deltas and capacity limits
  src/declaration_index.zig lazy parent/name lookup over flat document outlines
  src/references.zig same-document bindings, references and semantic queries
  src/completion_items.zig completion item kinds, docs resolution and generation-specific insertion text
  src/language_completions.zig completion context detection and versioned keyword/annotation candidates
  src/language_completions.json pinned Godot 3.6.2/4.5.1 keyword and annotation completion data
  src/annotation_arguments.zig annotation argument context scanning and value candidates
  src/annotation_arguments.json pinned Godot 4.5.1 annotation argument rules and slots
  src/rename.zig     identifier validation and same-document rename planning
  src/symbol_index.zig workspace symbol store and ASCII collation
  src/workspace_index.zig cross-file bindings, native receiver inference and script-path links
  src/receiver_expression.zig growable postfix trees for native method/property result inference
  src/container_literal.zig bounded literal keys and exact array/dictionary expression selection
  src/scalar_expression.zig unary/binary result typing over the receiver expression tree
  src/control_flow.zig bounded statement walk for reachable explicit script returns
  src/generation_diagnostics.zig Godot 3/4 lexical syntax rules with generation-specific codes
  src/return_diagnostics.zig typed missing-return checks over the control-flow analysis
  src/workspace_io.zig project scan, URI validation and resource-path resolution
  src/resource_uid.zig Godot 4 resource UID parsing and unique-path registry
  src/scene_metadata.zig text-scene node paths, script assignments, native types and instance metadata
  src/scene_binary.zig Godot 3/4 binary PackedScene decoding (RSRC/RSCC), bundled resources and embedded scripts
  src/scene_dynamic.zig straight-line analysis of locally constructed and attached runtime nodes
  src/project_config.zig root project autoload entries, singleton flags and source ranges
  src/engine_api.zig generation-specific embedded engine catalog lookup
  src/lsp.zig        standard LSP requests and native engine API fallback
  src/tests.zig      test root that imports every module for `zig build test`
src/backend/
  zig_backend.ts     spawn, framing, request/response adapter
  zig_backend.test.ts differential tests against lexGDScript
  zig_backend_parse.test.ts differential tests against parseGDScript
  zig_backend_references.test.ts differential same-document reference queries
  zig_backend_rename.test.ts differential rename ranges and identifier validation
  zig_backend_highlights.test.ts differential same-document highlights
  zig_backend_definition.test.ts differential declaration resolution
  zig_backend_hover.test.ts differential hover names and ranges
  zig_backend_signature.test.ts differential tests against the local signature service
  zig_backend_completion.test.ts differential candidate names and nonempty member/local results
  native_documents.ts document synchronization, text deltas and outline delta assembly
  native_documents.test.ts UTF-16 delta and revision-ordering tests
src/index/
  ascii_collation.ts host collation probe and the shared ASCII comparator
  zig_symbol_mirror.ts native symbol mirror and its fallback rules
  zig_symbol_mirror.test.ts differential tests against symbol_index
src/language/engine_api/
  schema.ts          catalog data shapes shared with the generator
  catalog.ts         EngineApi over the bundled Godot 3 and 4 catalogs
  data/godot4.json   Godot 4.5.1 classes and members
  data/godot3.json   Godot 3.6.2 classes and members
src/language/mode.ts local and hybrid language-server mode selection
src/dashboard/
  panel_html.ts      dependency-free dashboard document for the status report
  tech_stack.ts      static language and runtime map rendered in the panel
  status_panel.ts    webview panel observing the shared sidecar adapter
tools/
  generate_engine_api.ts downloads pinned Godot documentation XML into the catalog
  profile_native_parse.ts end-to-end parse benchmark against parseGDScript
  profile_native_documents.ts end-to-end resident-document outline benchmark
```

## Verification of this document

The native tests and ReleaseSafe build target Zig 0.17.1, including `std.process.Init`,
`std.Io.Reader`/`Writer`, `std.json` and `std.base64` usage. A toolchain upgrade requires rebuilding and
rerunning the native, process-level and differential suites; the version pin alone does not establish
semantic or protocol parity.
