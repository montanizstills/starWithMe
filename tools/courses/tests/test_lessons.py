"""courses lessons (SWM-354), against a fake Claude API. No key, no network, no cost."""
import copy
import hashlib
import io
import json

import pytest
import yaml

from courses import cli
from courses.lessons import empty_sections, reading_grade
from courses.model import load_course
from courses.render import markdown_problems, md_to_html
from fake_claude import KEY, LESSON, api_error, reply

NOTES = "## hello \n ### functoins\n  - a job w/ a name\n" + "  - more words about the job\n" * 8
PARTS = ["By the end of this module you can:", "## Why this matters", "## What a function is", "**Example:**", "**Quick check:**",
         "Show the answer", "## Try it yourself", "## Words to know", "## Key points"]


@pytest.fixture
def folders(tmp_path, claude):
    notes, course = tmp_path / "notes" / "My_Course", tmp_path / "courses" / "My_Course"
    notes.mkdir(parents=True)
    course.mkdir(parents=True)
    (notes / "001-hello.md").write_text(NOTES)
    (notes / "todo").mkdir()
    claude.replies = [reply(answer=LESSON)]
    return notes, course


def lessons(capsys, folders, *extra):
    code = cli.main(["lessons", str(folders[0]), "--into", str(folders[1]), *extra])
    out, err = capsys.readouterr()
    assert KEY not in out + err
    return code, (json.loads(out) if out.strip() else None), err


def status(report, n=0):
    return report["lessons"][n]["status"]


def test_raw_notes_become_a_lesson_with_every_part_in_order(claude, folders, capsys):
    notes, course = folders
    code, report, err = lessons(capsys, folders, "--yes")
    assert code == 0, err
    assert report["lessons"] == [{"id": "001-hello", "status": "written", "reading_grade": report["lessons"][0]["reading_grade"], "to_check": 2}]
    text = (course / "001-hello.md").read_text()
    assert [text.index(p) for p in PARTS] == sorted(text.index(p) for p in PARTS)
    assert (notes / "001-hello.md").read_text() == NOTES  # the notes are never touched

    made = load_course(course)
    assert made.issues == []
    [lesson] = made.lessons
    assert lesson.title == "Saying hello in code"
    assert lesson.front_matter["lesson"]["notes_hash"] == "sha256:" + hashlib.sha256(NOTES.encode()).hexdigest()
    page = md_to_html(lesson.body)
    assert "<details>" in page and "<summary>Show the answer</summary>" in page and "markdown=" not in page
    assert "<h3>Two parts</h3>" in page and "<li>a name</li>" in page and "# not a heading" in page
    assert "A job | with a name." in page
    # The reviewer's list is in the file and never on the page
    assert "# - ADDED, not in the notes: The coffee machine comparison: is it clear?" in text
    assert "ADDED" not in page and "UNCLEAR" not in page


def test_what_is_sent_to_claude(claude, folders, capsys):
    lessons(capsys, folders, "--yes")
    [request] = claude.requests
    assert "functoins" in request["body"]["messages"][0]["content"]
    assert request["body"]["output_config"]["format"]["schema"]["required"] == list(LESSON)


def test_unchanged_notes_cost_nothing_and_need_no_key(claude, folders, capsys, monkeypatch):
    lessons(capsys, folders, "--yes")
    monkeypatch.delenv("ANTHROPIC_API_KEY")
    code, report, _ = lessons(capsys, folders)
    assert code == 0 and status(report) == "unchanged" and report["usage"] is None and len(claude.requests) == 1


def test_changed_notes_make_the_lesson_again_and_keep_the_video_request(claude, folders, capsys):
    notes, course = folders
    lessons(capsys, folders, "--yes")
    path = course / "001-hello.md"
    path.write_text(path.read_text().replace("\nlesson:", "\nvideo: {generate: true}\nlesson:", 1))
    (notes / "001-hello.md").write_text(NOTES + "  - one more\n")
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 0 and status(report) == "written" and len(claude.requests) == 2
    assert load_course(course).lessons[0].front_matter["video"] == {"generate": True}


@pytest.mark.parametrize("by_hand", [True, False])
def test_a_persons_words_are_never_overwritten(claude, folders, capsys, by_hand):
    notes, course = folders
    path = course / "001-hello.md"
    if by_hand:
        path.write_text("# Mine\n\nWritten by a person.\n")
    else:
        lessons(capsys, folders, "--yes")
        path.write_text(path.read_text().replace("all day", "every day"))
        (notes / "001-hello.md").write_text(NOTES + "  - one more\n")
    before, calls = path.read_bytes(), len(claude.requests)
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 0 and status(report) == ("by_hand" if by_hand else "edited")
    assert path.read_bytes() == before and len(claude.requests) == calls


def test_a_lesson_edited_during_the_call_is_left_alone(claude, folders, capsys):
    path = folders[1] / "001-hello.md"
    claude.on_request = lambda: path.write_text("# Mine\n")
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 3 and "was edited" in report["lessons"][0]["reason"] and path.read_text() == "# Mine\n"


