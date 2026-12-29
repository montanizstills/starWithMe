"""How to answer each Canvas question type (Strategy pattern).

To support a new type, write one function and add it to ANSWER_BY_TYPE.
"""
from playwright.sync_api import Locator


def plain(text: str) -> str:
    """Answer text as Canvas shows it: Markdown code ticks gone, spaces collapsed."""
    return " ".join(text.replace("`", "").split())


def tick_correct_choices(question: Locator, spec: dict) -> None:
    # SWM-204 answer key: answer_weight 100 marks a correct answer.
    wanted = {plain(a["answer_text"]) for a in spec["answers"] if a.get("answer_weight") == 100}
    found = set()
    for row in question.locator(".answer").all():
        label = plain(row.locator(".answer_label").inner_text())
        if label in wanted:
            row.locator("input.question_input").check()
            found.add(label)
    missing = wanted - found
    assert not missing, f"correct answer not shown in Canvas: {missing}"


ANSWER_BY_TYPE = {
    "multiple_choice_question": tick_correct_choices,
    "true_false_question": tick_correct_choices,
    "multiple_answers_question": tick_correct_choices,
}


def answer_correctly(question: Locator, spec: dict) -> None:
    kind = spec["question_type"]
    assert kind in ANSWER_BY_TYPE, f"no way to answer {kind} yet: add it to tests/pages/answers.py"
    ANSWER_BY_TYPE[kind](question, spec)
