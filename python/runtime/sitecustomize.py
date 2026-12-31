"""Atomis session runtime for Python.

Loaded automatically at interpreter startup because the generated mirror is
on PYTHONPATH, so the probe builtins exist before ANY user module executes —
the Python mirror of `node --import`. Probe values flow as NDJSON on fd 3;
log markers ride the same stream objects `print` uses so ordering is exact.
"""

import os
import sys

# The folder of the program is on the path before the standard library, so
# a `keyword.py` or a `json.py` of the program was imported here in the place
# of the one this file needs: it ran before the program did, and without what
# was missing in it the program had no probes and ended with a NameError.
_here = os.path.dirname(os.path.abspath(__file__))
_modules_before = set(sys.modules)
_path_before = sys.path[:]
sys.path[:] = [entry for entry in sys.path if os.path.abspath(entry) != _here]
try:
    import atexit
    import builtins
    import io
    import json
    import reprlib
    # _thread, not threading: importing threading at startup changes what a
    # program that monkey-patches it (gevent) sees.
    import _thread
    from time import monotonic as _monotonic
finally:
    sys.path[:] = _path_before


def _forget_shadowed_modules():
    """Takes the modules imported above that the program has a file for out
    of `sys.modules`: its own `import json` must find its own."""
    try:
        own = {entry.partition(".")[0] for entry in os.listdir(_here)}
    except OSError:
        return
    for name in set(sys.modules) - _modules_before:
        top = name.partition(".")[0]
        if top in own and top not in sys.builtin_module_names:
            del sys.modules[name]


_forget_shadowed_modules()

_MAX_PREVIEW = 512
_MARKER_START = "\x1e"
_MARKER_END = "\x1f"
_sequence = 0

# A probe in a hot loop must not send every hit: that was a record (JSON,
# a write, server work) per iteration, and the server cut the run off. Each
# probe sends its first hits as they happen; past those it keeps only its
# latest value, sent at most every _FLUSH_SECONDS while the program hits
# probes and once more at exit, so the editor ends on the last value with
# the true hit count. _MAX_RECORDS bounds what a run sends while it runs
# (a program with very many probes); the exit flush is one per probe.
_MAX_HITS_PER_PROBE = 100
_MAX_RECORDS = 10_000
_FLUSH_SECONDS = 0.1
_hits = {}
_records = 0
# probe id -> (hit, line, column, name, held, preview, truncated), the
# latest hit not yet sent: `held` is a copy of the value while `preview` is
# None, else its type name. A hit's value and number travel together.
_pending = {}
# probe id -> the highest hit written to fd 3, moved only under
# _send_lock: a record is checked against it where it is written, so a
# probe's records leave in hit order. A late snapshot of an older hit (a
# thread whose __repr__ was slow, or one of two flushes at once) used to
# be sent after a newer one, and the editor showed the older value.
_sent = {}
# Reentrant: a signal handler that probes runs on the thread holding it.
# Held for the check, the numbering and the write; never while user code
# (a __repr__) runs.
_send_lock = _thread.RLock()
_next_flush = 0.0
# What a hit past the first ones keeps, to be formatted when it is sent (most
# never are): numbers, texts that are not long, and the lists, tuples, dicts
# and sets of them, copied. Nothing can change a copy, and no __del__ or
# weakref can tell that what is in it lived a little longer. Anything else is
# formatted at the hit, because holding it would change when the program's
# own objects are freed (a __del__ that prints would print later, or never).
# By identity, never `in` a set: that hashes the value's class, and a
# metaclass with `__hash__ = None` raised in the middle of the program.
_NONE_TYPE = type(None)
_NOT_KEPT = object()
_MAX_KEPT_TEXT = 4096
_MAX_ITEMS = 64
_MAX_LEVEL = 4


