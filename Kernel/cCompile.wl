(* Loaded in CoffeeLiqueur`CWorker`Private`. No shell interpolation and no Wolfram headers
   needed: the custom executable links only the portable WXF evaluator. *)
Options[cCompile] = {
	"Compiler" -> Automatic,
	"CompileOptions" -> {},
	"LinkerOptions" -> {},
	"IncludeRuntime" -> True,
	"IncludeDirectories" -> {},
	"ReportFunction" -> Automatic
};

compileFailure[tag_, description_, fields_:<||>, report_:Automatic] := (
	If[report === Automatic, workerMessage[cCompile::error, description], report[description]];
	Failure[tag, Join[<|"MessageTemplate" -> description|>, fields]]
);

cCompile[source : (_String | File[_String]), outputName_String, OptionsPattern[]] := Module[
	{
		compiler = OptionValue["Compiler"],
		flags = OptionValue["CompileOptions"],
		links = OptionValue["LinkerOptions"],
		runtime = OptionValue["IncludeRuntime"],
		includes = OptionValue["IncludeDirectories"],
		report = OptionValue["ReportFunction"],
		fail,
		text,
		original = None,
		includeDirectory, output, name, parent, temporary, custom, unit, executable, command,
		result, published,
		extension
	},
	fail[tag_, description_, fields_:<||>] := compileFailure[tag, description, fields, report];

	If[
		!MemberQ[
			{"MacOSX-ARM64", "MacOSX-x86-64", "Linux-x86-64", "Linux-ARM64", "Windows-x86-64"},
			$SystemID
		],
		Return[fail["UnsupportedPlatform", "Unsupported worker platform: " <> $SystemID]]
	];
	If[
		!(compiler === Automatic || MatchQ[compiler, {__String}]) ||
			!MatchQ[includes, {___String}] ||
			!MatchQ[flags, {___String}] ||
			!MatchQ[links, {___String}] ||
			!MemberQ[{True, False}, runtime],
		Return[
			fail[
				"InvalidOptions",
				"Compiler must be Automatic or an argument list; IncludeDirectories, CompileOptions and LinkerOptions must be lists of strings, and IncludeRuntime must be True or False."
			]
		]
	];
	includes = Quiet[Check[ExpandFileName /@ includes, $Failed]];
	If[!MatchQ[includes, {___String}],
		Return[fail["InvalidOptions", "IncludeDirectories must contain valid directory paths."]]
	];
	If[outputName === "" || StringContainsQ[outputName, FromCharacterCode[0]],
		Return[fail["InvalidOutput", "Provide a nonempty executable output name."]]
	];
	name = FileNameTake[outputName];
	If[MemberQ[{"", ".", ".."}, name] || StringContainsQ[name, {"/", "\\"}],
		Return[fail["InvalidOutput", "Provide an executable filename."]]
	];

	includeDirectory = Directory[];
	If[Head[source] === File,
		original = Quiet[Check[ExpandFileName[source[[1]]], $Failed]];
		If[!StringQ[original] || !FileExistsQ[original] || DirectoryQ[original],
			Return[
				fail[
					"SourceNotFound",
					"C source file not found: " <> source[[1]],
					<|"Source" -> source|>
				]
			]
		];
		includeDirectory = DirectoryName[original];
		text = Quiet[Check[Import[original, "Text", CharacterEncoding -> "UTF-8"], $Failed]],
		text = source
	];
	If[!StringQ[text],
		Return[
			fail["SourceReadFailed", "Could not read the C source as UTF-8.", <|"Source" -> source|>]
		]
	];

	extension = If[$OperatingSystem === "Windows", ".exe", ""];
	parent = FileNameJoin[{$TemporaryDirectory, "CWorker", "Workers"}];
	output = Quiet[
		Check[
			ExpandFileName[
				FileNameJoin[
					{
						parent,
						name <> If[extension =!= "" && !StringEndsQ[ToLowerCase[name], extension],
							extension,
							""
						]
					}
				]
			],
			$Failed
		]
	];
	If[!StringQ[output] || DirectoryQ[output] || output === original,
		Return[fail["InvalidOutput", "Output must name an executable file distinct from the C source."]]
	];

	If[compiler === Automatic,
		compiler = {FileNameJoin[{cWorkerDirectory, "CCompiler", $SystemID, "zig" <> extension}], "cc"}
	];
	compiler = llFindCompiler[compiler];
	If[FailureQ[compiler],
		Return[
			fail[
				"CompilerNotFound",
				"Could not run the C compiler. Check the bundled CCompiler/" <> $SystemID <> "/zig" <>
					extension <>
					" and its execution permissions, or set \"Compiler\" -> {\"/path/to/zig\", \"cc\"}.",
				<|"Cause" -> compiler|>
			]
		]
	];

	parent = DirectoryName[output];
	If[!DirectoryQ[parent],
		If[
			!StringQ[
				Quiet[Check[CreateDirectory[parent, CreateIntermediateDirectories -> True], $Failed]]
			],
			Return[fail["OutputDirectory", "Cannot create output directory: " <> parent]]
		]
	];
	temporary = Quiet[Check[CreateDirectory[FileNameJoin[{parent, CreateUUID[".cCompile-"]}]], $Failed]];
	If[!StringQ[temporary],
		Return[fail["BuildDirectory", "Cannot create a temporary build directory in " <> parent]]
	];

	WithCleanup[
		custom = FileNameJoin[{temporary, CreateUUID["custom-"] <> ".c"}];
		unit = If[runtime, FileNameJoin[{temporary, "worker.c"}], custom];
		executable = FileNameJoin[{temporary, "worker" <> extension}];
		If[
			Quiet[
				Check[Export[custom, text, "Text", CharacterEncoding -> "UTF-8"], $Failed]
			] === $Failed,
			Return[fail["SourceWriteFailed", "Cannot write the temporary C source."]]
		];
		If[runtime,
			If[
				Quiet[
					Check[
						Export[
							unit,
							"#define LLINK_BINDINGS_HEADER \"" <> FileNameTake[custom] <>
								"\"\n#include \"llink_worker.c\"\n",
							"Text"
						],
						$Failed
					]
				] === $Failed,
				Return[fail["SourceWriteFailed", "Cannot write the worker runtime wrapper."]]
			]
		];

		command = Join[
			compiler,
			{
				"-O3", "-std=c11", "-D_POSIX_C_SOURCE=200809L",
				"-I", temporary,
				"-iquote", includeDirectory,
				"-I", nativeDirectory
			},
			Flatten[({"-I", #}& /@ includes)],
			If[$OperatingSystem === "MacOSX",
				{"-idirafter", FileNameJoin[{nativeDirectory, "CompilerSupport", "MacOSX"}]},
				{}
			],
			flags,
			{unit, FileNameJoin[{nativeDirectory, "wxfc.c"}], "-o", executable},
			links
		];

		result = Quiet[Check[RunProcess[command], $Failed]];
		If[!AssociationQ[result] || result["ExitCode"] =!= 0 || !FileExistsQ[executable],
			Return[
				fail[
					"CompilationFailed",
					"C worker compilation failed.\n" <> If[AssociationQ[result],
						result["StandardError"] <> result["StandardOutput"],
						"Could not run the compiler."
					],
					<|
						"Command" -> command,
						"Result" -> result,
						"Source" -> If[original === None, "Source text", original]
					|>
				]
			]
		];

		(* RunProcess captures diagnostics; report successful compiler output once it exits. *)
		If[report =!= Automatic,
			Scan[
				If[StringLength[#] > 0, report[#]]&,
				{result["StandardError"], result["StandardOutput"]}
			]
		];

		published = Quiet[Check[RenameFile[executable, output, OverwriteTarget -> True], $Failed]];
		If[!StringQ[published],
			Return[
				fail[
					"OutputWriteFailed",
					"Cannot replace executable: " <> output <>
						". Stop any worker using it and check directory permissions.",
					<|"Output" -> output|>
				]
			]
		];
		output,
		Quiet[DeleteDirectory[temporary, DeleteContents -> True]]
	]
];

cCompile[___] := compileFailure[
	"InvalidArguments",
	"Use cCompile[CSourceText or File[\"source.c\"], \"outputName\", options]."
];
