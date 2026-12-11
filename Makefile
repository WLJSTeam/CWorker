CC ?= cc
CFLAGS ?= -O3 -Wall -Wextra -Wpedantic

.PHONY: all bench test test-wolfram clean
all: wxfc

wxfc: Examples/main.c Native/wxfc.c Native/wxfc.h Native/wxfc_examples.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ Examples/main.c Native/wxfc.c $(LDLIBS)

wxfc-checked: Examples/main.c Native/wxfc.c Native/wxfc.h Native/wxfc_examples.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ Examples/main.c Native/wxfc.c $(LDLIBS)

test_wxfc: Tests/test_wxfc.c Native/wxfc.c Native/wxfc.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ Tests/test_wxfc.c Native/wxfc.c $(LDLIBS)

test_wxfc_fast: Tests/test_wxfc.c Native/wxfc.c Native/wxfc.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ Tests/test_wxfc.c Native/wxfc.c $(LDLIBS)

bench_wxfc: Benchmarks/bench_wxfc.c Native/wxfc.c Native/wxfc.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ Benchmarks/bench_wxfc.c Native/wxfc.c $(LDLIBS)

bench: bench_wxfc
	./bench_wxfc

test: test_wxfc test_wxfc_fast
	./test_wxfc
	./test_wxfc_fast

test-wolfram: wxfc
	wolframscript -charset UTF-8 -file Examples/example.wls

clean:
	rm -f wxfc wxfc-checked test_wxfc test_wxfc_fast bench_wxfc

# Native host/worker build. Zig is supported: make llink CC="zig cc".
WOLFRAM_INCLUDE ?= $(shell wolframscript -code 'FileNameJoin[{$$InstallationDirectory,"SystemFiles","IncludeFiles","C"}]')
ifeq ($(OS),Windows_NT)
LLINK_LIBRARY = llink.dll
LLINK_WORKER = llink_worker.exe
LLINK_FLAGS = -shared
LLINK_SYSTEM = Windows-x86-64
else
LLINK_MACHINE := $(shell uname -m)
ifeq ($(shell uname -s),Darwin)
LLINK_LIBRARY = llink.dylib
LLINK_FLAGS = -dynamiclib -pthread
LLINK_SYSTEM = $(if $(filter arm64,$(LLINK_MACHINE)),MacOSX-ARM64,MacOSX-x86-64)
else
LLINK_LIBRARY = llink.so
LLINK_FLAGS = -shared -fPIC -pthread
LLINK_SYSTEM = $(if $(filter aarch64 arm64,$(LLINK_MACHINE)),Linux-ARM64,Linux-x86-64)
endif
LLINK_WORKER = llink_worker
endif
LLINK_HEADERS = Native/llink_ipc.h Native/llink_api.h Native/llink_notify.h Native/llink_linux_start.h Native/llink_linux_notify.h Native/llink_windows.h Native/llink_windows_notify.h

.PHONY: llink test-llink clean-llink
llink: $(LLINK_LIBRARY) $(LLINK_WORKER)
	mkdir -p LibraryResources/$(LLINK_SYSTEM)
	cp $(LLINK_LIBRARY) $(LLINK_WORKER) LibraryResources/$(LLINK_SYSTEM)/
	rm -f LibraryResources/$(LLINK_SYSTEM)/manifest.json

$(LLINK_LIBRARY): Native/llink.c $(LLINK_HEADERS)
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 $(LLINK_FLAGS) -isystem "$(WOLFRAM_INCLUDE)" $(LDFLAGS) -o $@ Native/llink.c $(LDLIBS)

$(LLINK_WORKER): Native/llink_worker.c Native/llink_ipc.h Native/wxfc.c Native/wxfc.h Native/wxfc_examples.h
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 -D_POSIX_C_SOURCE=200809L $(LDFLAGS) -o $@ Native/llink_worker.c Native/wxfc.c $(LDLIBS)

test-llink: llink
	wolframscript -charset UTF-8 -file Tests/test_llink.wls

clean-llink:
	rm -f llink.dylib llink.so llink.dll llink_worker llink_worker.exe test_llink_native test_llink_native.exe

.PHONY: test-llink-wxf
test-llink-wxf: llink
	wolframscript -charset UTF-8 -file Tests/test_llink_wxf.wls

.PHONY: test-cworker test-cworker-callbacks test-cworker-messages bench-cworker
test-cworker: llink
	wolframscript -charset UTF-8 -file Tests/test_cworker.wls

test-cworker-callbacks: llink
	wolframscript -charset UTF-8 -file Tests/test_cworker_callbacks.wls

test-cworker-messages: llink
	wolframscript -charset UTF-8 -file Tests/test_cworker_messages.wls

bench-cworker: llink
	wolframscript -charset UTF-8 -file Benchmarks/bench_cworker.wls

.PHONY: test-llink-loader test-llink-native
test-llink-loader: llink
	wolframscript -charset UTF-8 -file Tests/test_llink_loader.wls

test-llink-native: llink
	$(CC) $(CPPFLAGS) -INative $(CFLAGS) -std=c11 -isystem "$(WOLFRAM_INCLUDE)" Tests/test_llink_native.c $(if $(filter Windows_NT,$(OS)),,-pthread) -o test_llink_native$(if $(filter Windows_NT,$(OS)),.exe,)
	./test_llink_native$(if $(filter Windows_NT,$(OS)),.exe,) "$(CURDIR)/$(LLINK_WORKER)"

.PHONY: test-ccompile
test-ccompile: llink
	wolframscript -charset UTF-8 -file Tests/test_ccompile.wls

.PHONY: test-output-array
test-output-array:
	wolframscript -charset UTF-8 -file Tests/test_output_array.wls
