"""A stand-in for the Claude API: answers POST /v1/messages from a list of canned replies.

The real `anthropic` package talks to it over HTTP, so the request the tool sends and
the way it reads the reply are both tested. The replies are written by hand in the shape
the API documents; no real call was recorded, and their text is about the mini course.
"""
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEY = "sk-ant-test-1234567890"

QUESTIONS = [
    {
        "question_type": "multiple_choice_question",
        "question_text": "What does this call return?\n\n```python\nhello(\"Ada\")\n```",
        "answers": [
            {"text": '`"Hello, Ada & <friends>"`', "correct": True},
            {"text": '`"Hello, name"`', "correct": False},
            {"text": "`None`", "correct": False},
            {"text": "`True`", "correct": False},
        ],
        "note_quote": 'return f"Hello, {name} & <friends>"',
    },
    {
        "question_type": "true_false_question",
        "question_text": "The function takes a string: yes or no?",
        "answers": [{"text": "false", "correct": False}, {"text": "true", "correct": True}],
        "note_quote": "def hello(name: str) -> str:",
    },
    {
        "question_type": "multiple_answers_question",
        "question_text": "Which items are in the list? Select all that apply.",
        "answers": [{"text": "one", "correct": True}, {"text": "two", "correct": True}, {"text": "ten", "correct": False}],
        "note_quote": "a passage the note does not have",
    },
]


LESSON = {
    "title": "Saying hello in code",
    "outcomes": ["Say what a function is", "Call one yourself"],
    "why_it_matters": "You greet people all day. A function lets a computer do it too.",
    "sections": [{
        "heading": "What a function is",
        "explanation": "A **function** is a small job with a name.\n# Two parts\nIt has:\n- a name\n- some steps",
        "example": "A coffee machine has a button called Latte.\n\n```python\n# not a heading\nhello()\n```",
        "question": "What does the name do?",
        "answer": "It lets you ask for the job.",
    }],
    "practice": {"situation": "Sam runs a shop.", "tasks": ["Name the job.", "List its steps."], "answer": "1. Greet\n2. Smile"},
    "key_terms": [{"term": "Function", "meaning": "A job | with a name."}],
    "key_points": ["A function has a name."],
    "for_reviewer": [{"kind": "added", "what": "The coffee machine\ncomparison: is it clear?"}, {"kind": "unclear", "what": "The list."}],
}


def reply(questions=None, stop_reason="end_turn", answer=None, **changes):
    """A quiz with these questions, or any other `answer`."""
    text = json.dumps(answer or {"questions": QUESTIONS if questions is None else questions})
    return {
        "id": "msg_test", "type": "message", "role": "assistant", "model": "claude-opus-5-6",
        "content": [{"type": "thinking", "thinking": "", "signature": "sig"}, {"type": "text", "text": text}],
        "stop_reason": stop_reason, "stop_sequence": None,
        "usage": {"input_tokens": 1000, "output_tokens": 2000},
        **changes,
    }


class FakeClaude:
    """`replies` are used in order, the last one again and again. (status, body) sends an error."""

    def __init__(self):
        self.replies = [reply()]
        self.requests = []
        self.on_request = lambda: None
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append({"path": self.path, "headers": dict(self.headers), "body": body})
                fake.on_request()
                answer = fake.replies.pop(0) if len(fake.replies) > 1 else fake.replies[0]
                status, payload = answer if isinstance(answer, tuple) else (200, answer)
                data = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("x-should-retry", "false")
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()


def api_error(status, kind, message):
    return status, {"type": "error", "error": {"type": kind, "message": message}, "request_id": "req_test"}
