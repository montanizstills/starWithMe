# courses: courses as code for Canvas

`courses validate` checks a course folder against the format ([SWM-204](https://star-with-me.atlassian.net/browse/SWM-204)). `courses apply` makes Canvas match it ([SWM-205](https://star-with-me.atlassian.net/browse/SWM-205)). The interface is fixed in [SWM-205's comment](https://star-with-me.atlassian.net/browse/SWM-205?focusedCommentId=10156).

```bash
tools/courses/courses validate courses/example-playwright-browser-use
tools/courses/courses apply courses/example-playwright-browser-use --target local > apply-report.json
tools/courses/courses apply --all --target local      # every course under courses/
tools/courses/courses delete courses/example-playwright-browser-use --target local
```

Run from the repo root. The wrapper creates `tools/courses/.venv` on first use (Python 3.11+).

## Course folder

One folder is one Canvas course; the folder name is its SIS id.

| File | What it is |
| --- | --- |
| `NNN-slug.md` | One lesson (a module with its page), in number order. The file name is its id; the first heading is its title and is left out of the page body. Optional front matter: `video: {generate: true}`. |
| `NNN-slug.quiz.yml` | The lesson's Classic Quiz. Canvas field names. `reviewed: false` quizzes are skipped. |
| `course.yml` | Optional. `name`, `course_code`, `default_view`, `public_description`, `defaults.quiz` and `sis_users` (test students, enrolled as active students). |

The full allow-list is [`src/courses/schema/course-format.schema.json`](src/courses/schema/course-format.schema.json). Unknown fields are errors. Text is Markdown; fenced code becomes `<pre><code>`.

## Environment

| Variable | |
| --- | --- |
| `CANVAS_URL` | Default `http://localhost:3000` for `local`; required for `staging`. |
| `CANVAS_API_TOKEN` | Site admin token. Locally, `tools/apply-example-course.sh` (run by `./start.sh --local`) writes it to `.env` with `tools/canvas-token.rb` (SWM-206). |
| `TEST_STUDENT_PASSWORD` | Required when `course.yml` lists `sis_users`. |
| `CANVAS_ACCOUNT_ID` | Optional, default `1`: the root account that receives the SIS Import. |

`--target local` also reads `./.env`; exported variables win. `--target staging` never reads `.env`. The token and password are never printed. The SIS CSV zip is built in a temporary folder that is deleted.

SIS imports must be allowed on the root account once. If they are off, apply exits 2 and says how to turn them on.

## What apply does

1. **Structure, by SIS Import, only for what is missing:** the course (default term and section), the `sis_users` and their active student enrollments. It waits for the import, so the jobs worker must be running.
2. **Course settings** by the API, and publishes the course (`event: offer`).
3. **Content**, for each lesson in order: the module at that position (renamed if the title changed), its page, and its quiz. Quiz questions go in first, then the quiz is published. A published quiz is published again after its questions change.

Re-runs match the course by SIS id, a module by position, and the page and quiz through that module's items (a quiz also by title). Only what differs is sent, so a second apply with no file changes reports `"changes": []`. HTML is compared by tags and text, since Canvas rewrites attributes and whitespace when it saves.

Nothing is deleted except quiz questions past the end of a quiz file. Extra modules are left alone and noted on stderr.

An existing test student's password isn't checked (Canvas can't tell us). After rotating `TEST_STUDENT_PASSWORD`, run apply once with `--reset-password`.

If the course was deleted in Canvas, apply brings the same course back (with its past submissions) instead of making a second one, and enrolls the `sis_users` again. Other students have to be enrolled again by hand.

## Delete

`courses delete <folder>` deletes the course whose SIS id is the folder's name ([SWM-224](https://star-with-me.atlassian.net/browse/SWM-224)). The folder itself doesn't have to exist any more. It shows the course and asks first; `--yes` skips the question. **On staging or production, get the human's OK every time, also with `--yes`.**

It only deletes courses that `apply` created. Those come from a SIS Import, so Canvas gives them a `sis_import_id`; a course made by hand has none, even if someone typed a SIS id into its settings, and is refused. Canvas keeps deleted courses, so `courses apply` undoes a delete.

## Rebuild every course after a restore

After restoring a database backup, students' work comes from the backup and course content comes from git:

```bash
tools/courses/courses apply --all --target local
```

`--all` applies every subfolder of `courses/` (or of the folder you name). All of them are validated before Canvas is called. If Canvas rejects one course, the others are still applied and the exit code is 3. A second run reports 0 changes.

## Output and exit codes

stdout is one JSON object: `course`, `target`, `course_id`, `changes` (`action` is `create`, `update` or `delete`), `skipped`, `quizzes` (each quiz's `canvas_id`, also when nothing changed) and `summary`. On exit 3 it also has `error`. With `--all` it is `target`, `courses` (one such object each) and `summary` (totals and `failed`). `delete` prints `course`, `target`, `course_id` and `changes`. Progress goes to stderr.

| Exit | Meaning |
| --- | --- |
| 0 | Success, whether or not anything changed |
| 1 | Validation error; Canvas wasn't called |
| 2 | Configuration: missing variable, Canvas unreachable, token refused, SIS imports off |
| 3 | Canvas rejected part of the apply; rerunning is safe |
| 4 | `delete` refused: not confirmed, or not a course this tool created |

## Tests

```bash
tools/courses/.venv/bin/pip install -r tools/courses/requirements-dev.txt
tools/courses/.venv/bin/python -m pytest -q tools/courses/tests
```

The unit tests run `apply` against an in-memory fake Canvas (`tests/fake_canvas.py`). CI runs them in the "PR Regression: Static and Unit" check (`quick.yml`). "PR Regression: Full Stack and Student Quiz" (`deploy-test.yml`) applies a course twice against the real Canvas and runs `tests/live_check.py`; `tests/local/course-rebuild.sh` then deletes, re-adds and rebuilds courses there.
