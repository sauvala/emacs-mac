#!/bin/sh
# Test src/macscrollwait.h without a working Emacs executable.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/emacs-scroll-wait-test.XXXXXX")
trap 'rm -rf "$build"' EXIT HUP INT TERM
"${CC:-cc}" -std=c11 -Wall -Wextra -O1 -g -fsanitize=address,undefined \
  -I"$root/src" "$root/test/manual/scroll-wait/scroll-wait-tests.c" \
  -o "$build/scroll-wait-tests"
"$build/scroll-wait-tests"
