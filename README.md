# zig-ctx

An explicit execution context for Zig: Go-style cancellation, deadlines and
request metadata, combined with Jai/Odin-style allocators, temporary memory and
injectable logging and tracing.

`Context` is a small, copyable, non-owning value that you pass as a parameter.
There are no globals, no hidden allocations and no custom runtime. It builds on
`std.mem.Allocator`, `std.Io`, native `std.Io` task cancellation and the
monotonic clock and timeout APIs.

For a guided tour of the design, read
[Introducing zig-ctx](https://relayweavelabs.com/notes/introducing-zig-ctx).

Requires Zig **0.17.1**.

## Install

<!-- x-release-please-start-version -->
```sh
zig fetch --save git+https://github.com/relayweave/zig-ctx#v0.2.0
```
<!-- x-release-please-end -->

```zig
// build.zig
const zig_ctx = b.dependency("zig_ctx", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zig_ctx", zig_ctx.module("zig_ctx"));
```

## Example

From [`examples/request.zig`](examples/request.zig), which is compiled and tested
with the library:

```zig
const Scope = zig_ctx.Scope(Context.Error);

pub fn handleRequest(parent: Context, request_id: u128) Error!u64 {
    // Request-scoped temporary memory, released in one go when the request ends.
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    defer arena.deinit();
    const ctx = parent
        .withRequestId(request_id)
        .withTempAllocator(arena.allocator())
        .withTimeout(.fromSeconds(2));

    const ids = try ctx.temp_allocator.alloc(u32, 4);
    for (ids, 0..) |*id, i| id.* = @intCast(i * 10);

    var total: std.atomic.Value(u64) = .init(0);
    var scope: Scope = undefined;
    scope.init(ctx);
    // Cancels and joins the tasks on every path, including early returns.
    defer scope.deinit();
    for (ids) |id| try scope.spawn(fetch, .{ scope.context(), id, &total });
    try scope.wait();

    const sum = total.load(.monotonic);
    // Formatted only if the logger accepts `.info`; logging never allocates.
    ctx.log(.info, "request done: {d} units", .{sum}, &.{.uint("tasks", ids.len)});
    return sum;
}
```

## Concepts

| Type | Purpose |
|---|---|
| `Context` | Allocator, temporary allocator, `std.Io`, cancellation token, deadline, logger, bound log fields, tracer, request id, trace context, `tracestate`, baggage. Every `with*` derivation returns a copy and never allocates. |
| `CancellationToken` | Cooperative parent/child cancellation with a recorded cause and on-cancel hooks. Cancelling a token cancels its descendants, never its ancestors. |
| `Deadline` | Absolute instant on the monotonic `awake` clock. A child context can shorten its parent's deadline but never extend it. |
| `Scope(TaskError)` | Structured concurrency on `std.Io.Group`. Tasks are always joined before `wait` or `deinit` returns. |
| `Logger`, `Tracer` | Injectable interfaces with no-op defaults. Sinks and exporters live outside this package. |
| `TraceContext`, `TraceState` | W3C Trace Context identity (`traceparent`) and vendor state (`tracestate`), with parsing and formatting. |
| `Baggage` | W3C baggage, validated and propagated unchanged. |
| `BudgetAllocator` | Caps the live bytes taken through any allocator. |

### Cancellation and deadlines

There are three layers, from cheapest to strongest:

1. `ctx.checkpoint()` checks native task cancellation, the token and the deadline
   in one call. Use it in CPU-bound loops.
2. `ctx.timeout()` returns the deadline as an `std.Io.Timeout`, for blocking
   calls such as `Event.waitTimeout`, `Condition.waitTimeout`, `operateTimeout`
   and the `std.Io.net` options. `ctx.sleep` wakes early on cancellation or the
   deadline.
3. `Scope` interrupts tasks that are blocked in I/O. Cancelling the scope or any
   ancestor token, reaching the deadline, or the first task failure triggers
   native `std.Io` cancellation, so blocked operations return `error.Canceled`
   immediately instead of waiting for their next checkpoint.

`Context.Error` keeps the causes apart:

- `error.Canceled`: the `std.Io` task itself was canceled.
- `error.ContextCanceled`: the context's token was canceled.
- `error.DeadlineExceeded`: the deadline passed.

`token.cancelWithCause(io, err)` records why a token was canceled, like Go's
`WithCancelCause`. `ctx.cause()` returns that error, or
`error.DeadlineExceeded`, without widening `Context.Error`. A `Scope` records
its first task failure as the cause, so sibling tasks can see why they were
interrupted.

Cleanup that must still run after cancellation (a rollback, a flush, releasing
a lease) uses `ctx.detached().withTimeout(budget)`. That keeps the allocators,
logger and ids, and drops the token and deadline. To also block native task
cancellation, wrap the cleanup in `ctx.io.swapCancelProtection(.blocked)`.

To interrupt blocking work that does not go through `std.Io`, such as a C
library or a foreign file descriptor, register a `CancellationToken.Hook` with
`addHook`. It runs once when the token or an ancestor is canceled. Once
`removeHook` returns, the callback is no longer running.

### Memory

- `ctx.allocator` is for results that outlive the call. The caller owns them.
- `ctx.temp_allocator` is for temporaries. The scope that created the
  temporary allocator, usually an `std.heap.ArenaAllocator`, frees everything
  when it ends. Give a nested scope its own arena; never reset a parent's arena
  from a child.
- Wrap any allocator in a `BudgetAllocator` to cap a scope's live memory.

### Logging and tracing

`Logger` and `Tracer` follow the `std.mem.Allocator` pattern: an opaque state
pointer plus a pointer to a static function table. To implement a backend,
fill in `Logger.VTable` or `Tracer.VTable` and return a handle that borrows
your state:

```zig
const vtable: zig_ctx.Logger.VTable = .{ .enabled = enabled, .write = write };

pub fn logger(self: *MySink) zig_ctx.Logger {
    return .{ .ptr = self, .vtable = &vtable };
}
```

- The no-op logger and tracer are the defaults. `ctx.log` checks `enabled`
  before formatting, so disabled logging costs one comparison.
- Messages are formatted into a bounded stack buffer, so logging never
  allocates.
- `Logger.std_log` forwards records to `std.log` under the `.context` scope.
- `ctx.withLogFields(&list)` binds fields to every record logged through the
  derived context, like slog's `With`. The `Logger.FieldList` lives in the
  caller's frame and is chained to the parent's, so nothing is allocated.
- `TraceState.parse` and `Baggage.parse` validate incoming headers. The
  context carries them unchanged through derivations and spans.
- Logging and tracing cannot fail from the caller's point of view. Backends
  handle their own errors and must be thread-safe if the context is shared
  across tasks.

### Testing

`zig_ctx.testing` provides deterministic backends:

- `VirtualClock`: a real `std.Io.Threaded` runtime whose clocks read virtual
  time and whose `random`/`randomSecure` are seeded (`.{ .seed = n }`).
  Deadlines, timeouts and jitter are tested by advancing time, not by waiting.
- `RecordingLogger` and `RecordingTracer`: allocation-free recorders you can
  inject in place of real sinks.

## Development

```sh
zig build test                        # library and example tests
zig build test -Doptimize=ReleaseSafe
zig build test -Dtarget=x86_64-windows  # compile for another target; runs only if the host can (-fqemu, -fwine)
zig build docs                        # API docs in zig-out/docs
zig build lint                        # fail on uses of deprecated APIs
zig fmt --check src examples build.zig build.zig.zon
```

Releases are cut by [release-please](https://github.com/googleapis/release-please)
from [Conventional Commits](https://www.conventionalcommits.org/) on `main`.
Merging the release PR tags `vX.Y.Z`, which is the ref consumers pass to
`zig fetch`.

## License

[Apache-2.0](LICENSE)
