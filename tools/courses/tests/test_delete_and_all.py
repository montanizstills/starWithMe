"""SWM-224: courses delete, and courses apply --all."""
import copy
import io
import json
import shutil

import pytest

from conftest import EXAMPLE, MINI
from courses import cli, sis
from fake_canvas import FakeCanvas

STATE = ("courses", "users", "enrollments", "modules", "items", "pages", "quizzes", "questions")


@pytest.fixture
def canvas(monkeypatch, tmp_path):
    monkeypatch.chdir(tmp_path)  # no stray ./.env
    monkeypatch.setattr(sis.time, "sleep", lambda s: None)
    with FakeCanvas() as fake:
        monkeypatch.setenv("CANVAS_URL", fake.url)
        monkeypatch.setenv("CANVAS_API_TOKEN", fake.state.token)
        monkeypatch.setenv("TEST_STUDENT_PASSWORD", "student-pass-9f8e7d")
        yield fake


def run(capsys, command, *args):
    code = cli.main([command, *map(str, args), "--target", "staging"])
    out, err = capsys.readouterr()
    return code, (json.loads(out) if out.strip() else None), err


def by_hand(st, name, sis_id=None):
    cid = st.nid()
    st.courses[cid] = {"id": cid, "sis_course_id": sis_id, "name": name, "course_code": name,
                       "workflow_state": "available", "sis_import_id": None}
    return cid


def live(st):
    return [c for c in st.courses.values() if c["workflow_state"] != "deleted"]


def deletes(st):
    return [r for r in st.requests if r[0] == "DELETE"]


def test_inject_delete_inject_leaves_one_copy(canvas, capsys):
    st = canvas.state
    assert run(capsys, "apply", EXAMPLE)[0] == 0
    code, report, err = run(capsys, "delete", EXAMPLE, "--yes")
    assert code == 0, err
    assert [(c["action"], c["type"]) for c in report["changes"]] == [("delete", "course")]
    assert live(st) == []

    code, report, err = run(capsys, "delete", EXAMPLE, "--yes")  # again: nothing left to do
    assert code == 0 and report["changes"] == [], err

    code, report, err = run(capsys, "apply", EXAMPLE)
    assert code == 0, err
    copies = [c for c in live(st) if c["sis_course_id"] == EXAMPLE.name]
    assert len(copies) == 1 and copies[0]["workflow_state"] == "available"
    assert len(st.modules[copies[0]["id"]]) == len(list(EXAMPLE.glob("[0-9]*.md")))  # no doubled lessons
    assert any(e["enrollment_state"] == "active" for e in st.enrollments)
    assert run(capsys, "apply", EXAMPLE)[1]["changes"] == []


@pytest.mark.parametrize("sis_id", [None, "mini-course"], ids=["no-sis-id", "sis-id-typed-by-hand"])
def test_delete_refuses_a_course_the_tool_did_not_create(canvas, capsys, sis_id):
    cid = by_hand(canvas.state, "mini-course", sis_id)
    code, report, err = run(capsys, "delete", MINI, "--yes")
    assert code == 4 and report is None
    assert "refused" in err and "Nothing was deleted" in err
    assert canvas.state.courses[cid]["workflow_state"] == "available"
    assert deletes(canvas.state) == []


def test_apply_does_not_bring_back_a_deleted_course_made_by_hand(canvas, capsys):
    cid = by_hand(canvas.state, "mini-course", "mini-course")
    canvas.state.courses[cid]["workflow_state"] = "deleted"
    code, report, _ = run(capsys, "apply", MINI)
    assert code == 3 and "didn't create" in report["error"]
    assert canvas.state.courses[cid]["workflow_state"] == "deleted"


@pytest.mark.parametrize("answer,code", [("y\n", 0), ("n\n", 4), ("\n", 4), ("", 4)])
def test_delete_asks_first(canvas, capsys, monkeypatch, answer, code):
    assert run(capsys, "apply", MINI)[0] == 0
    monkeypatch.setattr("sys.stdin", io.StringIO(answer))
    got, _, err = run(capsys, "delete", MINI)
    assert got == code and "[y/N]" in err
    assert len(live(canvas.state)) == (0 if code == 0 else 1)


def test_delete_leaves_other_courses_alone(canvas, capsys):
    other = by_hand(canvas.state, "Someone else's course")
    assert run(capsys, "apply", MINI)[0] == run(capsys, "apply", EXAMPLE)[0] == 0
    assert run(capsys, "delete", MINI, "--yes")[0] == 0
    assert {c["sis_course_id"] for c in live(canvas.state)} == {None, EXAMPLE.name}
    assert canvas.state.courses[other]["workflow_state"] == "available"


@pytest.fixture
def folder(tmp_path):
    parent = tmp_path / "all-courses"
    shutil.copytree(MINI, parent / "course-a")
    shutil.copytree(MINI, parent / "course-b")
    (parent / ".hidden").mkdir()
    (parent / "README.md").write_text("not a course\n")
    return parent


def test_apply_all_after_restoring_an_older_database(canvas, capsys, folder):
    st = canvas.state
    shutil.move(folder / "course-b", folder.parent / "course-b")  # not written yet
    assert run(capsys, "apply", "--all", folder)[0] == 0
    dump = copy.deepcopy({k: getattr(st, k) for k in STATE})

    # After the dump: a lesson changes and a course is added
    (folder / "course-a" / "001-introduction.md").write_text("# Lesson 1: Welcome\n\nNew text.\n")
    shutil.move(folder.parent / "course-b", folder / "course-b")
    assert run(capsys, "apply", "--all", folder)[0] == 0

    for k, v in dump.items():  # the older dump comes back
        setattr(st, k, v)
    assert [c["sis_course_id"] for c in live(st)] == ["course-a"]
    code, report, err = run(capsys, "apply", "--all", folder)
    assert code == 0, err
    a, b = report["courses"]
    assert sorted((c["action"], c["type"]) for c in a["changes"]) == [("update", "module"), ("update", "page")]
    assert ("create", "course") in [(c["action"], c["type"]) for c in b["changes"]]
    assert report["summary"]["failed"] == 0
    code, report, _ = run(capsys, "apply", "--all", folder)
    assert code == 0 and [r["changes"] for r in report["courses"]] == [[], []]


def test_apply_all_checks_every_course_before_calling_canvas(canvas, capsys, folder):
    (folder / "course-b" / "002-code.quiz.yml").write_text("reviewed: true\ntitle: x\n")
    assert run(capsys, "apply", "--all", folder)[0] == 1
    assert canvas.state.requests == []


def test_apply_all_carries_on_past_a_course_canvas_rejects(canvas, capsys, folder):
    cid = by_hand(canvas.state, "course-a", "course-a")
    canvas.state.courses[cid]["workflow_state"] = "deleted"
    code, report, err = run(capsys, "apply", "--all", folder)
    assert code == 3 and "failed: course-a" in err
    assert "error" in report["courses"][0] and "error" not in report["courses"][1]
    assert [c["sis_course_id"] for c in live(canvas.state)] == ["course-b"]


def test_apply_all_with_no_courses_is_exit_1(canvas, capsys, tmp_path):
    assert run(capsys, "apply", "--all", tmp_path / "none")[0] == 1


def test_apply_needs_a_folder_or_all(capsys):
    with pytest.raises(SystemExit):
        cli.main(["apply", "--target", "local"])
