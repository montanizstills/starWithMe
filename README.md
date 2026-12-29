# starWithMe
Quickly Learn Things Fast

## Run the API tests

The Canvas API tests are a Postman collection: sign-in, the example course, and a quiz the test student takes and gets graded on. The same file runs on every pull request.

**From a terminal.** Start the stack with `./start.sh --local`, wait for the line "Example course applied", then:

```
tools/postman/run.sh local
```

It needs Node.js, and no Postman account. The report lands in `postman/results/junit.xml`.

**In the Postman app.** Run the command above once, so both tokens are in `.env`. Then:

1. Import `postman/canvas-api.postman_collection.json` and `postman/environments/local.postman_environment.json`.
2. Select the "Canvas local" environment. Paste `CANVAS_API_TOKEN` from `.env` into `adminToken`, and `TEST_STUDENT_API_TOKEN` into `studentToken`.
3. Run the whole collection in order. Later requests use ids that earlier ones find.

Keep tokens in your own Postman app: never export or commit an environment that has them filled in.

**Against staging.** From a machine on the tailnet, with `CANVAS_URL`, `CANVAS_API_TOKEN` and `TEST_STUDENT_API_TOKEN` set for staging, run `tools/postman/run.sh staging`. Each run adds one quiz attempt for the test student.
