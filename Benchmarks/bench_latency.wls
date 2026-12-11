(* Single outstanding request, timestamped at callback entry rather than after
   the waiting loop. No llPoll/llWait; Pause only lets WL dispatch events.
   Run: wolframscript -file bench_latency.wls *)
directory = DirectoryName[$InputFileName, 2];
Get[FileNameJoin[{directory, "Kernel", "CWorker.wl"}]];
cleanup[] := Null;
waitPause = .001;
fail[value_] := (Print["FAILED: ", value]; cleanup[]; Exit[1]);
SetAttributes[await, HoldFirst];
await[condition_] := Module[{deadline = AbsoluteTime[] + 5},
  While[!TrueQ[condition] && AbsoluteTime[] < deadline, Pause[waitPause]];
  If[!TrueQ[condition], fail["callback timeout"]]];
stats[values_] := AssociationThread[
  {"Min", "Median", "P95", "P99", "Max"},
  N[10^6 {Min[values], Median[values], Quantile[values, .95],
    Quantile[values, .99], Max[values]}]];
report[label_, samples_] := Module[{result},
  result = <|"Samples" -> Length[samples],
    "CallbackMicroseconds" -> stats[samples[[All, 1]]],
    "SubmissionMicroseconds" -> stats[samples[[All, 2]]]|>;
  Print[label, ": ", InputForm[result]]; result];

w = cLaunch[Automatic, None, "MaxQueueLength" -> 1];
If[FailureQ[w], fail[w]];
cleanup[] := cKill[w];
pid = cWorkerInformation[w]["PID"];
trial[] := Module[{start, returned, finished = 0., value = None, id},
  start = AbsoluteTime[];
  id = cRun[w, MySymbol[42], Function[result,
    finished = AbsoluteTime[]; value = result], fail];
  returned = AbsoluteTime[];
  If[!IntegerQ[id], fail[id]];
  await[finished > 0.];
  If[value =!= 42, fail[value]];
  {finished - start, returned - start}];
Print["Environment: ", $Version, "; ", $SystemID];
cold = report["First cRun after launch", {trial[]}];
Do[trial[], {100}];
warm = report["cRun, 1000 individual round trips", Table[trial[], {1000}]];
waitPause = 0.;
warmYield = report["cRun, 1000 round trips with Pause[0] yielding", Table[trial[], {1000}]];
waitPause = .001;
idle = report["cRun, 200 round trips with 10 ms idle gaps",
  Table[Pause[.01]; trial[], {200}]];
If[cWorkerInformation[w]["PID"] =!= pid || cWorkerInformation[w]["PendingRequests"] =!= 0,
  fail["worker restarted or requests remain"]];
cKill[w]; cleanup[] := Null;

(* Lower-level transport: pre-serialize once; timestamp before import/ack.
   This includes staging, IPC, worker evaluation and async event dispatch,
   but excludes cRun queue management, ExportByteArray and result import. *)
Get[FileNameJoin[{directory, "Kernel", "llink.wl"}]];
If[llinkLoadResult =!= True, fail[llinkLoadResult]];
cleanup[] := llRelease[];
capacity = 1024*1024; page = llPageSize[];
input = llNewBuffer[capacity + 2 page];
output = llNewBuffer[capacity + 2 page];
binding = llBind[input, output, capacity];
If[!MatchQ[binding, {_Integer, _Integer, _Integer}], fail[binding]];
rawFinished = 0.; rawPayload = None;
task = llOnEvent[Function[{task, event, payload},
  rawFinished = AbsoluteTime[];
  If[event =!= "Completed", fail[{event, payload}]];
  rawPayload = payload]];
If[!MatchQ[task, _AsynchronousTaskObject], fail[task]];
pid = llStart[llinkWorker]; If[!IntegerQ[pid], fail[pid]];
bytes = ExportByteArray[MySymbol[42], "WXF", PerformanceGoal -> "Speed"];
rawTrial[] := Module[{start, returned, id, result},
  rawFinished = 0.; rawPayload = None;
  start = AbsoluteTime[];
  id = llSubmitWXF[bytes];
  returned = AbsoluteTime[];
  If[!IntegerQ[id], fail[id]];
  await[rawFinished > 0.];
  If[!MatchQ[rawPayload, {id, 2, 0, _Integer}], fail[rawPayload]];
  result = llReadResult[output, binding[[2]], id];
  If[result =!= 42, fail[result]];
  {rawFinished - start, returned - start}];
Do[rawTrial[], {100}];
raw = report["Raw submit to event entry, 1000 individual round trips",
  Table[rawTrial[], {1000}]];
waitPause = 0.;
rawYield = report["Raw submit to event entry, 1000 round trips with Pause[0] yielding",
  Table[rawTrial[], {1000}]];
If[llWorkerPID[] =!= pid, fail["raw worker restarted"]];
llRelease[]; cleanup[] := Null;
Print["All results validated; processes released. Times are microseconds."];