def _keep(value, level=_MAX_LEVEL):
    """A copy whose preview is the one of the value, or _NOT_KEPT."""
    kind = type(value)
    if kind is int or kind is float or kind is bool or kind is _NONE_TYPE:
        return value
    if kind is str:
        return value if len(value) <= _MAX_KEPT_TEXT else _NOT_KEPT
    if level == 0:
        return _NOT_KEPT
    if kind is list or kind is tuple:
        # One more than is shown, which shows that there are more.
        kept = value[: _MAX_ITEMS + 1]
        changed = None
        for index, item in enumerate(kept):
            of = type(item)
            if of is int or of is float:
                continue
            copy = _keep(item, level - 1)
            if copy is _NOT_KEPT:
                return _NOT_KEPT
            if copy is not item:
                if changed is None:
                    changed = list(kept)
                changed[index] = copy
        return kept if changed is None else kind(changed)
    if kind is dict and len(value) <= _MAX_ITEMS:
        kept = value.copy()
        for key, item in kept.items():
            # A key is shared: a tuple is kept as it is, or not at all.
            of = type(key)
            if of is not int and _keep(key, level - 1) is not key:
                return _NOT_KEPT
            copy = _keep(item, level - 1)
            if copy is _NOT_KEPT:
                return _NOT_KEPT
            if copy is not item:
                # Another value of a key that is there: the dict can be
                # walked meanwhile.
                kept[key] = copy
        return kept
    if kind is set and len(value) <= _MAX_ITEMS:
        # Shown in order when they have one, else as the set walks them,
        # and a copy may walk them in another way.
        kept = value.copy()
        first = None
        for item in kept:
            of = type(item)
            if first is None:
                first = of
            if of is not first or of is not int and of is not str or _keep(item) is _NOT_KEPT:
                return _NOT_KEPT
        return kept
    return _NOT_KEPT


class _BoundedRepr(reprlib.Repr):
    """reprlib has no handler for bytes or bytearray, so its fallback built
    the full repr() of a 50 MB buffer before cutting it to 512 characters.
    These slice first, the way reprlib's own handler for str does."""

    def repr_bytes(self, value, level):
        # reprlib dispatches on the type's NAME: a user class called
        # `bytes` must not be sliced (its __getitem__ is user code).
        if type(value) is not bytes and type(value) is not bytearray:
            return self.repr_instance(value, level)
        return reprlib.Repr.repr_str(self, value, level)

    repr_bytearray = repr_bytes


# A bounded repr, not repr-then-truncate: a 100MB string or a hundred-million
# element list must not be materialized in full just to keep 512 characters —
# in a hot loop that is a stall or an OOM inside the user's own program.
_repr = _BoundedRepr()
_repr.maxstring = _MAX_PREVIEW
_repr.maxother = _MAX_PREVIEW
_repr.maxlist = _repr.maxtuple = _repr.maxset = _repr.maxfrozenset = _MAX_ITEMS
_repr.maxdict = _MAX_ITEMS
_repr.maxlevel = _MAX_LEVEL


def _truncate(preview):
    if len(preview) <= _MAX_PREVIEW:
        return preview, False
    return preview[:_MAX_PREVIEW] + "…", True


def _type_name(value):
    return type(value).__name__


def _preview_of(value):
    try:
        return _repr.repr(value)
    except Exception:  # noqa: BLE001 - user __repr__ may raise anything
        return "<preview unavailable>"


def _send(probe_id, line, column, name, type_name, preview, truncated, hits):
    with _send_lock:
        if _sent.get(probe_id, 0) >= hits:
            return
        _sent[probe_id] = hits
        _write_record(probe_id, line, column, name, type_name, preview, truncated, hits)


def _write_record(probe_id, line, column, name, type_name, preview, truncated, hits):
    global _sequence
    record = {
        "protocolVersion": 1,
        "kind": "probe_value",
        "probeId": probe_id,
        "name": name,
        "line": line,
        "column": column,
        "typeName": type_name,
        "preview": preview,
        "truncated": truncated,
        "hits": hits,
        "sequence": _sequence,
    }
    _sequence += 1
    try:
        # "replace" and a broad except: a preview with a lone surrogate (a
        # user __repr__ can return anything) must degrade, never raise back
        # into the program at the probe site.
        os.write(3, (json.dumps(record) + "\n").encode("utf-8", "replace"))
    except Exception:  # noqa: BLE001
        pass


