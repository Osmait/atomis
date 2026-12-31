import ast
import re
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
            '_atomis_print_loop(print, 1, 7, 11, 5, 10, 1, "i", i)("iter", i)', generated
        )
        self.assertIn('_atomis_print(print, 1, 7, 14, 1)("total:", total)', generated)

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

    def test_a_lone_carriage_return_ends_a_line_as_python_reads_it(self):
        # Python (and the editor) break lines at \r and \r\n as at \n.
        result = instrument('x=1\ry="\U0001F600" + )\n', "file:///x/main.py", True, [], 1)
        diagnostic = result["parseDiagnostics"][0]
        self.assertEqual((diagnostic["line"], diagnostic["column"]), (2, 10))
        # The probe of a line after a lone \r goes on that line, and the
        # breaks stay as they were.
        source = "x = 1\ry = 2\r\nprint(x + y)\n"
        generated = instrument(source, "file:///x/main.py", True, [], 1)["generated"]
        self.assertEqual(re.findall(r"\r\n|\r|\n", generated), ["\r", "\r\n", "\n"])
        self.assertTrue(re.split(r"\r\n|\r|\n", generated)[1].startswith("y = 2; _atomis_probe("))
        ast.parse(generated)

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
            "_atomis_log": lambda *args: None,
            "_atomis_log_loop": lambda *args: None,
            "_atomis_print": lambda printer, *args: printer,
            "_atomis_print_loop": lambda printer, *args: printer,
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
            "_atomis_print": lambda printer, *args: markers.append(args[0]) or printer,
            "_atomis_print_loop": lambda printer, *args: markers.append(args[0]) or printer,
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
        self.assertIn("print('mine', file=buf)\n", generated)

    def test_a_print_to_file_none_is_a_stdout_print(self):
        # `file=None` is print's default, not a file of the program's: it
        # keeps its marker, and the loop attribution with it.
        generated, markers, _ = self._run(
            "print('value', file=None)\n"
            "for i in range(2):\n"
            "    print(i, file=None)\n"
        )
        self.assertEqual(markers, [1, 1, 1])
        self.assertIn("_atomis_print(print, 1, 1, 1, 1)('value', file=None)", generated)
        self.assertIn('_atomis_print_loop(print, 1, 1, 3, 5, 2, 1, "i", i)(i, file=None)', generated)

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


def _run_instrumented(source, env=None, timeout=None, files=()):
    """Instruments `source` and runs it the way the server does: the real
    runtime on PYTHONPATH and fd 3 open for probe records. Returns stdout
    and the probe records."""
    import json
    import os
    import shutil
    import subprocess
    import sys
    import tempfile

    here = os.path.dirname(os.path.abspath(__file__))
    with tempfile.TemporaryDirectory() as directory:
        result = instrument(source, "file:///main.py", True, [], 0)
        main = os.path.join(directory, "main.py")
        with open(main, "w", encoding="utf-8") as handle:
            handle.write(result["generated"])
        for name, text in files:
            with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
                handle.write(text)
        shutil.copy(
            os.path.join(here, "..", "runtime", "sitecustomize.py"), directory
        )
        read_end, write_end = os.pipe()
        with os.fdopen(read_end, "rb") as probes:
            process = subprocess.Popen(
                [sys.executable, main],
                cwd=directory,
                env={**os.environ, "PYTHONPATH": directory, **(env or {})},
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                # The pipe ends are close-on-exec; only the inheritable
                # copy made on fd 3 survives into the program.
                close_fds=False,
                preexec_fn=lambda: os.dup2(write_end, 3),
            )
            os.close(write_end)
            # Read on the side: a program that fills its stdout pipe first
            # would wait for this one forever.
            import threading

            chunks = []
            reader = threading.Thread(target=lambda: chunks.append(probes.read()))
            reader.start()
            try:
                stdout, stderr = process.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                reader.join()
                raise AssertionError("the program hung") from None
            reader.join()
            records = chunks[0]
        if process.returncode != 0:
            raise AssertionError(stderr.decode())
    return stdout.decode(errors="replace"), [json.loads(line) for line in records.splitlines()]


