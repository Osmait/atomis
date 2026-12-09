/* Atomis session runtime for C. Injected with `-include` when compiling the
 * generated mirror, so user sources never change. Probe values flow as
 * NDJSON on fd 3; log markers ride the same stdio streams printf uses. The
 * `_Generic` dispatch selects a function designator, so unselected branches
 * never type-check their arguments and struct values fall back safely. */
#ifndef ATOMIS_RUNTIME_H
#define ATOMIS_RUNTIME_H

#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define __ATOMIS_MAX_PREVIEW 512

static void __atomis_unbuffer(void) __attribute__((constructor));
static void __atomis_unbuffer(void) {
	setvbuf(stdout, NULL, _IONBF, 0);
	setvbuf(stderr, NULL, _IONBF, 0);
}

static void __atomis_json_escape(char *out, size_t cap, const char *in) {
	size_t used = 0;
	for (const unsigned char *p = (const unsigned char *)in; *p; p++) {
		if (used + 8 >= cap) break;
		switch (*p) {
		case '"': out[used++] = '\\'; out[used++] = '"'; break;
		case '\\': out[used++] = '\\'; out[used++] = '\\'; break;
		case '\n': out[used++] = '\\'; out[used++] = 'n'; break;
		case '\r': out[used++] = '\\'; out[used++] = 'r'; break;
		case '\t': out[used++] = '\\'; out[used++] = 't'; break;
		default:
			if (*p < 0x20)
				used += (size_t)snprintf(out + used, cap - used, "\\u%04x", *p);
			else out[used++] = (char)*p;
		}
	}
	out[used] = '\0';
}

/* The editor orders probes by sequence, so every translation unit of a
 * multi-file program must count on the same variable: this header is
 * included into each `.c`, and a weak definition lets the linker keep one.
 * Threads probing at once share it too, so it only moves atomically. */
__attribute__((weak)) int __atomis_sequence = 0;

/* A probe in a hot loop must stop costing the program anything once nobody
 * will see it: the editor shows the first values of each probe, and the
 * server keeps a bounded number per run. Past either bound a probe returns
 * before formatting anything. The run-wide count is shared like the
 * sequence. */
#define __ATOMIS_MAX_HITS_PER_PROBE 100
#define __ATOMIS_MAX_RECORDS 10000
#define __ATOMIS_PROBE_SLOTS 4096
__attribute__((weak)) int __atomis_records = 0;

/* Whether this hit of probe `id` is still sent. Each probe site passes its
 * own string literal, so the literal's address names the site: a lock-free
 * table (atomics only, safe from threads and signal handlers alike) finds
 * its counter without reading the string. */
