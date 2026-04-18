#!/usr/bin/env python3
"""Normalize and dedupe the reset-and-run capture log output."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Iterable, List

import typer


app = typer.Typer(help="Normalize and dedupe Snowflake capture logs.")

FUSED_BORDER_RE = re.compile(r"^\+[-]+\+\+[-]+\+$")
BORDER_RE = re.compile(r"^\+[-]+\+$")
BLOCK_START_RE = re.compile(
    r"^\s*(?:"
    r"\d+\)|"
    r"create or replace|"
    r"create|drop|insert|update|show|describe|select|attach|load|install|alter|truncate|delete|copy|use"
    r")\b",
    re.IGNORECASE,
)
NOISE_LINE_RE = re.compile(r"^\[Snowflake Ext INFO\]")


def looks_like_block_start(line: str) -> bool:
    return bool(BLOCK_START_RE.match(line.strip()))


def is_noise_line(line: str) -> bool:
    return bool(NOISE_LINE_RE.match(line.strip()))


def is_table_artifact_line(line: str) -> bool:
    stripped = line.strip()
    return stripped.startswith((
        "|",
        "+",
        "┌",
        "└",
        "├",
        "┘",
        "│",
    ))


def is_sparse_table_artifact_line(line: str) -> bool:
    stripped = line.strip()
    if not is_table_artifact_line(line):
        return False

    text_chars = [ch for ch in stripped if ch.isalnum()]
    return len(text_chars) <= 2


def collapse_redundant_adjacent_lines(lines: List[str]) -> List[str]:
    if not lines:
        return lines

    cleaned = [lines[0]]
    for line in lines[1:]:
        if (
            line == cleaned[-1]
            and line.strip() != ""
            and not is_table_artifact_line(line)
            and not looks_like_block_start(line)
        ):
            continue
        if (
            line == cleaned[-1]
            and is_sparse_table_artifact_line(line)
        ):
            continue
        if line == "" and cleaned[-1] == "":
            continue
        cleaned.append(line)

    return cleaned


def normalize_lines(lines: Iterable[str]) -> List[str]:
    normalized: List[str] = []
    prev_border = None

    for raw_line in lines:
        line = raw_line.rstrip("\r\n")

        if is_noise_line(line):
            continue

        # Handle fused table borders like +----++----+
        if FUSED_BORDER_RE.fullmatch(line):
            left, right = line.split("++", 1)
            if BORDER_RE.fullmatch(left + "+") and BORDER_RE.fullmatch("+" + right):
                for split_line in (left + "+", "+" + right):
                    if BORDER_RE.fullmatch(split_line):
                        if prev_border != split_line:
                            normalized.append(split_line)
                            prev_border = split_line
                    else:
                        prev_border = None
                        normalized.append(split_line)
                continue

        if BORDER_RE.fullmatch(line):
            if prev_border == line:
                continue
            prev_border = line
            normalized.append(line)
            continue

        prev_border = None
        normalized.append(line)

    return normalized


def collapse_repeated_suffix(lines: List[str]) -> List[str]:
    collapsed = list(lines)

    while True:
        changed = False
        length = len(collapsed)

        for chunk in range(length // 2, 1, -1):
            if length >= chunk * 2:
                suffix = collapsed[-chunk:]
                previous = collapsed[length - chunk * 2 : length - chunk]
                if suffix == previous:
                    collapsed = collapsed[: length - chunk]
                    changed = True
                    break

            if length >= chunk * 2 - 1:
                suffix = collapsed[-chunk:]
                previous = collapsed[length - chunk * 2 + 1 : length - chunk + 1]
                if suffix == previous:
                    # Keep one shared seam line.
                    collapsed = collapsed[: length - (chunk - 1)]
                    changed = True
                    break

        if not changed:
            return collapsed


def collapse_repeated_command_lines(lines: List[str]) -> List[str]:
    if not lines:
        return lines

    cleaned = [lines[0]]
    for line in lines[1:]:
        if line == cleaned[-1] and looks_like_block_start(line):
            continue
        cleaned.append(line)

    return cleaned


def collapse_repeated_chunks(lines: List[str]) -> List[str]:
    cleaned: List[str] = []
    i = 0
    total = len(lines)

    while i < total:
        max_chunk = (total - i) // 2
        matched = False

        for chunk in range(max_chunk, 1, -1):
            first = lines[i : i + chunk]
            second = lines[i + chunk : i + chunk * 2]
            if len(second) < chunk:
                continue

            if first != second:
                continue

            repeats = 2
            start = i + chunk * 2
            while start + chunk <= total and lines[i : i + chunk] == lines[start : start + chunk]:
                repeats += 1
                start += chunk

            cleaned.extend(first)
            i += chunk * repeats
            matched = True
            break

        if not matched:
            cleaned.append(lines[i])
            i += 1

    return cleaned


def trim_trailing_blanks(lines: List[str]) -> List[str]:
    index = len(lines)
    while index > 0 and lines[index - 1].strip() == "":
        index -= 1
    return lines[:index]


def dedupe_blocks(lines: List[str]) -> List[str]:
    blocks: List[List[str]] = []
    current_block: List[str] = []

    for line in lines:
        if looks_like_block_start(line) and current_block:
            blocks.append(current_block)
            current_block = []
        current_block.append(line)

    if current_block:
        blocks.append(current_block)

    deduped: List[List[str]] = []

    for block in blocks:
        candidate = collapse_repeated_suffix(trim_trailing_blanks(block))
        if not candidate:
            continue

        if not deduped:
            deduped.append(candidate)
            continue

        previous = deduped[-1]

        if candidate == previous:
            continue

        if len(previous) < len(candidate) and candidate[: len(previous)] == previous:
            deduped[-1] = candidate
            continue

        if len(previous) > len(candidate) and previous[: len(candidate)] == candidate:
            continue

        deduped.append(candidate)

    return [line for block in deduped for line in block]


def format_log(source: Path, destination: Path) -> tuple[int, int]:
    raw_lines = source.read_text(encoding="utf-8", errors="replace").splitlines()
    normalized = normalize_lines(raw_lines)
    normalized = collapse_repeated_command_lines(normalized)
    normalized = collapse_repeated_chunks(normalized)
    normalized = collapse_redundant_adjacent_lines(normalized)
    cleaned = dedupe_blocks(normalized)
    destination.write_text("\n".join(cleaned) + "\n", encoding="utf-8")
    return len(raw_lines), len(cleaned)


@app.command()
def run(
    source: Path = typer.Argument(..., help="Path to raw run log."),
    destination: Path = typer.Argument(..., help="Path to cleaned output log."),
    verbose: bool = typer.Option(False, "--verbose", help="Show counts after dedupe."),
):
    source_count, cleaned_count = format_log(source, destination)

    if verbose:
        try:
            from rich.console import Console
            from rich.theme import Theme

            console = Console(theme=Theme({"info": "blue", "metric": "magenta"}))
            console.print(f"[metric]Source lines[/metric]: [info]{source_count}[/]")
            console.print(f"[metric]Cleaned lines[/metric]: [info]{cleaned_count}[/]")
        except Exception:
            print(f"Source lines: {source_count}")
            print(f"Cleaned lines: {cleaned_count}")


if __name__ == "__main__":
    app()
