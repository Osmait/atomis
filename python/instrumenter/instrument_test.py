import sys
import unittest

from pylive_instrument import instrument

SAMPLE = """def apply_tax(price, tax):
    inner = price + tax
    return inner


price = 40
tax: int = 3
a, b = 1, 2
total = apply_tax(price, tax)
for i in range(3):
    print("iter", i)
while total > 100:
    total = total - 1
print("total:", total)
values = [
    price,
    total,
]
"""


class InstrumentTests(unittest.TestCase):
    def test_probes_simple_assignments_top_level_included(self):
        result = instrument(SAMPLE, "file:///main.py", True, [], 1)
        generated = result["generated"]
        self.assertIsNotNone(generated)
        self.assertEqual(SAMPLE.count("\n"), generated.count("\n"))
        self.assertIn('price = 40; _atomis_probe("', generated)
        self.assertIn('"price", price)', generated)
        self.assertIn('tax: int = 3; _atomis_probe("', generated)
        self.assertIn('inner = price + tax; _atomis_probe("', generated)
        self.assertIn('], "values", values)'.replace("], ", ', '), generated)
        supported = [p for p in result["probes"] if p["supported"]]
        unsupported = [p for p in result["probes"] if not p["supported"]]
        # inner, price, tax, total, total (reassign in while), values
        self.assertEqual(len(supported), 6)
        self.assertEqual(len(unsupported), 1)
        self.assertEqual(unsupported[0]["reason"], "destructuring pattern")

    def test_multiline_statement_inserts_after_the_closing_line(self):
        result = instrument(SAMPLE, "file:///main.py", True, [], 1)
        self.assertIn(']; _atomis_probe("', result["generated"])

    def test_log_markers_track_loops(self):
        result = instrument(SAMPLE, "file:///main.py", True, [], 7)
        generated = result["generated"]
        self.assertIn(
            '_atomis_print_loop(1, 7, 11, 5, 10, 1, "i", i)(', generated
        )
        self.assertIn("_atomis_print(1, 7, 14, 1)(", generated)

    def test_manual_mode_inserts_only_selected(self):
        everything = instrument(SAMPLE, "file:///main.py", True, [], 1)
        price = next(
            p for p in everything["probes"] if p["name"] == "price"
        )
        none = instrument(SAMPLE, "file:///main.py", False, [], 1)
        self.assertNotIn("_atomis_probe", none["generated"])
        selected = instrument(
            SAMPLE, "file:///main.py", False, [price["probeId"]], 1
        )
        self.assertIn('"price", price)', selected["generated"])

    def test_parse_errors_carry_positions(self):
        result = instrument("x = (\n", "file:///main.py", True, [], 1)
        self.assertIsNone(result["generated"])
        self.assertGreaterEqual(result["parseDiagnostics"][0]["line"], 1)

    def test_parse_error_columns_count_utf16_like_the_editor(self):
        # SyntaxError counts code points; Monaco counts the emoji twice.
        result = instrument('s = "\U0001F600" + )\n', "file:///x/main.py", True, [], 1)
        self.assertEqual(result["parseDiagnostics"][0]["column"], 12)

    def test_instrumented_source_passes_through(self):
        source = 'x = 1; _atomis_probe("a", 1, 1, "x", x)\n'
        result = instrument(source, "file:///main.py", True, [], 1)
        self.assertEqual(result["generated"], source)
        self.assertEqual(result["probes"], [])

    def test_the_generated_code_actually_runs(self):
        # The regression that motivates this: probe calls inside a class
        # body used to start with two underscores, Python name-mangled them
        # to _Config__atomis_probe, and every class with an attribute died
        # with NameError at definition time. Executing the output is the
        # only assertion that cannot lie about it.
        source = (
            "class Config:\n"
            "    debug = True\n"
            "    retries: int = 3\n"
            "total = Config.retries\n"
            "print(total)\n"
        )
        result = instrument(source, "file:///main.py", True, [], 1)
        generated = result["generated"]
        self.assertIsNotNone(generated)
        self.assertIn("debug = True; _atomis_probe(", generated)
        seen = []
        namespace = {
            "_atomis_probe": lambda *args: seen.append(args[3]),
            "_atomis_print": lambda *args: print,
            "_atomis_print_loop": lambda *args: print,
        }
        import io
        from contextlib import redirect_stdout

        with redirect_stdout(io.StringIO()):
            exec(compile(generated, "main.py", "exec"), namespace)  # noqa: S102
        self.assertIn("debug", seen)
        self.assertIn("total", seen)

    def _run(self, source):
        result = instrument(source, "file:///main.py", True, [], 1)
        generated = result["generated"]
        self.assertIsNotNone(generated, result["parseDiagnostics"])
        markers = []
        namespace = {
            "_atomis_probe": lambda *args: None,
            "_atomis_log": lambda *args: markers.append(args[0]),
            "_atomis_log_loop": lambda *args: markers.append(args[0]),
            "_atomis_print": lambda *args: markers.append(args[0]) or print,
            "_atomis_print_loop": lambda *args: markers.append(args[0]) or print,
        }
        import io
        from contextlib import redirect_stderr, redirect_stdout

        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            exec(compile(generated, "main.py", "exec"), namespace)  # noqa: S102
        return generated, markers, namespace

    def test_a_for_else_and_a_nested_def_never_read_an_unbound_loop_variable(self):
        # An empty list: the else runs and `item` never existed.
        _, _, namespace = self._run(
            "found = None\n"
            "for item in []:\n"
            "    break\n"
            "else:\n"
            "    print('not found')\n"
            "for item in [1]:\n"
            "    def later():\n"
            "        print('inside')\n"
            "        item = 2\n"
            "        return item\n"
            "    result = later()\n"
        )
        self.assertEqual(namespace["result"], 2)

    def test_stderr_prints_get_stderr_markers_and_a_file_of_the_programs_none(self):
        generated, markers, _ = self._run(
            "import sys, io\n"
            "buf = io.StringIO()\n"
            "print('out')\n"
            "print('err', file=sys.stderr)\n"
            "print('mine', file=buf)\n"
        )
        self.assertEqual(markers, [1, 2])
        self.assertNotIn("_atomis_print(1, 1, 5", generated)

    def test_a_print_to_file_none_is_a_stdout_print(self):
        # `file=None` is print's default, not a file of the program's: it
        # keeps its marker, and the loop attribution with it.
        generated, markers, _ = self._run(
            "print('value', file=None)\n"
            "for i in range(2):\n"
            "    print(i, file=None)\n"
        )
        self.assertEqual(markers, [1, 1, 1])
        self.assertIn("_atomis_print(1, 1, 1, 1)(", generated)
        self.assertIn('_atomis_print_loop(1, 1, 3, 5, 2, 1, "i", i)(', generated)

    def test_a_program_with_its_own_print_keeps_calling_it(self):
        generated, markers, _ = self._run(
            "def print(*args):\n"
            "    pass\n"
            "print('mine')\n"
        )
        self.assertNotIn("_atomis_print(", generated)
        self.assertEqual(markers, [1])

    def test_every_way_to_bind_a_print_of_ones_own_keeps_calling_it(self):
        for binding in (
            "from helpers import *\n",
            "try:\n    pass\nexcept Exception as print:\n    pass\n",
            "match 1:\n    case print:\n        pass\n",
            "match [1]:\n    case [*print]:\n        pass\n",
            "match {}:\n    case {**print}:\n        pass\n",
            "with open('x') as print:\n    pass\n",
            "(print := len)\n",
            "def f(print):\n    pass\n",
            "def g[print]():\n    pass\n",
        ):
            if "[print]" in binding and sys.version_info < (3, 12):
                continue
            generated = instrument(binding + "print('mine')\n", "file:///main.py", True, [], 1)["generated"]
            self.assertNotIn("_atomis_print(", generated, binding)
            self.assertIn("print('mine'); _atomis_log(", generated, binding)

    def test_a_replaced_builtin_print_gets_the_call_as_written(self):
        # mock.patch("builtins.print") and logging shims replace the builtin
        # at run time; they must receive exactly the program's arguments.
        import builtins
        import importlib.util
        import os

        path = os.path.join(os.path.dirname(__file__), "..", "runtime", "sitecustomize.py")
        spec = importlib.util.spec_from_file_location("atomis_sitecustomize_test", path)
        runtime = importlib.util.module_from_spec(spec)
        original = builtins.print
        saved = {name: getattr(builtins, name, None) for name in ("_atomis_probe", "_atomis_log", "_atomis_log_loop", "_atomis_print", "_atomis_print_loop")}
        try:
            spec.loader.exec_module(runtime)
            calls = []
            builtins.print = lambda *args, **kwargs: calls.append((args, kwargs))
            runtime._print(1, 1, 1, 1)("a", 2, sep="-")
            self.assertEqual(calls, [(("a", 2), {"sep": "-"})])
        finally:
            builtins.print = original
            for name, value in saved.items():
                if value is None:
                    if hasattr(builtins, name):
                        delattr(builtins, name)
                else:
                    setattr(builtins, name, value)

    def test_threads_printing_at_once_keep_their_own_markers(self):
        # Through the real runtime: every line arrives with its own marker
        # and its own loop value. Text and marker written apart, they
        # interleaved under threads.
        import os
        import re
        import subprocess
        import sys
        import tempfile

        source = (
            "import sys, threading\n"
            "sys.setswitchinterval(1e-6)\n"
            "def work(n):\n"
            "    for k in range(300):\n"
            "        print('worker', n, 'step', k)\n"
            "threads = [threading.Thread(target=work, args=(n,)) for n in range(8)]\n"
            "for thread in threads:\n"
            "    thread.start()\n"
            "for thread in threads:\n"
            "    thread.join()\n"
            "import io, contextlib\n"
            "captured = io.StringIO()\n"
            "with contextlib.redirect_stdout(captured):\n"
            "    print('kept')\n"
            "print('captured', repr(captured.getvalue()))\n"
        )
        generated = instrument(source, "file:///main.py", True, [], 1)["generated"]
        runtime = os.path.join(os.path.dirname(__file__), "..", "runtime")
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "main.py")
            with open(path, "w") as handle:
                handle.write(generated)
            with open(os.devnull, "wb") as sink:
                completed = subprocess.run(
                    [sys.executable, path],
                    env={**os.environ, "PYTHONPATH": runtime},
                    pass_fds=(sink.fileno(), 3),
                    preexec_fn=lambda: os.dup2(sink.fileno(), 3),
                    stdout=subprocess.PIPE,
                    check=True,
                )
        frames = completed.stdout.decode().split("\x1f")
        self.assertEqual(frames.pop(), "")
        tail = frames.pop()
        self.assertTrue(tail.startswith("captured 'kept\\n'\n\x1eATOMIS_LOG:1:15:1"), tail)
        self.assertEqual(len(frames), 8 * 300)
        frame = re.compile(r"worker \d+ step (\d+)\n\x1eATOMIS_LOG:1:5:9:4:5:k:(\d+)")
        for text in frames:
            match = frame.fullmatch(text)
            self.assertTrue(match and match[1] == match[2], repr(text))

    def test_a_while_condition_names_its_leftmost_plain_name(self):
        generated, _, _ = self._run(
            "queue = [1, 2]\n"
            "while len(queue) > 0:\n"
            "    print(queue.pop())\n"
            "n = 2\n"
            "while n > 0:\n"
            "    print(n)\n"
            "    n -= 1\n"
        )
        self.assertNotIn('"len"', generated)
        self.assertIn('"n", n)', generated)

    def _run_test_runner(self, source):
        """Runs the test runner on one test file; its fd-3 events and its
        exit code."""
        import json
        import os
        import subprocess
        import sys
        import tempfile

        runner = os.path.join(os.path.dirname(__file__), "..", "test-runner", "atomis_test_runner.py")
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sample_test.py")
            with open(path, "w") as handle:
                handle.write(source)
            read, write = os.pipe()
            completed = subprocess.run(
                [sys.executable, runner, path],
                # 3 too: the descriptor the child dup2s the pipe onto.
                pass_fds=(write, 3),
                preexec_fn=lambda: os.dup2(write, 3),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            os.close(write)
            with os.fdopen(read) as events:
                return list(map(json.loads, events)), completed.returncode

    @staticmethod
    def _results(events):
        return {
            event["name"]: (event["status"], event.get("error"))
            for event in events
            if event["kind"] == "test_result"
        }

    @staticmethod
    def _summary(events):
        summaries = [event for event in events if event["kind"] == "test_summary"]
        return (summaries[0]["passed"], summaries[0]["failed"]) if summaries else None

    def test_the_runner_awaits_async_tests_and_runs_class_fixtures(self):
        events, _ = self._run_test_runner(
            "import unittest\n"
            "async def test_async_fails():\n"
            "    assert False\n"
            "class Shared(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def setUpClass(cls):\n"
            "        cls.value = 41\n"
            "    def test_uses(self):\n"
            "        self.assertEqual(self.value + 1, 42)\n"
        )
        self.assertEqual(
            {name: status for name, (status, _) in self._results(events).items()},
            {"sample_test.test_async_fails": "failed", "sample_test.Shared.test_uses": "passed"},
        )

    def test_a_class_fixture_calling_sys_exit_fails_without_ending_the_run(self):
        events, code = self._run_test_runner(
            "import sys, unittest\n"
            "class Exits(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def setUpClass(cls):\n"
            "        sys.exit(1)\n"
            "    def test_a(self):\n"
            "        pass\n"
            "class ExitsAfter(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def tearDownClass(cls):\n"
            "        sys.exit(2)\n"
            "    def test_b(self):\n"
            "        pass\n"
            "def test_later():\n"
            "    pass\n"
        )
        self.assertEqual(
            self._results(events),
            {
                "sample_test.Exits.test_a": ("failed", "SystemExit(1)"),
                "sample_test.ExitsAfter.test_b": ("passed", None),
                "sample_test.ExitsAfter.tearDownClass": ("failed", "SystemExit(2)"),
                "sample_test.test_later": ("passed", None),
            },
        )
        self.assertEqual(self._summary(events), (2, 2))
        self.assertEqual(code, 1)

    def test_class_cleanups_run_and_count_when_a_class_fixture_fails(self):
        events, code = self._run_test_runner(
            "import unittest\n"
            "STATE = {'patched': False}\n"
            "def unpatch():\n"
            "    STATE['patched'] = False\n"
            "class A_TeardownFails(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def setUpClass(cls):\n"
            "        STATE['patched'] = True\n"
            "        cls.addClassCleanup(unpatch)\n"
            "    @classmethod\n"
            "    def tearDownClass(cls):\n"
            "        raise AssertionError('teardown')\n"
            "    def test_passes(self):\n"
            "        pass\n"
            "class B_SetupFails(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def setUpClass(cls):\n"
            "        STATE['patched'] = True\n"
            "        cls.addClassCleanup(unpatch)\n"
            "        raise RuntimeError('setup')\n"
            "    def test_never_runs(self):\n"
            "        pass\n"
            "class C_CleanupFails(unittest.TestCase):\n"
            "    @classmethod\n"
            "    def setUpClass(cls):\n"
            "        assert not STATE['patched']\n"
            "        cls.addClassCleanup(lambda: 1 / 0)\n"
            "    def test_passes(self):\n"
            "        pass\n"
            "def test_unpatched():\n"
            "    assert not STATE['patched']\n"
        )
        self.assertEqual(
            self._results(events),
            {
                "sample_test.A_TeardownFails.test_passes": ("passed", None),
                "sample_test.A_TeardownFails.tearDownClass": ("failed", "AssertionError"),
                "sample_test.B_SetupFails.test_never_runs": ("failed", "RuntimeError"),
                "sample_test.C_CleanupFails.test_passes": ("passed", None),
                "sample_test.C_CleanupFails.doClassCleanups": ("failed", "ZeroDivisionError"),
                "sample_test.test_unpatched": ("passed", None),
            },
        )
        self.assertEqual(self._summary(events), (3, 3))
        self.assertEqual(code, 1)

    def test_a_file_with_a_bom_still_instruments(self):
        # Editors on Windows prepend U+FEFF; CPython runs such a file, so
        # the instrumenter must too — read with plain utf-8 the BOM reached
        # ast.parse and came back as a bogus syntax error on line 1.
        import io
        import json
        import tempfile
        from contextlib import redirect_stdout

        from pylive_instrument import main

        with tempfile.TemporaryDirectory() as workdir:
            source_path = f"{workdir}/main.py"
            with open(source_path, "wb") as handle:
                handle.write("x = 1\nprint(x)\n".encode("utf-8-sig"))
            captured = io.StringIO()
            with redirect_stdout(captured):
                exit_code = main([
                    "--input", source_path,
                    "--output", f"{workdir}/out.py",
                    "--source-map", f"{workdir}/map.json",
                ])
            self.assertEqual(exit_code, 0)
            payload = json.loads(captured.getvalue())
            self.assertEqual(payload["parseDiagnostics"], [])
            with open(f"{workdir}/out.py", encoding="utf-8") as handle:
                self.assertIn('x = 1; _atomis_probe("', handle.read())

    def test_the_worker_answers_exactly_what_the_cli_writes(self):
        # The server prefers the long-lived worker and falls back to the CLI;
        # a session must not see a difference between the two.
        import json
        import os
        import subprocess
        import sys
        import tempfile

        here = os.path.dirname(os.path.abspath(__file__))
        with tempfile.TemporaryDirectory() as directory:
            source = os.path.join(directory, "main.py")
            with open(source, "w", encoding="utf-8") as handle:
                handle.write("\ufeff" + SAMPLE)
            output = os.path.join(directory, "out.py")
            source_map = os.path.join(directory, "map.json")
            cli = subprocess.run(
                [sys.executable, os.path.join(here, "pylive_instrument.py"),
                 "--input", source, "--output", output, "--source-map", source_map,
                 "--uri", "file:///w/src/main.py", "--version", "4", "--file-id", "2"],
                capture_output=True, text=True, check=True,
            )
            request = {
                "id": 7, "source": "\ufeff" + SAMPLE, "uri": "file:///w/src/main.py",
                "version": 4, "fileId": 2, "autoInspect": True, "manual": [],
                "output": output, "sourceMap": source_map,
            }
            worker = subprocess.run(
                [sys.executable, os.path.join(here, "pylive_worker.py")],
                input=json.dumps(request) + "\nnot json\n",
                capture_output=True, text=True, check=True,
            )
            answers = [json.loads(line) for line in worker.stdout.splitlines()]
            self.assertEqual(answers[0]["id"], 7)
            self.assertEqual(answers[0]["json"], cli.stdout.strip())
            with open(output, encoding="utf-8") as handle:
                self.assertEqual(answers[0]["generated"], handle.read())
            # A bad line is answered, not fatal to the worker.
            self.assertIn("error", answers[1])


if __name__ == "__main__":
    unittest.main()
