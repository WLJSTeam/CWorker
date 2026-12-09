# WXFC

WXFC evaluates one uncompressed WXF expression in C11 on a single thread. It reads a function's head directly from the input, resolves it in a reusable hash table, and calls the registered C function. Each call to `wxf_next_*` consumes the next argument. Nested calls run when their parent reads them. On return, WXFC skips any unread arguments without invoking their heads and resumes at the next argument of the enclosing call. The top-level result is encoded directly into the output buffer.

## Build and run

```sh
make
./wxfc request.wxf response.wxf
make test
make test-wolfram
```

With Zig on your `PATH`, build and run with `make -B CC='zig cc' && ./wxfc request.wxf response.wxf`.

The example executable has handlers for `MySymbol1`, `MySymbol2` and `MySymbol`. The first sums three integers, the second returns its array, and the third reads its trailing arguments and returns the first argument. The Wolfram example uses `Export[..., "WXF", PerformanceGoal -> "Speed"]`, runs the executable, and imports the result. The CLI defaults to 64 MiB each for scratch and output. Pass sizes in MiB as the third and fourth arguments to override them.

`make` builds the sandbox-oriented executable at `-O3` with `WXFC_UNCHECKED`. This compiles out checks for input bounds, callback argument types, rank, and buffer capacity in the evaluator. Callbacks and buffer sizes must match the request. `make wxfc-checked` builds a version that aborts with a diagnostic on these errors. The C library uses checked mode unless compiled with `-DWXFC_UNCHECKED`.

## Register C callbacks

```c
#include "wxfc.h"

static WxfValue my_symbol1(WxfArgs *args, uint32_t argc)
{
    (void)argc;
    int64_t a = wxf_next_int(args);
    int64_t b = wxf_next_int(args);
    int64_t c = wxf_next_int(args);
    return wxf_int(a + b + c);
}

static const WxfBinding bindings[] = {
    {"Global`MySymbol1", my_symbol1}
};

void setup(WxfSlot slots[2])
{
    wxf_dispatch_init(slots, 2, bindings, 1);
}
```

Initialize the slots once, then pass them and their count to `wxf_eval` on each call. The table compares exact UTF-8 head names, including the Wolfram context. Arguments must be read in order. Use separate C statements for consecutive reads because C does not specify the order in which function arguments are evaluated. A callback can read several nested calls in order to act as a script entry point.

## Data and buffers

- Scalars reach C as `int64_t`, `double`, and NUL-terminated UTF-8 strings. Strings use scratch for the terminator and remain valid for the duration of the callback.
- `WxfArray` starts with a 32-bit element count and exposes rank, dimensions, numeric type, and flat row-major data. Packed and numeric array payloads are borrowed from input. Use the typed element accessors or copy into a matching native C array with `wxf_array_copy_native` when you need aligned native data.
- Ordinary numeric lists use 8 scratch bytes per element, with integers represented as `int64_t` and reals as `double`. Ragged lists keep the first observed dimension at each depth and store only different list lengths as preorder overrides. Empty branches are supported. Nonempty leaves must share a depth and a numeric type. A ragged list can contain packed rows.
- Return a decoded array with `wxf_array` or construct an array from native elements with `wxf_make_array`. Use `wxf_alloc` for callback-generated payloads that must survive the callback. Returned strings likewise need storage that survives the callback. Rectangular lists with elements are emitted as packed arrays. Ragged and empty lists are emitted with Wolfram `List` heads.
- The evaluator uses no heap allocations. A scalar-only evaluation can run with zero scratch. When a callback returns a scalar, its scratch is immediately reusable. Scratch used by string and array results stays available through enclosing callbacks and final encoding.

For repeated calls in one process, allocate disjoint input, scratch, and output buffers once. Fill the input buffer with each request and pass its actual length to `wxf_eval`. Read the returned number of bytes from output before the next call overwrites them. `wxf_eval` resets its cursor and scratch offsets for each call, so all three buffers and the dispatch table can be reused without clearing or reallocating them. The file-based CLI allocates its buffers once per invocation.

```c
size_t used = wxf_eval(input, input_size, scratch, scratch_capacity,
                       output, output_capacity, slots, slot_count);
