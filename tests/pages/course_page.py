from playwright.sync_api import Page, expect


class CoursePage:
    def __init__(self, page: Page, title: str):
        self.page = page
        self.title = title

    def open(self) -> None:
        self.page.goto("/courses")
        link = self.page.get_by_role("link", name=self.title, exact=True)
        expect(
            link, f'course "{self.title}" not found for the test student: was `courses apply` run?'
        ).to_have_count(1)
        link.click()

    def open_quiz(self, quiz_title: str) -> None:
        self.page.get_by_role("link", name=quiz_title, exact=True).first.click()
