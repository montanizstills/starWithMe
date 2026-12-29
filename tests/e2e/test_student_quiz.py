from playwright.sync_api import Page

from pages.login_page import LoginPage
from pages.student import Student


def test_student_takes_quiz_and_gets_full_marks(student_page: Page, course: dict):
    student = Student(student_page, course)
    student.take_every_quiz()
    student.expect_full_marks_on_every_quiz()


def test_wrong_password_is_rejected(page: Page, base_url: str):
    # Guards the login check itself: a bad password must not reach the dashboard.
    login_page = LoginPage(page, base_url)
    login_page.open()
    login_page.log_in("student-test-wrong-login", "wrong-password")
    login_page.expect_logged_out()
