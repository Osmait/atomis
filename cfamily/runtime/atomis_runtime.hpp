// Atomis session runtime: what a program of C++ sees of it. It goes before
// the first line of the generated mirror (`-include`), and like the one of C
// it is only what has to be there: the templates that look at a type of the
// program. The code is in `atomis_runtime.c` and `atomis_stream.cpp`.
//
// The only header is <iosfwd>, which says that `std::ostream` exists: with
// <algorithm> in here, `using namespace std; int count;` had two `count`s.
// Everything else is `__atomis`, a name that is not the program's to use.
#pragma once

#include <iosfwd>

#include "atomis_runtime.h"

namespace __atomis {

// The text of a value.
struct preview {
	char text[__ATOMIS_PREVIEW_ROOM];
	// Less than 0 when there is nothing to show.
	int length = 0;
	int cut = 0;
};

// Runs `write`, which streams `value`, into a preview. It keeps the first
// characters and refuses the rest, so the rest of a long value's
// `operator<<` calls return at once.
void stream(preview &into, void (*write)(std::ostream &, const void *), const void *value);
// `text`, cut at the length of a preview.
void copy(preview &into, const char *text, __atomis_size length);
// The same for text that may not be there any more.
void copy_view(preview &into, const char *text, __atomis_size length);
// Adds to a text, with room left for its end; false once it is full.
bool add(preview &into, const char *text, __atomis_size length);
// The end of a list that is full.
void add_cut(preview &into);
void log(int fd, int file_id, int line, int col);
void log_loop(int fd, int file_id, int line, int col, int loop_line, int loop_col,
              const char *variable, const char *value);
void log_held(int fd, int file_id, int line, int col, int loop_line, int loop_col,
              const char *variable, const char *value);

template <class T> struct plain_of { using type = T; };
template <class T> struct plain_of<const T> { using type = T; };
template <class T> struct plain_of<volatile T> { using type = T; };
template <class T> struct plain_of<const volatile T> { using type = T; };
template <class T> using plain = typename plain_of<T>::type;

template <class A, class B> constexpr bool same = __is_same(A, B);
template <class T>
constexpr bool is_char = same<T, char> || same<T, signed char> || same<T, unsigned char>;
template <class T> constexpr bool is_volatile = !same<T, const plain<T>> && !same<T, plain<T>>;
// Up to 8 bytes: an `__int128` has a way of its own.
template <class T> constexpr bool is_integer = __is_integral(T) && sizeof(T) <= 8;
template <class T, bool = __is_integral(T)> constexpr bool is_signed = false;
template <class T> constexpr bool is_signed<T, true> = T(-1) < T(0);

template <class T> struct pointer { static constexpr bool is = false; };
template <class T> struct pointer<T *> { static constexpr bool is = true; using to = T; };
template <class T> struct array { static constexpr bool is = false; };
template <class T, __atomis_size N> struct array<T[N]> {
	static constexpr bool is = true;
	using item = T;
};

struct type_text {
	const char *text;
	int length;
};
// The `T = …]` that ends the name of this function.
template <class T> constexpr type_text type_name() {
	const char *all = __PRETTY_FUNCTION__;
	int start = 0, end = 0;
	while (!(all[start] == 'T' && all[start + 1] == ' ' && all[start + 2] == '=')) ++start;
	start += 4;
	for (end = start; all[end + 1] != '\0';) ++end;
	return {all + start, end - start};
}

// In a namespace without a name: what a value can do depends on what the
// file includes (without <ostream> nothing can be streamed), so each file
// of the program keeps its own copy of these.
namespace {

template <class T> void write(std::ostream &out, const void *value) {
	out << *static_cast<const T *>(value);
}

// A pointer is shown as its text or its address, and never streamed: `<<`
// reads a `char *` to its NUL, takes the characters out of a `streambuf *`
// for the program to miss, and one of the program's own may follow a
// pointer that the program knows not to follow yet.
template <class T> void show_pointer(preview &into, T *value) {
	if constexpr (is_char<plain<T>> && !is_volatile<T>) {
		if (value == nullptr) return copy(into, "nullptr", 7);
		into.length = __atomis_text_string(into.text, value, &into.cut);
		if (into.length >= 0) return;
	}
	if constexpr (__is_function(T))
		into.length = __atomis_text_pointer(into.text, reinterpret_cast<const void *>(value));
	else
		into.length = __atomis_text_pointer(
		    into.text, const_cast<const void *>(static_cast<const volatile void *>(value)));
}

template <class T> constexpr bool name_begins(const char *with) {
	const type_text name = type_name<T>();
	int at = 0;
	while (with[at] != '\0' && at < name.length && name.text[at] == with[at]) ++at;
	return with[at] == '\0';
}

// A class of the library. Its values are shown from here: an `operator<<`
// that the program has for `std::vector<T>` may not compile for the `T` of
// this one, and nobody asked for it.
template <class T> constexpr bool is_std = __is_class(T) && name_begins<T>("std::");

// Text that knows its length: std::string and std::string_view.
template <class T>
concept text_like = requires(const T &value) {
	typename T::traits_type;
	static_cast<const char *>(value.data());
	static_cast<__atomis_size>(value.size());
};

// One that has its items for itself: a `std::span` may outlive them.
template <class T>
concept container = is_std<T> && !text_like<T> && requires(const T &value) {
	typename T::value_type;
	value.begin();
	value.end();
	value.size();
} && (requires { typename T::allocator_type; } ||
      requires(T &value, const typename T::value_type &item) { value.fill(item); });

template <class T>
concept pair_like = is_std<T> && requires(const T &value) {
	value.first;
	value.second;
};

template <class T> constexpr bool is_optional = is_std<T> && name_begins<T>("std::optional<");

// Whether an item of a container has a text that no code of the program
// makes.
template <class T> constexpr bool is_item() {
	using U = plain<T>;
	if constexpr (__is_integral(U) || __is_floating_point(U) || __is_enum(U)) return true;
	else if constexpr (!is_std<U>) return false;
	else if constexpr (text_like<U>) return requires(const U &value) { value.capacity(); };
	else if constexpr (container<U>) return is_item<typename U::value_type>();
	else if constexpr (pair_like<U>)
		return is_item<decltype(U::first)>() && is_item<decltype(U::second)>();
	else if constexpr (is_optional<U>) return is_item<typename U::value_type>();
	else return false;
}

// What a smart pointer streams is the pointer that it holds.
template <class T>
concept smart_pointer = requires(const T &value) {
	typename T::element_type;
	requires pointer<decltype(value.get())>::is;
};

// Whether showing a value runs code of the program: its `operator<<`.
template <class T> constexpr bool is_streamed() {
	using U = plain<T>;
	if constexpr (__is_integral(U) || __is_floating_point(U) || pointer<U>::is ||
	              array<T>::is || text_like<U> || smart_pointer<U>)
		return false;
	else if constexpr (is_std<U> && !name_begins<U>("std::complex<") &&
	                   !name_begins<U>("std::bitset<") && !name_begins<U>("std::filesystem::"))
		return false;
	else return requires(std::ostream &out, const T &value) { out << value; };
}

template <class T> void show(preview &into, const T &value, bool owned = false);

template <class T> bool add_item(preview &into, const T &value) {
	using U = plain<T>;
	if constexpr (container<U>) {
		if (!add(into, "{", 1)) return false;
		bool first = true;
		for (const auto &item : value) {
			if (!first && !add(into, ", ", 2)) return false;
			first = false;
			if (!add_item<typename U::value_type>(into, item)) return false;
		}
		return add(into, "}", 1);
	} else if constexpr (pair_like<U>)
		return add(into, "{", 1) && add_item(into, value.first) && add(into, ", ", 2) &&
		       add_item(into, value.second) && add(into, "}", 1);
	else if constexpr (is_optional<U>)
		return value.has_value() ? add_item(into, *value) : add(into, "nullopt", 7);
	else if constexpr (text_like<U>)
		return add(into, "\"", 1) && add(into, value.data(), value.size()) &&
		       add(into, "\"", 1);
	else {
		preview item;
		show(item, value);
		return add(into, item.text, __atomis_size(item.length));
	}
}

// `owned` is for the variable that is the value, and not a reference to
// it: what a reference names may be another thread's to change, and then
// there is no going over its items.
template <class T> void show(preview &into, const T &value, bool owned) {
	using U = plain<T>;
	if constexpr (is_integer<U>) {
		if constexpr (is_signed<U>) into.length = __atomis_text_signed(into.text, value);
		else into.length = __atomis_text_unsigned(into.text, value);
	} else if constexpr (__is_integral(U)) {
		// Wider than what there is a function for: by its digits.
		char digits[48];
		int at = sizeof digits;
		U left = value;
		do {
			const int digit = int(left % 10);
			digits[--at] = char('0' + (digit < 0 ? -digit : digit));
		} while ((left /= 10) != 0);
		if (value < 0) digits[--at] = '-';
		copy(into, digits + at, sizeof digits - at);
	} else if constexpr (__is_floating_point(U))
		into.length = __atomis_text_double(into.text, double(value));
	else if constexpr (pointer<U>::is) show_pointer(into, static_cast<U>(value));
	else if constexpr (array<T>::is) {
		using item = typename array<T>::item;
		// A char array would decay to a C string, and nothing promises a NUL
		// inside it: its text stops at the first NUL or at its declared
		// length. One that is volatile is not text to read.
		if constexpr (is_char<plain<item>> && !is_volatile<item>) {
			const char *text = reinterpret_cast<const char *>(value);
			__atomis_size length = 0;
			while (length < sizeof value && text[length] != '\0') ++length;
			copy(into, text, length);
		} else if constexpr (is_integer<plain<item>> || __is_floating_point(plain<item>)) {
			constexpr int kind = __is_floating_point(plain<item>) ? __ATOMIS_FLOATING
			                     : is_signed<plain<item>>         ? __ATOMIS_SIGNED
			                                                      : __ATOMIS_UNSIGNED;
			into.length = __atomis_text_array(into.text, value, kind, sizeof(item),
			                                  sizeof value, &into.cut);
		} else show_pointer(into, &value[0]);
	} else if constexpr (is_streamed<T>())
		stream(into, write<T>, __builtin_addressof(value));
	else if constexpr (text_like<U> && !is_volatile<T>) {
		if constexpr (requires { value.capacity(); }) copy(into, value.data(), value.size());
		else copy_view(into, value.data(), value.size());
	} else if constexpr (smart_pointer<U> && !is_volatile<T>)
		show_pointer(into, value.get());
	else if constexpr (is_std<U> && !is_volatile<T>) {
		if constexpr (is_item<U>())
			if (owned) {
				if (!add_item(into, value)) add_cut(into);
				return;
			}
		if constexpr (container<U>) {
			add(into, "<", 1);
			add_item(into, value.size());
			add(into, " items>", 7);
		} else if constexpr (requires { value.load(); }) show(into, value.load());
		else into.length = -1;
	}
	else if constexpr (requires { +value; } && __is_enum(U))
		into.length = __atomis_text_signed(into.text, (long long)+value);
	else copy(into, "<no operator<<>", 15);
}

template <class T>
void probe(const char *id, int line, int col, const char *name, const T &value, bool owned) {
	using U = plain<T>;
	static constexpr type_text type = type_name<T>();
	constexpr int size = int(sizeof(T)), align = int(alignof(T));
	// A number is made text only when it is sent.
	if constexpr (is_integer<U> && is_signed<U>)
		__atomis_put_signed(id, line, col, name, type.text, type.length, size, align,
		                    size * 8, value);
	else if constexpr (is_integer<U>)
		__atomis_put_unsigned(id, line, col, name, type.text, type.length, size, align,
		                      size * 8, value);
	else if constexpr (__is_floating_point(U))
		__atomis_put_double(id, line, col, name, type.text, type.length, size, align, 0,
		                    double(value));
	else {
		preview text;
		show(text, value, owned);
		// Nothing to say of a std::mutex.
		if (text.length < 0) return;
		__atomis_put_text(id, line, col, name, type.text, type.length, size, align,
		                  __is_integral(U) || __is_enum(U) ? size * 8 : 0, text.text,
		                  __atomis_size(text.length), text.cut);
	}
}

template <class T>
void loop(int fd, int file_id, int line, int col, int loop_line, int loop_col,
          const char *variable, const T &value) {
	preview text;
	show(text, value);
	log_loop(fd, file_id, line, col, loop_line, loop_col, variable,
	         text.length < 0 ? "?" : text.text);
}

// The program's own operator<< must not run under the lock: it could wait
// for another thread that is waiting for the stream. Such a value gives the
// lock up first and is marked as before, after the print; only its line may
// then be split from its marker by another thread's.
template <class T>
void loop_held(int fd, int file_id, int line, int col, int loop_line, int loop_col,
               const char *variable, const T &value) {
	if constexpr (is_streamed<T>()) {
		__atomis_release(fd);
		loop(fd, file_id, line, col, loop_line, loop_col, variable, value);
	} else {
		preview text;
		show(text, value);
		log_held(fd, file_id, line, col, loop_line, loop_col, variable,
		         text.length < 0 ? "?" : text.text);
	}
}

} // namespace
} // namespace __atomis

