(* Run `make llink` before loading. Context zero is the original default worker.
   These are intentionally ordinary (non-thread-safe) LibraryLink functions. *)
llinkDirectory = DirectoryName[$InputFileName];
llinkLibrary = FileNameJoin[{llinkDirectory, "llink.dylib"}];
llinkWorker = FileNameJoin[{llinkDirectory, "llink_worker"}];
llPageSize = LibraryFunctionLoad[llinkLibrary, "llPageSize", {}, Integer];
llNewContext = LibraryFunctionLoad[llinkLibrary, "llNewContext", {}, Integer];
llSelectContext = LibraryFunctionLoad[llinkLibrary, "llSelectContext", {Integer}, Integer];
llFreeContext = LibraryFunctionLoad[llinkLibrary, "llFreeContext", {Integer}, Integer];
llNewBuffer = LibraryFunctionLoad[llinkLibrary, "llNewBuffer", {Integer}, "ByteArray"];
llBind = LibraryFunctionLoad[llinkLibrary, "llBind",
  {{"ByteArray", "Shared"}, {"ByteArray", "Shared"}, Integer}, {Integer, 1}];
llStart = LibraryFunctionLoad[llinkLibrary, "llStart", {"UTF8String"}, Integer];
llSubmit = LibraryFunctionLoad[llinkLibrary, "llSubmit", {Integer, Integer, Integer}, Integer];
llWait = LibraryFunctionLoad[llinkLibrary, "llWait", {Integer}, Integer];
llDetail = LibraryFunctionLoad[llinkLibrary, "llDetail", {}, Integer];
llStop = LibraryFunctionLoad[llinkLibrary, "llStop", {}, Integer];
llRelease = LibraryFunctionLoad[llinkLibrary, "llRelease", {}, Integer];

llLoadInput = LibraryFunctionLoad[llinkLibrary, "llLoadInput", {{"ByteArray", "Constant"}}, Integer];
llInvoke = LibraryFunctionLoad[llinkLibrary, "llInvoke", {Integer}, Integer];
llRequestID = LibraryFunctionLoad[llinkLibrary, "llRequestID", {}, Integer];
llOutputLength = LibraryFunctionLoad[llinkLibrary, "llOutputLength", {Integer}, Integer];
llAcknowledge = LibraryFunctionLoad[llinkLibrary, "llAcknowledge", {Integer}, Integer];
llSubscribe = LibraryFunctionLoad[llinkLibrary, "llSubscribe", {}, Integer];
llOnEvent[handler_] := Internal`CreateAsynchronousTask[llSubscribe, {}, handler];
llPoll[] := llWait[0];

(* Imports only a complete result for this request, then releases the slot.
   Import failure/abort leaves the slot reserved for inspection or discard. *)
llReadResult[output_ByteArray, first_Integer, id_Integer] := Module[{length, value},
  length = llOutputLength[id];
  If[!IntegerQ[length], Return[length]];
  value = ImportByteArray[output[[first ;; first + length - 1]], "WXF"];
  If[value === $Failed, Return[$Failed]];
  llAcknowledge[id];
  value
];
llWorkerPID = LibraryFunctionLoad[llinkLibrary, "llWorkerPID", {}, Integer];

(* Prefer this combined call for independently submitted requests: loading and
   reserving the buffer occur in one non-preemptible LibraryLink invocation. *)
llSubmitWXF = LibraryFunctionLoad[llinkLibrary, "llSubmitWXF", {{"ByteArray", "Constant"}}, Integer];