def _loop_values(stdout):
    """Each printed line with the loop value its marker carries, or None."""
    return [
        (text, marker[1] if marker[0] else None)
        for text, *marker in re.findall(
            "([^\\n]*)\\n\x1eATOMIS_LOG:\\d+:\\d+:\\d+(?:(:\\d+:\\d+:\\w+:)([^\x1f]*))?\x1f", stdout
        )
    ]


def _repr_of_the_runtime():
    """How the runtime shortens a value, made as it makes it."""
    import reprlib

    short = reprlib.Repr()
    short.maxstring = short.maxother = 512
    short.maxlist = short.maxtuple = short.maxset = short.maxfrozenset = short.maxdict = 64
    short.maxlevel = 4
    return short


class UnboundLoopVariableTests(unittest.TestCase):
    """Python takes a name away: at the end of `except … as name`, and with
    `del`. A marker that then read it ended a good program."""

    BODY = (
        "    for e in ['1', 'x']:\n"
        "        print('before')\n"
        "        try:\n"
        "            int(e)\n"
        "        except ValueError as e:\n"
        "            print('bad')\n"
        "        print('after')\n"
    )
    SEEN = [("before", "'1'"), ("after", "'1'"), ("before", "'x'"), ("bad", None), ("after", None)]

    def test_a_handler_that_takes_the_loop_variable(self):
        for scope in ("if True:\n%s", "def f():\n%sf()\n", "async def f():\n%simport asyncio\nasyncio.run(f())\n"):
            with self.subTest(scope):
                stdout, _ = _run_instrumented(scope % self.BODY)
                self.assertEqual(_loop_values(stdout), self.SEEN)

    def test_a_handler_in_the_body_of_a_class(self):
        # A function there does not see the names of the class: no value,
        # and never the one of a global of the same name.
        stdout, _ = _run_instrumented("e = 'global'\nclass C:\n" + self.BODY)
        self.assertEqual([text for text, _ in _loop_values(stdout)], [text for text, _ in self.SEEN])
        self.assertNotIn("global", stdout)

    def test_del_of_the_loop_variable(self):
        stdout, _ = _run_instrumented(
            "for x in [1, 2]:\n    print('has')\n    del (x)\n    print('gone')\n"
            "n = 1\nwhile n:\n    del n\n    print('while')\n    n = 0\n"
            "for a, b in [(1, 2)]:\n    del b, a\n    print('pair')\n"
        )
        self.assertEqual(
            _loop_values(stdout),
            [("has", "1"), ("gone", None), ("has", "2"), ("gone", None), ("while", None), ("pair", None)],
        )

    def test_a_function_that_takes_a_global_or_a_nonlocal(self):
        stdout, _ = _run_instrumented(
            "def drop():\n    global x\n    del x\n"
            "for x in [1]:\n    drop()\n    print('global')\n"
            "def outer():\n    def inner():\n        nonlocal y\n        del y\n"
            "    for y in [1]:\n        inner()\n        print('nonlocal')\n"
            "outer()\n"
        )
        self.assertEqual(_loop_values(stdout), [("global", None), ("nonlocal", None)])

    def test_a_name_that_stays_is_read_as_before(self):
        # Another loop's handler, or one of another function, says nothing
        # about this variable: no function is made only to read it.
        result = instrument(
            "for e in [1]:\n    print(e)\n    def f():\n        try: pass\n        except E as e: pass\n"
            "for x in [1]:\n    try: pass\n    except E as e: pass\n    print(x)\n",
            "file:///main.py", True, [], 1,
        )
        self.assertNotIn("lambda", result["generated"])


