(* Measures WL serialization/queue/callback costs as well as native work. *)
directory = DirectoryName[$InputFileName, 2];
Get[FileNameJoin[{directory, "Kernel", "CWorker.wl"}]];
exe = CoffeeLiqueur`CWorker`Private`llinkWorker;
SetAttributes[await, HoldFirst];
await[condition_] := Module[{end = AbsoluteTime[] + 30},
  While[!TrueQ[condition] && AbsoluteTime[] < end, Pause[.001]];
  If[!TrueQ[condition], Print["Benchmark timed out"]; cKill[w]; Exit[1]]];
w = cLaunch[exe, None, "MaxQueueLength" -> 2048];
If[FailureQ[w], Print[w]; Exit[1]];
(* Warm serialization, import, native mapping and callback dispatch. *)
done = 0; cRun[w, MySymbol[1], (++done)&]; await[done === 1];
cRun[w, MyDelay[10000, MySymbol[0]], None];
enqueue = Table[First[AbsoluteTiming[cRun[w, MySymbol[k], None]]], {k, 1, 1000}];
Print["Enqueue scalar, median microseconds: ", 10^6 Median[enqueue]];
Print["Retained serialized bytes for 1000 queued requests: ", cWorkerInformation[w]["RetainedRequestBytes"]];
cKill[w];
w = cLaunch[exe, None, "MaxQueueLength" -> 2048];
done = 0; cRun[w, MySymbol[1], (++done)&]; await[done === 1];
n = 1000; done = 0; finished = 0.;
start = AbsoluteTime[];
PreemptProtect[Do[cRun[w, MySymbol[k], Function[value, ++done; If[done === n, finished = AbsoluteTime[]]]], {k, n}]];
await[done === n];
Print["1000 queued scalar calls, seconds through final callback: ", finished - start];
Print["Amortized scalar microseconds/call: ", 10^6 (finished - start)/n];
Print["Retained serialized bytes after completion: ", cWorkerInformation[w]["RetainedRequestBytes"]];
array = Developer`ToPackedArray[N[Range[10000]]];
n = 100; done = 0;
start = AbsoluteTime[];
PreemptProtect[Do[cRun[w, MySymbol2[array], Function[value, ++done; If[done === n, finished = AbsoluteTime[]]]], {n}]];
await[done === n];
Print["100 packed-array round trips (80000 payload bytes), seconds: ", finished - start];
Print["Array microseconds/call: ", 10^6 (finished - start)/n];
cKill[w];