def _probe(probe_id, line, column, name, value):
    global _records
    # Threads may race on these counts by a hit or a record; that is all a
    # race can do here.
    hits = _hits.get(probe_id, 0) + 1
    _hits[probe_id] = hits
    if hits <= _MAX_HITS_PER_PROBE and _records < _MAX_RECORDS:
        _records += 1
        preview, truncated = _truncate(_preview_of(value))
        _send(probe_id, line, column, name, _type_name(value), preview, truncated, hits)
        return
    kept = _keep(value)
    if kept is not _NOT_KEPT:
        snapshot = (hits, line, column, name, kept, None, False)
    else:
        preview, truncated = _truncate(_preview_of(value))
        snapshot = (hits, line, column, name, _type_name(value), preview, truncated)
    # Formatting may run a __repr__ that lets another thread in: a newer
    # hit published meanwhile stays.
    waiting = _pending.get(probe_id)
    if (waiting is None or waiting[0] < hits) and _sent.get(probe_id, 0) < hits:
        _pending[probe_id] = snapshot
    if _monotonic() >= _next_flush:
        _flush(False)


def _flush(final):
    """Sends the latest value of every probe that has one waiting: within
    the run's budget while the program runs, all of them at exit."""
    global _records, _next_flush
    _next_flush = _monotonic() + _FLUSH_SECONDS
    while _pending:
        if not final and _records >= _MAX_RECORDS:
            return
        try:
            probe_id, entry = _pending.popitem()
        except KeyError:  # another thread took the last one
            return
        hit, line, column, name, held, preview, truncated = entry
        if _sent.get(probe_id, 0) >= hit:
            continue
        if preview is None:
            type_name = _type_name(held)
            preview, truncated = _truncate(_preview_of(held))
        else:
            type_name = held
        if not final:
            _records += 1
        _send(probe_id, line, column, name, type_name, preview, truncated, hit)


# Registered before any user code, so it runs after the program's own exit
# handlers (which may still hit probes). Not reached on os._exit, a fatal
# signal or a crash of the interpreter: those lose the waiting values.
atexit.register(_flush, True)


def _after_fork_in_child():
    global _send_lock, _print_lock
    # A forked child must not send its parent's waiting values as its own,
    # and another thread of the parent may have held a lock at the fork.
    _pending.clear()
    _send_lock = _thread.RLock()
    _print_lock = _thread.RLock()


os.register_at_fork(after_in_child=_after_fork_in_child)


def _stream(fd):
    """The stream a marker belongs on, or None while the program has swapped
    it out: a marker written into `contextlib.redirect_stdout`'s StringIO
    became part of what the program captured, changing its own logic."""
    if fd == 1:
        return sys.stdout if sys.stdout is sys.__stdout__ else None
    return sys.stderr if sys.stderr is sys.__stderr__ else None


# Held while a marker, or a print's text with its marker, is written: one
# thread's text and marker are never split by another's. Reentrant: a
# signal handler that prints runs on the thread holding it.
_print_lock = _thread.RLock()
# The builtin as it was at startup. A print that is not it (the program's
# own, or a replacement: mock.patch, a logging shim) is called as written.
_builtin_print = builtins.print


def _marker(file_id, line, column):
    return f"{_MARKER_START}ATOMIS_LOG:{file_id}:{line}:{column}{_MARKER_END}"


def _loop_marker(file_id, line, column, loop_line, loop_column, variable, value):
    preview = _preview_of(value)
    preview, _ = _truncate(preview)
    # The marker travels in-band on stdout: a preview carrying the marker's
    # own delimiters (or a newline) would cut the frame short and leak the
    # rest as phantom output.
    preview = (
        preview.replace(_MARKER_START, "?")
        .replace(_MARKER_END, "?")
        .replace("\n", "\\n")
    )
    return (
        f"{_MARKER_START}ATOMIS_LOG:{file_id}:{line}:{column}"
        f":{loop_line}:{loop_column}:{variable}:{preview}{_MARKER_END}"
    )


def _write_marker(fd, marker):
    stream = _stream(fd)
    if stream is None:
        return
    try:
        with _print_lock:
            stream.write(marker)
    except Exception:  # noqa: BLE001
        pass


def _log(fd, file_id, line, column):
    _write_marker(fd, _marker(file_id, line, column))