```

The subset covers machine integers and reals, C strings without embedded NUL, and real or integer arrays up to rank 32 and 32-bit element counts. Associations, arbitrary-precision numbers, complex values, and compressed WXF are outside this subset. See the [Wolfram WXF format description](https://reference.wolfram.com/language/tutorial/WXFFormatDescription.html).

## In-memory benchmarks

```sh
make -B CC='zig cc' bench
```

Measured on an Apple M1 with Zig 0.17.1 at `-O3` in unchecked mode. Each time is the median of five batches after warm-up, divided by the number of calls per batch. The timer covers WXF parsing, dispatch, callback math, and result encoding. Input construction and file I/O happen outside the timed loop. The benchmark reuses the same three buffers and dispatch table throughout.

| Workload | WXF input | Median per call |
| --- | ---: | ---: |
| Add three integers | 28 bytes | 28 ns |
| Sum of squares, 16 packed Float64 values | 148 bytes | 26 ns |
| Scale-add, 16 packed Float64 values | 164 bytes | 41 ns |
| Sum of squares, 1 million packed Float64 values | 8 MB | 0.95 ms |
| Scale-add, 1 million packed Float64 values | 8 MB | 0.52 ms |
| Sum of squares, 8 million Float64 NumericArray values | 64 MB | 7.59 ms |
| Scale-add, 8 million Float64 NumericArray values | 64 MB | 4.82 ms |

Sum of squares uses a single running total and returns one real. Scale-add computes `1.25 * x + 0.5` for each element, writes the transformed values into scratch, and encodes a packed Float64 result of the same length. Both callbacks read the input payload directly.

## Queued workers from Wolfram Language (macOS)

Build with `make llink`, then load `CWorker.wl`. Each `cLaunch` creates an
independent persistent process, input/output buffers, event listener, and FIFO
queue. Multiple workers run concurrently in the same kernel.

```wl
Get["/Users/kirill/Github/WXFC/CWorker.wl"];
executable = "/Users/kirill/Github/WXFC/llink_worker";

w = cLaunch[executable, Function[failure, Print["Worker event: ", failure]],
  "BufferSize" -> 1024*1024,
  "AutoRestart" -> True,
  "MaxRetries" -> 1
];

id1 = cRun[w, MySymbol[33], Function[result, Print[result]],
  Function[failure, Print["Request 1 failed: ", failure]]];
id2 = cRun[w, MySymbol[21], Function[result, Print[result]],
  Function[failure, Print["Request 2 failed: ", failure]]];

other = cLaunch[executable];
cRun[other, MySymbol1[10, 20, 30], Print]; (* Runs independently of w. *)
cWorkerInformation[w]

