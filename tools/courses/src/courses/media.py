"""Read and check media.lock.yml, the video data contract (SWM-220).

The video pipeline writes the file; this tool only reads it. Messages never
repeat a value from the file, because a bad one could hold a signed link or a
raw HeyGen response.
"""
from __future__ import annotations

import json
from datetime import datetime
from importlib import resources
from urllib.parse import parse_qsl, urlsplit

import yaml
from jsonschema import Draft202012Validator

LOCK_FILE = "media.lock.yml"
VALIDATOR = Draft202012Validator(json.loads(
    resources.files("courses").joinpath("schema/media-lock.schema.json").read_text(encoding="utf-8")))

# Query parameters of links that stop working: S3/CloudFront (HeyGen), Google.
SIGNED_PARAMS = {"expires", "signature", "x-amz-expires", "x-amz-signature", "x-goog-expires", "x-goog-signature"}

NOT_A_NOTE_ID = "not a note id: use the note's file name without .md, like 001-introduction"
EXPECTED = {
    "url": "must be an https:// URL",
    "captionsUrl": "must be an https:// URL",
    "generatedAt": "must be an ISO-8601 time in UTC, like 2026-12-28T15:04:05Z",
    "contentHash": "must be the sha256 of the note (64 lowercase hex digits)",
    "durationSec": "must be a whole number of seconds above 0",
    "status": "must be one of: none, pending, ready, failed",
    "source": 'must be "heygen"',
    "videoId": "must be text",
    "error": "must be a short text (at most 300 characters)",
}


class _Loader(yaml.SafeLoader):
    """Safe YAML that keeps times as text and refuses duplicate keys (plain
    PyYAML would silently keep the last of two entries for one note)."""

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            if not isinstance(key_node, yaml.ScalarNode):
                continue
            if key_node.value in seen:
                raise yaml.constructor.ConstructorError(None, None, "duplicate key", key_node.start_mark)
            seen.add(key_node.value)
        return super().construct_mapping(node, deep)


_Loader.yaml_implicit_resolvers = {
    first: [(tag, regexp) for tag, regexp in resolvers if tag != "tag:yaml.org,2002:timestamp"]
    for first, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
}


def load_lock(path) -> tuple:
    """Returns (entries, problems); problems are (path in file, message) pairs."""
    try:
        data = yaml.load(path.read_text(encoding="utf-8"), Loader=_Loader)
    except yaml.YAMLError as e:
        mark = getattr(e, "problem_mark", None)
        return {}, [(f"line {mark.line + 1}" if mark else "", f"not valid YAML: {getattr(e, 'problem', None) or 'cannot be read'}")]
    except UnicodeDecodeError:
        return {}, [("", "not UTF-8 text")]
    if data is None:
        return {}, []
    if not isinstance(data, dict):
        return {}, [("", "must be a mapping of note ids to entries")]
    problems = [(str(k), NOT_A_NOTE_ID) for k in data if not isinstance(k, str)]
    for err in sorted(VALIDATOR.iter_errors(data), key=lambda e: [str(p) for p in e.absolute_path]):
        problems.extend(_explain(err))
    for note_id, entry in data.items():
        if isinstance(entry, dict):
            problems.extend((f"{note_id}.{field}", message) for field, message in _check_entry(entry))
    return data, problems


def _explain(err) -> list:
    where = ".".join(str(p) for p in err.absolute_path)
    if "propertyNames" in err.absolute_schema_path:
        return [(str(err.instance), NOT_A_NOTE_ID)]
    if err.validator == "additionalProperties":
        extra = sorted(str(k) for k in set(err.instance) - set(err.schema["properties"]))
        return [(f"{where}.{key}", "unknown field") for key in extra]
    if err.validator == "required":
        # jsonschema reports each missing field as its own error
        field = next(f for f in err.validator_value if f not in err.instance and repr(f) in err.message)
        ready = err.instance.get("status") == "ready"
        return [(f"{where}.{field}", "required field is missing" + (" (status is ready)" if ready else ""))]
    field = str(err.absolute_path[-1]) if len(err.absolute_path) > 1 else ""
    return [(where, EXPECTED.get(field, "must be a mapping of fields"))]


def _check_entry(entry: dict):
    """What JSON Schema can't say."""
    for field in ("url", "captionsUrl"):
        value = entry.get(field)
        if not isinstance(value, str):
            continue
        try:
            params = {k.lower() for k, _ in parse_qsl(urlsplit(value).query, keep_blank_values=True)}
        except ValueError:
            yield field, EXPECTED[field]
            continue
        if params & SIGNED_PARAMS:
            yield field, "a signed link that expires (HeyGen's last 7 days); store the video somewhere permanent and link to that"
    when = entry.get("generatedAt")
    if isinstance(when, str) and VALIDATOR.evolve(schema=VALIDATOR.schema["$defs"]["entry"]["properties"]["generatedAt"]).is_valid(when):
        try:
            datetime.strptime(when[:19], "%Y-%m-%dT%H:%M:%S")
        except ValueError:
            yield "generatedAt", "not a real date and time"
    if "error" in entry and entry.get("status") != "failed":
        yield "error", "only allowed when status is failed"
