"""The video data contract, media.lock.yml (SWM-220).

media_lock/valid and media_lock/invalid hold one example lock file each for the
video-course fixture. An invalid one starts with `# expect: <start of the error>`.
"""
import json
import shutil
from hashlib import sha256

import pytest

from conftest import HERE
from courses import render
from courses.cli import main
from courses.model import load_course
from fake_canvas import sanitize
from test_apply import apply, canvas, fast_sis  # noqa: F401 (fixtures)

VIDEO = HERE / "fixtures" / "video-course"
VALID = sorted((HERE / "media_lock" / "valid").glob("*.yml"))
INVALID = sorted((HERE / "media_lock" / "invalid").glob("*.yml"))
URL = "https://media.example.com/video-course/001-ready.mp4"


@pytest.fixture
def course(tmp_path):
    dst = tmp_path / "video-course"
    shutil.copytree(VIDEO, dst)
    return dst


def validate(capsys, folder):
    code = main(["validate", str(folder)])
    out, err = capsys.readouterr()
    return code, json.loads(out), err


def body(canvas, report, page):
    return canvas.state.pages[report["course_id"]][page]["body"]


def test_examples_are_there():
    assert len(VALID) >= 4 and len(INVALID) >= 25


@pytest.mark.parametrize("lock", VALID, ids=lambda p: p.stem)
def test_valid_lock_file(course, capsys, lock):
    shutil.copy(lock, course / "media.lock.yml")
    code, report, err = validate(capsys, course)
    assert code == 0 and report["warnings"] == [], err


@pytest.mark.parametrize("lock", INVALID, ids=lambda p: p.stem)
def test_invalid_lock_file(course, capsys, lock):
    shutil.copy(lock, course / "media.lock.yml")
    expect = lock.read_text().splitlines()[0].removeprefix("# expect: ")
    code, report, err = validate(capsys, course)
    assert code == 1 and not report["valid"]
    messages = [": ".join(x for x in (e["path"], e["message"]) if x) for e in report["errors"]]
    assert len(messages) == 1 and messages[0].startswith(expect), messages
    assert report["errors"][0]["file"] == "media.lock.yml"
    assert "Signature=stub" not in err and "raw payload" not in err


def test_changed_note_is_a_stale_warning_not_an_error(course, capsys):
    note = course / "001-ready.md"
    note.write_text(note.read_text() + "\nOne more line.\n")
    code, report, _ = validate(capsys, course)
    assert code == 0 and report["valid"]
    assert [(w["path"], w["message"]) for w in report["warnings"]] == [
        ("001-ready.contentHash", "stale video: 001-ready.md changed after the video was made")]


def test_entry_without_a_note_is_a_warning(course, capsys):
    (course / "002-pending.md").rename(course / "002-renamed.md")
    code, report, _ = validate(capsys, course)
    assert code == 0
    assert [w["path"] for w in report["warnings"]] == ["002-pending"]


def test_200_notes_one_lock_file(tmp_path, capsys):
    folder = tmp_path / "big-course"
    folder.mkdir()
    lock = []
    for n in range(1, 201):
        text = f"---\nvideo: {{generate: true}}\n---\n# Topic {n}\n\nText {n}.\n"
        (folder / f"{n:03d}-topic-{n}.md").write_text(text)
        lock.append(f"{n:03d}-topic-{n}:\n  source: heygen\n  status: ready\n  videoId: stub-{n}\n"
                    f"  url: https://media.example.com/{n}.mp4\n  generatedAt: 2026-12-28T15:04:05Z\n"
                    f"  contentHash: {sha256(text.encode()).hexdigest()}\n")
    (folder / "media.lock.yml").write_text("".join(lock))
    code, report, err = validate(capsys, folder)
    assert code == 0 and report["lessons"] == 200 and report["warnings"] == [], err
    assert [l.video["videoId"] for l in load_course(folder).lessons] == [f"stub-{n}" for n in range(1, 201)]


@pytest.mark.parametrize("lock", [None, ""], ids=["missing", "empty"])
def test_apply_without_videos(canvas, capsys, course, lock):  # noqa: F811
    (course / "media.lock.yml").unlink()
    if lock is not None:
        (course / "media.lock.yml").write_text(lock)
    code, report, err = apply(capsys, course)
    assert code == 0, err
    assert not any("<video" in p["body"] for p in canvas.state.pages[report["course_id"]].values())


def test_apply_embeds_only_ready_entries_and_reruns_change_nothing(canvas, capsys, course):  # noqa: F811
    code, first, err = apply(capsys, course)
    assert code == 0, err
    ready = body(canvas, first, "lesson-1-ready-video")
    assert ready.startswith("<video ") and f'src="{URL}"' in ready and "001-ready.vtt" in ready
    assert "<video" not in body(canvas, first, "lesson-2-pending-video")
    assert "<video" not in body(canvas, first, "lesson-3-no-video")
    code, second, err = apply(capsys, course)
    assert code == 0 and second["changes"] == [], err


def test_apply_follows_a_new_url_and_a_removed_video(canvas, capsys, course):  # noqa: F811
    apply(capsys, course)
    lock = course / "media.lock.yml"
    lock.write_text(lock.read_text().replace("001-ready.mp4", "001-take-2.mp4"))
    _, report, _ = apply(capsys, course)
    assert [(c["action"], c["type"], c["id"]) for c in report["changes"]] == [("update", "page", "001-ready")]
    assert "001-take-2.mp4" in body(canvas, report, "lesson-1-ready-video")
    lock.write_text("")
    _, report, _ = apply(capsys, course)
    assert [c["id"] for c in report["changes"]] == ["001-ready"]
    assert "<video" not in body(canvas, report, "lesson-1-ready-video")


def test_apply_with_an_invalid_lock_file_never_calls_canvas(canvas, capsys, course):  # noqa: F811
    shutil.copy(HERE / "media_lock" / "invalid" / "http-url.yml", course / "media.lock.yml")
    code, report, _ = apply(capsys, course)
    assert code == 1 and report is None and canvas.state.requests == []


def test_video_html_is_escaped_and_survives_the_sanitizer():
    html = render.video_html({"url": 'https://x.example/a.mp4?a=1&b="2'})
    assert 'src="https://x.example/a.mp4?a=1&amp;b=&quot;2"' in html
    assert render.same_html(sanitize(html), html)
