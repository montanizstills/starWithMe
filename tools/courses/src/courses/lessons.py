"""courses lessons: write a lesson that teaches from each raw note, for a person to review (SWM-354).

This module decides which notes need a lesson, owns the files, and lays every lesson
out the same way. The words come from a writer: any object with `write(note_text) ->
lesson`, where a lesson is the plain dict described in claude_lessons.SCHEMA.
"""
from __future__ import annotations

import hashlib
import os
import re
from pathlib import Path

import yaml

from .model import Course, Lesson, split_note
from .render import markdown_problems

NEW, CHANGED = "new", "changed"  # these two get a lesson written
UNCHANGED, EDITED, BY_HAND, TOO_SHORT = "unchanged", "edited", "by_hand", "too_short"
WRITTEN, FAILED = "written", "failed"

MIN_WORDS = 30  # fewer than this and the lesson would be made up
MAX_GRADE = 12.0  # the last year of US high school

KINDS = {"added": "ADDED, not in the notes", "corrected": "CORRECTED", "unclear": "UNCLEAR in the notes",
         "empty": "EMPTY in the notes, so not taught"}


class LessonError(Exception):
    """No usable lesson for this one note; the other notes still get theirs."""


def note_text(notes: Course, note: Lesson) -> str:
    return (notes.folder / note.file).read_bytes().decode("utf-8")


def empty_sections(text: str) -> list:
    """Headings of the notes with nothing under them yet. The owner fills those in, never the writer."""
    text = re.sub(r"```.*?```", lambda m: m[0].replace("#", "x"), re.sub(r"<!--.*?-->", "", text, flags=re.S), flags=re.S)
    parts = re.split(r"^[ \t]*(#{1,6})[ \t]+(.*)$", split_note(text)[2], flags=re.M)[1:]
    found = []
    for n, (marks, heading, under) in enumerate(zip(parts[::3], parts[1::3], parts[2::3])):
        title = n == 0 and marks == "#"
        has_parts = len(parts) > 3 * n + 3 and len(parts[3 * n + 3]) > len(marks)
        says_something = re.search(r":\W*\w", heading)  # "## At rest: BitLocker, FileVault"
        if not (title or has_parts or says_something or re.search(r"\w", under)):
            found.append(heading.strip(" *:"))
    return found


def status_of(note: Lesson, path: Path) -> str:
    if path.exists():
        front, body = _read(path)
        made = front.get("lesson")
        if not isinstance(made, dict):
            return BY_HAND  # a person wrote it, so it is never ours to replace
        if made.get("notes_hash") == f"sha256:{note.content_hash}":
            return UNCHANGED
        if made.get("text_hash") != _hash(body):
            return EDITED
    if len(note.body.split()) < MIN_WORDS:
        return TOO_SHORT
    return CHANGED if path.exists() else NEW


def write_lesson(notes: Course, note: Lesson, path: Path, writer) -> dict:
    """Writes the lesson file. Returns {"reading_grade", "to_check"}."""
    before = path.read_bytes() if path.exists() else None
    front = {k: v for k, v in _read(path)[0].items() if k != "lesson"} if before else {}
    text = note_text(notes, note)
    lesson = writer.write(text)
    to_check = [{"kind": "empty", "what": heading} for heading in empty_sections(text)] + lesson["for_reviewer"]
    body = render(lesson)
    problems = markdown_problems(split_note(body)[2])
    if problems:
        raise LessonError("the reply would look broken in Canvas: " + "; ".join(problems))
    front["lesson"] = {"notes_hash": f"sha256:{note.content_hash}", "text_hash": _hash(body)}
    text = f"---\n{_for_reviewer(to_check, note, writer.model)}{yaml.safe_dump(front, sort_keys=False, allow_unicode=True)}---\n{body}"
    if (path.read_bytes() if path.exists() else None) != before:
        raise LessonError(f"{path.name} was edited while its lesson was being written, so it was left alone")
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)
    return {"reading_grade": reading_grade(body), "to_check": len(to_check)}


