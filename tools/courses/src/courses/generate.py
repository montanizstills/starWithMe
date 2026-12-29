"""courses generate: write a quiz file for each lesson note, for a person to review (SWM-221).

This module decides which notes need a quiz and owns the files. The questions
come from a writer: any object with `write(note_text) -> [question]`, where a
question is the plain dict described in claude_writer.SCHEMA. Another model is
another writer (Strategy); nothing here changes.
"""
from __future__ import annotations

import os
import random
import re
import textwrap
from pathlib import Path

import yaml

from .model import Course, Lesson, check_quiz

NEW, CHANGED = "new", "changed"  # these two get a quiz written
UNCHANGED, STALE, BY_HAND = "unchanged", "stale", "by_hand"
WRITTEN, FAILED = "written", "failed"

HEADER = """\
# Generated from {note} by `courses generate` (SWM-221), model {model}.
# Check every question and answer, fix what is wrong, then set reviewed: true.
# Until then `courses apply` skips this quiz. answer_weight 100 = correct.
"""
QUOTE_MISSING = "CHECK THIS ONE: these words are not in the note"


class QuizError(Exception):
    """No usable quiz for this one note; the other notes still get theirs."""


def status_of(lesson: Lesson) -> str:
    quiz = lesson.quiz or lesson.draft
    if quiz is None:
        return NEW
    if quiz.source_hash is None:
        return BY_HAND  # a person wrote it, so it is never ours to replace
    if quiz.source_hash == lesson.content_hash:
        return UNCHANGED
    return STALE if quiz.reviewed else CHANGED


def quiz_path(course: Course, lesson: Lesson) -> Path:
    return course.folder / f"{lesson.id}.quiz.yml"


def quiz_title(course: Course, lesson: Lesson) -> str:
    """Canvas quizzes are matched by title, so it has to be unique in the course."""
    title = f"Check your understanding: {lesson.title}"
    twins = [l for l in course.lessons if l.title == lesson.title]
    return title if len(twins) == 1 else f"{title} (lesson {lesson.number})"


def write_quiz(course: Course, lesson: Lesson, writer) -> dict:
    """Writes the lesson's quiz file. Returns {"questions", "to_check"}."""
    path = quiz_path(course, lesson)
    before = _read(path)
    note = (course.folder / lesson.file).read_bytes().decode("utf-8")
    questions = writer.write(note)
    text, to_check = render(course, lesson, note, questions, writer.model)
    if _read(path) != before:
        raise QuizError(f"{path.name} was edited while its quiz was being written, so it was left alone")
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)
    return {"questions": len(questions), "to_check": to_check}


def _read(path: Path):
    return path.read_bytes() if path.exists() else None


def render(course: Course, lesson: Lesson, note: str, questions: list, model: str) -> tuple:
    """The quiz file's text, and how many questions quote words the note doesn't have."""
    # Seeded by the note, so the same reply always gives the same file.
    rng = random.Random(lesson.content_hash)
    quiz = {
        "reviewed": False,
        "source_hash": f"sha256:{lesson.content_hash}",
        "title": quiz_title(course, lesson),
        "questions": [_canvas_question(q, rng) for q in questions],
    }
    to_check = 0
    parts = [HEADER.format(note=lesson.file, model=model),
             _dump({k: v for k, v in quiz.items() if k != "questions"}), "\nquestions:\n"]
    for question, source in zip(quiz["questions"], questions):
        quote = " ".join(source["note_quote"].split())
        found = bool(_words(quote)) and f" {_words(quote)} " in f" {_words(note)} "
        to_check += not found
        parts.append(f"  # Note says: {quote}\n" if found else f"  # {QUOTE_MISSING}: {quote}\n")
        parts.append(textwrap.indent(_dump([question]), "  ") + "\n")
    text = "".join(parts).rstrip("\n") + "\n"

    # Never write a file that `courses validate` would refuse.
    try:
        same = yaml.safe_load(text) == quiz
    except yaml.YAMLError:
        same = False
    if not same:
        raise QuizError("the reply has characters that can't be stored in a quiz file")
    problems = check_quiz(quiz, f"{lesson.id}.quiz.yml")
    if problems:
        raise QuizError("the reply is not a valid quiz: " + "; ".join(f"{i.path}: {i.message}" for i in problems[:3]))
    return text, to_check


def _canvas_question(q: dict, rng: random.Random) -> dict:
    answers = [{"answer_text": a["text"].strip(), "answer_weight": 100 if a["correct"] else 0} for a in q["answers"]]
    if q["question_type"] == "true_false_question":
        for a in answers:
            a["answer_text"] = a["answer_text"].capitalize()
        answers.sort(key=lambda a: a["answer_text"], reverse=True)  # True, then False
    else:
        # Models tend to put the right answer first, and Canvas only shuffles
        # when the course asks it to.
        rng.shuffle(answers)
    return {
        "question_type": q["question_type"],
        "points_possible": 1,
        "question_text": q["question_text"].strip(),
        "answers": answers,
    }


def _words(text: str) -> str:
    """Only letters and digits, so Markdown marks and line breaks don't matter."""
    return " ".join(re.findall(r"\w+", text.lower()))


class _Dumper(yaml.SafeDumper):
    """Multi-line text as a | block, which is easier to review."""


_Dumper.add_representer(str, lambda d, s: d.represent_scalar("tag:yaml.org,2002:str", s, style="|" if "\n" in s else None))


def _dump(data) -> str:
    return yaml.dump(data, Dumper=_Dumper, sort_keys=False, allow_unicode=True, width=1000)
