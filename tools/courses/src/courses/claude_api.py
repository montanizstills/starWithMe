"""The only file that knows the Claude API: one question in, one JSON answer out, and what it cost.

The quiz writer (claude_writer.py) and the lesson writer (claude_lessons.py) each bring
their own instructions and answer format. Errors never repeat what was sent or the
reply, and the key goes through redact().
"""
from __future__ import annotations

import json

from .canvas import ConfigError, redact, register_secret

KEY_NAME = "ANTHROPIC_API_KEY"
MODEL = "claude-opus-5-6"

# USD per million tokens, (input, output). Checked 2026-12-29:
# https://platform.claude.com/docs/en/about-claude/pricing
PRICE = (4.00, 20.00)
FALLBACK_PRICE = (5.00, 25.00)  # Claude Opus 4.8, the dearest model `fallbacks` can pick

CHARS_PER_TOKEN = 3  # for the estimate shown before anything is spent; no call is made for it


class ReplyError(Exception):
    """No usable answer to this one question; the next one can still work."""


def estimate_usd(texts: list, system: str, schema: dict, typical_output: int, max_tokens: int) -> tuple:
    """(likely, most) cost of one request per text."""
    prompt = len(system) + len(json.dumps(schema))
    tokens_in = sum(prompt + len(t) for t in texts) / CHARS_PER_TOKEN
    return tuple((tokens_in * PRICE[0] + len(texts) * out * PRICE[1]) / 1e6 for out in (typical_output, max_tokens))


class ClaudeClient:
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

    def ask(self, system: str, schema: dict, content: str, max_tokens: int) -> dict:
        try:
            reply = self.client.beta.messages.create(
                model=MODEL,
                max_tokens=max_tokens,
                system=system,
                messages=[{"role": "user", "content": content}],
                output_config={"effort": "medium", "format": {"type": "json_schema", "schema": schema}},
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
            raise ReplyError({
                "refusal": "Claude declined to write this one (a safety check stopped it)",
                "max_tokens": f"the reply was cut off at {max_tokens} tokens",
                "schema_enforcement_failed": "the reply never matched the format that was asked for; running again can work",
            }.get(reply.stop_reason, f"the reply stopped early ({reply.stop_reason})"))
        texts = [b.text for b in reply.content if b.type == "text"]
        try:
            answer = json.loads(texts[-1])
        except (IndexError, ValueError):
            answer = None
        if not isinstance(answer, dict) or not set(schema["required"]) <= set(answer):
            raise ReplyError("the reply was not the JSON that was asked for")
        return answer

    def _count(self, usage) -> None:
        # With a fallback, `usage` covers only the last attempt and `iterations` has them all.
        for u in usage.iterations or [usage]:
            price = FALLBACK_PRICE if getattr(u, "type", "") == "fallback_message" else PRICE
            self.input_tokens += u.input_tokens
            self.output_tokens += u.output_tokens
            self.usd += (u.input_tokens * price[0] + u.output_tokens * price[1]) / 1e6
