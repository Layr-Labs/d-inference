#!/usr/bin/env python3
"""Check a fixed speculative row limit on an isolated loopback provider."""
from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import json
import os
import signal
import sys
import time
from contextlib import contextmanager
from dataclasses import dataclass

MAX_WIDTH = 8
TOKENS = 300
MAX_LINE = 64 * 1024
MAX_METRICS_BYTES = 1 << 20


def burst_widths(limit: int) -> tuple[int, ...]:
    """Exercise both sides of the expected cutoff before returning to light load."""
    widths = {1, 2, 3, 4, MAX_WIDTH}
    if limit > 0:
        widths.add(limit)
    if limit < MAX_WIDTH:
        widths.add(limit + 1)
    return (*sorted(widths), 2, 1)


class Inconclusive(Exception):
    """The available evidence cannot establish a policy result."""


@dataclass(frozen=True)
class Interval:
    start: float
    end: float


@dataclass(frozen=True)
class Counters:
    proposed: int
    active: int
    waiting: int


@dataclass(frozen=True)
class Sample:
    interval: Interval
    counters: Counters


def parse_metrics(metrics: str, model: str, enabled: bool) -> Counters:
    """Match the exact label emitted by MTPPrometheusRenderer."""
    label = '{model=' + json.dumps(model, ensure_ascii=False) + '}'

    def value(name):
        lines = [line for line in metrics.splitlines() if line.startswith(name + "{")]
        if len(lines) != 1:
            raise Inconclusive(f"expected one {name} sample")
        identity, _, count = lines[0].rpartition(" ")
        if identity != name + label or not count.isascii() or not count.isdigit():
            raise Inconclusive(f"unexpected model or malformed {name} sample")
        return int(count)

    if value("mtp_active") != int(enabled):
        raise Inconclusive("unexpected drafter activation")
    return Counters(value("mtp_tokens_proposed_total"), value("kv_active_requests"),
                    value("kv_waiting_requests"))


def stream_interval(response) -> Interval:
    """Exclude stream startup and drain. SSE deltas need not be single tokens."""
    events = []
    usage = None
    for _ in range(4096):
        line = response.readline(MAX_LINE + 1)
        if not line or len(line) > MAX_LINE:
            break
        if not line.startswith(b"data:"):
            continue
        data = line[5:].strip()
        if data == b"[DONE]":
            if type(usage) is not int or usage != TOKENS:
                raise Inconclusive("missing usage or incomplete generation")
            if len(events) < 3:
                raise Inconclusive("too few streamed events")
            margin = max(1, len(events) // 10)
            return Interval(events[margin], events[-margin - 1])
        packet = json.loads(data)
        if "error" in packet:
            raise Inconclusive("provider returned a stream error")
        if packet.get("usage") is not None:
            usage = packet["usage"].get("completion_tokens")
        choices = packet.get("choices", [])
        if len(choices) > 1:
            raise Inconclusive("expected a single choice per stream")
        if choices:
            delta = choices[0]["delta"]
            fields = (delta.get(k) for k in ("content", "reasoning_content", "reasoning"))
            if any(isinstance(part, str) and part for part in fields):
                events.append(time.monotonic())
    raise Inconclusive("missing stream terminator or oversized stream")


def evaluate(streams: list[Interval], samples: list[Sample], limit: int) -> dict:
    # Require the entire metrics read to fall inside every stream's middle.
    start = max(s.start for s in streams)
    end = min(s.end for s in streams)
    if any(a.counters.proposed > b.counters.proposed for a, b in zip(samples, samples[1:])):
        raise Inconclusive("proposal counter reset")
    counts = []
    for sample in samples:
        if start <= sample.interval.start and sample.interval.end <= end:
            if sample.counters.active != len(streams) or sample.counters.waiting:
                raise Inconclusive("unexpected active or queued request count")
            counts.append(sample.counters.proposed)
    if len(counts) < 3:
        raise Inconclusive("insufficient concurrent stream observations")
    delta = counts[-1] - counts[0]
    expected = len(streams) <= limit
    return dict(samples=len(counts), proposals=delta, expect_drafts=expected,
                status="pass" if (delta > 0) == expected else "fail")


class Provider:
    def __init__(self, port, model, key):
        self.port = port
        self.model = model
        self.headers = {"Authorization": "Bearer " + key, "Content-Type": "application/json"}

    @contextmanager
    def request(self, path, body=None):
        # No proxy handling, redirects or retries with the bearer credential.
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        try:
            connection.request("GET" if body is None else "POST", path, body, self.headers)
            with connection.getresponse() as response:
                if response.status != 200:
                    raise Inconclusive(f"{path} returned HTTP {response.status}")
                yield response
        finally:
            connection.close()

    def sample(self, enabled):
        start = time.monotonic()
        with self.request("/metrics") as response:
            data = response.read(MAX_METRICS_BYTES + 1)
        if len(data) > MAX_METRICS_BYTES:
            raise Inconclusive("oversized metrics response")
        return Sample(Interval(start, time.monotonic()), parse_metrics(data.decode(), self.model, enabled))

    def stream(self, index):
        prompt = f"Request {index}. Explain in detail how a refrigerator keeps food cold."
        body = json.dumps(dict(model=self.model, messages=[dict(role="user", content=prompt)],
                               max_tokens=TOKENS, temperature=0, stream=True,
                               stream_options=dict(include_usage=True)))
        with self.request("/v1/chat/completions", body) as response:
            return stream_interval(response)


def burst(provider, width, limit):
    baseline = provider.sample(limit > 0)
    if baseline.counters.active or baseline.counters.waiting:
        raise Inconclusive("provider is not idle before burst")
    samples = [baseline]
    with concurrent.futures.ThreadPoolExecutor(max_workers=width) as pool:
        jobs = [pool.submit(provider.stream, i) for i in range(width)]
        while not any(job.done() for job in jobs):
            samples.append(provider.sample(limit > 0))
            concurrent.futures.wait(jobs, timeout=0.15, return_when=concurrent.futures.FIRST_COMPLETED)
        streams = [job.result() for job in jobs]
    return evaluate(streams, samples, limit)


@contextmanager
def burst_deadline(width, seconds=180):
    # A trickling stream can evade socket inactivity timeouts. Raising in
    # the main thread alone would still wait for the executor's blocked jobs.
    result = dict(width=width, status="inconclusive", reason="burst deadline exceeded")
    message = (json.dumps(result) + "\n").encode()

    def expire(signum, frame):
        try:
            os.write(sys.stdout.fileno(), message)
        finally:
            os._exit(2)

    previous = signal.signal(signal.SIGALRM, expire)
    signal.alarm(seconds)
    try:
        yield
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--api-key-env", required=True)
    parser.add_argument("--max-draft-rows", type=int, choices=range(MAX_WIDTH + 1), required=True,
                        help="expected row limit, zero for a disabled drafter")
    args = parser.parse_args()
    key = os.environ.get(args.api_key_env)
    if not key or not 0 < args.port <= 65535 or not args.model:
        parser.error("provide a valid port, model and populated key variable")
    provider = Provider(args.port, args.model, key)
    failed = False
    for width in burst_widths(args.max_draft_rows):
        try:
            with burst_deadline(width):
                result = burst(provider, width, args.max_draft_rows)
        except Exception as error:
            # Arbitrary HTTP and decoder errors can contain provider output.
            reason = str(error) if isinstance(error, Inconclusive) else type(error).__name__
            print(json.dumps(dict(width=width, status="inconclusive", reason=reason)), flush=True)
            return 2
        print(json.dumps(dict(width=width, **result)), flush=True)
        failed |= result["status"] == "fail"
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
