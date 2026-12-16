#!/usr/bin/env python3
"""Deterministic simulation of ReadyV2 prefix-cache anchor publication.

This is a SIMULATION / MODEL, not measured production data. It models one
multi-turn growing prompt chain and reports ReadyV2 anchors published per
request and coordinator anchor upserts for three provider strategies:

  * parent_positions_only: parent dba7f9ef, announces only this request's
    durable boundary positions.
  * full_anchor_always: the Wave-1 flag-on path before cross-request dedupe
    (255cca6344), announcing the bounded full currently durable anchor set on
    every nonempty publish, ignoring positions and without cross-request dedupe.
  * full_anchor_deduped: DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS=1, empty
    positions guard plus a 60 s cross-request identical-set dedupe and a
    16-anchor cap (earliest plus deepest 15).

Python standard library only. Output is Markdown followed by JSON.
"""

from __future__ import annotations

import argparse
import json
from dataclasses import dataclass, field
from typing import Any


DEFAULT_ASSUMPTIONS = [
    "Single conversation chain with one request per simulated turn; deterministic model only (no GPU, network or host measurement).",
    "A normal turn grows prompt_tokens by tokens_per_turn and commits one complete checkpoint at the deepest whole block boundary at or below prompt_tokens; that endpoint becomes a fresh durable anchor in the current cache epoch.",
    "A skip-write turn (--skip-write-turns) commits no checkpoint, so positions is empty, modeling a donation refused or skipped (for example write_rate_limited, skipped_novel or a floor refusal).",
    "A duplicate turn (--duplicate-turns) repeats the previous turn's prompt and publishes its already-durable boundary position (nonempty positions, unchanged anchor set), modeling a re-publication for an already-durable endpoint.",
    "An anchor is fresh when created no more than --ttl-seconds earlier; sliding-hit TTL extension is not modeled. Only anchors at or below the request's prompt_tokens are in the prompt chain.",
    "parent_positions_only announces the fresh valid anchors among positions only, deduped within one request; empty positions emit no ReadyV2 receipt.",
    "full_anchor_always models the Wave-1 255cca6344 flag-on path before cross-request dedupe: an empty positions turn emits nothing (the same guard as full_anchor_deduped), and every nonempty publish emits the capped fresh durable anchor set regardless of positions with no cross-request dedupe. (Older f0aa4bb2 had no empty-positions guard and would also emit on a skip-write turn.)",
    "full_anchor_deduped models DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS=1: empty positions emit nothing; the emitted set is capped at anchor_cap (earliest plus the deepest anchor_cap-1); an identical set is suppressed while less than reannounce_seconds has elapsed since the last announcement in the same epoch; a changed set or elapsed interval re-emits; an epoch change clears durable anchors and the dedupe state.",
    "coordinator_anchor_upserts counts one holder upsert per anchor entry received in ReadyV2 ready_anchors arrays (sum of anchor counts across emitted receipts); no coordinator-side duplicate suppression is modeled.",
    "All values are simulated from these assumptions, not measured provider or coordinator data.",
]


@dataclass(frozen=True)
class Config:
    turns: int
    block_size: int
    initial_prompt_tokens: int
    tokens_per_turn: int
    request_interval_seconds: float
    ttl_seconds: float
    reannounce_seconds: float
    anchor_cap: int
    skip_write_turns: frozenset[int] = field(default_factory=frozenset)
    duplicate_turns: frozenset[int] = field(default_factory=frozenset)
    epoch_change_turn: int = 0


@dataclass
class DurableAnchor:
    position: int
    created_at: float
    epoch: int


def parse_turn_set(raw: str, turns: int, name: str) -> frozenset[int]:
    if not raw.strip():
        return frozenset()
    result: set[int] = set()
    for part in raw.replace(";", ",").split(","):
        part = part.strip()
        if not part:
            continue
        try:
            turn = int(part)
        except ValueError as exc:
            raise ValueError(f"{name} must be comma-separated turn numbers") from exc
        if not 1 <= turn <= turns:
            raise ValueError(f"{name} turn {turn} outside 1..{turns}")
        result.add(turn)
    return frozenset(result)


def capped_anchors(positions: list[int], cap: int) -> list[int]:
    ordered = sorted(set(positions))
    if len(ordered) <= cap:
        return ordered
    if cap == 1:
        return [ordered[0]]
    return [ordered[0]] + ordered[-(cap - 1):]


