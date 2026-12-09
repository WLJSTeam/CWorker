(* Persistent, queued LibraryLink workers. Load once with Get[.../CWorker.wl]. *)
BeginPackage["CoffeeLiqueur`CWorker`"];
cLaunch::usage = "cLaunch[path, onCrash, opts] allocates shared buffers and launches an independent persistent worker. onCrash receives a Failure with crash/recovery details.";
cRun::usage = "cRun[worker, expression, onResult, onFailure] serializes and queues a request, returning its integer ID. onResult[value] or onFailure[Failure[...]] is called once.";
cKill::usage = "cKill[worker] kills that worker, releases buffers, and reports cancellation to its unfinished requests.";
cWorker::usage = "cWorker[id] is an opaque handle to a persistent C worker.";
cWorkerInformation::usage = "cWorkerInformation[worker] returns state, PID, queue and memory counters without waiting.";
cCompile::usage = "cCompile[text or File[path], outputName] builds C callbacks and a bindings[] table with bundled Zig into a persistent worker under $TemporaryDirectory/CWorker/Workers, adding the worker runtime automatically. Returns an absolute executable path, or emits a message and returns Failure. Only the filename part of outputName is used. Use Compiler to override bundled Zig, IncludeDirectories to add header search paths, and ReportFunction to receive diagnostic strings instead of error messages.";
cCompile::error = "`1`";
cRun::callback = "A callback aborted or threw an uncaught value; the worker queue remains usable.";
$cMessageLimit::usage = "Maximum CWorker diagnostics per $cMessageInterval seconds (default 3), plus one suppression notice. Set to 0 for silence or Infinity for no limit. User callback output is unaffected.";
$cMessageInterval::usage = "Duration in seconds of CWorker's shared diagnostic rate-limit window (default 5).";
cWorker::msglimit = "Further CWorker messages are suppressed for up to `1` seconds. Failure values and callbacks are unaffected.";
If[!ValueQ[$cMessageLimit], $cMessageLimit = 3];
If[!ValueQ[$cMessageInterval], $cMessageInterval = 5];
Options[cLaunch] = {"BufferSize" -> 1024*1024, "MaxQueueLength" -> 1024,
  "MaxQueueBytes" -> 16*1024*1024, "AutoRestart" -> False,
  "RetryFailedCommand" -> True, "MaxRetries" -> 1, "MaxRestarts" -> 10};
Begin["`Private`"];
messageWindowStart = 0.; messageWindowCount = 0;
SetAttributes[workerMessage, HoldFirst];
workerMessage[name_, args___] := Module[{action, interval, limit, now},
  (* Only counters are protected. Never emit frontend output under this guard. *)
  action = PreemptProtect[
    limit = If[$cMessageLimit === Infinity || (IntegerQ[$cMessageLimit] && $cMessageLimit >= 0), $cMessageLimit, 3];
    interval = If[NumberQ[$cMessageInterval] && TrueQ[$cMessageInterval > 0], $cMessageInterval, 5];
    now = AbsoluteTime[];
    If[now < messageWindowStart || now - messageWindowStart >= interval,
      messageWindowStart = now; messageWindowCount = 0];
    Which[
      limit === 0, 0,
      limit === Infinity, 1,
      messageWindowCount < limit, ++messageWindowCount; 1,
      messageWindowCount === limit, ++messageWindowCount; 2,
      True, 0]
  ];
  Switch[action,
    1, Quiet[Message[name, args], General::stop],
    2, Quiet[Message[cWorker::msglimit, interval], General::stop],
    _, Null]
];
cWorkerDirectory = DirectoryName[$InputFileName];
Get[FileNameJoin[{cWorkerDirectory, "build_llink.wl"}]];
Get[FileNameJoin[{cWorkerDirectory, "cCompile.wl"}]];
(* Keep raw bindings private even if llink.wl was previously loaded globally. *)
Block[{$ContextPath = {"System`", "CoffeeLiqueur`CWorker`Private`"}},
  Get[FileNameJoin[{DirectoryName[$InputFileName], "llink.wl"}]]];

