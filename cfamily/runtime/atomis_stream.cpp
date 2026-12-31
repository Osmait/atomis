// Atomis session runtime for C++: what needs the streams of the library.
// Compiled once for a session, like `atomis_runtime.c`, and linked after it.
#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <iostream>
#include <streambuf>

#include "atomis_runtime.hpp"

namespace __atomis {
namespace {

// The error number of the program, as it was before a value was shown.
struct KeepErrno {
	const int number = errno;
	~KeepErrno() { errno = number; }
};

// Keeps what fits and refuses the rest: a container streamed whole would be
// built in full on each hit to keep 512 bytes of it. A few more than those,
// so that a cut is seen. A refused write sets badbit.
class bounded_buffer : public std::streambuf {
public:
	bounded_buffer() { setp(data, data + sizeof data); }
	const char *text() const { return data; }
	std::size_t length() const { return std::size_t(pptr() - pbase()); }

protected:
	int_type overflow(int_type) override { return traits_type::eof(); }

private:
	char data[2 * __ATOMIS_MAX_PREVIEW];
};

// Markers go through C stdio, which `start` unbuffers. After
// `std::ios::sync_with_stdio(false)` std::cout keeps its own buffer, so the
// text a marker follows would arrive after it; flushing first keeps the order
// in both modes (printf output is already out by then).
//
// The flush must add nothing the program did not do before: no exception
// (a stream with `exceptions(badbit)` whose sync fails keeps its badbit),
// and no recursion (a custom streambuf whose sync() calls printf, which
// is instrumented, would flush again from inside its own flush).
void flush_quietly(int fd) {
	static thread_local bool flushing = false;
	if (flushing) return;
	flushing = true;
	const KeepErrno keep;
	try {
		(fd == 1 ? std::cout : std::cerr).flush();
	} catch (...) {
	}
	flushing = false;
}

} // namespace

void copy(preview &into, const char *text, __atomis_size length) {
	const __atomis_size end = __atomis_text_end(text, length, __ATOMIS_MAX_PREVIEW);
	for (__atomis_size at = 0; at < end; ++at) into.text[at] = text[at];
	into.length = int(end);
	if (end < length) {
		for (const char *mark = "…"; *mark != '\0'; ++mark) into.text[into.length++] = *mark;
		into.cut = 1;
	}
	into.text[into.length] = '\0';
}

void copy_view(preview &into, const char *text, __atomis_size length) {
	char kept[__ATOMIS_MAX_PREVIEW + 1];
	if (length > sizeof kept) length = sizeof kept;
	if (__atomis_text_copy(kept, text, length)) copy(into, kept, length);
	else into.length = __atomis_text_pointer(into.text, text);
}

bool add(preview &into, const char *text, __atomis_size length) {
	const __atomis_size room = __ATOMIS_MAX_PREVIEW - 8 - __atomis_size(into.length);
	// Half of a number is another number.
	if (length > room && length < 64) return false;
	const __atomis_size end = __atomis_text_end(text, length, room);
	for (__atomis_size at = 0; at < end; ++at) into.text[into.length++] = text[at];
	into.text[into.length] = '\0';
	return end == length;
}

void add_cut(preview &into) {
	for (const char *mark = "…}"; *mark != '\0'; ++mark) into.text[into.length++] = *mark;
	into.text[into.length] = '\0';
	into.cut = 1;
}

void stream(preview &into, void (*write)(std::ostream &, const void *), const void *value) {
	const KeepErrno keep;
	bounded_buffer buffer;
	std::ostream out(&buffer);
	// What the program's `operator<<` hits is not something it did, and what
	// it throws is not for the code around the value.
	++__atomis_looking;
	try {
		write(out, value);
	} catch (...) {
	}
	--__atomis_looking;
	copy(into, buffer.text(), buffer.length());
}

void log(int fd, int file_id, int line, int col) {
	flush_quietly(fd);
	__atomis_mark(fd, file_id, line, col, 0, 0, nullptr, nullptr);
}

void log_loop(int fd, int file_id, int line, int col, int loop_line, int loop_col,
              const char *variable, const char *value) {
	flush_quietly(fd);
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, value);
}

void log_held(int fd, int file_id, int line, int col, int loop_line, int loop_col,
              const char *variable, const char *value) {
	__atomis_mark(fd, file_id, line, col, loop_line, loop_col, variable, value);
	__atomis_release(fd);
}

} // namespace __atomis

int __atomis_printf_held(const char *format, ...) {
	__atomis::flush_quietly(1);
	__atomis_hold(1);
	va_list args;
	va_start(args, format);
	const int written = std::vfprintf(stdout, format, args);
	va_end(args);
	return written;
}

int __atomis_puts_held(const char *text) {
	__atomis::flush_quietly(1);
	__atomis_hold(1);
	return std::fprintf(stdout, "%s\n", text);
}

int __atomis_fprintf_held(void *stream, const char *format, ...) {
	const int fd = stream == stderr ? 2 : 1;
	__atomis::flush_quietly(fd);
	__atomis_hold(fd);
	va_list args;
	va_start(args, format);
	const int written = std::vfprintf(static_cast<std::FILE *>(stream), format, args);
	va_end(args);
	return written;
}
