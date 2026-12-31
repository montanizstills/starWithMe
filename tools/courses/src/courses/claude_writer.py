"""Asks Claude for a note's quiz questions (SWM-221). The only file that knows the Claude API.

Errors never repeat the note or the reply, and the key goes through redact().
"""
from __future__ import annotations

import json

from .canvas import ConfigError, redact, register_secret
from .generate import QuizError

KEY_NAME = "ANTHROPIC_API_KEY"
MODEL = "claude-opus-5-6"
MAX_TOKENS = 16000  # thinking and answer together; also the most one note can cost

# USD per million tokens, (input, output). Checked 2026-12-29:
# https://platform.claude.com/docs/en/about-claude/pricing
PRICE = (4.00, 20.00)
FALLBACK_PRICE = (5.00, 25.00)  # Claude Opus 4.8, the dearest model `fallbacks` can pick

# For the estimate shown before anything is spent. No call is made for it.
CHARS_PER_TOKEN = 3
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

STOPPED = {
    "refusal": "Claude declined to write this quiz (a safety check stopped it)",
    "max_tokens": f"the reply was cut off at {MAX_TOKENS} tokens",
    "schema_enforcement_failed": "the reply never matched the question format; running again can work",
}


def estimate_usd(notes: list) -> tuple:
    """(likely, most) cost of one request per note."""
    prompt = len(SYSTEM) + len(json.dumps(SCHEMA))
    tokens_in = sum(prompt + len(n) for n in notes) / CHARS_PER_TOKEN
    return tuple((tokens_in * PRICE[0] + len(notes) * out * PRICE[1]) / 1e6 for out in (TYPICAL_OUTPUT_TOKENS, MAX_TOKENS))


class ClaudeWriter:
    model = MODEL

    def __init__(self, environ):
        key = (environ.get(KEY_NAME) or "").strip()
        if not key:
            raise ConfigError(f"{KEY_NAME} is not set. It lives in Bitwarden; see tools/courses/README.md, Quizzes")
        register_secret(key)
        try:
            import anthropic
        except ImportError:
            raise ConfigError("the anthropic package is missing; run this through tools/courses/courses") from None
        self.sdk = anthropic
        self.client = anthropic.Anthropic(api_key=key)  # retries rate limits and outages itself
        self.input_tokens = self.output_tokens = 0
        self.usd = 0.0

    def write(self, note: str) -> list:
        try:
            reply = self.client.beta.messages.create(
                model=MODEL,
                max_tokens=MAX_TOKENS,
                system=SYSTEM,
                messages=[{"role": "user", "content": f"<note>\n{note}\n</note>\n\nWrite the quiz for this note."}],
                output_config={"effort": "medium", "format": {"type": "json_schema", "schema": SCHEMA}},
                # Security lessons can trip the cyber safety check by mistake.
                # This retries a declined note on the model Anthropic recommends.
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",
            )
        except self.sdk.AuthenticationError:
            raise ConfigError(f"the Claude API refused {KEY_NAME}") from None
        except self.sdk.APIStatusError as e:
            raise ConfigError(f"the Claude API answered {e.status_code}: {redact(e.message)[:300]}") from None
        except self.sdk.APIConnectionError:
            raise ConfigError("the Claude API is unreachable") from None

        self._count(reply.usage)
        if reply.stop_reason != "end_turn":
            raise QuizError(STOPPED.get(reply.stop_reason, f"the reply stopped early ({reply.stop_reason})"))
        texts = [b.text for b in reply.content if b.type == "text"]
        try:
            questions = json.loads(texts[-1])["questions"]
        except (IndexError, ValueError, KeyError, TypeError):
            raise QuizError("the reply was not the JSON that was asked for") from None
        if not questions:
            raise QuizError("Claude found nothing in this note to ask about")
        return questions

    def _count(self, usage) -> None:
        # With a fallback, `usage` covers only the last attempt and `iterations` has them all.
        for u in usage.iterations or [usage]:
            price = FALLBACK_PRICE if getattr(u, "type", "") == "fallback_message" else PRICE
            self.input_tokens += u.input_tokens
            self.output_tokens += u.output_tokens
            self.usd += (u.input_tokens * price[0] + u.output_tokens * price[1]) / 1e6