SetAttributes[inContext, HoldRest];
inContext[id_, expression_] := PreemptProtect[Module[{previous = llSelectContext[id]},
  If[!IntegerQ[previous], Return[previous]];
  WithCleanup[expression,
    If[!IntegerQ[Quiet[llSelectContext[previous]]], llSelectContext[0]]]
]];
(* ValueQ[f[x]] can be True merely because f has other downvalues. *)
known[cWorker[id_Integer]] := Head[workers[id]] === Symbol;
known[_] := False;
validLimit[x_] := x === Infinity || (IntegerQ[x] && x >= 0);
problem[tag_, fields_:<||>] := Failure[tag, fields];
invalid[] := problem["InvalidWorker"];
safeCallback[None, _] := Null;
safeCallback[callback_, value_] := Module[{outcome},
  outcome = CheckAbort[
    Catch[Catch[callback[value]; callbackOK, _, (callbackBad)&]], callbackBad];
  If[outcome =!= callbackOK, workerMessage[cRun::callback]];
  Null
];

(* Protect native context selection and queue mutations, then restore the
   context before running user code. Frontend callbacks such as Print may need
   preemptive evaluation; running them inside PreemptProtect can deadlock.
   This is a per-call list, not a scheduled task or a polling queue. *)
SetAttributes[callbackScope, HoldAll];
callbackScope[expression_] := If[TrueQ[callbackScopeActive],
  PreemptProtect[expression],
  Block[{callbackActions = {}, callbackScopeActive = True},
    (* Async events can be dispatched as an enclosing PreemptProtect exits.
       Nested handlers append to the outer scope instead of running user code
       while that outer protected call is still on the stack. *)
    WithCleanup[PreemptProtect[expression],
      callbackScopeActive = False; Scan[ReleaseHold, callbackActions]]
  ]
];
deferCallback[None, _] := Null;
deferCallback[callback_, value_] := With[{f = callback, v = value},
  AppendTo[callbackActions, HoldComplete[safeCallback[f, v]]]; Null
];
deferResume[id_, generation_] := With[{wid = id, gen = generation},
  AppendTo[callbackActions, HoldComplete[resumeWorker[wid, gen]]]; Null
];
resumeWorker[id_, generation_] := callbackScope[
  If[Head[workers[id]] === Symbol && workers[id]["Generation"] === generation,
    inContext[id, pump[workers[id]]]]
];

subscribe[s_] := With[{id = s["Context"], generation = ++s["Generation"]},
  s["Task"] = llOnEvent[Function[{task, event, data}, received[id, generation, event, data]]]
];

cLaunch[] := cLaunch[Automatic];
cLaunch[Automatic, onCrash : Except[_Rule | _RuleDelayed] : None, opts : OptionsPattern[]] :=
  If[llinkLoadResult === True, cLaunch[llinkWorker, onCrash, opts],
    problem["LibraryUnavailable", <|"Cause" -> llinkLoadResult|>]];

cLaunch[path_String, onCrash : Except[_Rule | _RuleDelayed] : None, OptionsPattern[]] := callbackScope[Module[
  {capacity = OptionValue["BufferSize"], count = OptionValue["MaxQueueLength"],
   bytes = OptionValue["MaxQueueBytes"], auto = OptionValue["AutoRestart"],
   retry = OptionValue["RetryFailedCommand"], retries = OptionValue["MaxRetries"],
   restarts = OptionValue["MaxRestarts"], id, s, result, page, initialized = False},
  If[llinkLoadResult =!= True, Return[problem["LibraryUnavailable", <|"Cause" -> llinkLoadResult|>]]];
  If[!IntegerQ[capacity] || capacity <= 0 || !validLimit[count] || count === 0 ||
     !validLimit[bytes] || !MemberQ[{True, False}, auto] || !MemberQ[{True, False}, retry] ||
     !IntegerQ[retries] || retries < 0 || !validLimit[restarts],
    Return[problem["InvalidOptions"]]];
  If[!FileExistsQ[path] || DirectoryQ[path], Return[problem["ExecutableNotFound", <|"Path" -> path|>]]];
  id = llNewContext[];
  If[!IntegerQ[id], Return[problem["AllocationFailed", <|"Cause" -> id|>]]];
  s = Unique["CoffeeLiqueur`CWorker`Private`worker$"];
  WithCleanup[
    result = CheckAbort[inContext[id, AbortProtect[
      s["Context"] = id; s["Path"] = ExpandFileName[path]; s["CrashHandler"] = onCrash;
      s["Capacity"] = capacity; s["MaxCount"] = count; s["MaxBytes"] = bytes;
      s["AutoRestart"] = auto; s["Retry"] = retry; s["MaxRetries"] = retries;
      s["MaxRestarts"] = restarts; s["Restarts"] = 0; s["Generation"] = 0;
      s["Head"] = 1; s["Tail"] = 0; s["Active"] = 0; s["NativeID"] = 0;
      s["Count"] = 0; s["Bytes"] = 0; s["State"] = "Starting";
      page = llPageSize[];
      s["Input"] = llNewBuffer[capacity + 2 page];
      s["Output"] = llNewBuffer[capacity + 2 page];
      If[Head[s["Input"]] =!= ByteArray || Head[s["Output"]] =!= ByteArray,
        problem["AllocationFailed"],
        s["Range"] = Quiet[llBind[s["Input"], s["Output"], capacity]];
        If[!MatchQ[s["Range"], {_Integer, _Integer, _Integer}], problem["BindingFailed"],
          subscribe[s];
          If[Head[s["Task"]] =!= AsynchronousTaskObject, problem["SubscriptionFailed"],
            s["PID"] = Quiet[llStart[s["Path"]]];
            If[!IntegerQ[s["PID"]], problem["LaunchFailed", <|"Cause" -> s["PID"]|>],
              s["State"] = "Idle"; workers[id] = s; initialized = True; cWorker[id]]]]]
    ]], initialized = False; workers[id] =.; Abort[]]; result,
    If[!initialized, llFreeContext[id]; Remove[Evaluate[s]]]
  ]
]];

