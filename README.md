# tsjs.cr

Runs TypeScript in Crystal. Erasable TypeScript is stripped to JavaScript with
[Sucrase](https://github.com/alangpierce/sucrase) and run in an embedded
[QuickJS-ng](https://github.com/quickjs-ng/quickjs) engine, sandboxed and with
limits: memory, stack, and a time budget per run. The bundled versions are in
`vendor/quickjs/VERSION` and `vendor/sucrase/PACKAGES`, and at runtime in
`Radbas::TSJS.quickjs_version` and `Radbas::TSJS::Transformer::SUCRASE_VERSION`.

Scripts see only standard JavaScript plus the host functions you define. There
is no `fs`, `process`, `fetch` or `setTimeout`, and nothing is read from disk:
modules come from a resolver callback.

## Installation

```yaml
dependencies:
  radbas-tsjs:
    github: radbas/tsjs.cr
    version: ~> 0.2
```

`shards install` compiles the vendored engine (`make -C ext` as postinstall),
which needs only `cc` and `ar`. If `ext/libquickjs.a` is missing, the build
stops with a message telling you to run `make -C lib/radbas-tsjs/ext`.

Requires Crystal >= 1.22. Linux and macOS-style toolchains with glibc or musl,
x86_64 and aarch64. Static builds work (`crystal build --static`, e.g. on
Alpine).

## Usage

```crystal
require "radbas-tsjs"

# Settings only: shareable by any number of fibers and threads.
runtime = Radbas::TSJS::Runtime.new(memory_limit: 64 * 1024 * 1024, timeout: 5.seconds)

token = Radbas::TSJS::CancelToken.new # token.cancel from anywhere stops the run

result = runtime.with_context(cancel: token) do |ctx| # a fresh engine for this run
  ctx.module_loader = ->(name : String) : Radbas::TSJS::Source? {
    store.find(name).try { |s| Radbas::TSJS::Source.new(s.code, :typescript) }
  }

  ctx.define_function("__host_fetch") do |args| # Array(JSON::Any) -> anything to_json-able
    http_get(args[0].as_s, timeout: ctx.remaining) # bound host I/O by the run's budget
  end

  mod = ctx.import("flows/notify.ts")       # loads, links and evaluates
  ctx.call(mod, "default", [event, config]) # awaits the promise; JSON::Any
end                                         # engine freed here, always
```

### Runtime and context

- `Runtime.new(memory_limit:, stack_size:, timeout:, transform:)`: settings for
  runs. Defaults: 64 MiB heap, 1 MiB JS stack (at most 4 MiB), 30 s budget.
  Every limit must be positive: there is no "unlimited".
- `runtime.with_context(timeout: runtime.timeout, cancel: nil) { |ctx| … }`
  creates a fresh engine (heap, global scope, module cache, job queue), yields
  its context and frees it, also when the block raises. Runs share nothing, so
  one run can't leave work, memory or state behind for the next. A runtime
  holds no engine and may run any number of contexts at the same time. Creating
  an engine costs about as much as a context did (~0.1 ms).
- `timeout` is the budget for the whole block. It is checked while JavaScript
  runs and while promises are awaited; time spent in host functions counts too,
  but host functions must bound their own I/O: `ctx.deadline` and
  `ctx.remaining` tell them how long the run may still take. A host function
  called after the deadline doesn't run.
- `cancel:` takes a `Radbas::TSJS::CancelToken`. `token.cancel`, from any fiber
  or thread, stops the run with `CancelledError` (e.g. when a job lease is
  lost). A token belongs to the runs it is given to, so it can't stop an
  unrelated run; one token may serve every step of a workflow.
  `ctx.cancelled?` lets host functions check it.
- `runtime.on_unhandled_rejection { |error| … }`: promise rejections that no
  handler caught by the end of a run. They don't fail the run; without a hook
  they are logged as warnings (`Log` source `radbas.tsjs`). They are reported
  before `with_context` returns, without running script code (a getter on the
  error is interrupted). At most 1000 per run are reported; the rest are
  counted in a warning.
- `ctx.memory_usage`: statistics of the run's heap.
- A context belongs to the fiber that runs the block. Using it after the block,
  or from another fiber, raises `UsageError` (`deadline`, `remaining` and
  `cancelled?` may be read from any fiber).

### Running code

- `ctx.eval(code, filename = "<eval>")` runs a script and returns its completion
  value as `JSON::Any`. A promise completion value is awaited.
- `ctx.eval(code, filename, module: true)` runs an ES module (imports relative to
  *filename*, top-level `await`); returns `nil`.
- `ctx.import(name)` returns a `Radbas::TSJS::Module`. *name* is relative to the module
  root (`flows/notify.ts`) or an allowed bare specifier.
- `ctx.call(mod, export, args)` and `ctx.call(global_function, args)` call a
  function with JSON arguments (anything with `to_json`) and return the result
  as JSON. A returned promise is awaited.

Values cross the boundary as JSON: `undefined` becomes `nil`, inside objects the
rules of `JSON.stringify` apply (functions are dropped, `NaN` becomes `null`).
A function, symbol, BigInt or cycle as a result raises `ConversionError`.

Promise jobs run only while something is awaited (`eval`, `import`, `call`).
Jobs still queued when the context ends are dropped with the engine and never
run.

### Modules

Module names are POSIX-style paths below a virtual root. The resolver
(`ctx.module_loader`) gets a name and returns a `Radbas::TSJS::Source` or `nil`:

- `Radbas::TSJS::Source.new(code, :typescript | :javascript | :json)`. The kind alone
  decides how a module is treated; its name doesn't. `Radbas::TSJS::Source.for(name,
  code)` picks the kind from `.ts`/`.mts`, `.js`/`.mjs` or `.json` and raises
  `ArgumentError` for any other name.
- `./x` and `../x` resolve against the importing module; `..` above the root is
  rejected.
- Specifiers are used as written, as in browsers and Node: `./util.ts`, not
  `./util`. The resolver is asked for exactly that name. In the editor,
  `"allowImportingTsExtensions": true` lets TypeScript accept `.ts` imports.
- Bare specifiers are rejected unless allowed with `ctx.allow_module("radbas")`,
  which is how you offer your own virtual modules.
- Absolute paths, URLs and scheme specifiers (`qjs:std`, `node:fs`) are
  rejected.
- JSON modules export the parsed value as default. The only accepted import
  attribute is `with { type: "json" }`. A module's identity includes its
  attributes: importing the same file with and without them yields two
  separate instances.
- TypeScript modules are stripped with the runtime's `transform`: by default
  the Sucrase pool, cached by source (32 MiB of entries, least recently used
  out first). Waiting for a transformer and the transform itself count against
  the run's budget. Modules are cached per context, so a new run always sees
  changed sources.
- To keep transforms off the run path, transform when a flow is saved
  (`Radbas::TSJS.check` returns the JavaScript), store the result, serve it as
  `Source.new(js, :javascript)`, and create the runtime with `transform: nil`,
  which rejects TypeScript modules with `UsageError`.

### Host functions

`ctx.define_function(name) { |args| … }` defines a global function. Arguments
arrive as `Array(JSON::Any)`; the block's result is converted with `to_json`
(`nil` is `undefined`, `JSON::Any.new(nil)` is `null`).

- Raise `Radbas::TSJS::HostError.new("message")` to fail with a message that
  scripts see (an `Error` named `HostError`). Any other exception reaches
  scripts as `HostError: internal error`: its message may hold internal details
  (hosts, credentials, SQL) and stays on the Crystal side. Uncaught, both
  surface as a `HostError` (a `ScriptError`) whose `cause` is the original
  exception.
- `TimeoutError`, `CancelledError` and `MemoryError` (e.g. from a nested
  `ctx.call`) can't be caught by scripts and are raised again in Crystal.
- Host functions may call back into the context (`ctx.call`, `ctx.eval`).
- They may block (HTTP, database): only the calling fiber waits. Bound the
  wait with `ctx.remaining`.

Only flat global functions are offered. Wrap them in a nicer API with a JS/TS
prelude module (e.g. `import { http } from "radbas"`).

### Transforming and checking

```crystal
js = Radbas::TSJS.transform(source, filename: "flows/notify.ts") # raises Radbas::TSJS::SyntaxError
js = Radbas::TSJS.check(source, filename: "flows/notify.ts")     # transform + compile, no run
```

`Radbas::TSJS.check` also catches JavaScript syntax errors that Sucrase lets through;
imports aren't resolved. Use it on save. Sucrase keeps line numbers, so stack
traces point at the TypeScript lines.

There is no type checking: editors do that with `.d.ts` files. Only erasable
TypeScript is accepted, the same as TypeScript's `erasableSyntaxOnly` with
`verbatimModuleSyntax` and Node's type stripping: types are removed and no
code is generated. These raise a `SyntaxError` with their location:

- `enum` and `const enum` (use an object with `as const`)
- parameter properties, `constructor(private x: number)`
- namespaces with runtime code; namespaces that only hold types are fine
- `import x = require(…)`, `import x = N.y` and `export =`

Ambient declarations (`declare enum`, `declare namespace`, `declare module`)
are types and are allowed. Imports are kept as written: an import is removed
only when it is marked `type` (`import type { T }`, `import { type T }`), so
importing a type without `type` fails when the module is linked (a
`ScriptError`: "Could not find export"). Set
`"erasableSyntaxOnly": true` and `"verbatimModuleSyntax": true` in the editor's
`tsconfig.json` to see these errors while writing. JSX and CommonJS aren't
supported.

Transforms run in their own QuickJS engines, apart from user limits. A pool
serves `Radbas::TSJS.transform`/`check`: `Radbas::TSJS.transformer_pool_size`
transformers (default: CPU count, 1 to 4), created on demand, each compiling
the bundle once (about 25 ms). A transformer that fails (out of memory, timed
out) is dropped and its slot refilled on next use. Set the size before the
first transform; changing it later raises `UsageError`.

- `Radbas::TSJS.transform_timeout` (default 10 s) limits one transform;
  `deadline:` limits waiting for a transformer and the transform. Both raise
  `TimeoutError`.
- `Radbas::TSJS.max_source_size` (default 2 MiB) rejects larger sources with
  `SourceTooLargeError`.

### Errors

Every public method raises a subclass of `Radbas::TSJS::Error`:

| Error                                 | When |
| ------------------------------------- | ---- |
| `Radbas::TSJS::SyntaxError`           | transform or compile failed; `#filename`, `#line`, `#column` (1-based) |
| `Radbas::TSJS::ScriptError`           | an uncaught JS exception; `#name`, `#js_message`, `#stack` |
| `Radbas::TSJS::HostError`             | a `ScriptError`: a host function failed; `#cause` is the exception |
| `Radbas::TSJS::StackOverflowError`    | a `ScriptError`: the stack limit was hit (scripts can catch it as a `RangeError`, and fake it) |
| `Radbas::TSJS::TimeoutError`          | the time budget was exceeded, or a transform took too long |
| `Radbas::TSJS::CancelledError`        | the run's `CancelToken` was cancelled |
| `Radbas::TSJS::MemoryError`           | the memory limit was hit (scripts can't catch or fake it) |
| `Radbas::TSJS::UnsettledPromiseError` | a promise stays pending and no jobs are left |
| `Radbas::TSJS::ModuleNotFoundError`   | the resolver returned `nil`, or the specifier isn't allowed; `#specifier` |
| `Radbas::TSJS::ConversionError`       | a value isn't JSON-representable |
| `Radbas::TSJS::SourceTooLargeError`   | a TypeScript source exceeds `max_source_size` |
| `Radbas::TSJS::UsageError`            | a context used outside its block or from another fiber; a TypeScript module without a transform; a setting changed too late |

Once a run timed out or was cancelled, every further call in that block raises
the same error. Errors whose class tells what the script did (`ScriptError`
and its subclasses) are the script's fault; `TimeoutError`, `CancelledError`
and `MemoryError` come from limits.

### Threads and fibers

A runtime may be shared by any number of fibers and threads; each
`with_context` has its own engine. A context is bound to the fiber that runs
its block.

In a parallel execution context, a fiber may resume on another thread after a
blocking host call, and its engine with it. QuickJS-ng's core appears to keep
no thread-local state (that lives in `quickjs-libc`, which isn't linked), and
the specs run that setup, but it isn't guaranteed: prefer a single-threaded
execution context (`Fiber::ExecutionContext::Concurrent` or `Isolated`) per
group of workers.

Crystal fiber stacks are 8 MiB. The JS stack lives on the fiber's stack, with
Crystal frames of host functions and a nested transform on top; hence the 4 MiB
cap on `stack_size`.

### Running untrusted code

The engine runs in your process. Limits, the module rules and the JSON
boundary keep scripts from reaching the host, but a bug in the engine itself
would affect the whole process. For code from many tenants, run workers in
separate processes that a supervisor restarts.

### Context intrinsics

Contexts get Object, Function, Array, Error, Symbol, BigInt, Math, Reflect,
Iterator, Date, RegExp, JSON, Proxy, Map/Set/WeakMap/WeakSet, typed arrays and
Promise. Left out: WeakRef/FinalizationRegistry (behaviour depends on the GC),
`performance`, DOMException and `atob`/`btoa`.

## Development

```sh
make deps          # shards install, bin/ameba
make check         # format check, ameba, specs
make spec          # specs against ext/libquickjs-debug.a (-Dtsjs_debug)
make leakcheck     # RSS soak test (release build); SOAK_SCALE=0.1 for a quick run
make valgrind      # the soak test under valgrind, definite leaks only
make bench         # benchmarks
make sucrase       # rebuild src/radbas-tsjs/sucrase/bundle.js (needs Node)
```

Specs link the engine built with assertions on: `JS_FreeRuntime` then asserts
that no JavaScript objects are left, so a reference leak fails the run.

**Updating QuickJS-ng:** `tools/update-quickjs.sh v0.x.y`, diff `quickjs.h`
against the previous version, re-check the bindings in
`src/radbas-tsjs/lib_quickjs.cr` and the inline helpers in
`src/radbas-tsjs/lib_quickjs/value.cr`, run `make check`. Bump deliberately.

**Updating Sucrase:** bump the version in `tools/sucrase/package.json`, then
`make sucrase` and `make check`. The bundle banner and
`Radbas::TSJS::Transformer::SUCRASE_VERSION` follow the installed package. Commit the
regenerated bundle, the lock file and `vendor/sucrase/` (licences and versions
of the bundled packages).

## Licence

MIT. The vendored engine and the packages in the Sucrase bundle keep their
licences: `vendor/quickjs/LICENSE` (MIT) and `vendor/sucrase/` (MIT, and
Apache-2.0 for ts-interface-checker; `vendor/sucrase/PACKAGES` lists them).
