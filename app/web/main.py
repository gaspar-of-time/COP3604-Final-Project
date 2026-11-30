# FastAPI web tier serving the RAG chat UI, streaming /ask answers, and Prometheus metrics.
import json
import logging
import os
import socket
import time
from contextlib import asynccontextmanager

import asyncpg
import httpx
from fastapi import FastAPI, Request, Response
from fastapi.responses import HTMLResponse, JSONResponse, StreamingResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, REGISTRY, generate_latest

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

DB_PASSWORD = os.environ["DB_PASSWORD"]
PGHOST = os.environ.get("PGHOST", "db")
PGPORT = int(os.environ.get("PGPORT", "5432"))
PGDATABASE = os.environ.get("PGDATABASE", "ragdb")
PGUSER = os.environ.get("PGUSER", "raguser")
INFER_LB_URL = os.environ.get("INFER_LB_URL", "http://infer-lb:11434")
HOSTNAME = socket.gethostname()

EMBED_URL = f"{INFER_LB_URL}/api/embeddings"
GENERATE_URL = f"{INFER_LB_URL}/api/generate"
EMBED_MODEL = "nomic-embed-text"
GEN_MODEL = "qwen2.5:1.5b-instruct"
INFER_ERROR = "The local AI inference service is temporarily unavailable. Please try again shortly."

request_count = Counter("web_request_total", "Total requests", ["method", "path", "status"])
request_latency = Histogram(
    "web_request_duration_seconds",
    "Request latency",
    ["path"],
    buckets=[0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60, 120, 300],
)
ttft_histogram = Histogram("web_ttft_seconds", "Time to first token", buckets=[0.1, 0.25, 0.5, 1, 2, 5, 10, 30, 60, 120, 240])
tps_histogram = Histogram("web_tokens_per_second", "Tokens per second", buckets=[0.5, 1, 2, 5, 10, 20, 50])

db_pool: asyncpg.Pool | None = None


@asynccontextmanager
async def lifespan(app: FastAPI):
    global db_pool
    db_pool = await asyncpg.create_pool(
        host=PGHOST, port=PGPORT, database=PGDATABASE, user=PGUSER, password=DB_PASSWORD, min_size=1, max_size=5
    )
    yield
    await db_pool.close()


app = FastAPI(title="Ask the Terraform GCP Docs", lifespan=lifespan)


@app.middleware("http")
async def observability_middleware(request: Request, call_next):
    path = request.url.path
    start = time.perf_counter()
    response = await call_next(request)
    elapsed = time.perf_counter() - start
    # Expose container hostname so load tests can verify replica distribution.
    response.headers["X-Served-By"] = HOSTNAME
    request_count.labels(method=request.method, path=path, status=str(response.status_code)).inc()
    request_latency.labels(path=path).observe(elapsed)
    return response