def build_turns(cfg: Config) -> list[dict[str, Any]]:
    """Build the deterministic per-turn chain scenario."""
    turns: list[dict[str, Any]] = []
    current_prompt = cfg.initial_prompt_tokens
    last_written_position: int | None = None
    last_prompt_tokens = cfg.initial_prompt_tokens
    durable: list[DurableAnchor] = []
    epoch = 0

    for index in range(cfg.turns):
        turn = index + 1
        now = index * cfg.request_interval_seconds
        epoch_changed = cfg.epoch_change_turn == turn
        if epoch_changed:
            epoch += 1
            durable = []
            last_written_position = None

        if turn in cfg.duplicate_turns:
            prompt_tokens = last_prompt_tokens
            positions = [last_written_position] if last_written_position is not None else []
            kind = "duplicate"
        elif turn in cfg.skip_write_turns:
            prompt_tokens = current_prompt
            positions = []
            kind = "skip_write"
            current_prompt += cfg.tokens_per_turn
            last_prompt_tokens = prompt_tokens
        else:
            prompt_tokens = current_prompt
            deepest = (prompt_tokens // cfg.block_size) * cfg.block_size if prompt_tokens > 0 else 0
            known = {anchor.position for anchor in durable if anchor.epoch == epoch}
            if deepest > 0 and deepest not in known:
                positions = [deepest]
                durable.append(DurableAnchor(position=deepest, created_at=now, epoch=epoch))
                last_written_position = deepest
            else:
                positions = []
            kind = "normal"
            current_prompt += cfg.tokens_per_turn
            last_prompt_tokens = prompt_tokens

        turns.append({
            "turn": turn,
            "time_seconds": now,
            "prompt_tokens": prompt_tokens,
            "kind": kind,
            "positions": list(positions),
            "epoch": epoch,
            "epoch_changed": epoch_changed,
            "durable_snapshot": [anchor for anchor in durable if anchor.epoch == epoch],
        })
    return turns


def simulate(mode: str, cfg: Config, turns: list[dict[str, Any]]) -> dict[str, Any]:
    per_request: list[dict[str, Any]] = []
    last_announced: list[int] | None = None
    last_announced_at: float | None = None
    announced_epoch: int | None = None
    active_epoch: int | None = None

    for turn in turns:
        now = float(turn["time_seconds"])
        epoch = int(turn["epoch"])
        if active_epoch != epoch:
            active_epoch = epoch
            last_announced = None
            last_announced_at = None
            announced_epoch = None

        prompt_tokens = int(turn["prompt_tokens"])
        positions = [int(p) for p in turn["positions"]]
        fresh_durable = [
            anchor.position
            for anchor in turn["durable_snapshot"]
            if anchor.epoch == epoch
            and anchor.position <= prompt_tokens
            and now - anchor.created_at <= cfg.ttl_seconds
        ]

        emitted = True
        suppressed_reason: str | None = None
        anchors: list[int] = []

        if mode == "parent_positions_only":
            valid_positions = {
                anchor.position
                for anchor in turn["durable_snapshot"]
                if anchor.epoch == epoch
                and anchor.position <= prompt_tokens
                and now - anchor.created_at <= cfg.ttl_seconds
            }
            anchors = sorted({p for p in positions if p in valid_positions})
            if not anchors:
                emitted = False
        elif mode == "full_anchor_always":
            if not positions:
                emitted = False
                suppressed_reason = "empty_positions_guard"
            else:
                anchors = capped_anchors(fresh_durable, cfg.anchor_cap)
                if not anchors:
                    emitted = False
        elif mode == "full_anchor_deduped":
            if not positions:
                emitted = False
                suppressed_reason = "empty_positions_guard"
            else:
                anchors = capped_anchors(fresh_durable, cfg.anchor_cap)
                if not anchors:
                    emitted = False
                elif (
                    announced_epoch == epoch
                    and anchors == last_announced
                    and last_announced_at is not None
                    and now - last_announced_at < cfg.reannounce_seconds
                ):
                    emitted = False
                    suppressed_reason = "identical_set_within_reannounce_interval"
                    anchors = []
                else:
                    last_announced = list(anchors)
                    last_announced_at = now
                    announced_epoch = epoch
        else:
            raise ValueError(f"unknown mode: {mode}")

        per_request.append({
            "turn": turn["turn"],
            "time_seconds": now,
            "prompt_tokens": prompt_tokens,
            "turn_kind": turn["kind"],
            "positions": positions,
            "ready_emitted": emitted,
            "anchors_published": anchors,
            "anchor_count": len(anchors),
            "suppressed_reason": suppressed_reason,
        })

    total_anchors = sum(row["anchor_count"] for row in per_request)
    receipts = sum(1 for row in per_request if row["ready_emitted"])
    counts = [row["anchor_count"] for row in per_request]
    return {
        "per_request": per_request,
        "summary": {
            "ready_receipts": receipts,
            "total_anchors_published": total_anchors,
            "mean_anchors_per_request": round(total_anchors / cfg.turns, 3) if cfg.turns else 0.0,
            "max_anchors_per_request": max(counts) if counts else 0,
            "coordinator_anchor_upserts": total_anchors,
        },
    }


MODE_LABELS = {
    "parent_positions_only": "Parent positions-only",
    "full_anchor_always": "Full-anchor always (255cca flag on, no cross-request dedupe)",
    "full_anchor_deduped": "Full-anchor deduped (READY_FULL_ANCHORS=1)",
}


def markdown_report(report: dict[str, Any]) -> str:
    cfg = report["config"]
    lines = [
        "# ReadyV2 prefix-cache anchor simulation (SIMULATION/MODEL — not measured production)",
        "",
        "Deterministic stdlib-only model of one multi-turn growing prompt chain. "
        "These numbers are simulated from documented assumptions, not measured provider or coordinator data.",
        "",
        "## Assumptions",
        "",
    ]
    lines.extend(f"- {item}" for item in report["assumptions"])
    lines.extend([
        "",
        "## Configuration",
        "",
        f"- turns: {cfg['turns']}",
        f"- block_size: {cfg['block_size']}",
        f"- initial_prompt_tokens: {cfg['initial_prompt_tokens']}",
        f"- tokens_per_turn: {cfg['tokens_per_turn']}",
        f"- request_interval_seconds: {cfg['request_interval_seconds']}",
        f"- ttl_seconds: {cfg['ttl_seconds']}",
        f"- reannounce_seconds: {cfg['reannounce_seconds']}",
        f"- anchor_cap: {cfg['anchor_cap']}",
        f"- skip_write_turns: {cfg['skip_write_turns']}",
        f"- duplicate_turns: {cfg['duplicate_turns']}",
        f"- epoch_change_turn: {cfg['epoch_change_turn']}",
        "",
        "## Summary",
        "",
        "| Strategy | ReadyV2 receipts | Total anchors published | Mean anchors/request | Max anchors/request | Coordinator anchor upserts |",
        "|---|---:|---:|---:|---:|---:|",
    ])
    for mode in ("parent_positions_only", "full_anchor_always", "full_anchor_deduped"):
        summary = report["modes"][mode]["summary"]
        lines.append(
            f"| {MODE_LABELS[mode]} | {summary['ready_receipts']} | "
            f"{summary['total_anchors_published']} | {summary['mean_anchors_per_request']} | "
            f"{summary['max_anchors_per_request']} | {summary['coordinator_anchor_upserts']} |"
        )
    lines.extend([
        "",
        "## Per-request anchors published",
        "",
        "| Turn | Time s | Prompt tokens | Turn kind | Positions | Parent positions-only | Full-anchor always (255cca flag on, no dedupe) | Full-anchor deduped (READY_FULL_ANCHORS=1) |",
        "|---:|---:|---:|---|---|---:|---:|---:|",
    ])
    rows = report["modes"]["parent_positions_only"]["per_request"]
    for index, row in enumerate(rows):
        always = report["modes"]["full_anchor_always"]["per_request"][index]
        deduped = report["modes"]["full_anchor_deduped"]["per_request"][index]
        lines.append(
            f"| {row['turn']} | {row['time_seconds']:g} | {row['prompt_tokens']} | {row['turn_kind']} | "
            f"{row['positions'] or '[]'} | {row['anchor_count']} | {always['anchor_count']} | {deduped['anchor_count']} |"
        )
    lines.extend([
        "",
        "Per-request anchor counts only; see JSON for the exact token-count anchor sets and suppression reasons.",
        "",
        "## JSON",
        "",
        "```json",
        json.dumps(report, indent=2, sort_keys=False),
        "```",
    ])
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--turns", type=int, default=20)
    parser.add_argument("--block-size", type=int, default=256)
    parser.add_argument("--initial-prompt-tokens", type=int, default=512)
    parser.add_argument("--tokens-per-turn", type=int, default=512)
    parser.add_argument("--request-interval-seconds", type=float, default=20.0)
    parser.add_argument("--ttl-seconds", type=float, default=1800.0)
    parser.add_argument("--reannounce-seconds", type=float, default=60.0)
    parser.add_argument("--anchor-cap", type=int, default=16)
    parser.add_argument("--skip-write-turns", default="9")
    parser.add_argument("--duplicate-turns", default="10,11")
    parser.add_argument("--epoch-change-turn", type=int, default=0)
    parser.add_argument("--format", choices=("both", "markdown", "json"), default="both")
    args = parser.parse_args(argv)

    try:
        if args.turns < 1:
            raise ValueError("--turns must be >= 1")
        if args.block_size < 1:
            raise ValueError("--block-size must be >= 1")
        if args.initial_prompt_tokens < 0:
            raise ValueError("--initial-prompt-tokens must be >= 0")
        if args.tokens_per_turn < 1:
            raise ValueError("--tokens-per-turn must be >= 1")
        if args.request_interval_seconds < 0 or args.ttl_seconds <= 0 or args.reannounce_seconds <= 0:
            raise ValueError("intervals and TTL must be nonnegative/positive")
        if args.anchor_cap < 1:
            raise ValueError("--anchor-cap must be >= 1")
        if args.epoch_change_turn < 0 or args.epoch_change_turn > args.turns:
            raise ValueError("--epoch-change-turn must be 0 or within 1..turns")
        skip = parse_turn_set(args.skip_write_turns, args.turns, "--skip-write-turns")
        duplicate = parse_turn_set(args.duplicate_turns, args.turns, "--duplicate-turns")
        if skip & duplicate:
            raise ValueError("--skip-write-turns and --duplicate-turns must be disjoint")
        cfg = Config(
            turns=args.turns,
            block_size=args.block_size,
            initial_prompt_tokens=args.initial_prompt_tokens,
            tokens_per_turn=args.tokens_per_turn,
            request_interval_seconds=args.request_interval_seconds,
            ttl_seconds=args.ttl_seconds,
            reannounce_seconds=args.reannounce_seconds,
            anchor_cap=args.anchor_cap,
            skip_write_turns=skip,
            duplicate_turns=duplicate,
            epoch_change_turn=args.epoch_change_turn,
        )
    except ValueError as exc:
        parser.error(str(exc))

    turns = build_turns(cfg)
    modes = {
        mode: simulate(mode, cfg, turns)
        for mode in ("parent_positions_only", "full_anchor_always", "full_anchor_deduped")
    }
    always_total = modes["full_anchor_always"]["summary"]["coordinator_anchor_upserts"]
    deduped_total = modes["full_anchor_deduped"]["summary"]["coordinator_anchor_upserts"]
    parent_total = modes["parent_positions_only"]["summary"]["coordinator_anchor_upserts"]
    report = {
        "schema": 1,
        "label": "simulation_model_not_measured_production",
        "disclaimer": "Deterministic simulation/model only; not measured production provider or coordinator data.",
        "config": {
            "turns": cfg.turns,
            "block_size": cfg.block_size,
            "initial_prompt_tokens": cfg.initial_prompt_tokens,
            "tokens_per_turn": cfg.tokens_per_turn,
            "request_interval_seconds": cfg.request_interval_seconds,
            "ttl_seconds": cfg.ttl_seconds,
            "reannounce_seconds": cfg.reannounce_seconds,
            "anchor_cap": cfg.anchor_cap,
            "skip_write_turns": sorted(cfg.skip_write_turns),
            "duplicate_turns": sorted(cfg.duplicate_turns),
            "epoch_change_turn": cfg.epoch_change_turn,
        },
        "assumptions": DEFAULT_ASSUMPTIONS,
        "modes": modes,
        "comparison": {
            "deduped_vs_full_anchor_always_anchor_reduction": always_total - deduped_total,
            "deduped_vs_full_anchor_always_anchor_reduction_percent": (
                round((always_total - deduped_total) / always_total * 100.0, 2) if always_total else 0.0
            ),
            "full_anchor_always_vs_parent_extra_anchor_upserts": always_total - parent_total,
            "deduped_vs_parent_extra_anchor_upserts": deduped_total - parent_total,
        },
    }

    if args.format in ("both", "markdown"):
        print(markdown_report(report), end="")
    if args.format == "json":
        print(json.dumps(report, indent=2))
    elif args.format == "both":
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