(* Later, when these workers are no longer needed: *)
cKill[w];
cKill[other];
```

`MySymbol[x]` is an identity example; `MySymbol1[a,b,c]` adds three integers.
The executable must implement `llink_ipc.h`'s persistent worker protocol; an
arbitrary CLI executable is not compatible. Register application functions in
its WXF dispatch table, as demonstrated in `llink_worker.c` and
`wxfc_examples.h`. `CWorker.wln` is a runnable notebook with queues, concurrent
workers, and crash recovery. The original `llinktest.wln` demonstrates the raw
buffer API.

### Call and callback contract

- `cLaunch[path, onCrash, opts]` allocates and binds buffers once, registers the
  event handler, and completes the startup handshake. `onCrash` is optional
  (`None` by default) and receives one `Failure` for each observed unexpected
  process failure, including failures recovered automatically.
- `cRun[w, expr, onResult, onFailure]` evaluates and serializes `expr` immediately,
  capturing its current value. It returns an integer request ID without waiting
  for the calculation. IDs are local to the worker and remain unchanged on
  retry. Calls on the same worker execute in FIFO order. Each accepted request
  invokes `onResult[value]` once or `onFailure[failure]` once on terminal failure.
  The failure handler is optional. `None` suppresses either callback.
- Rejected calls (invalid handle, failed worker, oversized input, full queue)
  return `Failure` directly and do not invoke a callback. Check the return value
  when using a bounded queue. `cLaunch` also returns `Failure` on startup errors.
- `cKill[w]` kills/reaps only that process, joins its listener, removes its event
  subscription, and releases its buffers and queue. Accepted unfinished calls
  receive `Failure["Cancelled", ...]`. An intentional kill does not call the
  worker's `onCrash` handler or auto-restart it. Repeated kills are harmless.
- `cWorkerInformation[w]` returns the last event-driven state, PID, active request
  ID, pending/queued counts, retained WXF bytes, buffer capacity, and restart
  count. It does not poll or wait. Handles are session-local; kill workers before
  unloading their library or replacing it with a rebuilt version.

Completion is pushed through LibraryLink events, with no scheduled polling.
Only a complete matching result is imported. It is acknowledged before the
buffers are reused. The next queued calculation starts before the previous
result callback runs. Callbacks can submit more work or kill workers; uncaught
`Throw`/`Abort` in a callback is reported and contained. Keep callbacks short:
they execute in the WL kernel, while C computations run in parallel processes.
Kernel activity can delay callbacks and therefore the next queued invocation.
The internal WL async-task bridge is verified on Wolfram Engine 15.

### Options and crash recovery

| `cLaunch` option | Default | Meaning |
| --- | --- | --- |
| `"BufferSize"` | `1048576` | Usable bytes in **each** of the two shared buffers. Both serialized input and result must fit. |
| `"MaxQueueLength"` | `1024` | Maximum accepted unfinished requests, including the active one; `Infinity` allowed. |
| `"MaxQueueBytes"` | `16777216` | Maximum retained serialized request bytes; `Infinity` allowed. Includes the active request only while its bytes are retained for retry. |
| `"AutoRestart"` | `False` | Restart after unexpected exit/crash or submission transport failure, then continue queued work. |
| `"RetryFailedCommand"` | `True` | With auto-restart, replay the active request before advancing the queue. |
| `"MaxRetries"` | `1` | Extra attempts per request, after the original attempt. |
| `"MaxRestarts"` | `10` | Total automatic restarts over this worker's lifetime, including idle crashes; `Infinity` allowed. |

A worker-level failure contains `"Worker"`, `"RequestID"` (`None` if idle),
`"Code"` (signal or exit code when available), `"Cause"`, `"Attempt"`,
`"Restarted"`, and `"Retrying"`. Access fields with `failure["Retrying"]`, etc.
The per-request failure callback runs only when that request will not be retried;
a successful retry invokes only its result callback. Exhausting retries fails
that request but lets later requests proceed if the process can restart.
Disabling restart, exhausting the total restart budget, or failing the startup
handshake fails all remaining queued calls instead of leaving them pending.
Every restart replaces the event subscription, so late events from a previous
process cannot consume a new process's result.

Auto-retry is **at-least-once execution**: a worker might perform side effects
and die before reporting its result. Enable replay for pure calculations or
operations that tolerate repetition. Startup and recovery handshakes are
synchronous and bounded; serialization, the input staging copy, result import,
and user callbacks also run in WL. The child calculation itself never blocks
`cRun`.

### Memory and speed

Each worker allocates two fixed ByteArrays directly in C, avoiding temporary
integer lists. Only whole interior pages are shared; padding costs two pages
per ByteArray. The child maps input read-only and writes output directly. This
is process crash isolation, not a filesystem/network security sandbox.

Each queued request keeps one WXF ByteArray and its callbacks, with no retained
original expression or result history. Independent indexed entries avoid
copying the queue on every insertion/removal. Completed entries are removed.
With replay disabled, the active serialized ByteArray is dropped immediately
after staging; with replay enabled it is retained until completion. Queue byte
limits exclude metadata, callback captures, and the temporary serialization
allocation used to validate an incoming request.

`ExportByteArray` still allocates a fresh serialized request, followed by one
local staging copy into the reusable input pages. Worker input/output access is
zero-copy across processes; no payload travels through the notification socket.
Importing the exact result slice makes the usual WL slice/import allocations.
The example child reserves a reusable 64 MiB scratch allocation; its pages are
touched as calculations need them. Adjust this capacity in `llink_worker.c` for
your workloads.

```sh
make test-cworker
make bench-cworker
```

A local Apple M1 / Wolfram Engine 15 run measured **25 µs median** to serialize
and enqueue a scalar request while the worker was busy. A batch of 1000 scalar
requests took **0.179 s through the final result callback** (about 179 µs/call),
and 100 packed-array round trips of 80,000 payload bytes took 0.020 s (about
202 µs/call). These include the wrapper and WL serialization/import/event costs,
not just the C calculation. They are illustrative single-run measurements, not
latency guarantees. A 1000-request scalar queue retained 23,873 WXF bytes plus
metadata/callbacks, and zero WXF request bytes after completion. For extremely
small calculations, batch operations into one request to amortize these costs.

## Persistent asynchronous WXF worker (macOS)

`llink.c` hosts two fixed ByteArray regions in the WL kernel. `llink_worker.c`
is a persistent executable that evaluates WXF with `wxfc.c`, reading the input
region and encoding the result directly into the output region. It reuses its
process, mappings, dispatch table, and 64 MiB scratch allocation across calls.
`wxfc_examples.h` contains the example callbacks shared with the CLI.

```sh
make llink
make test-llink
make test-llink-wxf
```

Override `WOLFRAM_INCLUDE` if the Wolfram headers are installed elsewhere.
The implementation requires macOS and is tested with Wolfram Engine 15 on
Apple Silicon. Open `llinktest.wln` for the event-driven interactive demo.

### Register handlers once, then submit requests

```wl
Get["/Users/kirill/Github/WXFC/llink.wl"];
capacity = 1024*1024;
page = llPageSize[];
input = ByteArray[ConstantArray[0, capacity + 2 page]];
output = ByteArray[ConstantArray[0, capacity + 2 page]];
{inputFirst, outputFirst, capacity} = llBind[input, output, capacity];
results = <||>;
failures = <||>;

