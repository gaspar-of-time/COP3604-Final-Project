# Test Suite: AI Tool Prompts and Disclosure

## AI Tool Used

**Tool:** Antigravity (powered by Google Gemini / DeepMind)
**Date:** 2026-11-29
**Course:** COP3604 Final Project

This file documents the AI tool and all prompts used to build the test suite
(`tests/run_tests.sh`, `tests/known_answer.txt`), as required by the project
requirements (§Testing: "Use a generative AI tool to build the tests below.
Document every test run: the AI tool and prompt(s) used…").

---

## Prompts Used to Generate Tests

### 1: Smoke test

**Prompt excerpt given to Antigravity:**
> "Write a smoke test for the full stack. It should: check the front end is reachable
> through the load balancer (HTTP 200 on /), send a question with a known answer from the
> corpus and confirm the answer substring is present and a source is cited, and confirm
> that ports 11434 and 5432 are blocked from the internet."

### 2: Front-end load test

**Prompt excerpt:**
> "Write an Apache Bench (ab) front-end load test: ab -n 5000 -c 50 http://<LB_IP>/.
> Pass criteria: zero failed requests, all web containers served traffic (hostname in
> X-Served-By header or container logs), and automatic scale-up to 6 containers
> occurred. Record elapsed time and requests/second."

### 3: AI load test

**Prompt excerpt:**
> "Write an AI endpoint load test using ab with a JSON POST body (hey or curl loop as
> fallback). Send 1, 5, and 10 concurrent users to POST /ask. Record p50/p95 latency,
> tokens/second (from the application Prometheus metric), and error rate. Identify the
> bottleneck. Define pass/fail thresholds: p95 < 120 s, error rate < 5%."

### 4: AI failover test

**Prompt excerpt:**
> "Write a failover test: pause one Ollama container while concurrent /ask requests are
> in flight. Pass if requests keep succeeding through the surviving replica, the HAProxy
> health check removes the failed replica from rotation within 15 s, and it auto-recovers
> when unpaused. This is disruptive: the test must check for the exact string
> RUN-DISRUPTIVE before executing the pause command."

### 5: Rate-limit test

**Prompt excerpt:**
> "Write a rate-limit test: send a burst of 40 requests to /ask within 10 seconds.
> Pass if at least some responses are HTTP 429 and the service remains healthy after
> the burst."

---

## Commands Run, Dates, and Results

> Test logs are saved to `tests/results/` as timestamped files.
> Each run appends a PASS/FAIL summary line at the end of its log.
> See `tests/results/` for actual execution logs.

---

## Notes on AI-Generated Test Corrections

- The AI-generated smoke test initially used `curl -f` which exits non-zero on 4xx/5xx;
  corrected to capture HTTP status code separately so the test can distinguish 429 from
  connection errors.
- The initial ab invocation did not check `Failed requests: 0` explicitly;
  the script was updated to grep the ab output.
- The failover test was updated to require the literal string `RUN-DISRUPTIVE` in the
  environment variable `ALLOW_DISRUPTIVE=RUN-DISRUPTIVE` before pausing containers,
  per standing project safety rules.