(* Queue entries are independent downvalues, so enqueue/dequeue do not copy the
   remaining queue. Only serialized bytes and callbacks are retained. *)
cRun[w_, expression_, onResult_, onFailure_:None] := callbackScope[Module[{s, bytes, n, id},
  If[!known[w], Return[invalid[]]]; s = workers[w[[1]]];
  If[s["State"] === "Failed", Return[problem["WorkerFailed"]]];
  If[s["Count"] >= s["MaxCount"], Return[problem["QueueFull"]]];
  bytes = ExportByteArray[expression, "WXF", PerformanceGoal -> "Speed"];
  If[Head[bytes] =!= ByteArray, Return[problem["SerializationFailed"]]];
  n = Length[bytes];
  If[n > s["Capacity"], Return[problem["InputTooLarge", <|"Bytes" -> n, "Capacity" -> s["Capacity"]|>]]];
  If[s["Bytes"] + n > s["MaxBytes"], Return[problem["QueueBytesExceeded"]]];
  WithCleanup[AbortProtect[
    id = ++s["Tail"];
    s["Job", id] = {bytes, onResult, onFailure, 0, n};
    ++s["Count"]; s["Bytes"] += n;
  ], If[s["State"] === "Idle", inContext[s["Context"], pump[s]]]];
  id
]];

drop[s_, id_] := Module[{job = s["Job", id]},
  If[Head[job[[1]]] === ByteArray, s["Bytes"] -= job[[5]]];
  s["Job", id] =.; --s["Count"];
];

pump[s_] := If[s["State"] === "Idle" && s["Active"] === 0 && s["Head"] <= s["Tail"],
  Module[{id = s["Head"], job, native}, AbortProtect[
    ++s["Head"]; s["Active"] = id; s["State"] = "Running";
    job = s["Job", id]; ++job[[4]]; s["Job", id] = job;
    native = Quiet[llSubmitWXF[job[[1]]]];
    If[IntegerQ[native],
      s["NativeID"] = native;
      If[!TrueQ[s["AutoRestart"] && s["Retry"]],
        job[[1]] = None; s["Bytes"] -= job[[5]]; s["Job", id] = job],
      s["NativeID"] = 0
    ]
  ]; If[!IntegerQ[native], failedWorker[s, "SubmissionFailed", 0, native]]]
];

(* All native access is selected/restored as one preemption-protected operation.
   Replacing a subscription on restart also invalidates old queued events. *)
received[id_, generation_, event_, payload_] := callbackScope[Module[{s},
  If[Head[workers[id]] =!= Symbol, Return[Null]]; s = workers[id];
  If[generation =!= s["Generation"] || s["State"] === "Failed", Return[Null]];
  inContext[id,
    Switch[event,
      "Completed", completed[s, payload],
      "Crashed" | "Exited", failedWorker[s, event, payload[[3]], None],
      _, Null]
  ]
]];

