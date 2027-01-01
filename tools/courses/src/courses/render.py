"""Markdown -> HTML for Canvas text fields, and an HTML comparison that
survives Canvas's sanitizer.

The one conversion the tool makes (SWM-204): fenced code becomes
<pre><code>, so code renders as preformatted text in pages and quiz questions.
"""
from __future__ import annotations

import html
import re
from html.parser import HTMLParser

import markdown

EXTENSIONS = ["fenced_code", "tables", "sane_lists", "md_in_html"]  # the last one: <details markdown="1">


def md_to_html(text: str) -> str:
    if not text:
        return ""
    return markdown.markdown(text, extensions=EXTENSIONS, output_format="html")


def md_inline(text: str) -> str:
    """For short text such as answers: no wrapping <p> when it is one paragraph."""
    out = md_to_html(text).strip()
    m = re.fullmatch(r"<p>(.*)</p>", out, flags=re.S)
    if m and "<p>" not in m.group(1):
        return m.group(1)
    return out


def md_plain(text: str) -> str:
    """Visible text of a Markdown snippet, for Canvas's plain-text fields."""
    return " ".join(html.unescape(re.sub(r"<[^>]+>", "", md_inline(text))).split())


def markdown_problems(text: str) -> list:
    """Spacing mistakes that leave Markdown marks or grey boxes on the page (SWM-354)."""
    fence = r"^( *)(```+|~~~+).*?^\1\2[ ]*$"
    page = md_to_html(re.sub(fence, "", text, flags=re.S | re.M))
    problems = []
    if "<pre><code>" in page:
        problems.append("text indented by 4 or more spaces shows as a grey code box")
    shown = html.unescape(re.sub(r"<(pre|code)>.*?</\1>", "", page, flags=re.S))
    shown = re.sub(r"<[^>]+>", "", shown)
    if re.search(r"^\s*#{1,6}\s+\S", shown, flags=re.M):
        problems.append("a heading shows its # marks (remove the spaces before it)")
    if re.search(r"^\s*[-*+]\s+\S", shown, flags=re.M):
        problems.append("a list runs together as one paragraph (put a blank line before it)")
    return problems


def video_html(video: dict | None) -> str:
    """The player for a ready media.lock.yml entry (SWM-220). Only tags and
    attributes that Canvas's sanitizer keeps."""
    if not video:
        return ""
    track = ""
    if video.get("captionsUrl"):
        track = f'<track kind="captions" label="Captions" src="{html.escape(video["captionsUrl"])}">'
    return f'<video controls playsinline width="100%" src="{html.escape(video["url"])}">{track}</video>\n'


class _Canon(HTMLParser):
    """Tags and visible text only: attributes, whitespace and entity spelling
    are ignored, because Canvas rewrites them when it sanitizes HTML. The
    exception is where a video and its captions load from (SWM-220)."""

    IGNORED = {"tbody", "thead", "span"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tokens: list = []

    def handle_starttag(self, tag, attrs):
        if tag in ("video", "track"):
            self.tokens.append(f"<{tag} {dict(attrs).get('src') or ''}")
        elif tag not in self.IGNORED:
            self.tokens.append("<" + tag)

    def handle_startendtag(self, tag, attrs):
        if tag == "track":  # <track ... /> is <track ...>
            self.handle_starttag(tag, attrs)
        elif tag not in self.IGNORED:
            self.tokens.append("<" + tag + "/")

    def handle_endtag(self, tag):
        if tag not in self.IGNORED and tag != "track":
            self.tokens.append("/" + tag)

    def handle_data(self, data):
        text = " ".join(data.split())
        if text:
            if self.tokens and self.tokens[-1].startswith("#"):
                self.tokens[-1] += " " + text
            else:
                self.tokens.append("#" + text)


def canon(fragment) -> tuple:
    if not fragment:
        return ()
    p = _Canon()
    p.feed(str(fragment))
    p.close()
    # A lone paragraph wrapper is not a difference Canvas cares about.
    t = p.tokens
    if len(t) >= 2 and t[0] == "<p" and t[-1] == "/p" and t.count("<p") == 1:
        t = t[1:-1]
    return tuple(t)


def same_html(a, b) -> bool:
    return canon(a) == canon(b)
