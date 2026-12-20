CC      = gcc
# -ffile-prefix-map keeps the build directory out of DWARF, so the binary is
# bit-identical wherever it is built. Checked by ../unrepro.
CFLAGS  = -std=c11 -O2 -Wall -Wextra -Wpedantic -ffile-prefix-map=$(CURDIR)=.

pngc: pngc.c
	$(CC) $(CFLAGS) -o $@ $<

test: pngc
	t/run.sh ./pngc
	@$(MAKE) --no-print-directory overread

# The mutation sweep. Not part of `make test`, for the same reason
# test-asan is not: it builds and runs the whole suite once per
# mutant, which is about four minutes. It is the thing to run when
# the suite changes, because what it checks is whether the suite can
# still fail, and that is exactly the property that degrades without
# anyone noticing.
mutants: pngc
	t/mutants.sh

# This decoder parses attacker-chosen binary with attacker-chosen dimensions,
# which is the exact shape of problem that produces image-decoder CVEs, so the
# whole suite has to pass again with the sanitizers on.
#
# exitcode=86 is load-bearing: a sanitizer abort exits 1 by default, and
# t/run.sh asserts "exit 1" to mean "cleanly rejected this file", so without it
# test-asan could not fail. UBSan needs halt_on_error or it only prints.
SANOPT = ASAN_OPTIONS=exitcode=86 \
	 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=86

SANCC = $(CC) -std=c11 -g -O1 -fsanitize=address,undefined \
	-fno-omit-frame-pointer -Wall -Wextra -Wpedantic \
	-ffile-prefix-map=$(CURDIR)=.

test-asan: pngc.c
	$(SANCC) -o pngc-asan pngc.c
	$(SANOPT) t/run.sh ./pngc-asan

# A buffer bigger than its data hides an over-read from ASan. bneed rounds up
# from 64 KiB, so btrim gives the slack back on the four buffers that hold
# somebody else's bytes, and this is what notices if one of those calls goes.
# For each buffer the same one-byte read past the data is built twice: with the
# slack left on it has to go unreported, with the trim it has to exit 86. The
# unplanted build has to come out clean, or 86 would mean nothing.
OVER = t/tmp/overread
OVERPNG = t/png/basn6a08.png

overread: pngc.c
	@rm -rf $(OVER) && mkdir -p $(OVER)
	@$(SANCC) -o $(OVER)/clean pngc.c
	@$(SANOPT) $(OVER)/clean $(OVERPNG) >/dev/null 2>$(OVER)/err || { \
		echo 'FAIL: [overread] the unplanted build is not clean'; \
		head -4 $(OVER)/err; exit 1; }
	@set -e; i=0; for what in file idat raw img; do \
		i=$$((i+1)); \
		$(SANCC) -DPNGC_PLANT=$$i -DPNGC_LOOSE -o $(OVER)/loose pngc.c; \
		$(SANCC) -DPNGC_PLANT=$$i -o $(OVER)/exact pngc.c; \
		$(SANOPT) $(OVER)/loose $(OVERPNG) >/dev/null 2>$(OVER)/err && l=0 || l=$$?; \
		grep -q 'planted read' $(OVER)/err || { \
			echo "FAIL: [overread] $$what: the planted read never ran"; exit 1; }; \
		$(SANOPT) $(OVER)/exact $(OVERPNG) >/dev/null 2>$(OVER)/err && t=0 || t=$$?; \
		[ $$l = 0 ] || { \
			echo "FAIL: [overread] $$what: exit $$l with the slack on, want 0"; exit 1; }; \
		[ $$t = 86 ] && grep -q heap-buffer-overflow $(OVER)/err || { \
			echo "FAIL: [overread] $$what: exit $$t once trimmed, want 86"; exit 1; }; \
		echo "[overread] $$what: invisible in the slack, reported once trimmed"; \
	done
	@rm -rf $(OVER)

clean:
	rm -f pngc pngc-asan
	rm -rf t/tmp

.PHONY: test mutants test-asan overread clean
