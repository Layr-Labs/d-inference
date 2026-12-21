import io
import json
import os
import subprocess
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import mtp_batch_probe as probe
from mtp_batch_probe import Counters, Inconclusive, Interval, Sample


def metrics(count, active=1, requests=0):
    return (f'mtp_active{{model="local/test"}} {active}\n'
            f'kv_active_requests{{model="local/test"}} {requests}\n'
            f'kv_waiting_requests{{model="local/test"}} 0\n'
            f'mtp_tokens_proposed_total{{model="local/test"}} {count}\n')


def stream(usage=300, *, include_usage=True):
    delta = {"choices": [{"delta": {"reasoning_content": "private"}}]}
    events = [delta] * 12
    if include_usage:
        events.append({"usage": {"completion_tokens": usage}})
    return b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" for e in events)


class EvidenceTests(unittest.TestCase):
    def test_exact_model_and_activation(self):
        self.assertEqual(probe.parse_metrics(metrics(23), "local/test", True), Counters(23, 0, 0))
        self.assertEqual(probe.parse_metrics(metrics(0, 0), "local/test", False), Counters(0, 0, 0))
        for invalid in ("", metrics(-1), metrics(1) * 2, metrics(2, 0),
                        metrics(3).replace("test", "other"), metrics(1.5)):
            with self.subTest(invalid=invalid), self.assertRaises(Inconclusive):
                probe.parse_metrics(invalid, "local/test", True)

    def test_requires_usage_and_terminator(self):
        done = b"data: [DONE]\n"
        probe.stream_interval(io.BytesIO(stream() + done))
        for invalid in (stream(), stream(299) + done, stream(True) + done, done,
                        b"data: " + b"x" * probe.MAX_LINE + b"\n" + stream() + done):
            with self.assertRaises(Inconclusive):
                probe.stream_interval(io.BytesIO(invalid))

    def test_excludes_metrics_reads_straddling_the_overlap(self):
        streams = [Interval(0, 9), Interval(2, 8), Interval(1, 10)]
        samples = [Sample(Interval(i, i+1), Counters(n, 3, 0)) for i, n in
                   [(1.5, 1), (3, 9), (4, 9), (6, 9), (7.5, 12)]]
        self.assertEqual(probe.evaluate(streams, samples, 2),
                         dict(samples=3, proposals=0, expect_drafts=False, status="pass"))
        self.assertEqual(probe.evaluate(streams, samples, 3)["status"], "fail")
        with self.assertRaises(Inconclusive):
            probe.evaluate(streams, samples[:3], 2)
        with self.assertRaises(Inconclusive):
            probe.evaluate(streams, samples + [Sample(Interval(10, 11), Counters(0, 3, 0))], 2)

    def test_unexpected_load_invalidates_the_observation(self):
        for active, waiting in [(1, 0), (3, 0), (2, 1)]:
            samples = [Sample(Interval(i, i+1), Counters(i, active, waiting)) for i in range(3)]
            with self.subTest(active=active, waiting=waiting), self.assertRaises(Inconclusive):
                probe.evaluate([Interval(0, 4)] * 2, samples, 2)

    def test_burst_widths_cover_each_cutoff(self):
        for limit in range(9):
            with self.subTest(limit=limit):
                widths = probe.burst_widths(limit)
                self.assertEqual(widths[-2:], (2, 1))
                ramp = widths[:-2]
                self.assertEqual(ramp, tuple(sorted(set(ramp))))
                self.assertEqual((ramp[0], ramp[-1]), (1, 8))
                if limit > 0:
                    self.assertIn(limit, ramp)
                if limit < 8:
                    self.assertIn(limit + 1, ramp)
                if limit in (0, 2):
                    self.assertEqual(widths, (1, 2, 3, 4, 8, 2, 1))

    def test_adjacent_limits_cannot_pass_as_each_other(self):
        for expected in range(9):
            for actual in range(9):
                with self.subTest(expected=expected, actual=actual):
                    results = []
                    for width in probe.burst_widths(expected):
                        streams = [Interval(0, 4)] * width
                        samples = [Sample(Interval(i, i+1), Counters(i if width <= actual else 0, width, 0))
                                   for i in range(3)]
                        results.append(probe.evaluate(streams, samples, expected)["status"])
                    self.assertEqual(all(r == "pass" for r in results), expected == actual)

    def test_limit_and_recovery(self):
        for width in (1, 2, 3, 4, 8, 2, 1):
            samples = [Sample(Interval(i, i+1), Counters(i, width, 0)) for i in range(3)]
            result = probe.evaluate([Interval(0, 4)] * width, samples, 2)
            self.assertEqual(result["status"], "pass" if width <= 2 else "fail")


