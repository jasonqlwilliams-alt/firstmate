#!/usr/bin/env bash
# Build an inert foreground or background process with a real executable name.
# Compiling directly to that name works with multicall sleep on PATH and keeps
# the native executable usable on macOS. The optional argument is seconds.
fm_test_make_sleeping_process() {  # <executable>
  local compiler
  compiler=$(command -v cc || command -v gcc) || {
    printf 'building the sleeping process fixture requires cc or gcc\n' >&2
    return 1
  }
  "$compiler" -x c -o "$1" - <<'C'
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    unsigned int remaining = argc > 1 ? (unsigned int)strtoul(argv[1], NULL, 10) : 900;
    while (remaining > 0)
        remaining = sleep(remaining);
    return 0;
}
C
}