// What the instrumenter puts in a program is constexpr, and does nothing
// while the compiler evaluates it: a lambda is constexpr without saying so,
// and one with a value inside must still be good for a `constexpr`
// variable, a `static_assert` or the size of an array.
template <class T>
static constexpr void __atomis_probe(const char *id, int line, int col, const char *name,
                                     const T &value) {
	if (!__builtin_is_constant_evaluated()) __atomis::probe(id, line, col, name, value, true);
}

// The same for a variable that is a reference.
template <class T>
static constexpr void __atomis_probe_ref(const char *id, int line, int col, const char *name,
                                         const T &value) {
	if (!__builtin_is_constant_evaluated()) __atomis::probe(id, line, col, name, value, false);
}

constexpr void __atomis_log(int fd, int file_id, int line, int col) {
	if (!__builtin_is_constant_evaluated()) __atomis::log(fd, file_id, line, col);
}

template <class T>
static constexpr void __atomis_log_loop(int fd, int file_id, int line, int col, int loop_line,
                                        int loop_col, const char *variable, const T &value) {
	if (!__builtin_is_constant_evaluated())
		__atomis::loop(fd, file_id, line, col, loop_line, loop_col, variable, value);
}

// The prints that a thread may share with others: see `atomis_runtime.h`.
// Nothing of the program's runs while the lock is held: the buffer of
// std::cout or std::cerr, which may be the program's, is flushed before the
// lock is taken.
//
// `std::cout << …` keeps the plain marker: the stream writes each `<<` on
// its own, so its lines interleave between threads with or without one.
int __atomis_printf_held(const char *format, ...) __attribute__((__format__(__printf__, 1, 2)));
int __atomis_puts_held(const char *text);
int __atomis_fprintf_held(void *stream, const char *format, ...)
    __attribute__((__format__(__printf__, 2, 3)));

constexpr void __atomis_log_held(int fd, int file_id, int line, int col) {
	if (!__builtin_is_constant_evaluated())
		__atomis::log_held(fd, file_id, line, col, 0, 0, nullptr, nullptr);
}

template <class T>
static constexpr void __atomis_log_loop_held(int fd, int file_id, int line, int col,
                                             int loop_line, int loop_col,
                                             const char *variable, const T &value) {
	if (!__builtin_is_constant_evaluated())
		__atomis::loop_held(fd, file_id, line, col, loop_line, loop_col, variable, value);
}
