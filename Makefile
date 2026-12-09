CC ?= cc
CFLAGS ?= -O3 -Wall -Wextra -Wpedantic

.PHONY: all bench test test-wolfram clean
all: wxfc

wxfc: main.c wxfc.c wxfc.h wxfc_examples.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ main.c wxfc.c $(LDLIBS)

wxfc-checked: main.c wxfc.c wxfc.h wxfc_examples.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ main.c wxfc.c $(LDLIBS)

test_wxfc: test_wxfc.c wxfc.c wxfc.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ test_wxfc.c wxfc.c $(LDLIBS)

test_wxfc_fast: test_wxfc.c wxfc.c wxfc.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ test_wxfc.c wxfc.c $(LDLIBS)

bench_wxfc: bench_wxfc.c wxfc.c wxfc.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -DWXFC_UNCHECKED $(LDFLAGS) -o $@ bench_wxfc.c wxfc.c $(LDLIBS)

bench: bench_wxfc
	./bench_wxfc

test: test_wxfc test_wxfc_fast
	./test_wxfc
	./test_wxfc_fast

test-wolfram: wxfc
	wolframscript -charset UTF-8 -file example.wls

clean:
	rm -f wxfc wxfc-checked test_wxfc test_wxfc_fast bench_wxfc

# macOS zero-copy LibraryLink prototype. Override for a different installation.
WOLFRAM_INCLUDE ?= /Applications/Wolfram Engine.app/Contents/Resources/Wolfram Player.app/Contents/SystemFiles/IncludeFiles/C

.PHONY: llink test-llink clean-llink
llink: llink.dylib llink_worker

llink.dylib: llink.c llink_ipc.h llink_notify.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 -dynamiclib -isystem "$(WOLFRAM_INCLUDE)" $(LDFLAGS) -o $@ llink.c -pthread $(LDLIBS)

llink_worker: llink_worker.c llink_ipc.h wxfc.c wxfc.h wxfc_examples.h
	$(CC) $(CPPFLAGS) $(CFLAGS) -std=c11 $(LDFLAGS) -o $@ llink_worker.c wxfc.c $(LDLIBS)

test-llink: llink
	wolframscript -charset UTF-8 -file test_llink.wls

clean-llink:
	rm -f llink.dylib llink_worker

.PHONY: test-llink-wxf
test-llink-wxf: llink
	wolframscript -charset UTF-8 -file test_llink_wxf.wls

.PHONY: test-cworker bench-cworker
test-cworker: llink
	wolframscript -charset UTF-8 -file test_cworker.wls

bench-cworker: llink
	wolframscript -charset UTF-8 -file bench_cworker.wls