class RuntimeTests(unittest.TestCase):
    def test_a_file_of_the_program_named_as_a_module_the_runtime_uses(self):
        # The folder of the program is on the path before the standard
        # library when the runtime starts, as it is for the program.
        files = [
            ("json.py", "print('my json')\ndef mine(): return 'json of the program'\n"),
            ("keyword.py", "words = ['if', 'else']\n"),
            ("reprlib.py", "print('never imported')\n"),
        ]
        stdout, records = _run_instrumented(
            "import json\nimport keyword\ntext = json.mine()\nwords = keyword.words\n", files=files
        )
        # Its own modules, run when it imports them, and no other.
        self.assertEqual(stdout, "my json\n")
        self.assertEqual([r["preview"] for r in records], ["'json of the program'", "['if', 'else']"])

    def test_the_runtime_leaves_the_path_and_the_modules_as_they_were(self):
        source = (
            "import sys, os\n"
            "path = [os.path.basename(p) for p in sys.path[:2]]\n"
            "here = os.path.basename(os.path.dirname(os.path.abspath(__file__)))\n"
            "same = path == [here, here]\n"
        )
        _, records = _run_instrumented(source)
        self.assertEqual({r["name"]: r["preview"] for r in records}["same"], "True")

    def test_a_probe_heavy_loop_finishes_and_ends_on_its_last_value(self):
        stdout, records = _run_instrumented(
            "def f(n): y=n*2; return y\n"
            "for i in range(20000): x = f(i)\n"
            "print(x)\n"
        )
        # The program's own output is untouched (the marker is the log's).
        self.assertTrue(stdout.startswith("39998\n"), stdout)
        last = {r["name"]: (r["preview"], r["hits"]) for r in records}
        # The last iteration's value with every hit counted, from a few
        # hundred records instead of 40,000.
        self.assertEqual(last, {"y": ("39998", 20000), "x": ("39998", 20000)})
        self.assertLess(len(records), 300)
        self.assertEqual([r["sequence"] for r in records], list(range(len(records))))
        first = [r["hits"] for r in records if r["name"] == "x"][:100]
        self.assertEqual(first, list(range(1, 101)))

    def test_a_loop_past_the_first_hits_shows_its_last_iteration(self):
        _, records = _run_instrumented(
            "total = 0\n"
            "for i in range(500): total += i; seen = total\n"
            "for i in range(300): label = 'item %d' % i\n"
        )
        last = {r["name"]: (r["preview"], r["hits"]) for r in records}
        self.assertEqual(last["seen"], ("124750", 500))
        self.assertEqual(last["label"], ("'item 299'", 300))

    def test_a_slow_loop_keeps_sending_its_latest_value(self):
        _, records = _run_instrumented(
            "import time\n"
            "for i in range(250):\n"
            "    tick = i\n"
            "    time.sleep(0.002)\n"
        )
        ticks = [r for r in records if r["name"] == "tick"]
        # The first hundred, then the latest every 100 ms, then the last.
        self.assertGreater(len(ticks), 102)
        self.assertEqual((ticks[-1]["preview"], ticks[-1]["hits"]), ("249", 250))

    def test_a_value_kept_is_the_one_of_its_hit(self):
        # Changed after its last hit, and shown as it was at it: with the
        # text that the first hits, which are never kept, have.
        values = {
            "number": ("i", 299),
            "text": ("'a' * 3000", "a" * 3000),
            "row": ("row", [299, 1.5, True, None, "x"]),
            "long": ("long", [299] + [0] * 199),
            "grid": ("grid", [[299], [], [[2], {"k": [299]}]]),
            "pair": ("(i, grid[0])", (299, [299])),
            "one": ("(i,)", (299,)),
            "table": ("table", {"b": 299, "a": [1], (1, 2): 3}),
            "names": ("names", {"c", "a", "b"}),
            "deep": ("[[[[[i]]]]]", [[[[[299]]]]]),
            "raw": ("bytes(3)", bytes(3)),
            "empty": ("[[], {}, (), set()]", [[], {}, (), set()]),
        }
        stdout, records = _run_instrumented(
            "row = [0, 1.5, True, None, 'x']\n"
            "long = [0] * 200\n"
            "grid = [[0], [], [[2], {'k': [0]}]]\n"
            "table = {'b': 0, 'a': [1], (1, 2): 3}\n"
            "names = {'c', 'a', 'b'}\n"
            "me = []\n"
            "me.append(me)\n"
            "for i in range(300):\n"
            "    row[0] = long[0] = grid[0][0] = grid[2][1]['k'][0] = table['b'] = i\n"
            + "".join(f"    v_{name} = {text}\n" for name, (text, _) in values.items())
            + "    v_me = me\n"
            "row[0] = long[0] = grid[0][0] = grid[2][1]['k'][0] = table['b'] = -1\n"
            "names.clear()\n"
            "print('done')\n"
        )
        self.assertIn("done", stdout)
        last = {r["name"]: r for r in records}
        direct = _repr_of_the_runtime()
        for name, (_, value) in values.items():
            record = last[f"v_{name}"]
            preview = direct.repr(value)
            shown = preview if len(preview) <= 512 else preview[:512] + "…"
            self.assertEqual((record["preview"], record["hits"]), (shown, 300), name)
            self.assertEqual(record["typeName"], type(value).__name__)
        self.assertEqual(last["v_me"]["preview"], "[[[[[...]]]]]")

    def test_a_held_value_is_freed_when_the_program_frees_it(self):
        stdout, _ = _run_instrumented(
            "class R:\n"
            "    def __del__(self): print('freed')\n"
            "for i in range(150):\n"
            "    r = R()\n"
            "del r\n"
            "print('after')\n"
        )
        import re

        printed = re.sub("\x1e[^\x1f]*\x1f", "", stdout)
        # Holding the last `r` for later would print its "freed" late.
        self.assertEqual(printed.split(), ["freed"] * 150 + ["after"])

    def test_a_class_whose_metaclass_is_unhashable_runs_on(self):
        stdout, records = _run_instrumented(
            "class Meta(type):\n"
            "    __hash__ = None\n"
            "class T(metaclass=Meta):\n"
            "    pass\n"
            "for i in range(150):\n"
            "    t = T()\n"
            "print('done')\n"
        )
        # Hit 101 asked whether T was one of the kept types by hashing it.
        self.assertIn("done", stdout)
        self.assertEqual(records[-1]["name"], "t")
        self.assertEqual(records[-1]["hits"], 150)

    def test_a_slow_repr_cannot_replace_a_newer_value(self):
        _, records = _run_instrumented(
            "import threading\n"
            "started, newer = threading.Event(), threading.Event()\n"
            "class Slow:\n"
            "    def __init__(self, n, wait):\n"
            "        self.n, self.wait = n, wait\n"
            "    def __repr__(self):\n"
            "        if self.wait:\n"
            "            started.set()\n"
            "            newer.wait()\n"
            "        return 'Slow(%d)' % self.n\n"
            "def probe(s):\n"
            "    v = s\n"
            "for i in range(100):\n"
            "    probe(Slow(i, False))\n"
            "# Hit 101 here, so the periodic send is not due again for 100 ms.\n"
            "probe(Slow(100, False))\n"
            "late = threading.Thread(target=probe, args=(Slow(-1, True),))\n"
            "late.start()\n"
            "started.wait()\n"
            "probe(Slow(103, False))\n"
            "newer.set()\n"
            "late.join()\n"
        )
        last = [r for r in records if r["name"] == "v"][-1]
        # Hit 102 finished formatting after hit 103 was kept.
        self.assertEqual((last["preview"], last["hits"]), ("Slow(103)", 103))

    def test_a_probes_records_leave_in_hit_order(self):
        _, records = _run_instrumented(
            "import threading\n"
            "started, newer = threading.Event(), threading.Event()\n"
            "class Slow:\n"
            "    def __init__(self, n, wait):\n"
            "        self.n, self.wait = n, wait\n"
            "    def __repr__(self):\n"
            "        if self.wait:\n"
            "            started.set()\n"
            "            newer.wait()\n"
            "        return 'Slow(%d)' % self.n\n"
            "def probe(s):\n"
            "    v = s\n"
            "for i in range(98):\n"
            "    probe(Slow(i, False))\n"
            "late = threading.Thread(target=probe, args=(Slow(-1, True),))\n"
            "late.start()\n"
            "started.wait()\n"
            "probe(Slow(100, False))\n"
            "newer.set()\n"
            "late.join()\n"
        )
        hits = [r["hits"] for r in records if r["name"] == "v"]
        # Hit 99 finished formatting after hit 100 was sent: sent after it,
        # it was the value the editor kept.
        self.assertEqual(hits, sorted(set(hits)))
        last = [r for r in records if r["name"] == "v"][-1]
        self.assertEqual((last["preview"], last["hits"]), ("Slow(100)", 100))

    def test_threads_printing_at_once_keep_their_own_markers(self):
        stdout, _ = _run_instrumented(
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
        )
        import re

        frames = stdout[:-1].split("\x1f") if stdout.endswith("\x1f") else [stdout]
        self.assertEqual(len(frames), 8 * 300)
        frame = re.compile(r"worker \d+ step (\d+)\n\x1eATOMIS_LOG:0:5:9:4:5:k:(\d+)")
        for text in frames:
            match = frame.fullmatch(text)
            # Text and marker written apart, another thread's line (or part
            # of it: print writes each argument apart) came between them.
            self.assertTrue(match and match[1] == match[2], repr(text))

    def test_a_print_is_written_as_it_was(self):
        stdout, _ = _run_instrumented(
            "import builtins, sys\n"
            "print('a', 1, sep='-', end='!', flush=True)\n"
            "print('err', file=sys.stderr)\n"
            "def shout(*args, **kwargs):\n"
            "    sys.stdout.write('LOUD ')\n"
            "def program(print):\n"
            "    print('own')\n"
            "program(shout)\n"
            "saved = builtins.print\n"
            "builtins.print = shout\n"
            "print('patched')\n"
            "builtins.print = saved\n"
            "import io, contextlib\n"
            "with contextlib.redirect_stdout(io.StringIO()) as captured:\n"
            "    print('captured')\n"
            "print(captured.getvalue(), end='')\n"
        )
        # The builtin's own text with its marker; the program's print called
        # as written, its marker after it; a redirected stdout gets the text
        # alone, as before.
        self.assertEqual(
            stdout,
            "a-1!\x1eATOMIS_LOG:0:2:1\x1f"
            "LOUD \x1eATOMIS_LOG:0:7:5\x1f"
            "LOUD \x1eATOMIS_LOG:0:11:1\x1f"
            "captured\n\x1eATOMIS_LOG:0:16:1\x1f",
        )

    def test_a_marker_the_stream_cannot_encode_never_fails_the_print(self):
        # An ASCII stdout: the loop value's preview cannot be encoded, the
        # program's own text can. The print happens; the marker is dropped.
        stdout, _ = _run_instrumented(
            "for s in ['\u00e9']:\n"
            "    print('ok')\n"
            "print('after')\n",
            env={"PYTHONIOENCODING": "ascii"},
        )
        self.assertEqual(stdout, "ok\nafter\n\x1eATOMIS_LOG:0:3:1\x1f")

    def test_a_print_running_the_programs_code_writes_as_it_did(self):
        # __str__ is the program's code: what it prints itself comes after
        # the text print had written, and a failure halfway leaves that
        # text written, as print does.
        stdout, _ = _run_instrumented(
            "class Loud:\n"
            "    def __str__(self):\n"
            "        print('inner')\n"
            "        return 'loud'\n"
            "class Bad:\n"
            "    def __str__(self):\n"
            "        raise ValueError('no')\n"
            "print('prefix', Loud(), flush=True)\n"
            "try:\n"
            "    print('before', Bad())\n"
            "except ValueError:\n"
            "    pass\n"
            "print('a', end='')\n"
            "print('b')\n"
        )
        self.assertEqual(
            stdout,
            "prefix inner\n\x1eATOMIS_LOG:0:3:9\x1floud\n\x1eATOMIS_LOG:0:8:1\x1f"
            "before "
            "a\x1eATOMIS_LOG:0:13:1\x1fb\n\x1eATOMIS_LOG:0:14:1\x1f",
        )

    def test_a_str_that_waits_on_a_printing_thread_does_not_hang(self):
        # The program's __str__ waits for a thread that prints: run under
        # the print lock, it would wait forever.
        stdout, _ = _run_instrumented(
            "import threading\n"
            "class Waits:\n"
            "    def __str__(self):\n"
            "        worker = threading.Thread(target=lambda: print('worker'))\n"
            "        worker.start()\n"
            "        worker.join()\n"
            "        return 'done'\n"
            "print('value', Waits())\n",
            timeout=20,
        )
        self.assertEqual(stdout, "value worker\ndone\n\x1eATOMIS_LOG:0:8:1\x1f")

    def test_a_flush_flag_that_waits_on_a_printing_thread_does_not_hang(self):
        # `flush=` of the program's own: its truthiness is its code, and it
        # waits for a thread that prints. Run under the print lock, it
        # would wait forever.
        stdout, _ = _run_instrumented(
            "import threading\n"
            "def work():\n"
            "    print('worker')\n"
            "class Flag:\n"
            "    def __bool__(self):\n"
            "        worker = threading.Thread(target=work)\n"
            "        worker.start()\n"
            "        worker.join()\n"
            "        return True\n"
            "print('value', flush=Flag())\n",
            timeout=20,
        )
        self.assertEqual(
            stdout, "worker\n\x1eATOMIS_LOG:0:3:5\x1fvalue\n\x1eATOMIS_LOG:0:10:1\x1f"
        )

    def test_the_run_wide_budget_stops_every_probe(self):
        _, records = _run_instrumented(
            "".join(f"def f{n}(i): v{n} = i; return v{n}\n" for n in range(150))
            + "fs = [" + ", ".join(f"f{n}" for n in range(150)) + "]\n"
            + "for i in range(100):\n    for f in fs: f(i)\n"
        )
        # 10,000 while the program ran, then each probe's waiting value.
        self.assertGreater(len(records), 10_000)
        self.assertLessEqual(len(records), 10_000 + 151)
        last = {r["name"]: (r["preview"], r["hits"]) for r in records}
        self.assertEqual({value for name, value in last.items() if name != "fs"}, {("99", 100)})

    def test_bytes_previews_slice_before_repr(self):
        stdout, records = _run_instrumented(
            "import time\n"
            "data = bytes(50_000_000)\n"
            "buffer = bytearray(data)\n"
            "start = time.perf_counter()\n"
            "for _ in range(10): copy = data\n"
            "for _ in range(10): other = buffer\n"
            "print(time.perf_counter() - start)\n"
        )
        # Twenty full reprs of 50 MB took over a second; sliced first, the
        # probes cost microseconds.
        self.assertLess(float(stdout.split()[0]), 0.4)
        previews = {r["name"]: r["preview"] for r in records}
        self.assertTrue(previews["copy"].startswith("b'\\x00"), previews["copy"])
        self.assertTrue(previews["other"].startswith("bytearray(b'\\x00"))
        self.assertLessEqual(len(previews["data"]), 513)

    def test_a_user_class_named_bytes_is_not_sliced(self):
        stdout, records = _run_instrumented(
            "class bytes:\n"
            "    def __getitem__(self, index): raise SystemExit('sliced')\n"
            "    def __repr__(self): return '<mine>'\n"
            "mine = bytes()\n"
            "print('ok')\n"
        )
        self.assertTrue(stdout.startswith("ok"))
        self.assertEqual([r["preview"] for r in records if r["name"] == "mine"], ["<mine>"])


if __name__ == "__main__":
    unittest.main()
