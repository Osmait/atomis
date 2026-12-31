#!/usr/bin/env python3
"""Atomis test runner for Python sessions.

Imports every given test file, runs its `test_*` functions sequentially, and
reports NDJSON events on fd 3 with the same schema as the Zig custom runner
(`test_start`, `test_result`, `test_summary`), so the server reuses the same
reader and the same way to find what each test wrote to stderr.

`--start N` leaves out the first N tests: a test that ends the process
(`os._exit`, a crash in C) takes the others with it, and the server starts
the runner again after that one.
"""

import asyncio
import importlib.util
import inspect
import json
import os
import sys
import time
import traceback
import unittest


def emit(payload):
    try:
        os.write(3, (json.dumps(payload) + "\n").encode("utf-8"))
    except OSError:
        pass


# Results that are not a test (a tearDownClass that failed) have numbers from
# here on: a test's number is its place in the list, which `--start` counts.
NOT_A_TEST = 1 << 30


def mark_stderr(what, index):
    """What a test writes to stderr is between two marks in stderr itself:
    the server reads the two pipes in the order it finds them, so an event
    on fd 3 cannot say where in stderr a test begins."""
    try:
        sys.stderr.flush()
        os.write(2, f"\x1eATOMIS_TEST:{what}:{index}\x1f".encode())
    except (OSError, ValueError, AttributeError):
        pass


def collect_tests(module, module_name):
    """`test_*` functions, plus the methods of `unittest.TestCase` classes —
    the standard shape a Python test file takes, which used to be skipped in
    silence and summarized as 0/0. Each test comes with the TestCase class
    it belongs to (None for a function), for the class fixtures."""
    for name, value in list(vars(module).items()):
        if isinstance(value, type):
            if issubclass(value, unittest.TestCase) and value is not unittest.TestCase:
                for method_name in sorted(vars(value)):
                    if not method_name.startswith("test"):
                        continue
                    if not callable(getattr(value, method_name, None)):
                        continue
                    yield (
                        f"{name}.{method_name}",
                        _bound_case(value, method_name),
                        value,
                    )
            # A class merely named test_* is not a callable test.
            continue
        if name.startswith("test_") and callable(value):
            yield name, value, None


class _ClassFixtures:
    """setUpClass before a TestCase class's first test, tearDownClass after
    its last — what unittest's suite does, and what running one case at a
    time skipped: a class that prepared shared state there failed every
    test.

    A failing setUpClass fails each test of the class (they re-raise
    `error`). A failing tearDownClass or class cleanup has no test left to
    fail, so it goes to `report(name, error)` as a result of its own. A
    fixture calling sys.exit() is a failure like any other: it must not take
    the runner, the remaining tests and the summary down with it."""

    def __init__(self, report):
        self.report = report
        self.current = None
        self.label = None
        self.error = None

    def leave_before(self, case_class):
        """What the class before this one has to clean is not of the test
        that comes now."""
        if case_class is not self.current:
            self.leave()

    def enter(self, case_class, label):
        if case_class is self.current:
            return
        self.current = case_class
        self.label = label
        self.error = None
        if case_class is None or getattr(case_class, "__unittest_skip__", False):
            return
        try:
            case_class.setUpClass()
        except (Exception, SystemExit) as error:  # noqa: BLE001
            traceback.print_exc()
            self.error = error

    def leave(self):
        case_class, self.current = self.current, None
        if case_class is None or getattr(case_class, "__unittest_skip__", False):
            return
        failures = []
        try:
            if self.error is None:
                case_class.tearDownClass()
        except (Exception, SystemExit) as error:  # noqa: BLE001
            failures.append(("tearDownClass", error))
        finally:
            # After a failed setUpClass or tearDownClass too: what the class
            # registered must not stay in effect for the tests after it.
            failures.extend(self._run_class_cleanups(case_class))
        for fixture, error in failures:
            self.report(f"{self.label}.{fixture}", error)

    @staticmethod
    def _run_class_cleanups(case_class):
        """doClassCleanups() keeps what a cleanup raised in
        `tearDown_exceptions` rather than raising it; a sys.exit() does
        escape it, and leaves the rest of the cleanups to run."""
        failures = []
        while True:
            interrupted = None
            try:
                case_class.doClassCleanups()
            except (Exception, SystemExit) as error:  # noqa: BLE001
                interrupted = error
            for _, error, _ in getattr(case_class, "tearDown_exceptions", None) or ():
                failures.append(("doClassCleanups", error))
            if interrupted is None:
                return failures
            failures.append(("doClassCleanups", interrupted))
            if not getattr(case_class, "_class_cleanups", None):
                return failures