onEvent[_, "Completed", {id_, 2, 0, bytes_}] :=
  AssociateTo[results, id -> llReadResult[output, outputFirst, id]];
onEvent[_, event : ("Crashed" | "Exited"), {id_, status_, code_, 0}] := (
  AssociateTo[failures, id -> <|"Event" -> event, "Code" -> code|>];
  If[id > 0, llAcknowledge[id]];
);
task = llOnEvent[onEvent];              (* attached before spawning *)
pid = llStart[llinkWorker];             (* once, not once per request *)

id = llSubmitWXF[ExportByteArray[
  MySymbol1[1, 2, 3], "WXF", PerformanceGoal -> "Speed"]];
(* Returns immediately after staging and sending the command.
   WL can evaluate other expressions while the worker calculates.
   Later, the handler stores results[id] == 6. *)
```

`llSubmitWXF` stages the serialized bytes and submits them in **one LibraryLink
call**, preventing independently submitted callers from interleaving those two
steps. The command carries the byte length and a monotonically increasing
request ID. It uses a nonblocking socket send; it does not wait for computation.
Only setup (`llStart`), serialization, the local staging copy, and result import
run synchronously in WL. Startup has bounded five-second handshake waits.

For explicit control, the equivalent two-step interface is:

```wl
inputLength = llLoadInput[ExportByteArray[
  MySymbol[{{1, 2}, {3, 4, 5}}, 33., 90.], "WXF", PerformanceGoal -> "Speed"]];
id = llInvoke[inputLength];
```

Do not interleave separate callers between `llLoadInput` and `llInvoke`; prefer
`llSubmitWXF` in handlers or other independently submitted code. `llInvoke`
requires the actual staged length, not buffer capacity.

### Completion and crash notifications

A small host-side listener sleeps indefinitely in `kqueue` on socket readability,
child exit, and a shutdown event. It calls LibraryLink's `raiseAsyncEvent` with
metadata only; it never evaluates WL, accesses ByteArrays, consumes a reply, or
reaps the child. WL registers the handler through
``Internal`CreateAsynchronousTask`` and
`createAsynchronousTaskWithoutThread`, following the examples shipped in
`SystemFiles/Links/LibraryLink/Examples.m`. This WL entry point is **internal**;
its behavior was verified on the installed Engine 15, and should be rechecked
when changing Wolfram versions.

