#include "dlhtml.h"
#include <ctype.h>
#include <string.h>

static int ci_at(const unsigned char *b, size_t n, size_t i, const char *s) {
	size_t k = strlen(s);
	if (i + k > n) return 0;
	for (size_t j = 0; j < k; j++)
		if (tolower(b[i + j]) != s[j]) return 0;
	return 1;
}

static int tag_at(const unsigned char *b, size_t n, size_t i, const char *name) {
	size_t k = strlen(name);
	return b[i] == '<' && ci_at(b, n, i + 1, name) && i + 1 + k < n &&
		(b[i + 1 + k] == '>' || isspace(b[i + 1 + k]) || b[i + 1 + k] == '/');
}

static size_t after_gt(const unsigned char *b, size_t n, size_t i) {
	for (; i < n; i++)
		if (b[i] == '>') return i + 1;
	return DL_NEED_MORE;
}

size_t dl_insertion_point(const unsigned char *b, size_t n, int final) {
	int body = 0;
	for (size_t i = 0; i < n; i++) {
		if (b[i] != '<') continue;
		if (tag_at(b, n, i, "head")) {
			size_t p = after_gt(b, n, i);
			return p == DL_NEED_MORE && final ? n : p;
		}
		if (tag_at(b, n, i, "body") || tag_at(b, n, i, "script")) { body = 1; break; }
	}
	if (!final && !body && n < 32768) return DL_NEED_MORE;
	size_t html = DL_NEED_MORE;
	for (size_t i = 0; i < n; i++) {
		if (b[i] != '<') continue;
		if (tag_at(b, n, i, "html")) { html = after_gt(b, n, i); break; }
		if (ci_at(b, n, i + 1, "!doctype")) {
			size_t p = after_gt(b, n, i);
			if (p != DL_NEED_MORE) html = p;
		}
	}
	return html == DL_NEED_MORE ? 0 : html;
}

size_t dl_safe_cut(const unsigned char *b, size_t n, int final) {
	if (final || !n) return n;
	size_t i = n;
	while (i > 0 && b[i - 1] != '<') i--;
	if (i == 0) return n;
	i--;
	for (size_t j = i; j < n; j++)
		if (b[j] == '>') return n;
	return n - i > 65536 ? n : i;
}

size_t dl_strip_integrity(const unsigned char *b, size_t n, unsigned char *out, size_t *stripped) {
	size_t o = 0, from = 0;
	int in_tag = 0;
	unsigned char q = 0;
	for (size_t i = 0; i < n; i++) {
		unsigned char c = b[i];
		if (!in_tag) {
			if (c == '<' && i + 1 < n && isalpha(b[i + 1])) in_tag = 1;
			continue;
		}
		if (q) { if (c == q) q = 0; continue; }
		if (c == '"' || c == '\'') { q = c; continue; }
		if (c == '>') { in_tag = 0; continue; }
		if (!isspace(c) || !ci_at(b, n, i + 1, "integrity")) continue;
		size_t j = i + 10;
		while (j < n && isspace(b[j])) j++;
		if (j >= n || b[j] != '=') continue;
		j++;
		while (j < n && isspace(b[j])) j++;
		if (j < n && (b[j] == '"' || b[j] == '\'')) {
			unsigned char qq = b[j++];
			while (j < n && b[j] != qq) j++;
			if (j < n) j++;
		} else {
			while (j < n && !isspace(b[j]) && b[j] != '>') j++;
		}
		memcpy(out + o, b + from, i - from);
		o += i - from;
		from = j;
		i = j - 1;
		if (stripped) (*stripped)++;
	}
	memcpy(out + o, b + from, n - from);
	return o + n - from;
}
