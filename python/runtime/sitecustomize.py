"""Atomis session runtime for Python.

Loaded automatically at interpreter startup because the generated mirror is
on PYTHONPATH, so the probe builtins exist before ANY user module executes —
the Python mirror of `node --import`. Probe values flow as NDJSON on fd 3;
log markers ride the same stream objects `print` uses so ordering is exact.
"""

import builtins
import io
import json
import os
import reprlib
import sys
import threading

_MAX_PREVIEW = 512
_MARKER_START = "\x1e"
_MARKER_END = "\x1f"
_sequence = 0

# A bounded repr, not repr-then-truncate: a 100MB string or a hundred-million
# element list must not be materialized in full just to keep 512 characters —
# in a hot loop that is a stall or an OOM inside the user's own program.
_repr = reprlib.Repr()
_repr.maxstring = _MAX_PREVIEW
_repr.maxother = _MAX_PREVIEW
_repr.maxlist = _repr.maxtuple = _repr.maxset = _repr.maxfrozenset = 64
_repr.maxdict = 64
_repr.maxlevel = 4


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


def _probe(probe_id, line, column, name, value):
    global _sequence
    preview = _preview_of(value)
    preview, truncated = _truncate(preview)
    record = {
        "protocolVersion": 1,
        "kind": "probe_value",
        "probeId": probe_id,
        "name": name,
        "line": line,
        "column": column,
        "typeName": _type_name(value),
        "preview": preview,
        "truncated": truncated,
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


def _stream(fd):
    """The stream a marker belongs on, or None while the program has swapped
    it out: a marker written into `contextlib.redirect_stdout`'s StringIO
    became part of what the program captured, changing its own logic."""
    if fd == 1:
        return sys.stdout if sys.stdout is sys.__stdout__ else None
    return sys.stderr if sys.stderr is sys.__stderr__ else None


def _log(fd, file_id, line, column):
    stream = _stream(fd)
    if stream is None:
        return
    try:
        stream.write(
            f"{_MARKER_START}ATOMIS_LOG:{file_id}:{line}:{column}{_MARKER_END}"
        )
    except Exception:  # noqa: BLE001
        pass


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


def _log_loop(fd, file_id, line, column, loop_line, loop_column, variable, value):
    stream = _stream(fd)
    if stream is None:
        return
    marker = _loop_marker(file_id, line, column, loop_line, loop_column, variable, value)
    try:
        stream.write(marker)
    except Exception:  # noqa: BLE001
        pass


# Reentrant: a signal handler that prints runs on the thread holding it.
_print_lock = threading.RLock()
# The builtin as it was at startup: replaced later (mock.patch, a logging
# shim), calls go to the replacement exactly as the program wrote them.
_builtin_print = builtins.print


def _marked_print(fd, marker):
    """`print`, writing its text and the source marker in ONE write under a
    lock. `print` itself writes each argument, separator and ending apart,
    and the marker came after: threads printing at once interleaved them,
    and a line took another's location and loop value."""

    def marked_print(*args, **kwargs):
        stream = _stream(fd)
        file = kwargs.get("file")
        target = sys.stdout if file is None else file
        if builtins.print is not _builtin_print or stream is None or target is not stream:
            # A print of the program's own, or to a stream of its own: the
            # call exactly as written, no marker.
            return builtins.print(*args, **kwargs)
        text = io.StringIO()
        _builtin_print(*args, **{**kwargs, "file": text, "flush": False})
        with _print_lock:
            stream.write(text.getvalue() + marker)
            if kwargs.get("flush"):
                stream.flush()
        return None

    return marked_print


def _print(fd, file_id, line, column):
    return _marked_print(fd, f"{_MARKER_START}ATOMIS_LOG:{file_id}:{line}:{column}{_MARKER_END}")


def _print_loop(fd, file_id, line, column, loop_line, loop_column, variable, value):
    return _marked_print(
        fd, _loop_marker(file_id, line, column, loop_line, loop_column, variable, value)
    )


builtins._atomis_probe = _probe
builtins._atomis_log = _log
builtins._atomis_log_loop = _log_loop
builtins._atomis_print = _print
builtins._atomis_print_loop = _print_loop
