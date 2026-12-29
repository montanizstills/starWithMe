"""courses generate (SWM-221), against a fake Claude API. No key, no network, no cost."""
import copy
import hashlib
import io
import json

import pytest
import yaml

from courses import cli
from courses.model import load_course
from fake_claude import QUESTIONS, FakeClaude, api_error, reply

KEY = "sk-ant-test-1234567890"


@pytest.fixture
def claude(monkeypatch):
    for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
        monkeypatch.delenv(name, raising=False)
    with FakeClaude() as fake:
        monkeypatch.setenv("ANTHROPIC_BASE_URL", fake.url)
        monkeypatch.setenv("ANTHROPIC_API_KEY", KEY)
        yield fake


@pytest.fixture
def course(mini):
    """Mini course where only 002 has no quiz: 001 is by hand, 003 is removed."""
    (mini / "001-introduction.quiz.yml").write_text((mini / "002-code.quiz.yml").read_text().replace("Lesson 2", "Lesson 1"))
    (mini / "002-code.quiz.yml").unlink()
    (mini / "003-draft.quiz.yml").unlink()
    (mini / "003-draft.md").unlink()
    return mini


def generate(capsys, folder, *extra):
    code = cli.main(["generate", str(folder), *extra])
    out, err = capsys.readouterr()
    assert KEY not in out + err
    return code, (json.loads(out) if out.strip() else None), err


def statuses(report):
    return {l["id"]: l["status"] for l in report["lessons"]}


def review(path, **changes):
    data = yaml.safe_load(path.read_text())
    path.write_text(yaml.safe_dump({**data, "reviewed": True, **changes}, sort_keys=False))


def test_new_note_gets_a_quiz_that_waits_for_review(claude, course, capsys):
    by_hand = (course / "001-introduction.quiz.yml").read_bytes()
    code, report, err = generate(capsys, course, "--yes")
    assert code == 0, err
    assert statuses(report) == {"001-introduction": "by_hand", "002-code": "written"}
    assert report["lessons"][1]["questions"] == 3 and report["lessons"][1]["to_check"] == 1
    assert report["usage"] == {"input_tokens": 1000, "output_tokens": 2000, "estimated_usd": 0.044}
    assert (course / "001-introduction.quiz.yml").read_bytes() == by_hand

    path = course / "002-code.quiz.yml"
    text, quiz = path.read_text(), yaml.safe_load(path.read_text())
    assert quiz["reviewed"] is False
    assert quiz["source_hash"] == "sha256:" + hashlib.sha256((course / "002-code.md").read_bytes()).hexdigest()
    assert quiz["title"] == "Check your understanding: Lesson 2: Code"
    assert set(quiz) == {"reviewed", "source_hash", "title", "questions"}  # settings come from course.yml
    choice, true_false, several = quiz["questions"]
    assert choice["question_text"] == QUESTIONS[0]["question_text"]
    assert [a["answer_text"] for a in choice["answers"] if a["answer_weight"] == 100] == ['`"Hello, Ada & <friends>"`']
    assert true_false["answers"] == [{"answer_text": "True", "answer_weight": 100}, {"answer_text": "False", "answer_weight": 0}]
    assert sum(a["answer_weight"] == 100 for a in several["answers"]) == 2
    assert text.count("# Note says:") == 2 and text.count("# CHECK THIS ONE") == 1
    assert [p.name for p in course.iterdir() if p.name.endswith(".tmp")] == []

    assert cli.main(["validate", str(course)]) == 0
    validated = json.loads(capsys.readouterr().out)
    assert validated["skipped"] == [{"file": "002-code.quiz.yml", "reason": "reviewed: false"}]
    review(path)
    assert cli.main(["validate", str(course)]) == 0
    assert json.loads(capsys.readouterr().out)["quizzes"] == 2


def test_what_is_sent_to_claude(claude, course, capsys):
    generate(capsys, course, "--yes")
    [request] = claude.requests
    body = request["body"]
    assert body["model"] == "claude-opus-5-6"
    assert "def hello(name: str) -> str:" in body["messages"][0]["content"]
    assert "Welcome" not in json.dumps(body)  # only this note
    assert body["output_config"]["format"]["type"] == "json_schema"
    assert body["fallbacks"] == "default"
    assert "server-side-fallback-2026-07-01" in {k.lower(): v for k, v in request["headers"].items()}["anthropic-beta"]


