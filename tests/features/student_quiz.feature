Feature: A student passes the course quiz
  The test student uses Canvas the way a real student does. The course name,
  the login and the correct answers all come from the course files.

  Scenario: The test student gets full marks
    Given I am logged in as the test student
    When I take every quiz in my course with the correct answers
    Then I get full marks on every quiz

  Scenario: A wrong password is turned away
    Given I am on the login page
    When I log in with the wrong password
    Then I am still logged out
