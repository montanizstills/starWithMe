"""Asks Claude for a note's quiz questions (SWM-221): the instructions and the answer format."""
from __future__ import annotations

from . import claude_api
from .generate import QuizError

MAX_TOKENS = 16000  # thinking and answer together; also the most one note can cost
TYPICAL_OUTPUT_TOKENS = 5000  # a guess until the first live run

SYSTEM = """\
You write short quizzes for an online course. Each quiz checks whether a student understood one lesson note. A person reviews your questions before any student sees them.

Rules for the questions:
- Ask only about what the note itself says. A student who read only this note must be able to answer. Don't test facts that you know but the note doesn't state.
- Write 5 to 10 questions, depending on how much the note covers, spread over the whole note. If the note is too short for 5 good questions, write fewer.
- Test understanding: what something is for, how two things differ, which one fits a situation. Don't ask about the note's layout or wording.
- Notes can have typos and shorthand. Spell things correctly, and never make a question depend on a typo. If a statement in the note looks factually wrong, don't ask about it.
- Each question stands alone. Don't write "according to the note".

Question types:
- multiple_choice_question: 4 answers, exactly one correct. Use this for most questions.
- multiple_answers_question: 4 or 5 answers, at least two correct and at least one wrong. End the question with "Select all that apply."
- true_false_question: exactly two answers, "True" and "False", one of them correct.

Wrong answers must be plausible but clearly wrong. Keep the answers of a question similar in length. Never use "all of the above" or "none of the above", because answers are shuffled.

question_text and answers are Markdown: use backticks for code and commands.

note_quote is for the reviewer: copy, word for word with any typos, the one short passage of the note that proves the correct answer."""

SCHEMA = {
    "type": "object",
    "additionalProperties": False,
    "required": ["questions"],
    "properties": {
        "questions": {
            "type": "array",
            "items": {
                "type": "object",
                "additionalProperties": False,
                "required": ["question_type", "question_text", "answers", "note_quote"],
                "properties": {
                    "question_type": {"type": "string", "enum": ["multiple_choice_question", "true_false_question", "multiple_answers_question"]},
                    "question_text": {"type": "string"},
                    "answers": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "additionalProperties": False,
                            "required": ["text", "correct"],
                            "properties": {"text": {"type": "string"}, "correct": {"type": "boolean"}},
                        },
                    },
                    "note_quote": {"type": "string"},
                },
            },
        }
    },
}


def estimate_usd(notes: list) -> tuple:
    """(likely, most) cost of one request per note."""
    return claude_api.estimate_usd(notes, SYSTEM, SCHEMA, TYPICAL_OUTPUT_TOKENS, MAX_TOKENS)


class ClaudeWriter:
    model = claude_api.MODEL

    def __init__(self, client: claude_api.ClaudeClient):
        self.client = client

    def write(self, note: str) -> list:
        try:
            questions = self.client.ask(SYSTEM, SCHEMA, f"<note>\n{note}\n</note>\n\nWrite the quiz for this note.", MAX_TOKENS)["questions"]
        except claude_api.ReplyError as e:
            raise QuizError(str(e)) from None
        if not questions:
            raise QuizError("Claude found nothing in this note to ask about")
        return questions