The handler receives:

```wl
handler[task, "Completed", {requestID, 2, resultCode, outputLength}]
handler[task, "Crashed",   {requestID, 4, signalNumber, 0}]
handler[task, "Exited",    {requestID, 3, exitCode, 0}]
```

A successful WXF result has `resultCode == 0`. Crash and exit events arrive
without a WL polling loop, including a real input-protection fault or a parser
abort. The subscription survives explicit worker restarts. An idle process exit
uses request ID 0. `llStop`/`llRelease` are explicit cancellation and suppress
notifications from the worker they stop.

Events execute when the kernel can dispatch them; they are not a second WL
execution thread. Handler latency does not control buffer safety. Polling and
notification delivery are deduplicated by request ID, so a call to `llPoll` or
`llWait` cannot steal a completion notification. Delayed callbacks can carry an
older ID; the result and acknowledgment APIs reject stale IDs. Event handlers
should catch their own errors. A failed/aborted handler leaves the slot reserved
until an explicit acknowledgement or cancellation.

### Buffer ownership and result lengths

There is **one outstanding invocation** per bound pair. Once accepted, both
regions are reserved until the matching request is acknowledged. A second
submission or `llLoadInput` fails both while the worker is running **and after
completion while the result is still unconsumed**. Calls are rejected rather
than queued or silently overwriting another invocation's data.

`llReadResult[output, outputFirst, id]` checks that this ID has completed,
gets its exact output length, imports the slice below, then acknowledges the
request. A failed import keeps the reservation. To inspect or import manually:

```wl
n = llOutputLength[id];                (* rejects busy/stale/failed results *)
value = ImportByteArray[output[[outputFirst ;; outputFirst + n - 1]], "WXF"];
llAcknowledge[id];                     (* now the next request may be sent *)
```

`llAcknowledge[id]` can also explicitly discard a completed/failed invocation.
It rejects running, stale, and already-acknowledged IDs. Following a crash,
acknowledge the failed ID, then call `llStart[llinkWorker]` to restart. Successful
invocations never restart the child. `llWorkerPID[]` allows checking this.

WL can inspect the original output ByteArray at any time, but raw reads during
work may contain partial results. The guarded import helper prevents this;
manual raw reads deliberately bypass that protection. Do not write either
bound region during a pending invocation. Direct mutation outside the host API
cannot be policed by this protocol. A WL assignment to a new ByteArray does not
retarget the existing binding.

### Where copying occurs

`ExportByteArray` creates a fresh WL allocation on every call. `llLoadInput`
(and `llSubmitWXF`) makes one explicit local copy into the reusable input
region. **The worker reads those existing pages and writes the output pages
directly**: there is no interprocess payload copy or read-back synchronization.
The output is already visible in WL before a handler or wait runs. WL's final
slice/import creates the result expression in the usual way. Eliminating the
input staging copy would require a serializer that writes into the bound
region, rather than a fresh `ExportByteArray` result.

`"Shared"` retains both arrays inside the kernel. Mach memory entries share
only complete pages **inside** their payloads. Allocator headers and neighboring
objects are not exported. The returned offsets are one-based WL indices; `n +
2 page` bytes per array supplies alignment and final-page padding regardless of
the allocator's address. The worker's byte zero corresponds to
`input[[inputFirst]]` or `output[[outputFirst]]`. A bare 128-byte allocation is
too small to export safely this way. The library keeps both Shared references
until release/unload, even if their WL symbols are cleared.

Input is OS-enforced read-only in the child. Output is write-only by convention,
with a read/write OS mapping. This is process crash isolation, not a
filesystem/network security sandbox. No parent task port is transferred, and
unrelated kernel file descriptors are excluded at spawn. Worker code can still
corrupt its shared output or its final-page padding; output is not transactional.

### API and diagnostics