def _log_loop(fd, file_id, line, column, loop_line, loop_column, variable, value):
    if _stream(fd) is not None:
        _write_marker(fd, _loop_marker(file_id, line, column, loop_line, loop_column, variable, value))


# Values whose str() runs no code of the program's and cannot fail halfway:
# a print of only these is formatted up front and written with its marker
# in one write, under the lock.
_PLAIN_TYPES = (str, int, float, bool, type(None), complex)
_PRINT_KEYWORDS = frozenset(("sep", "end", "file", "flush"))


def _plain_print(args, kwargs):
    return (
        _PRINT_KEYWORDS.issuperset(kwargs)
        and all(type(arg) in _PLAIN_TYPES for arg in args)
        and all(type(kwargs.get(key)) in (str, type(None)) for key in ("sep", "end"))
        # Only a literal `flush=True`/`False`: any other is truthy or not by
        # the program's own code, which must not run under the lock (it
        # could wait on a printing thread).
        and type(kwargs.get("flush", False)) is bool
    )


def _marked(printer, fd, marker):
    """The print the instrumented call makes.

    The builtin print of plain values (str, numbers, None) to the stream
    the marker belongs on: its text is formatted first, then written with
    the marker in ONE write under the lock (print writes each argument,
    separator and ending apart, and another thread's line could land
    between them and the marker).

    Anything else runs exactly as before, the marker after it: a print of
    the program's own, another stream, or a value whose __str__ is the
    program's code. That code must run where print runs it, between the
    writes (what it prints itself, or a failure halfway, show as they
    did), and never under the lock: it could wait on a thread that is
    printing. `marker()` makes the marker after the text, as before (a
    loop value's __repr__ runs after the arguments' __str__), and outside
    the lock for the same reason."""

    def marked(*args, **kwargs):
        stream = _stream(fd)
        target = kwargs.get("file")
        if target is None:
            target = sys.stdout
        if (
            printer is not _builtin_print
            or stream is None
            or target is not stream
            or not _plain_print(args, kwargs)
        ):
            result = printer(*args, **kwargs)
            if _stream(fd) is not None:
                _write_marker(fd, marker())
            return result
        try:
            text = io.StringIO()
            _builtin_print(*args, **{**kwargs, "file": text, "flush": False})
            text = text.getvalue()
            tail = marker()
        except Exception:  # noqa: BLE001
            # A huge int past the digit limit, say: let print fail as it
            # does, having written what it writes before failing.
            return _unmarked(args, kwargs, fd, marker)
        with _print_lock:
            try:
                stream.write(text + tail)
            except UnicodeEncodeError:
                # Nothing was written (the text is encoded whole first).
                # The program's own text fails as it did; a marker that
                # the stream cannot encode is dropped, never the print.
                pass
            else:
                if kwargs.get("flush"):
                    stream.flush()
                return None
        return _unmarked(args, kwargs, fd, lambda: tail)

    return marked


def _unmarked(args, kwargs, fd, marker):
    """The builtin print as written, then the marker, best effort."""
    _builtin_print(*args, **kwargs)
    _write_marker(fd, marker())
    return None


def _print(printer, fd, file_id, line, column):
    return _marked(printer, fd, lambda: _marker(file_id, line, column))


def _print_loop(printer, fd, file_id, line, column, loop_line, loop_column, variable, value):
    return _marked(
        printer,
        fd,
        lambda: _loop_marker(file_id, line, column, loop_line, loop_column, variable, value),
    )


def _print_loop_read(printer, fd, file_id, line, column, loop_line, loop_column, variable, read):
    """`_print_loop` for a variable that the program may have taken away
    (`del`, the end of an `except … as`): without it, the marker says only
    the place."""
    try:
        value = read()
    except NameError:
        return _print(printer, fd, file_id, line, column)
    return _print_loop(printer, fd, file_id, line, column, loop_line, loop_column, variable, value)


builtins._atomis_probe = _probe
builtins._atomis_log = _log
builtins._atomis_log_loop = _log_loop
builtins._atomis_print = _print
builtins._atomis_print_loop = _print_loop
builtins._atomis_print_loop_read = _print_loop_read
