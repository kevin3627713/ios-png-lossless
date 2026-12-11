# Google Zopfli (vendored subset)

Original sources: <https://github.com/google/zopfli/tree/bd64b2f0553d4f1ef4e6627647c5d9fc8c71ffc0/src/zopfli>
(tag `zopfli-1.0.3`, commit `bd64b2f0553d4f1ef4e6627647c5d9fc8c71ffc0`).

Copyright 2013 Google Inc. and contributors. Apache 2.0; see LICENSE.
The command line tools, gzip container, and PNG re-encoder are not
included. One local portability patch in `lz77.c` replaces unaligned,
type-punned reads with bounded byte comparison and avoids forming an
out-of-range pointer for short images. Other C and header files are
unmodified. The app verifies the compressor's zlib output against the
original sample bytes and preserves PNG non-IDAT chunks itself.