| WL call | Behavior |
| --- | --- |
| `llPageSize[]` | OS page size. |
| `llBind[input, output, capacity]` | Retains the pair; returns `{inputFirst, outputFirst, capacity}`. |
| `llOnEvent[handler]` | Registers/replaces the asynchronous handler while no invocation is pending. May be called before `llStart`. |
| `llStart[path]` | Spawns the persistent protocol-compatible worker, maps buffers, and starts the listener; returns PID. |
| `llSubmitWXF[bytes]` | Loads a WXF ByteArray and invokes atomically; returns request ID. |
| `llLoadInput[bytes]` / `llInvoke[length]` | Explicit staging and submission; returns length / request ID. |
| `llRequestID[]` | Most recently assigned ID. |
| `llOutputLength[id]` | Exact encoded output size, only for a successful, unacknowledged WXF result. |
| `llReadResult[output, first, id]` | Imports the completed result and acknowledges it. |
| `llAcknowledge[id]` | Releases a completed or failed invocation's slot. |
| `llPoll[]` | Immediate, nonblocking status check; optional when using events. |
| `llWait[ms]` | Optional **blocking** wait; 0 polls, -1 waits without a deadline. Use event handlers to keep WL available. |
| `llDetail[]` | Last observed completion code, exit code, or signal, refreshed by `llPoll`/`llWait`. |
| `llWorkerPID[]` | Current PID, or 0 after exit. |
| `llStop[]` | Explicitly kills/reaps the worker and discards the pending job; keeps the binding/subscription. |
| `llRelease[]` | Stops/joins the listener, kills/reaps the worker, removes the async task, releases memory entries and retained arrays. Safe to repeat. |

Status values: **0 ready**, **1 busy/timeout**, **2 result pending**,
**3 exited**, **4 signaled/crashed**, **5 stopped**. LibraryFunction error codes:
1001 invalid lifecycle state (including busy/unconsumed/stale request), 1002
insufficient capacity or wrong request length, 1003 Mach mapping failure, 1004
OS/launch/listener failure, 1005 protocol failure, 1006 startup timeout/failure,
1007 invalid argument. Each native context owns one worker/pair. Context zero
preserves the original raw API. `llNewContext[]` creates another context;
`llSelectContext[id]` selects it and returns the previous ID;
`llFreeContext[id]` stops/releases it. Selection plus all dependent calls must
be protected against preemption, with the old selection restored on every exit.
`CWorker.wl` handles this automatically, including reentrant callbacks. The
ordinary LibraryLink exports are not registered as thread-safe.
`llNewBuffer[n]` returns a zero-filled ByteArray allocated directly by LibraryLink.
Library unload releases **all** contexts and reaps all of their workers.

The low-level `llSubmit[operation, value, delayMS]` remains for tests. It returns
status 1; obtain its assigned ID with `llRequestID[]` and acknowledge afterward.
Operations: 1 adds a byte value from input into output, 2 fills output, 3 signals
SIGKILL, 4 exits with the given code, 5 deliberately writes read-only input, and
6 evaluates `value` staged WXF bytes. `MyDelay[ms, expression]` is a worker-only
demo callback (0–60000 ms) for observing nonblocking WXF jobs. The WXF worker
build keeps parser/capacity checks enabled; malformed data, unknown callbacks,
or exhausted output/scratch capacity abort the child and notify WL.

The tests cover WXF round trips, exact lengths, input/output protections,
busy/unconsumed/stale request rejection, event-driven callback chains with an
unchanged PID, polling/notification races, failure notifications, restart,
cleanup, and unloading during work. The native WXFC tests and original CLI
round trips also remain available through `make test test-wolfram`.

References: [WXF import/export](https://reference.wolfram.com/language/ref/format/WXF.html),
[Wolfram shared NumericArray ownership](https://reference.wolfram.com/language/LibraryLink/tutorial/InteractionWithWolframLanguage.html),
[asynchronous tasks](https://reference.wolfram.com/language/tutorial/AsynchronousTasks.html),
and [Apple named memory entries](https://developer.apple.com/library/archive/documentation/Darwin/Conceptual/KernelProgramming/vm/vm.html).
