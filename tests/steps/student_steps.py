"""What each plain-English step in tests/features/*.feature does (SWM-231).

Keep steps to a line or two: the work belongs in tests/pages.
"""
from playwright.sync_api import Page
from pytest_bdd import given, then, when

from pages.login_page import LoginPage
from pages.student import Student


@given("I am logged in as the test student", target_fixture="student")
def logged_in_as_test_student(student_page: Page, course: dict) -> Student:
    return Student(student_page, course)


@when("I take every quiz in my course with the correct answers")
def take_every_quiz(student: Student) -> None:
    student.take_every_quiz()


@then("I get full marks on every quiz")
def full_marks_on_every_quiz(student: Student) -> None:
    student.expect_full_marks_on_every_quiz()


@given("I am on the login page", target_fixture="login_page")
def on_login_page(page: Page, base_url: str) -> LoginPage:
    login_page = LoginPage(page, base_url)
    login_page.open()
    return login_page


@when("I log in with the wrong password")
def log_in_with_wrong_password(login_page: LoginPage) -> None:
    login_page.log_in("student-test-wrong-login", "wrong-password")


@then("I am still logged out")
def still_logged_out(login_page: LoginPage) -> None:
    login_page.expect_logged_out()
