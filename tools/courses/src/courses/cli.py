"""courses validate <folder>
courses apply <folder> --target local|staging
courses apply --all [<folder of courses>] --target local|staging
courses delete <folder> --target local|staging [--yes]

stdout carries exactly one JSON object; progress and errors go to stderr.
Exit codes (SWM-205): 0 success, 1 validation error (Canvas not called),
2 configuration error (missing variable, Canvas unreachable, token refused),
3 Canvas rejected part of the work (rerunning is safe), 4 delete refused
(not confirmed, or not a course this tool created; SWM-224).
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

from .canvas import Canvas, CanvasError, ConfigError, redact, register_secret
from .model import FOLDER_RE, load_course

LOCAL_URL = "http://localhost:3000"


def read_dotenv(path: Path) -> dict:
    values = {}
    if not path.is_file():
        return values
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip().removeprefix("export ").strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[key] = value
    return values


def settings(target: str, environ=None, dotenv_path: Path | None = None) -> dict:
    """Exported variables win; --target local also reads ./.env; staging never does."""
    env = dict(environ if environ is not None else os.environ)
    if target == "local":
        for k, v in read_dotenv(dotenv_path or Path(".env")).items():
            env.setdefault(k, v)
    url = env.get("CANVAS_URL") or (LOCAL_URL if target == "local" else "")
    if not url:
        raise ConfigError("CANVAS_URL is required for --target staging (the staging URL on the tailnet)")
    token = env.get("CANVAS_API_TOKEN", "")
    if not token:
        raise ConfigError("CANVAS_API_TOKEN is not set (tools/apply-example-course.sh writes it to .env for local)")
    register_secret(token)
    password = env.get("TEST_STUDENT_PASSWORD") or None
    register_secret(password)
    return {"url": url, "token": token, "password": password, "account_id": env.get("CANVAS_ACCOUNT_ID") or "1"}


def emit(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, indent=2) + "\n")
    sys.stdout.flush()


def cmd_validate(args) -> int:
    course = load_course(args.folder)
    for issue in course.issues:
        print(issue, file=sys.stderr)
    quizzes = sum(1 for l in course.lessons if l.quiz)
    ok = not course.errors
    print(f"{'ok' if ok else 'invalid'}: {course.sis_id}: {len(course.lessons)} lesson(s), {quizzes} quiz(zes), "
          f"{len(course.skipped)} skipped, {len(course.errors)} error(s), {len(course.warnings)} warning(s)", file=sys.stderr)
    emit({
        "course": course.sis_id,
        "valid": ok,
        "lessons": len(course.lessons),
        "quizzes": quizzes,
        "skipped": course.skipped,
        "errors": [i.as_dict() for i in course.errors],
        "warnings": [i.as_dict() for i in course.warnings],
    })
    return 0 if ok else 1


def course_folders(parent: Path) -> list:
    """Every course in a folder: its subfolders, except hidden ones."""
    if not parent.is_dir():
        return []
    return sorted(p for p in parent.iterdir() if p.is_dir() and not p.name.startswith("."))


def cmd_apply(args) -> int:
    from .apply import Applier

    if args.all:
        parent = args.folder or "courses"
        folders = course_folders(Path(parent))
        if not folders:
            print(f"error: no course folders in {parent}", file=sys.stderr)
            return 1
    else:
        folders = [args.folder]

    # Check every course before touching Canvas
    courses = [load_course(f) for f in folders]
    for folder, course in zip(folders, courses):
        for issue in course.issues:
            print(f"{course.sis_id}: {issue}" if args.all else issue, file=sys.stderr)
        if course.errors:
            print(f"invalid: {len(course.errors)} error(s); Canvas was not called. Run: courses validate {folder}", file=sys.stderr)
    if any(c.errors for c in courses):
        return 1

    reports = []
    try:
        cfg = settings(args.target)
        if any(c.sis_users for c in courses) and not cfg["password"]:
            raise ConfigError("TEST_STUDENT_PASSWORD is not set, and course.yml lists sis_users")
        canvas = Canvas(cfg["url"], cfg["token"])
        for course in courses:
            applier = Applier(canvas, course, args.target, cfg["account_id"], cfg["password"], args.reset_password)
            print(f"applying {course.sis_id} to {args.target} ({cfg['url']})", file=sys.stderr)
            try:
                report = applier.run()
            except CanvasError as e:  # with --all, the other courses still get their turn
                print(f"error: {redact(e)}", file=sys.stderr)
                report = {**applier.report(), "error": redact(e)}
            else:
                s = report["summary"]
                print(f"done: {s['created']} created, {s['updated']} updated, {s['unchanged']} unchanged, {len(report['skipped'])} skipped", file=sys.stderr)
            reports.append(report)
    except ConfigError as e:
        print(f"error: {redact(e)}", file=sys.stderr)
        return 2
    failed = [r["course"] for r in reports if "error" in r]
    if args.all:
        total = {k: sum(r["summary"][k] for r in reports) for k in ("created", "updated", "unchanged")}
        print(f"all: {len(reports) - len(failed)} of {len(reports)} course(s) match their files"
              + (f"; failed: {', '.join(failed)}" if failed else ""), file=sys.stderr)
        emit({"target": args.target, "courses": reports, "summary": {**total, "failed": len(failed)}})
    else:
        emit(reports[0])
    return 3 if failed else 0


def cmd_delete(args) -> int:
    from .apply import find_deleted

    # Only the name matters, so a course whose folder has left git can be deleted too
    sis_id = Path(args.folder).resolve().name
    if not FOLDER_RE.match(sis_id):
        print(f"error: {sis_id!r} can't be a course's SIS id", file=sys.stderr)
        return 1

    def refuse(why: str) -> int:
        print(f"refused: {why}. Nothing was deleted.", file=sys.stderr)
        return 4

    def done(course_id, changes) -> int:
        emit({"course": sis_id, "target": args.target, "course_id": course_id, "changes": changes})
        return 0

    try:
        cfg = settings(args.target)
        canvas = Canvas(cfg["url"], cfg["token"])
        canvas.get("/api/v1/users/self")  # fails fast with exit 2 on a bad token or URL
        course = canvas.get_or_none(f"/api/v1/courses/sis_course_id:{sis_id}", {"include[]": "total_students"})
        if course is None:
            gone = find_deleted(canvas, sis_id)
            if gone:
                print(f"{sis_id} (course {gone['id']}) is already deleted", file=sys.stderr)
                return done(gone["id"], [])
            return refuse(f"no course on {args.target} has the SIS id {sis_id}, so this tool didn't create it")
        # Every course apply creates comes from a SIS Import. One made by hand
        # has no sis_import_id, even if someone typed a SIS id into its settings.
        if course.get("sis_course_id") != sis_id or not course.get("sis_import_id"):
            return refuse(f"course {course['id']} ({course.get('name')}) was not created by this tool (no SIS Import)")
        if not args.yes:
            print(f"Delete {course.get('name')!r} (SIS id {sis_id}, course {course['id']}, {course.get('total_students', '?')} student(s)) "
                  f"from {args.target} at {cfg['url']}? [y/N] ", end="", file=sys.stderr, flush=True)
            if sys.stdin.readline().strip().lower() not in ("y", "yes"):
                print(file=sys.stderr)
                return refuse("not confirmed (answer y, or pass --yes)")
        canvas.delete(f"/api/v1/courses/{course['id']}?event=delete")
        print(f"deleted {sis_id} (course {course['id']})", file=sys.stderr)
        return done(course["id"], [{"action": "delete", "type": "course", "id": sis_id, "canvas_id": course["id"]}])
    except ConfigError as e:
        print(f"error: {redact(e)}", file=sys.stderr)
        return 2
    except CanvasError as e:
        print(f"error: {redact(e)}", file=sys.stderr)
        return 3


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="courses", description="Courses as code for Canvas (SWM-203).")
    sub = p.add_subparsers(dest="command", required=True)
    v = sub.add_parser("validate", help="check a course folder against the format (SWM-204)")
    v.add_argument("folder")
    v.set_defaults(func=cmd_validate)
    a = sub.add_parser("apply", help="make Canvas match a course folder (SWM-205)")
    a.add_argument("folder", nargs="?", help="a course folder; with --all, the folder that holds the courses (default: courses)")
    a.add_argument("--all", action="store_true", help="apply every course in the folder, for example after a database restore (SWM-224)")
    a.add_argument("--target", choices=["local", "staging"], required=True)
    a.add_argument("--reset-password", action="store_true",
                   help="set the test students' password to TEST_STUDENT_PASSWORD again, even if they already exist")
    a.set_defaults(func=cmd_apply)
    d = sub.add_parser("delete", help="delete a course that apply created, matched by its SIS id (SWM-224)")
    d.add_argument("folder", help="the course folder (its name is the SIS id)")
    d.add_argument("--target", choices=["local", "staging"], required=True)
    d.add_argument("--yes", action="store_true", help="don't ask for confirmation")
    d.set_defaults(func=cmd_delete)
    args = p.parse_args(argv)
    if args.command == "apply" and not args.folder and not args.all:
        a.error("give a course folder, or --all")
    try:
        return args.func(args)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