def test_unchanged_note_costs_nothing_and_needs_no_key(claude, course, capsys, monkeypatch):
    generate(capsys, course, "--yes")
    before = (course / "002-code.quiz.yml").read_bytes()
    monkeypatch.delenv("ANTHROPIC_API_KEY")
    code, report, _ = generate(capsys, course)
    assert code == 0 and statuses(report)["002-code"] == "unchanged" and report["usage"] is None
    assert len(claude.requests) == 1
    assert (course / "002-code.quiz.yml").read_bytes() == before


def test_changed_note_with_unreviewed_quiz_is_regenerated(claude, course, capsys):
    generate(capsys, course, "--yes")
    old = yaml.safe_load((course / "002-code.quiz.yml").read_text())
    with open(course / "002-code.md", "a") as f:
        f.write("- three\n")
    claude.replies = [reply(QUESTIONS[:1])]
    code, report, _ = generate(capsys, course, "--yes")
    new = yaml.safe_load((course / "002-code.quiz.yml").read_text())
    assert code == 0 and statuses(report)["002-code"] == "written" and len(claude.requests) == 2
    assert len(new["questions"]) == 1 and new["source_hash"] != old["source_hash"]


def test_changed_note_with_reviewed_quiz_is_stale_and_never_overwritten(claude, course, capsys):
    generate(capsys, course, "--yes")
    path = course / "002-code.quiz.yml"
    review(path)
    before = path.read_bytes()
    with open(course / "002-code.md", "a") as f:
        f.write("- three\n")
    code, report, err = generate(capsys, course, "--yes")
    assert code == 0 and statuses(report)["002-code"] == "stale" and "stale: 002-code" in err
    assert path.read_bytes() == before and len(claude.requests) == 1
    assert ["stale quiz" in i.message for i in load_course(course).warnings] == [True]


def test_quiz_edited_during_the_call_is_left_alone(claude, course, capsys):
    path = course / "002-code.quiz.yml"
    claude.on_request = lambda: path.write_text("mine")
    code, report, _ = generate(capsys, course, "--yes")
    assert code == 3 and statuses(report)["002-code"] == "failed"
    assert path.read_text() == "mine"


def test_nothing_is_spent_without_a_yes(claude, course, capsys, monkeypatch):
    for answer in ("\n", "n\n", ""):
        monkeypatch.setattr("sys.stdin", io.StringIO(answer))
        code, _, err = generate(capsys, course)
        assert code == 4 and "refused" in err and "about $" in err
    code, report, err = generate(capsys, course, "--dry-run", "--yes")
    assert code == 0 and statuses(report)["002-code"] == "new" and "about $" in err
    assert claude.requests == [] and not (course / "002-code.quiz.yml").exists()
    monkeypatch.setattr("sys.stdin", io.StringIO("y\n"))
    assert generate(capsys, course)[0] == 0 and len(claude.requests) == 1


