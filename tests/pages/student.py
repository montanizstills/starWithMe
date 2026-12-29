"""What a student can do in Canvas (Facade pattern).

Steps and tests call this class. It hides which pages, links and buttons are used.
"""
from playwright.sync_api import Page

from pages.course_page import CoursePage
from pages.quiz_page import QuizPage


class Student:
    def __init__(self, page: Page, course: dict):
        self.page = page
        self.course = course
        self.results = []  # (quiz, address of its result page)

    def take_every_quiz(self) -> None:
        for quiz in self.course["quizzes"]:
            course_page = CoursePage(self.page, self.course["title"])
            course_page.open()
            course_page.open_quiz(quiz["title"])
            quiz_page = QuizPage(self.page, quiz)
            quiz_page.start()
            quiz_page.answer_everything_correctly()
            quiz_page.submit()
            self.results.append((quiz, self.page.url))

    def expect_full_marks_on_every_quiz(self) -> None:
        assert self.results, "no quiz was taken"
        for quiz, address in self.results:
            self.page.goto(address)
            QuizPage(self.page, quiz).expect_full_marks()