def render(lesson: dict) -> str:
    parts = [f"# {_line(lesson['title'])}", "By the end of this module you can:", _bullets(lesson["outcomes"]),
             "## Why this matters", _block(lesson["why_it_matters"])]
    for s in lesson["sections"]:
        parts += [f"## {_line(s['heading'])}", _block(s["explanation"]), f"**Example:** {_block(s['example'])}",
                  f"**Quick check:** {_block(s['question'])}", _answer(s["answer"])]
    practice = lesson["practice"]
    parts += ["## Try it yourself", _block(practice["situation"]),
              "\n".join(f"{i}. {_line(t)}" for i, t in enumerate(practice["tasks"], 1)), _answer(practice["answer"]),
              "## Words to know", "| Word | What it means |\n| --- | --- |\n" + "\n".join(
                  f"| **{_cell(t['term'])}** | {_cell(t['meaning'])} |" for t in lesson["key_terms"]),
              "## Key points", _bullets(lesson["key_points"])]
    return "\n\n".join(parts) + "\n"


def _for_reviewer(to_check: list, note: Lesson, model: str) -> str:
    """YAML comments, so they stay in the file and never reach Canvas."""
    lines = [f"Written from the notes {note.file} by `courses lessons`, model {model}.",
             "Edit anything below: a lesson you changed is never overwritten."]
    if to_check:
        lines.append("Check these first:")
        lines += [f"- {KINDS[r['kind']]}: {_line(r['what'])}" for r in to_check]
    return "".join(f"# {l}\n" for l in lines)


def _block(text: str) -> str:
    """Free text from the writer: its headings go below ours, and lists get the blank line Canvas needs."""
    out, fenced = [], False
    for line in text.strip().splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
        elif not fenced:
            line = re.sub(r"^ {0,3}#{1,6}\s+", "### ", line)
            item = r"\s*([-*+]|\d+\.)\s"
            if re.match(item, line) and out and out[-1].strip() and not re.match(item, out[-1]):
                out.append("")
        out.append(line)
    return "\n".join(out)


def _line(text: str) -> str:
    return " ".join(text.split())


def _cell(text: str) -> str:
    return _line(text).replace("|", "\\|")


def _bullets(items: list) -> str:
    return "\n".join(f"- {_line(i)}" for i in items)


def _answer(text: str) -> str:
    return f'<details markdown="1">\n<summary>Show the answer</summary>\n\n{_block(text)}\n\n</details>'


def _read(path: Path) -> tuple:
    """(front matter, everything after it)"""
    text = path.read_bytes().decode("utf-8").replace("\r\n", "\n")
    front_text = split_note(text)[0]
    if front_text is None:
        return {}, text
    try:
        front = yaml.safe_load(front_text) or {}
    except yaml.YAMLError:
        front = {}
    return front if isinstance(front, dict) else {}, text.split("\n---", 1)[1].partition("\n")[2]


def _hash(text: str) -> str:
    return "sha256:" + hashlib.sha256(text.encode("utf-8")).hexdigest()


def reading_grade(markdown: str) -> float:
    """Flesch-Kincaid US school grade of the prose. Syllables are counted by vowel groups, so it is approximate."""
    text = re.sub(r"```.*?```", "", markdown, flags=re.S)
    text = re.sub(r"<[^>]+>|`[^`]*`", " ", text)
    sentences = words = syllables = 0
    for line in text.splitlines():
        if line.startswith(("#", "|")):
            continue
        for sentence in re.split(r"[.!?]+(?:\W|$)", line):
            found = re.findall(r"[A-Za-z][A-Za-z']*", sentence)
            if found:
                sentences, words = sentences + 1, words + len(found)
                syllables += sum(_syllables(w.lower()) for w in found)
    if not words:
        return 0.0
    return round(0.39 * words / sentences + 11.8 * syllables / words - 15.59, 1)


def _syllables(word: str) -> int:
    count = len(re.findall(r"[aeiouy]+", word))
    if word.endswith("e") and not word.endswith("le") and count > 1:
        count -= 1
    return max(count, 1)