static int __atomis_admit(const char *id) {
	static const char *ids[__ATOMIS_PROBE_SLOTS];
	static int hits[__ATOMIS_PROBE_SLOTS];
	if (__atomic_load_n(&__atomis_records, __ATOMIC_RELAXED) >= __ATOMIS_MAX_RECORDS)
		return 0;
	unsigned long long start =
		((unsigned long long)(__UINTPTR_TYPE__)id * 0x9E3779B97F4A7C15ull) >> 52;
	for (unsigned step = 0; step < __ATOMIS_PROBE_SLOTS; step++) {
		unsigned slot = (unsigned)(start + step) & (__ATOMIS_PROBE_SLOTS - 1);
		const char *owner = __atomic_load_n(&ids[slot], __ATOMIC_ACQUIRE);
		if (owner == NULL) {
			const char *expected = NULL;
			owner = __atomic_compare_exchange_n(&ids[slot], &expected, id, 0,
				__ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ? id : expected;
		}
		if (owner != id) continue;
		if (__atomic_load_n(&hits[slot], __ATOMIC_RELAXED) >= __ATOMIS_MAX_HITS_PER_PROBE ||
		    __atomic_fetch_add(&hits[slot], 1, __ATOMIC_RELAXED) >= __ATOMIS_MAX_HITS_PER_PROBE)
			return 0;
		break;
	}
	/* (A full table leaves only the run-wide bound.) */
	return __atomic_fetch_add(&__atomis_records, 1, __ATOMIC_RELAXED) < __ATOMIS_MAX_RECORDS;
}

/* size/align describe the declared type at the probe site (the macro passes
 * sizeof/_Alignof before _Generic widens the value); bits > 0 marks integer
 * probes so the editor can re-format them in hex/bin/oct. */
static void __atomis_emit(const char *id, int line, int col, const char *name,
                           const char *type, const char *preview,
                           int size, int align, int bits) {
	char escaped[__ATOMIS_MAX_PREVIEW * 2];
	char record[__ATOMIS_MAX_PREVIEW * 2 + 256];
	char layout[96];
	__atomis_json_escape(escaped, sizeof escaped, preview);
	layout[0] = '\0';
	if (size > 0) {
		int used = snprintf(layout, sizeof layout,
			",\"sizeBytes\":%d,\"alignBytes\":%d", size, align);
		if (bits > 0 && used > 0)
			snprintf(layout + used, sizeof layout - (size_t)used,
				",\"bits\":%d", bits);
	}
	int n = snprintf(record, sizeof record,
		"{\"protocolVersion\":1,\"kind\":\"probe_value\",\"probeId\":\"%s\","
		"\"name\":\"%s\",\"line\":%d,\"column\":%d,\"typeName\":\"%s\","
		"\"preview\":\"%s\"%s,\"truncated\":false,\"sequence\":%d}\n",
		id, name, line, col, type, escaped, layout,
		__atomic_fetch_add(&__atomis_sequence, 1, __ATOMIC_RELAXED));
	if (n > 0) {
		ssize_t written = write(3, record, (size_t)n);
		(void)written;
	}
}

static void __atomis_probe_long(const char *id, int line, int col,
                                 const char *name, const char *type,
                                 int size, int align, long value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%ld", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, size * 8);
}

static void __atomis_probe_ulong(const char *id, int line, int col,
                                  const char *name, const char *type,
                                  int size, int align, unsigned long value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%lu", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, size * 8);
}

static void __atomis_probe_double(const char *id, int line, int col,
                                   const char *name, const char *type,
                                   int size, int align, double value) {
	char preview[48];
	snprintf(preview, sizeof preview, "%g", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

static void __atomis_probe_str(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, const char *value) {
	char preview[__ATOMIS_MAX_PREVIEW];
	if (value == NULL) {
		__atomis_emit(id, line, col, name, type, "NULL", size, align, 0);
		return;
	}
	snprintf(preview, sizeof preview, "\"%.500s\"", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

/* A plain `char` array holds text, but nothing promises a NUL inside it:
 * the precision bounds the read to the declared length, and an earlier NUL
 * still ends the text. */
static void __atomis_probe_char_array(const char *id, int line, int col,
                                       const char *name, const char *type,
                                       int size, int align, const char *value) {
	char preview[__ATOMIS_MAX_PREVIEW];
	snprintf(preview, sizeof preview, "\"%.*s\"", size < 500 ? size : 500, value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

/* The instrumenter only emits this for `char[N]` and passes the declared
 * type; sizeof still sees the whole array. */
#define __atomis_probe_chars(id, line, col, name, type, v) \
	(__atomis_admit(id) ? __atomis_probe_char_array(id, line, col, name, type, \
		(int)sizeof(v), (int)_Alignof(__typeof__(v)), (v)) : (void)0)

static void __atomis_probe_ptr(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, const void *value) {
	char preview[32];
	snprintf(preview, sizeof preview, "%p", value);
	__atomis_emit(id, line, col, name, type, preview, size, align, 0);
}

static void __atomis_probe_any(const char *id, int line, int col,
                                const char *name, const char *type,
                                int size, int align, ...) {
	__atomis_emit(id, line, col, name, "?", "<no preview>", size, align, 0);
	(void)type;
}

/* One array element, widened the way the scalar probes widen them. */
static void __atomis_fmt_long(char *out, size_t cap, long value) {
	snprintf(out, cap, "%ld", value);
}
static void __atomis_fmt_ulong(char *out, size_t cap, unsigned long value) {
	snprintf(out, cap, "%lu", value);
}
static void __atomis_fmt_double(char *out, size_t cap, double value) {
	snprintf(out, cap, "%g", value);
}

/* Appends one element to "{a, b"; false once the preview is full, leaving
 * room for the ", …}" that says so. */
static int __atomis_append_element(char *out, size_t *used, const char *item) {
	size_t length = strlen(item);
	if (*used + 2 + length + sizeof ", …}" >= __ATOMIS_MAX_PREVIEW) return 0;
	if (*used > 1) {
		out[(*used)++] = ',';
		out[(*used)++] = ' ';
	}
	memcpy(out + *used, item, length);
	*used += length;
	out[*used] = '\0';
	return 1;
}

static void __atomis_close_array(char *out, size_t used, int complete) {
	strcpy(out + used, complete ? "}" : used > 1 ? ", …}" : "…}");
}

/* A fixed-size array of numbers, which `_Generic` would see as a bare
 * pointer. The instrumenter only emits this for such arrays and passes the
 * declared type, which the value no longer carries; sizeof still sees the
 * whole array, so the count is the declared one. */
#define __atomis_probe_array(id, line, col, name, type, v) do { \
	if (!__atomis_admit(id)) break; \
	char __atomis_preview[__ATOMIS_MAX_PREVIEW] = "{"; \
	size_t __atomis_used = 1; \
	int __atomis_complete = 1; \
	for (size_t __atomis_i = 0; __atomis_i < sizeof(v) / sizeof((v)[0]); __atomis_i++) { \
		char __atomis_item[64]; \
		_Generic((v)[0], \
			float: __atomis_fmt_double, double: __atomis_fmt_double, \
			long double: __atomis_fmt_double, \
			unsigned char: __atomis_fmt_ulong, unsigned short: __atomis_fmt_ulong, \
			unsigned int: __atomis_fmt_ulong, unsigned long: __atomis_fmt_ulong, \
			unsigned long long: __atomis_fmt_ulong, \
			default: __atomis_fmt_long)(__atomis_item, sizeof __atomis_item, (v)[__atomis_i]); \
		if (!__atomis_append_element(__atomis_preview, &__atomis_used, __atomis_item)) { \
			__atomis_complete = 0; \
			break; \
		} \
	} \
	__atomis_close_array(__atomis_preview, __atomis_used, __atomis_complete); \
	__atomis_emit(id, line, col, name, type, __atomis_preview, (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), 0); \
} while (0)

#define __atomis_typename(v) _Generic((v), \
	_Bool: "bool", \
	char: "char", signed char: "signed char", \
	short: "short", int: "int", \
	long: "long", long long: "long long", \
	unsigned char: "unsigned char", unsigned short: "unsigned short", \
	unsigned int: "unsigned int", unsigned long: "unsigned long", \
	unsigned long long: "unsigned long long", \
	float: "float", double: "double", \
	char *: "char*", const char *: "char*", \
	void *: "void*", \
	default: "?")

#define __atomis_probe(id, line, col, name, v) (!__atomis_admit(id) ? (void)0 : \
	_Generic((v), \
	_Bool: __atomis_probe_long, \
	char: __atomis_probe_long, signed char: __atomis_probe_long, \
	short: __atomis_probe_long, int: __atomis_probe_long, \
	long: __atomis_probe_long, long long: __atomis_probe_long, \
	unsigned char: __atomis_probe_ulong, unsigned short: __atomis_probe_ulong, \
	unsigned int: __atomis_probe_ulong, unsigned long: __atomis_probe_ulong, \
	unsigned long long: __atomis_probe_ulong, \
	float: __atomis_probe_double, double: __atomis_probe_double, \
	char *: __atomis_probe_str, const char *: __atomis_probe_str, \
	void *: __atomis_probe_ptr, \
	default: __atomis_probe_any)(id, line, col, name, \
		__atomis_typename(v), (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), (v)))

static void __atomis_log(int fd, int file_id, int line, int col) {
	fprintf(fd == 1 ? stdout : stderr, "\x1e" "ATOMIS_LOG:%d:%d:%d\x1f",
	        file_id, line, col);
}

static void __atomis_log_loop_long(int fd, int file_id, int line, int col,
                                    int loop_line, int loop_col,
                                    const char *variable, long value) {
	fprintf(fd == 1 ? stdout : stderr,
	        "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:%ld\x1f",
	        file_id, line, col, loop_line, loop_col, variable, value);
}

static void __atomis_log_loop_any(int fd, int file_id, int line, int col,
                                   int loop_line, int loop_col,
                                   const char *variable, ...) {
	fprintf(fd == 1 ? stdout : stderr,
	        "\x1e" "ATOMIS_LOG:%d:%d:%d:%d:%d:%s:?\x1f",
	        file_id, line, col, loop_line, loop_col, variable);
}

#define __atomis_log_loop(fd, file_id, line, col, lline, lcol, var, v) \
	_Generic((v), \
		_Bool: __atomis_log_loop_long, char: __atomis_log_loop_long, \
		short: __atomis_log_loop_long, int: __atomis_log_loop_long, \
		long: __atomis_log_loop_long, long long: __atomis_log_loop_long, \
		unsigned char: __atomis_log_loop_long, \
		unsigned short: __atomis_log_loop_long, \
		unsigned int: __atomis_log_loop_long, \
		unsigned long: __atomis_log_loop_long, \
		default: __atomis_log_loop_any)(fd, file_id, line, col, lline, lcol, var, (v))

#endif /* ATOMIS_RUNTIME_H */
