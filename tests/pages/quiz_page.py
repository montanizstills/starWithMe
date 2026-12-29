import re

from playwright.sync_api import Page, expect

from pages.answers import answer_correctly


class QuizPage:
    """One Classic Quiz. `quiz` is its *.quiz.yml, which is also the answer key."""

    def __init__(self, page: Page, quiz: dict):
        self.page = page
        self.quiz = quiz

    def start(self) -> None:
        # Canvas shows "Take the Quiz" as a button (a form post) and "Resume Quiz" as a link.
        name = re.compile(r"^(Take the Quiz( Again)?|Resume Quiz)$")
        take = self.page.get_by_role("button", name=name).or_(self.page.get_by_role("link", name=name)).first
        expect(
            take, f'no attempt left on "{self.quiz["title"]}": the quiz needs allowed_attempts: -1'
        ).to_be_visible()
        take.click()

    def answer_everything_correctly(self) -> None:
        questions = self.page.locator("#questions .question")
        expect(questions).to_have_count(len(self.quiz["questions"]))
        for n, spec in enumerate(self.quiz["questions"]):
            answer_correctly(questions.nth(n), spec)

    def submit(self) -> None:
        with self.page.expect_navigation():
            self.page.get_by_role("button", name="Submit Quiz").click()

    def expect_full_marks(self) -> None:
        points = f'{sum(q["points_possible"] for q in self.quiz["questions"]):g}'
        expect(
            self.page.locator("body"), f'"{self.quiz["title"]}" did not score full marks'
        ).to_contain_text(re.compile(rf"\b{points} out of {points}\b"))
