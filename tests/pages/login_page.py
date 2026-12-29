import re

from playwright.sync_api import Page, expect


class LoginPage:
    def __init__(self, page: Page, base_url: str):
        self.page = page
        self.base_url = base_url

    def open(self) -> None:
        self.page.goto("/login/canvas")

    def log_in(self, login: str, password: str) -> None:
        form = self.page.locator("#login_form")
        # Canvas labels the login_id field "Email" even for users without one.
        form.get_by_label("Email").fill(login)
        form.get_by_label("Password").fill(password)
        with self.page.expect_navigation():
            form.get_by_role("button", name="Log In").click()

    def expect_logged_in(self) -> None:
        # Canvas lands on the dashboard, sometimes with a query such as ?login_success=1.
        expect(self.page, "login failed: check the test student's login and password").to_have_url(
            re.compile("^" + re.escape(self.base_url) + r"/(\?.*)?$")
        )

    def expect_logged_out(self) -> None:
        # The dashboard sends anyone who isn't logged in back to the login page.
        self.page.goto("/")
        expect(self.page).to_have_url(f"{self.base_url}/login/canvas")
