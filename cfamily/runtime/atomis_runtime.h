/* Atomis session runtime: what a program of C sees of it, and what the one
 * of C++ (`atomis_runtime.hpp`) is made on. It goes before the first line of
 * the generated mirror (`-include`), so user sources never change, and it is
 * only declarations: the code is in `atomis_runtime.c`, a file of its own.
 *
 * It includes nothing and every name in it begins with `__atomis`, which the
 * language keeps for its implementation: with <unistd.h> in here a program
 * could not have a `read` of its own, and its `#define _GNU_SOURCE` came too
 * late. */
#ifndef __ATOMIS_RUNTIME_H
#define __ATOMIS_RUNTIME_H

/* Names, for the program may do `#define int long long`. */
typedef __SIZE_TYPE__ __atomis_size;
typedef signed char __atomis_schar;
typedef unsigned char __atomis_uchar;
typedef short __atomis_short;
typedef unsigned short __atomis_ushort;
typedef int __atomis_int;
typedef unsigned __atomis_uint;
typedef long __atomis_long;
typedef unsigned long __atomis_ulong;
typedef long long __atomis_llong;
typedef unsigned long long __atomis_ullong;
typedef float __atomis_float;
typedef double __atomis_double;
typedef long double __atomis_ldouble;
typedef char __atomis_char;

/* The longest text of a value, with the mark of a cut one. */
#define __ATOMIS_MAX_PREVIEW 512
#define __ATOMIS_PREVIEW_ROOM (__ATOMIS_MAX_PREVIEW + 4)

#ifdef __cplusplus
extern "C" {
#endif

/* One value of one place. `id` and `name` are literals of the program, and
 * `type` too: `type_length` characters, or up to its NUL when that is -1.
 * size/align describe the declared type; bits > 0 marks integers, which the
 * editor can show in hex/bin/oct. */
#define __ATOMIS_SITE const char *id, int line, int col, const char *name, \
	const char *type, int type_length, int size, int align, int bits
void __atomis_put_signed(__ATOMIS_SITE, long long value);
void __atomis_put_unsigned(__ATOMIS_SITE, unsigned long long value);
void __atomis_put_double(__ATOMIS_SITE, double value);
void __atomis_put_text(__ATOMIS_SITE, const char *text, __atomis_size length, int cut);
/* The text behind a `char *`, quoted as in C, or its address. */
void __atomis_put_string(__ATOMIS_SITE, const void *value);
void __atomis_put_pointer(__ATOMIS_SITE, const void *value);
/* What cannot be shown: it takes any value and reads none. */
void __atomis_put_other(__ATOMIS_SITE, ...);
void __atomis_put_chars(__ATOMIS_SITE, const void *text);
void __atomis_put_array(__ATOMIS_SITE, const volatile void *items, int kind, int item_size);

/* The same as text, into `out` (__ATOMIS_PREVIEW_ROOM); they return its
 * length. `cut` is set to 1 when it is not the whole value. */
int __atomis_text_signed(char *out, long long value);
int __atomis_text_unsigned(char *out, unsigned long long value);
int __atomis_text_double(char *out, double value);
int __atomis_text_pointer(char *out, const void *value);
int __atomis_text_array(char *out, const volatile void *items, int kind, int item_size,
	int size, int *cut);
/* Copies bytes that may not be there; 0 when they are not. */
int __atomis_text_copy(char *out, const void *from, __atomis_size size);
/* -1 when what is there cannot be read, or is not text. */
int __atomis_text_string(char *out, const void *value, int *cut);
/* The end of the last whole character within `limit` bytes. */
__atomis_size __atomis_text_end(const char *text, __atomis_size length, __atomis_size limit);

/* While this is not 0 in a thread, the values that it hits are not taken:
 * code of the program that only runs because a value is being shown. */
extern __thread int __atomis_looking;

/* Takes and lets go of the lock of stdout (1) or stderr (2). */
void __atomis_hold(int fd);
void __atomis_release(int fd);
/* The mark of what was printed before it: `variable` and `value` are of its
 * loop, NULL without one. */
void __atomis_mark(int fd, int file_id, int line, int col, int loop_line, int loop_col,
	const char *variable, const char *value);

#ifdef __cplusplus
}
#endif

/* The kinds of the numbers in an array; 0 for what is no number. */
#define __ATOMIS_SIGNED 1
#define __ATOMIS_UNSIGNED 2
#define __ATOMIS_FLOATING 3

#ifndef __cplusplus

/* `_Generic` selects a function designator, and the value goes through a
 * second one: what has no preview is never read nor copied, however large
 * the struct is. */
#define __atomis_select(v, signed_, unsigned_, double_, string_, pointer_, other_) \
	_Generic((v), \
		_Bool: unsigned_, __atomis_char: signed_, \
		__atomis_schar: signed_, __atomis_short: signed_, __atomis_int: signed_, \
		__atomis_long: signed_, __atomis_llong: signed_, \
		__atomis_uchar: unsigned_, __atomis_ushort: unsigned_, \
		__atomis_uint: unsigned_, __atomis_ulong: unsigned_, \
		__atomis_ullong: unsigned_, \
		__atomis_float: double_, __atomis_double: double_, \
		__atomis_ldouble: double_, \
		__atomis_char *: string_, const __atomis_char *: string_, \
		void *: pointer_, const void *: pointer_, \
		default: other_)

