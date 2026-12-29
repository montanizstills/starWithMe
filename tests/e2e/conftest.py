"""Student test (SWM-226 in CI, SWM-225 on staging).

The test student logs in, opens the example course, takes its Classic Quiz
with the answer key from the course files and must score full marks.

  CANVAS_URL                Canvas base URL (default http://localhost:3000)
  TEST_STUDENT_PASSWORD     the password of the course's sis_users[0] test student
                            (the same value `courses apply` sets); never printed
  COURSE_DIR                course folder (default courses/example-playwright-browser-use)
"""
import os
from pathlib import Path

import pytest
import yaml
from playwright.sync_api import Page

from pages.login_page import LoginPage

# Step definitions for tests/features/*.feature (SWM-231).
pytest_plugins = ["steps.student_steps"]

ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture(scope="session")
def base_url():
    return os.environ.get("CANVAS_URL", "http://localhost:3000").rstrip("/")


@pytest.fixture(scope="session")
def course():
    course_dir = ROOT / os.environ.get("COURSE_DIR", "courses/example-playwright-browser-use")
    course_file = course_dir / "course.yml"
    if not course_file.is_file():
        pytest.fail(f"course file not found: {course_file}")
    data = yaml.safe_load(course_file.read_text())
    # SWM-204: a lesson's quiz sits beside it as NNN-slug.quiz.yml, in number order.
    quizzes = [yaml.safe_load(f.read_text()) for f in sorted(course_dir.glob("*.quiz.yml"))]
    if not quizzes:
        pytest.fail(f"{course_dir} has no *.quiz.yml")
    if not data.get("sis_users"):
        pytest.fail(f"{course_file} has no sis_users test student")
    return {"title": data["name"], "quizzes": quizzes, "login": data["sis_users"][0]["login_id"]}


def log_in(page: Page, base_url: str, login: str) -> None:
    password = os.environ.get("TEST_STUDENT_PASSWORD")
    # This is a release gate, so a missing password fails instead of skipping.
    if not password:
        pytest.fail("set TEST_STUDENT_PASSWORD")
    login_page = LoginPage(page, base_url)
    login_page.open()
    login_page.log_in(login, password)
    login_page.expect_logged_in()


@pytest.fixture(scope="session")
def student_state(browser, base_url, course, tmp_path_factory):
    # Log in once in a context of its own, so the password is typed outside the
    # page the test records; the session file stays in a temp dir.
    path = tmp_path_factory.mktemp("auth") / "student.storage.json"
    context = browser.new_context(base_url=base_url)
    log_in(context.new_page(), base_url, course["login"])
    context.storage_state(path=path)
    context.close()
    return path


@pytest.fixture
def student_page(new_context, student_state):
    # new_context (pytest-playwright) is what saves the screenshot on failure.
    return new_context(storage_state=student_state).new_page()