HTML_PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Ask the Terraform GCP Docs</title>
  <style>
    body { font-family: system-ui, sans-serif; background: #0f1117; color: #e2e8f0; margin: 0; padding: 2rem 1rem; display: flex; justify-content: center; }
    .card { background: #1a1d2e; border: 1px solid #2d3148; border-radius: 12px; padding: 2rem; width: 100%; max-width: 780px; }
    h1 { color: #818cf8; margin-top: 0; }
    .subtitle { color: #94a3b8; margin-bottom: 1.5rem; }
    .row { display: flex; gap: 0.75rem; }
    input { flex: 1; background: #0f1117; border: 1px solid #3b4066; border-radius: 8px; color: #e2e8f0; padding: 0.65rem 1rem; font-size: 1rem; }
    button { background: #4f46e5; border: none; border-radius: 8px; color: #fff; padding: 0.65rem 1.4rem; font-weight: 600; cursor: pointer; }
    button:disabled { opacity: 0.5; cursor: default; }
    #response-box { margin-top: 1.25rem; background: #0f1117; border: 1px solid #2d3148; border-radius: 8px; padding: 1rem; min-height: 120px; white-space: pre-wrap; }
    #sources-box { margin-top: 1rem; display: none; }
    .chip { display: inline-block; background: #1e2235; border: 1px solid #3b4066; border-radius: 999px; font-size: 0.8rem; color: #a5b4fc; padding: 0.2rem 0.7rem; margin: 0.2rem; }
    .error { color: #f87171; }
  </style>
</head>
<body>
  <div class="card">
    <h1>Ask the Terraform GCP Docs</h1>
    <p class="subtitle">Local CPU-only RAG over Terraform Google Cloud provider docs using Qwen 2.5 1.5B-Instruct and nomic-embed-text.</p>
    <div class="row">
      <input id="question" type="text" placeholder="e.g. What gcloud command generates application default credentials?" />
      <button id="ask-btn" onclick="ask()">Ask</button>
    </div>
    <div id="response-box">Your answer will appear here...</div>
    <div id="sources-box"><strong>Sources:</strong><div id="sources-list"></div></div>
  </div>
  <script>
    async function ask() {
      const q = document.getElementById("question").value.trim();
      if (!q) return;
      const btn = document.getElementById("ask-btn");
      const box = document.getElementById("response-box");
      const sBox = document.getElementById("sources-box");
      const sList = document.getElementById("sources-list");
      btn.disabled = true; box.textContent = ""; box.className = "";
      sBox.style.display = "none"; sList.innerHTML = "";
      try {
        const res = await fetch("/ask", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ question: q }) });
        if (!res.ok || !res.body) { box.textContent = "Server error (" + res.status + "). Please try again."; box.className = "error"; return; }
        const reader = res.body.getReader(), dec = new TextDecoder();
        let buf = "";
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          buf += dec.decode(value, { stream: true });
          const lines = buf.split("\\n");
          buf = lines.pop();
          for (const line of lines) {
            if (!line.startsWith("data: ")) continue;
            try {
              const msg = JSON.parse(line.slice(6));
              if (Array.isArray(msg.sources) && msg.sources.length) {
                sBox.style.display = "block";
                msg.sources.forEach(s => { const el = document.createElement("span"); el.className = "chip"; el.textContent = s; sList.appendChild(el); });
              } else if (typeof msg.error === "string") {
                box.textContent += msg.error; box.className = "error";
              } else if (typeof msg.token === "string") {
                box.textContent += msg.token;
              }
            } catch (_) {}
          }
        }
      } catch (err) {
        box.textContent = "Network error: " + err.message; box.className = "error";
      } finally {
        btn.disabled = false;
      }
    }
    document.getElementById("question").addEventListener("keydown", e => { if (e.key === "Enter") ask(); });
  </script>
</body>
</html>"""


@app.get("/", response_class=HTMLResponse)
async def index():
    return HTML_PAGE


def sse_event(payload: dict) -> str:
    return f"data: {json.dumps(payload)}\n\n"


async def ask_stream(question: str):
    """Embed question, retrieve matching chunks, and stream generated tokens over SSE."""
    try:
        async with httpx.AsyncClient(timeout=60.0) as client:
            resp = await client.post(EMBED_URL, json={"model": EMBED_MODEL, "prompt": question})
            resp.raise_for_status()
            embedding = resp.json()["embedding"]
    except Exception as exc:
        logger.warning("Embedding failed: %r", exc)
        yield sse_event({"error": INFER_ERROR})
        return

    vec_str = "[" + ",".join(str(v) for v in embedding) + "]"
    try:
        async with db_pool.acquire() as conn:
            rows = await conn.fetch(
                "SELECT doc_name, content FROM chunks ORDER BY embedding <=> $1::vector LIMIT 3",
                vec_str,
            )
    except Exception as exc:
        logger.warning("DB query failed: %s", exc)
        yield sse_event({"error": "The database is temporarily unavailable. Please try again shortly."})
        return

    sources = list(dict.fromkeys(r["doc_name"] for r in rows))
    context = "\n\n---\n\n".join(r["content"] for r in rows)
    prompt = (
        "Answer concisely using the Terraform Google Cloud documentation context below.\n\n"
        f"Context:\n{context}\n\nQuestion: {question}\n\nAnswer:"
    )

    # Record TTFT on first token and aggregate tokens/sec for Prometheus observability.
    t_start = time.perf_counter()
    tokens = 0
    ttft_recorded = False
    try:
        async with httpx.AsyncClient(timeout=httpx.Timeout(290.0, connect=10.0)) as client:
            async with client.stream(
                "POST",
                GENERATE_URL,
                json={"model": GEN_MODEL, "prompt": prompt, "stream": True, "options": {"num_predict": 200}},
            ) as gen_resp:
                gen_resp.raise_for_status()
                async for line in gen_resp.aiter_lines():
                    if not line:
                        continue
                    try:
                        chunk = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    tok = chunk.get("response", "")
                    if tok:
                        if not ttft_recorded:
                            ttft_histogram.observe(time.perf_counter() - t_start)
                            ttft_recorded = True
                        tokens += 1
                        yield sse_event({"token": tok})
                    if chunk.get("done", False):
                        break
    except Exception as exc:
        logger.warning("Generation failed: %r", exc)
        yield sse_event({"error": INFER_ERROR})
        return

    elapsed = time.perf_counter() - t_start
    if elapsed > 0 and tokens > 0:
        tps_histogram.observe(tokens / elapsed)
    yield sse_event({"sources": sources})


@app.post("/ask")
async def ask(request: Request):
    try:
        body = await request.json()
    except Exception:
        return JSONResponse({"error": "Invalid JSON body"}, status_code=400)
    question = body.get("question", "")
    if not isinstance(question, str) or not question.strip():
        return JSONResponse({"error": "question must be a non-empty string"}, status_code=422)
    return StreamingResponse(
        ask_stream(question.strip()),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


@app.get("/metrics")
async def metrics():
    return Response(content=generate_latest(REGISTRY), media_type=CONTENT_TYPE_LATEST)
