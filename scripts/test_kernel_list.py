"""Tests of scripts/kernel_list.py. Run: python3 -m unittest scripts/test_kernel_list.py"""

import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from kernel_list import kernel_list  # noqa: E402


def source(library, text, start, options=0):
    return {"library": library, "name": f"n{library}", "utils": True, "source": text, "options": options,
            "start": start, "seconds": 0.1, "thread": 7, "warm": False}


def pipeline(library, function, start, listed=True):
    return {"library": library, "listed": listed, "function": function, "hash_name": function,
            "constants": [[0, 53, [1]]], "start": start, "seconds": 0.1, "thread": 7, "warm": False}


def recording(*entries):
    return "".join(json.dumps(entry) + "\n" for entry in entries)


class KernelListTests(unittest.TestCase):
    def test_times_and_threads_do_not_change_the_list(self):
        first = recording(source(1, "a", 0.0), pipeline(1, "f", 0.1), pipeline(0, "g", 0.2))
        second = recording(source(4, "a", 5.0), pipeline(4, "f", 6.0), pipeline(0, "g", 9.0))
        self.assertEqual(kernel_list(first), kernel_list(second))
        self.assertNotIn("seconds", kernel_list(first))

    def test_repeats_join_and_other_options_do_not(self):
        text = kernel_list(recording(
            source(1, "a", 0), pipeline(1, "f", 1), source(2, "a", 2), pipeline(2, "f", 3), pipeline(2, "h", 4),
            source(3, "a", 5, options=2), pipeline(3, "f", 6)))
        rows = [json.loads(line) for line in text.splitlines()]
        self.assertEqual([(r["library"], r.get("function")) for r in rows],
                         [(1, None), (1, "f"), (1, "h"), (2, None), (2, "f")])

    def test_unlisted_pipelines_are_left_out(self):
        text = kernel_list(recording(source(1, "a", 0), pipeline(-1, "x", 1, listed=False)))
        self.assertEqual(len(text.splitlines()), 1)

    def test_a_broken_recording_is_refused(self):
        with self.assertRaises(ValueError):
            kernel_list(recording(pipeline(3, "f", 0)))
        with self.assertRaises(ValueError):
            kernel_list("")


if __name__ == "__main__":
    unittest.main()