completed[s_, {native_, 2, code_, size_}] := Module[
  {id = s["Active"], wid = s["Context"], job, value, n, ack, failure = None},
  If[id === 0 || native =!= s["NativeID"], Return[Null]];
  job = s["Job", id];
  AbortProtect[
    n = Quiet[llOutputLength[native]];
    If[!IntegerQ[n] || code =!= 0 || n =!= size,
      failure = {"ResultUnavailable", code, n},
      (* Only the result slice is materialized; the full capacity is never copied. *)
      value = CheckAbort[ImportByteArray[s["Output"][[s["Range"][[2]] ;; s["Range"][[2]] + n - 1]], "WXF"], $Failed];
      ack = Quiet[llAcknowledge[native]];
      If[ack =!= 0, failure = {"AcknowledgeFailed", 0, ack},
        drop[s, id]; s["Active"] = 0; s["NativeID"] = 0; s["State"] = "Idle"]
    ];
  ];
  If[failure =!= None, Return[failedWorker[s, Sequence @@ failure]]];
  (* Start the next computation before invoking potentially slow user code. *)
  pump[s];
  If[value === $Failed,
    deferCallback[job[[3]], problem["ImportFailed", <|"Worker" -> cWorker[wid], "RequestID" -> id|>]],
    deferCallback[job[[2]], value]]
];
completed[_, _] := Null;

failedWorker[s_, event_, code_, cause_] := Module[
  {id = s["Active"], job, retry = False, recovered = False, pid, info, global, failures = {}, wid = s["Context"]},
  AbortProtect[
    global = s["CrashHandler"];
    If[id > 0, job = s["Job", id]];
    retry = id > 0 && TrueQ[s["AutoRestart"] && s["Retry"]] && job[[4]] <= s["MaxRetries"];
    s["State"] = "Recovering"; ++s["Generation"];
    Quiet[llStop[]]; s["PID"] = 0; s["NativeID"] = 0;
    If[TrueQ[s["AutoRestart"]] && s["Restarts"] < s["MaxRestarts"],
      ++s["Restarts"]; subscribe[s];
      pid = If[Head[s["Task"]] === AsynchronousTaskObject, Quiet[llStart[s["Path"]]], $Failed];
      recovered = IntegerQ[pid] && pid > 0;
      If[recovered, s["PID"] = pid]
    ];
    retry = retry && recovered;
    info = problem[event, <|"Worker" -> cWorker[wid], "RequestID" -> If[id > 0, id, None],
      "Code" -> code, "Cause" -> cause, "Attempt" -> If[id > 0, job[[4]], 0],
      "Restarted" -> recovered, "Retrying" -> retry|>];
    s["Active"] = 0;
    If[id > 0,
      If[retry, --s["Head"],
        AppendTo[failures, {job[[3]], info}]; drop[s, id]]];
    If[recovered, s["State"] = "Idle",
      s["State"] = "Failed";
      Do[AppendTo[failures, {s["Job", k][[3]], problem["WorkerUnavailable", <|"Worker" -> cWorker[wid], "RequestID" -> k, "Cause" -> info|>]}];
        drop[s, k], {k, s["Head"], s["Tail"]}];
      s["Head"] = s["Tail"] + 1
    ];
  ];
  (* The state is already consistent if a callback enqueues or kills a worker. *)
  deferCallback[global, info];
  Scan[deferCallback[#[[1]], #[[2]]]&, failures];
  (* Give the crash handler its existing opportunity to cancel the retry.
     Re-select the context after callbacks, only if this generation survives. *)
  deferResume[wid, s["Generation"]];
];

cKill[w_] := callbackScope[Module[{s, id, callbacks},
  If[!known[w], Return[Null]]; id = w[[1]]; s = workers[id];
  AbortProtect[
    callbacks = Join[If[s["Active"] > 0, {{s["Active"], s["Job", s["Active"]][[3]]}}, {}],
      Table[{k, s["Job", k][[3]]}, {k, s["Head"], s["Tail"]}]];
    workers[id] =.; llFreeContext[id]; Remove[Evaluate[s]];
  ];
  Scan[deferCallback[#[[2]], problem["Cancelled", <|"Worker" -> w, "RequestID" -> #[[1]]|>]]&, callbacks];
  Null
]];

cWorkerInformation[w_] := callbackScope[Module[{s},
  If[!known[w], Return[invalid[]]]; s = workers[w[[1]]];
  <|"State" -> s["State"], "PID" -> s["PID"], "ActiveRequest" -> s["Active"],
    "PendingRequests" -> s["Count"], "QueuedRequests" -> Max[0, s["Tail"] - s["Head"] + 1],
    "RetainedRequestBytes" -> s["Bytes"], "BufferSize" -> s["Capacity"],
    "Restarts" -> s["Restarts"], "ZeroCopy" -> TrueQ[llZeroCopy[] === 1]|>
]];
End[];
EndPackage[];
