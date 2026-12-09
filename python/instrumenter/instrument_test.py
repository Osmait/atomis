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
            '; _atomis_log_loop(1, 7, 11, 5, 10, 1, "i", i)', generated
        )
        self.assertIn("; _atomis_log(1, 7, 14, 1)", generated)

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
        self.assertNotIn("_atomis_log(1, 1, 5", generated)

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

    def test_the_runner_awaits_async_tests_and_runs_class_fixtures(self):
        import json
        import os
        import subprocess
        import sys
        import tempfile

        runner = os.path.join(os.path.dirname(__file__), "..", "test-runner", "atomis_test_runner.py")
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sample_test.py")
            with open(path, "w") as handle:
                handle.write(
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
            read, write = os.pipe()
            subprocess.run(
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
                results = {
                    event["name"]: event["status"]
                    for event in map(json.loads, events)
                    if event["kind"] == "test_result"
                }
        self.assertEqual(
            results,
            {"sample_test.test_async_fails": "failed", "sample_test.Shared.test_uses": "passed"},
        )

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
