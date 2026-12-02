#pragma once
#include <stddef.h>

#define DL_NEED_MORE ((size_t)-1)

// Where to insert the shim script: right after <head ...>, else after <!doctype>/<html>.
// Returns DL_NEED_MORE if more data should be buffered first.
size_t dl_insertion_point(const unsigned char *b, size_t n, int final);

// How many bytes can be emitted now without splitting a tag (so integrity stripping never
// sees half an attribute). Holds back from the last unterminated '<'.
size_t dl_safe_cut(const unsigned char *b, size_t n, int final);

// Copies `in` to `out` (capacity >= n) with integrity="..." attributes removed from tags.
// Returns bytes written; adds the number of removed attributes to *stripped.
size_t dl_strip_integrity(const unsigned char *in, size_t n, unsigned char *out, size_t *stripped);