def test_missing_key(claude, course, capsys, monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY")
    code, report, err = generate(capsys, course, "--yes")
    assert code == 2 and "ANTHROPIC_API_KEY is not set" in err and claude.requests == []


def test_only(claude, mini, capsys):
    for name in ("002-code", "003-draft"):
        (mini / f"{name}.quiz.yml").unlink()
    code, report, _ = generate(capsys, mini, "--yes", "--only", "002", "--only", "001-introduction")
    assert code == 0 and statuses(report) == {"001-introduction": "written", "002-code": "written"}
    assert generate(capsys, mini, "--yes", "--only", "009")[0] == 1
    assert len(claude.requests) == 2


def broken(change):
    questions = copy.deepcopy(QUESTIONS)
    change(questions)
    return reply(questions)


@pytest.mark.parametrize("bad,why", [
    (reply(stop_reason="refusal"), "declined"),
    (reply(stop_reason="max_tokens"), "cut off"),
    (reply(stop_reason="schema_enforcement_failed"), "never matched"),
    (reply(content=[{"type": "text", "text": '{"questions": ['}]), "not the JSON"),
    (reply(content=[]), "not the JSON"),
    (reply([]), "nothing in this note"),
    (broken(lambda q: q[0]["answers"][1].update(correct=True)), "exactly one"),
    (broken(lambda q: q[0]["answers"][1].update(text="`None`")), "duplicate answer"),
    (broken(lambda q: q[1]["answers"][0].update(text="maybe")), "True"),
    (broken(lambda q: q[0].update(note_quote="bad \x00 character")), "can't be stored"),
])
def test_a_bad_reply_skips_that_note_only(claude, mini, capsys, bad, why):
    for name in ("002-code", "003-draft"):
        (mini / f"{name}.quiz.yml").unlink()
    claude.replies = [reply(), bad, reply()]
    code, report, _ = generate(capsys, mini, "--yes")
    assert code == 3
    assert statuses(report) == {"001-introduction": "written", "002-code": "failed", "003-draft": "written"}
    assert why in report["lessons"][1]["reason"]
    assert not (mini / "002-code.quiz.yml").exists()
    assert report["usage"]["output_tokens"] == 6000  # a failed reply is paid for too

    code, report, _ = generate(capsys, mini, "--yes")  # running again does only what is missing
    assert code == 0 and len(claude.requests) == 4


@pytest.mark.parametrize("error,why", [
    (api_error(401, "authentication_error", f"bad key {KEY}"), "refused ANTHROPIC_API_KEY"),
    (api_error(402, "billing_error", f"no credit for {KEY}"), "answered 402"),
    (api_error(529, "overloaded_error", "Overloaded"), "answered 529"),
])
def test_an_api_error_stops_the_run_and_keeps_finished_quizzes(claude, mini, capsys, error, why):
    for name in ("002-code", "003-draft"):
        (mini / f"{name}.quiz.yml").unlink()
    claude.replies = [reply(), error]
    code, report, _ = generate(capsys, mini, "--yes")
    assert code == 2 and why in report["error"] and len(claude.requests) == 2
    assert statuses(report) == {"001-introduction": "written", "002-code": "new", "003-draft": "new"}


def test_unreachable_api(claude, course, capsys, monkeypatch):
    monkeypatch.setenv("ANTHROPIC_BASE_URL", "http://127.0.0.1:9")
    code, report, _ = generate(capsys, course, "--yes")
    assert code == 2 and "unreachable" in report["error"]


def test_a_fallback_attempt_is_counted_at_its_own_price(claude, course, capsys):
    usage = {"input_tokens": 1000, "output_tokens": 2000, "iterations": [
        {"type": "message", "model": "claude-opus-5-6", "input_tokens": 1000, "output_tokens": 0},
        {"type": "fallback_message", "model": "claude-opus-4-8", "input_tokens": 1000, "output_tokens": 2000}]}
    claude.replies = [reply(usage=usage)]
    code, report, _ = generate(capsys, course, "--yes")
    assert code == 0 and report["usage"] == {"input_tokens": 2000, "output_tokens": 2000, "estimated_usd": 0.059}


def test_same_reply_gives_the_same_file(claude, course, capsys):
    generate(capsys, course, "--yes")
    path = course / "002-code.quiz.yml"
    first = path.read_bytes()
    path.unlink()
    generate(capsys, course, "--yes")
    assert path.read_bytes() == first


def test_lessons_with_the_same_title_get_different_quiz_titles(claude, mini, capsys):
    for n in ("002-code", "003-draft"):
        (mini / f"{n}.quiz.yml").unlink()
        (mini / f"{n}.md").write_text(f"# Practice\n\nText of {n}.\n")
    generate(capsys, mini, "--yes")
    titles = [yaml.safe_load((mini / f"{n}.quiz.yml").read_text())["title"] for n in ("002-code", "003-draft")]
    assert titles == ["Check your understanding: Practice (lesson 2)", "Check your understanding: Practice (lesson 3)"]


def test_a_broken_course_is_refused_before_any_call(claude, course, capsys):
    (course / "002-again.md").write_text("# Again\n")
    assert generate(capsys, course, "--yes")[0] == 1
    assert claude.requests == []


def test_200_notes(claude, tmp_path, capsys):
    folder = tmp_path / "big"
    folder.mkdir()
    for n in range(1, 201):
        (folder / f"{n:03d}-t.md").write_text(f"# Topic {n}\n\nText {n}.\n")
    code, report, _ = generate(capsys, folder, "--yes")
    assert code == 0 and set(statuses(report).values()) == {"written"} and len(claude.requests) == 200