def test_an_empty_section_is_listed_for_the_reviewer_and_never_filled(claude, folders, capsys):
    (folders[0] / "001-hello.md").write_text("# Hello\n\n## Classes\n<!-- insert -->\n\n" + NOTES)
    code, report, _ = lessons(capsys, folders, "--yes")
    text = (folders[1] / "001-hello.md").read_text()
    assert code == 0 and report["lessons"][0]["to_check"] == 3
    assert "# - EMPTY in the notes, so not taught: Classes" in text and "Classes" not in text.split("\n---\n")[1]
    assert "Never fill it in" in json.dumps(claude.requests[0]["body"]["system"])


@pytest.mark.parametrize("notes,empty", [
    ("# Title\n\n## One\n\n## Two\ntext", ["One"]),
    ("# Title\n\n## **Last:**\n- \n", ["Last"]),
    ("# Title\n\n## Parent\n### Child\ntext", []),
    ("# Title\n\n## At rest: BitLocker\n## Two\ntext", []),
    ("# Title\n\n## Code\n```\n# a comment\n```\n", []),
])
def test_which_sections_are_empty(notes, empty):
    assert empty_sections(notes) == empty


def test_notes_with_almost_no_words_are_skipped(claude, folders, capsys):
    (folders[0] / "001-hello.md").write_text("# Cryptography\n\n- AES\n")
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 0 and status(report) == "too_short" and claude.requests == []


def test_dry_run_and_no_answer_spend_nothing(claude, folders, capsys, monkeypatch):
    code, report, err = lessons(capsys, folders, "--dry-run")
    assert code == 0 and status(report) == "new" and "about $" in err
    monkeypatch.setattr("sys.stdin", io.StringIO("\n"))
    assert lessons(capsys, folders)[0] == 4
    assert claude.requests == [] and list(folders[1].iterdir()) == []


def changed(**parts):
    return reply(answer={**copy.deepcopy(LESSON), **parts})


@pytest.mark.parametrize("bad,why", [
    (reply(answer=LESSON, stop_reason="refusal"), "safety check"),
    (reply(answer=LESSON, stop_reason="max_tokens"), "cut off"),
    (reply(answer={"title": "Only this"}), "not the JSON"),
    (changed(sections=[]), "no sections"),
    (changed(why_it_matters="Look:\n\n    grey box"), "grey code box"),
])
def test_a_bad_reply_skips_that_note_only(claude, folders, capsys, bad, why):
    (folders[0] / "002-again.md").write_text(NOTES)
    claude.replies = [bad, reply(answer=LESSON)]
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 3 and [l["status"] for l in report["lessons"]] == ["failed", "written"]
    assert why in report["lessons"][0]["reason"]
    assert [p.name for p in folders[1].iterdir()] == ["002-again.md"]


def test_an_api_error_stops_the_run(claude, folders, capsys):
    claude.replies = [api_error(402, "billing_error", f"no credit for {KEY}")]
    code, report, _ = lessons(capsys, folders, "--yes")
    assert code == 2 and "answered 402" in report["error"] and status(report) == "new"


def test_a_hard_lesson_is_reported(claude, folders, capsys):
    claude.replies = [changed(why_it_matters="Organizational accountability necessitates comprehensive documentation " * 9 + ".")]
    code, report, err = lessons(capsys, folders, "--yes")
    assert code == 0 and report["lessons"][0]["reading_grade"] > 12 and "harder than high school" in err


def test_reading_grade():
    easy = "The cat sat on the mat. It was a good day. We had fun."
    hard = "Regulatory authorities periodically evaluate organizational compliance documentation, notwithstanding considerable administrative complexity."
    assert reading_grade(easy) < 3 < 15 < reading_grade(hard)
    assert reading_grade(easy + "\n\n```python\n" + hard + "\n```\n\n| " + hard + " |\n") == reading_grade(easy)
    assert reading_grade("") == 0


@pytest.mark.parametrize("folder", ["same", "missing"])
def test_wrong_folders_are_refused(claude, folders, capsys, folder):
    into = folders[0] if folder == "same" else folders[1] / "nope"
    assert lessons(capsys, (folders[0], into), "--yes")[0] == 1 and claude.requests == []


@pytest.mark.parametrize("text,word", [
    ("Text\n\n ### Heading\n", "heading"),
    ("Some text:\n- one\n- two\n", "list"),
    ("Text\n\n    - one\n", "grey"),
])
def test_validate_warns_about_text_that_looks_broken_in_canvas(mini, text, word):
    (mini / "001-introduction.md").write_text("# Hi\n\n" + text)
    [issue] = [i for i in load_course(mini).warnings if i.file == "001-introduction.md"]
    assert word in issue.message


def test_good_markdown_has_no_problems():
    assert markdown_problems("## A\n\nText - with a dash, C# and #1.\n\n- one\n    - nested\n\n1. a\n\n   ```bash\n   # comment\n   - x\n   ```\n\n~~~\n    # y\n~~~\n\n`# z`\n") == []