def _bound_case(case_class, method_name):
    def run():
        case = case_class(method_name)
        result = unittest.TestResult()
        case.run(result)
        for _, message in result.errors + result.failures:
            raise AssertionError(message)
        if result.skipped:
            raise unittest.SkipTest(result.skipped[0][1])

    return run


def _raise(error):
    def run():
        raise error

    return run


def main(paths):
    start = 0
    if "--start" in paths:
        at = paths.index("--start")
        start = int(paths[at + 1])
        paths = paths[:at] + paths[at + 2 :]
    if paths:
        sys.path.insert(0, os.path.dirname(os.path.abspath(paths[0])))
    place = 0
    others = NOT_A_TEST
    passed = failed = skipped = 0

    def run_reported(qualified, value, index):
        nonlocal passed, failed, skipped
        emit(
            {
                "protocolVersion": 1,
                "kind": "test_start",
                "index": index,
                "name": qualified,
            }
        )
        mark_stderr("start", index)
        started = time.perf_counter()
        status = "passed"
        error_name = None
        try:
            outcome = value()
            # A generator named test_* "passes" without running a line;
            # drive it so its asserts actually execute. An `async def`
            # test is a coroutine nobody awaited: run it.
            if inspect.iscoroutine(outcome):
                asyncio.run(outcome)
            elif hasattr(outcome, "__next__"):
                for _ in outcome:
                    pass
        except unittest.SkipTest:
            status = "skipped"
        except SystemExit as error:
            # A test calling sys.exit() must not take the runner (and
            # every remaining test, and the summary) down with it.
            status = "failed"
            error_name = f"SystemExit({error.code})"
        except Exception as error:  # noqa: BLE001
            traceback.print_exc()
            status = "failed"
            error_name = type(error).__name__
        duration_ns = int((time.perf_counter() - started) * 1_000_000_000)
        mark_stderr("end", index)
        result = {
            "protocolVersion": 1,
            "kind": "test_result",
            "index": index,
            "name": qualified,
            "status": status,
            "durationNs": duration_ns,
        }
        if error_name is not None:
            result["error"] = error_name
        emit(result)
        if status == "passed":
            passed += 1
        elif status == "skipped":
            skipped += 1
        else:
            failed += 1

    def report_fixture(name, error):
        nonlocal others
        run_reported(name, _raise(error), others)
        others += 1

    for path in paths:
        module_name = os.path.splitext(os.path.basename(path))[0]
        spec = importlib.util.spec_from_file_location(module_name, path)
        if spec is None or spec.loader is None:
            continue
        module = importlib.util.module_from_spec(spec)
        sys.modules[module_name] = module
        try:
            spec.loader.exec_module(module)
        except Exception:  # noqa: BLE001 - report and continue with other files
            traceback.print_exc()
            continue
        # A class fixture's failure is reported under the class's name, in
        # the same result shape as a failing test, so it counts as one.
        fixtures = _ClassFixtures(report_fixture)

        def with_fixtures(value, case_class, label):
            # Inside of the test, so that a setUpClass that ends the process
            # does it in a test that the server knows.
            def run():
                fixtures.enter(case_class, label)
                if fixtures.error is not None:
                    raise fixtures.error
                return value()

            return run

        for name, value, case_class in list(collect_tests(module, module_name)):
            place += 1
            if place <= start:
                continue
            qualified = f"{module_name}.{name}"
            fixtures.leave_before(case_class)
            run_reported(qualified, with_fixtures(value, case_class, qualified.rsplit(".", 1)[0]), place - 1)
        fixtures.leave()
    emit(
        {
            "protocolVersion": 1,
            "kind": "test_summary",
            "passed": passed,
            "failed": failed,
            "skipped": skipped,
            "leaked": 0,
        }
    )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