#define __atomis_typename(v) _Generic((v), \
	_Bool: "bool", \
	__atomis_char: "char", __atomis_schar: "signed char", \
	__atomis_short: "short", __atomis_int: "int", \
	__atomis_long: "long", __atomis_llong: "long long", \
	__atomis_uchar: "unsigned char", __atomis_ushort: "unsigned short", \
	__atomis_uint: "unsigned int", __atomis_ulong: "unsigned long", \
	__atomis_ullong: "unsigned long long", \
	__atomis_float: "float", __atomis_double: "double", \
	__atomis_ldouble: "long double", \
	__atomis_char *: "char*", const __atomis_char *: "char*", \
	void *: "void*", const void *: "void*", \
	default: "?")

#define __atomis_bits(v) \
	((int)sizeof(v) * 8 * __atomis_select(v, 1, 1, 0, 0, 0, 0))

#define __atomis_probe(id, line, col, name, v) \
	__atomis_select(v, __atomis_put_signed, __atomis_put_unsigned, \
		__atomis_put_double, __atomis_put_string, __atomis_put_pointer, \
		__atomis_put_other)(id, line, col, name, __atomis_typename(v), -1, \
		(int)sizeof(v), (int)_Alignof(__typeof__(v)), __atomis_bits(v), \
		__atomis_select(v, (v), (v), (v), (v), (v), 0))

/* A plain `char` array holds text, but nothing promises a NUL inside it:
 * the read is bounded by the declared length, and an earlier NUL still ends
 * the text. The instrumenter only emits this for `char[N]` and passes the
 * declared type; sizeof still sees the whole array. */
#define __atomis_probe_chars(id, line, col, name, type, v) \
	__atomis_put_chars(id, line, col, name, type, -1, (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), 0, (v))

/* A fixed-size array, which `_Generic` would see as a bare pointer. The
 * instrumenter only emits this for such arrays and passes the declared
 * type, which the value no longer carries. What its items are is asked
 * here, for the instrumenter may only know the name of their type. */
#define __atomis_probe_array(id, line, col, name, type, v) \
	__atomis_put_array(id, line, col, name, type, -1, (int)sizeof(v), \
		(int)_Alignof(__typeof__(v)), 0, (v), \
		__atomis_select((v)[0], __ATOMIS_SIGNED, __ATOMIS_UNSIGNED, \
			__ATOMIS_FLOATING, 0, 0, 0), (int)sizeof((v)[0]))

void __atomis_log(int fd, int file_id, int line, int col);
#define __ATOMIS_LOOP int fd, int file_id, int line, int col, int loop_line, \
	int loop_col, const char *variable
void __atomis_loop_signed(__ATOMIS_LOOP, long long value);
void __atomis_loop_unsigned(__ATOMIS_LOOP, unsigned long long value);
void __atomis_loop_double(__ATOMIS_LOOP, double value);
void __atomis_loop_string(__ATOMIS_LOOP, const void *value);
void __atomis_loop_pointer(__ATOMIS_LOOP, const void *value);
void __atomis_loop_other(__ATOMIS_LOOP, ...);

#define __atomis_log_loop(fd, file_id, line, col, lline, lcol, var, v) \
	__atomis_select(v, __atomis_loop_signed, __atomis_loop_unsigned, \
		__atomis_loop_double, __atomis_loop_string, __atomis_loop_pointer, \
		__atomis_loop_other)(fd, file_id, line, col, lline, lcol, var, \
		__atomis_select(v, (v), (v), (v), (v), (v), 0))

/* Prints a thread may share with others. An instrumented statement that is
 * exactly `printf(…)`, `puts(…)` or `fprintf(stdout|stderr, …)` becomes
 * `__atomis_printf_held(…), __atomis_log_held(…)`: the print takes the
 * stream's lock and returns still holding it, and the marker is written
 * under the same lock before it is released, so another thread's line can
 * never land between a line and its marker. The FILE lock is recursive, so
 * the print itself and the marker take it again freely. Arguments are all
 * evaluated before the call; only the loop variable a loop marker reads
 * runs between the two, as it did before. The stream is a `void *` here
 * because FILE is a name of <stdio.h>. */
int __atomis_printf_held(const char *format, ...)
	__attribute__((__format__(__printf__, 1, 2)));
int __atomis_puts_held(const char *text);
int __atomis_fprintf_held(void *stream, const char *format, ...)
	__attribute__((__format__(__printf__, 2, 3)));

#define __atomis_log_held(fd, file_id, line, col) \
	(__atomis_log(fd, file_id, line, col), __atomis_release(fd))
#define __atomis_log_loop_held(fd, file_id, line, col, lline, lcol, var, v) \
	(__atomis_log_loop(fd, file_id, line, col, lline, lcol, var, v), \
		__atomis_release(fd))

#endif /* !__cplusplus */

#endif /* __ATOMIS_RUNTIME_H */