class LoopbackTests(unittest.TestCase):
    def test_deadline_reports_an_inconclusive_result(self):
        run = subprocess.run(
            [sys.executable, "-c", "import signal, mtp_batch_probe as probe\n"
             "with probe.burst_deadline(3, seconds=1): signal.pause()"],
            cwd=Path(probe.__file__).parent, capture_output=True, text=True, timeout=5)
        self.assertEqual(run.returncode, 2)
        self.assertEqual(json.loads(run.stdout), dict(
            width=3, status="inconclusive", reason="burst deadline exceeded"))

    def run_probe(self, widths, limit):
        # Hold each synthetic burst open for five full-width metrics polls.
        # The simulated provider always drafts through five rows.
        expected = iter(widths)
        width = next(expected)
        active = polls = count = 0
        lock = threading.Lock()
        enough = threading.Event()

        class Server(ThreadingHTTPServer):
            request_queue_size = 16

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                nonlocal polls, count
                if self.path != "/metrics" or self.headers.get("Authorization") != "Bearer test-key":
                    self.send_error(403)
                    return
                with lock:
                    if active and active == width:
                        polls += 1
                        if width <= 5:
                            count += 1
                    body = metrics(count, requests=active).encode()
                    if polls >= 5:
                        enough.set()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                nonlocal active, polls, width
                request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if (self.path != "/v1/chat/completions" or request["model"] != "local/test"
                        or self.headers.get("Authorization") != "Bearer test-key"):
                    self.send_error(400)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                # A metrics read inside the overlap must already see this row.
                with lock:
                    active += 1
                self.wfile.write(stream(include_usage=False))
                if not enough.wait(5):
                    return
                with lock:
                    active -= 1
                    if not active:
                        width = next(expected, None)
                        polls = 0
                        enough.clear()
                self.wfile.write(stream() + b"data: [DONE]\n")

        with Server(("127.0.0.1", 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                run = subprocess.run(
                    [sys.executable, "-I", str(Path(probe.__file__)), "--port", str(server.server_port),
                     "--model", "local/test", "--api-key-env", "TEST_KEY", "--max-draft-rows", str(limit)],
                    capture_output=True, text=True, timeout=30, env=dict(os.environ, TEST_KEY="test-key"))
            finally:
                server.shutdown()
                thread.join()
        self.assertNotIn("test-key", run.stdout + run.stderr)
        self.assertNotIn("private", run.stdout + run.stderr)
        return run.returncode, [json.loads(line) for line in run.stdout.splitlines()]

    def test_active_drafter_when_disabled_is_inconclusive(self):
        code, rows = self.run_probe([1], limit=0)
        self.assertEqual(code, 2)
        self.assertEqual(rows, [dict(width=1, status="inconclusive", reason="unexpected drafter activation")])

    def test_cli_passes_the_matching_limit(self):
        widths = [1, 2, 3, 4, 5, 6, 8, 2, 1]
        code, rows = self.run_probe(widths, limit=5)
        self.assertEqual(code, 0)
        self.assertEqual([row["width"] for row in rows], widths)
        self.assertEqual([row["status"] for row in rows], ["pass"] * len(widths))

    def test_cli_detects_one_extra_drafting_row_and_checks_recovery(self):
        widths = [1, 2, 3, 4, 5, 8, 2, 1]
        code, rows = self.run_probe(widths, limit=4)
        self.assertEqual(code, 1)
        self.assertEqual([row["width"] for row in rows], widths)
        self.assertEqual([row["status"] for row in rows],
                         ["fail" if width == 5 else "pass" for width in widths])
        mismatch = rows[widths.index(5)]
        self.assertGreater(mismatch["proposals"], 0)
        self.assertFalse(mismatch["expect_drafts"])
