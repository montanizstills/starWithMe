# courses: courses as code for Canvas

`courses validate` checks a course folder against the format ([SWM-204](https://star-with-me.atlassian.net/browse/SWM-204)). `courses apply` makes Canvas match it ([SWM-205](https://star-with-me.atlassian.net/browse/SWM-205)). The interface is fixed in [SWM-205's comment](https://star-with-me.atlassian.net/browse/SWM-205?focusedCommentId=10156).

```bash
tools/courses/courses validate courses/example-playwright-browser-use
tools/courses/courses apply courses/example-playwright-browser-use --target local > apply-report.json
tools/courses/courses apply --all --target local      # every course under courses/
tools/courses/courses delete courses/example-playwright-browser-use --target local
tools/courses/courses lessons <notes-folder> --into <course-folder> --dry-run     # lessons from raw notes; without --dry-run it costs money
tools/courses/courses generate courses/example-playwright-browser-use --dry-run   # quizzes; without --dry-run it costs money
```

Run from the repo root. The wrapper creates `tools/courses/.venv` on first use (Python 3.11+).

## Course folder

One folder is one Canvas course; the folder name is its SIS id.

| File | What it is |
| --- | --- |
| `NNN-slug.md` | One lesson (a module with its page), in number order. The file name is its id; the first heading is its title and is left out of the page body. Optional front matter: `video: {generate: true}`. `lesson:` is written by [`courses lessons`](#lessons). |
| `NNN-slug.quiz.yml` | The lesson's Classic Quiz. Canvas field names. `reviewed: false` quizzes are skipped. |
| `course.yml` | Optional. `name`, `course_code`, `default_view`, `public_description`, `defaults.quiz` and `sis_users` (test students, enrolled as active students). |
| `media.lock.yml` | Optional. Generated video data, written only by the video pipeline. See [Videos](#videos). |

The full allow-list is [`src/courses/schema/course-format.schema.json`](src/courses/schema/course-format.schema.json). Unknown fields are errors. Text is Markdown; fenced code becomes `<pre><code>`.

## Videos

The author only asks for a video, with `video: {generate: true}` in the note. Everything generated lives in one `media.lock.yml` per course folder ([SWM-220](https://star-with-me.atlassian.net/browse/SWM-220)), which only the video pipeline writes. The schema is [`src/courses/schema/media-lock.schema.json`](src/courses/schema/media-lock.schema.json).

```yaml
001-governance:                # the note's file name without .md
  source: heygen
  status: ready                # none | pending | ready | failed
  videoId: abc123
  url: https://media.example.com/securityx/001-governance.mp4
  captionsUrl: https://media.example.com/securityx/001-governance.vtt   # optional
  durationSec: 95              # optional
  generatedAt: 2026-12-28T15:04:05Z
  contentHash: <sha256sum of 001-governance.md when the video was made>
```

- A `ready` entry needs every field above that isn't marked optional. `error` (a short text) is allowed only when `status` is `failed`.
- `courses apply` puts a player at the top of the page for `ready` entries only. No lock file, or an empty one, means no videos.
- `courses validate` treats a broken lock file as an error. A note that changed after its video was made (stale), or an entry with no note, is a warning. A stale video is still shown.
- `url` and `captionsUrl` must keep working. HeyGen's own links are signed and [expire after 7 days](https://docs.heygen.com/reference/video-status), so signed links are errors.
- Browsers load captions only from the site the page is on: Canvas removes the `crossorigin` attribute that would allow another site. Captions hosted elsewhere won't show.

This is a shared contract: post a breaking-change heads-up before changing it.

## Lessons

`courses lessons` turns raw notes into lessons that teach, at a high-school reading level, for a person to review ([SWM-354](https://star-with-me.atlassian.net/browse/SWM-354)). Notes and lessons live in two folders, and a lesson gets its note's file name. The notes are never changed.

**A real run spends money. Get the human's OK first, also with `--yes`.** The key, the cost shown and the question before spending work as described in [Quizzes](#quizzes).

```bash
tools/courses/courses lessons notes/SecurityX_CAS-005 --into courses/SecurityX_CAS-005 --dry-run
BWS_ACCESS_TOKEN=$(security find-generic-password -s swm-bws -w) bws run -- tools/courses/courses lessons notes/SecurityX_CAS-005 --into courses/SecurityX_CAS-005 --only 001
```

Every lesson has the same parts, in this order: what you will be able to do, why it matters, short sections (explanation, example, quick check with a hidden answer), a practice situation, words to know, key points. `courses generate` then writes the quiz from the finished lesson.

| Status | Meaning |
| --- | --- |
| `new`, `changed` | Gets a lesson: there is none, or the notes changed and nobody edited the lesson. |
| `unchanged` | Skipped: the notes are the ones the lesson was made from (`notes_hash`). |
| `edited` | Skipped: the notes changed, but a person edited the lesson (its text no longer matches `text_hash`). Update it by hand, or delete it to get a new one. |
| `by_hand` | Skipped: a person wrote the lesson. |
| `too_short` | Skipped: fewer than 30 words of notes, so the lesson would be made up. |
| `written`, `failed` | What happened to the `new` and `changed` ones. Running again retries only the failed ones. |

**To review:** the comments at the top of each lesson list what Claude added, corrected or found unclear, and which sections are empty in the notes (`to_check` in the output counts them). They never reach Canvas. `reading_grade` is the US school grade of the text by the Flesch-Kincaid formula. It is approximate, and technical terms push it up. Above 12 the command says so. The pull request is the review: `apply` loads any lesson in the course folder.

**Empty sections stay empty.** A heading with nothing under it is never taught, named in the lesson or asked about. Write the section in your notes and run the command again to get it into the lesson.

`src/courses/lessons.py` decides what to write, lays out the page and owns the files. `src/courses/claude_lessons.py` holds the instructions and the answer format.

## Quizzes

`courses generate` asks Claude to write a quiz for each note that has none, for a person to review ([SWM-221](https://star-with-me.atlassian.net/browse/SWM-221)).

**A real run spends money. Get the human's OK first, also with `--yes`.** `--dry-run` lists what would be generated and the estimated cost, and needs no key. Without `--yes`, the command shows the cost and asks.

```bash
tools/courses/courses generate <course-folder> --dry-run
BWS_ACCESS_TOKEN=$(security find-generic-password -s swm-bws -w) bws run -- tools/courses/courses generate <course-folder> --only 001   # one lesson; leave out --only for all
```

The key is `ANTHROPIC_API_KEY`. It lives in Bitwarden, and `bws run` passes it to the command. It is never read from `.env`, printed or stored.

| Status | Meaning |
| --- | --- |
| `new`, `changed` | Gets a quiz: the note has none, or the note changed and its quiz isn't reviewed yet. That quiz is replaced, with any edits made to it. |
| `unchanged` | Skipped: the quiz's `source_hash` is still the note's sha256. |
| `stale` | Skipped: the note changed after its quiz was reviewed. A reviewed quiz is never overwritten. Check it by hand and update its `source_hash` (`sha256sum NNN-slug.md`), or delete it to get a new one. `courses validate` warns about it too, and `apply` still applies it. |
| `by_hand` | Skipped: the quiz has no `source_hash`, so a person wrote it. |
| `written`, `failed` | What happened to the `new` and `changed` ones. Running again retries only the failed ones. |

**To review:** each question has a comment with the words of the note that support it. `CHECK THIS ONE` means those words aren't in the note, so the question may be made up (`to_check` in the output counts these). Fix or delete questions, then set `reviewed: true`. Until then `courses apply` skips the quiz.

Attempts, shuffling and other settings come from `course.yml` `defaults.quiz`, not from the generated file.

The cost shown is an estimate from the note's length. A note that Claude's safety check declines is retried on another model, which can add to it. The Claude Console has the real bill.

`src/courses/generate.py` decides what to write and owns the files. `src/courses/claude_writer.py` holds the instructions and the answer format. `src/courses/claude_api.py` holds the model and the prices, and is the only file that knows the Claude API. Another model is another class with the same `write(note)`.

## Environment

| Variable | |
| --- | --- |
| `CANVAS_URL` | Default `http://localhost:3000` for `local`; required for `staging`. |
| `CANVAS_API_TOKEN` | Site admin token. Locally, `tools/apply-example-course.sh` (run by `./start.sh --local`) writes it to `.env` with `tools/canvas-token.rb` (SWM-206). |
| `ANTHROPIC_API_KEY` | Only for `lessons` and `generate`; see [Quizzes](#quizzes). |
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

For `lessons` and `generate`: 2 is a missing key or a Claude API failure (finished quizzes are kept), 3 is one or more notes without a lesson or quiz, and 4 is not confirmed.

## Tests

```bash
tools/courses/.venv/bin/pip install -r tools/courses/requirements-dev.txt
tools/courses/.venv/bin/python -m pytest -q tools/courses/tests
```

The `lessons` and `generate` tests use the real `anthropic` package against a fake Claude API (`tests/fake_claude.py`) with hand-written replies, so they need no key and cost nothing. The other unit tests run `apply` against an in-memory fake Canvas (`tests/fake_canvas.py`). CI runs them in the "PR Regression: Static and Unit" check (`quick.yml`). "PR Regression: Full Stack and Student Quiz" (`deploy-test.yml`) applies a course twice against the real Canvas and runs `tests/live_check.py`; `tests/local/course-rebuild.sh` then deletes, re-adds and rebuilds courses there.
