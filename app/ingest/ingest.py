# Idempotent RAG ingestion script that chunks Markdown docs, embeds locally, and loads pgvector.
import hashlib
import logging
import os
import re
import sys
import time
from pathlib import Path

import httpx
import psycopg2

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")
logger = logging.getLogger(__name__)

DB_PASSWORD = os.environ["DB_PASSWORD"]
PGHOST = os.environ.get("PGHOST", "db")
PGPORT = int(os.environ.get("PGPORT", "5432"))
PGDATABASE = os.environ.get("PGDATABASE", "ragdb")
PGUSER = os.environ.get("PGUSER", "raguser")
INFER_LB_URL = os.environ.get("INFER_LB_URL", "http://infer-lb:11434")
DATA_DIR = Path(os.environ.get("DATA_DIR", "/data"))
EMBED_MODEL = "nomic-embed-text"
CHUNK_WORDS = 250
CHUNK_OVERLAP = 50
MIN_CHUNKS = 25


def strip_frontmatter(text: str) -> str:
    return re.sub(r"^---\s*\n.*?\n---\s*\n", "", text, count=1, flags=re.DOTALL)


def chunk_text(text: str, doc_name: str) -> list[dict]:
    words = text.split()
    chunks = []
    start, idx = 0, 0
    while start < len(words):
        end = min(start + CHUNK_WORDS, len(words))
        chunks.append({"doc_name": doc_name, "chunk_index": idx, "content": " ".join(words[start:end])})
        if end == len(words):
            break
        start = end - CHUNK_OVERLAP
        idx += 1
    return chunks


def get_embedding(client: httpx.Client, text: str) -> list[float]:
    url = INFER_LB_URL.rstrip("/") + "/api/embeddings"
    for attempt in range(1, 4):
        try:
            resp = client.post(url, json={"model": EMBED_MODEL, "prompt": text}, timeout=60.0)
            resp.raise_for_status()
            return resp.json()["embedding"]
        except Exception as exc:
            logger.warning("Embedding attempt %d/3 failed: %s", attempt, exc)
            if attempt < 3:
                time.sleep(5)
    raise RuntimeError("Failed to obtain embedding after 3 attempts")


def setup_db(conn) -> None:
    with conn.cursor() as cur:
        cur.execute("CREATE EXTENSION IF NOT EXISTS vector;")
        cur.execute("""
            CREATE TABLE IF NOT EXISTS chunks (
                id           SERIAL PRIMARY KEY,
                doc_name     TEXT NOT NULL,
                chunk_index  INT  NOT NULL,
                content      TEXT NOT NULL,
                content_hash TEXT UNIQUE NOT NULL,
                embedding    vector(768)
            );
        """)
        cur.execute("CREATE INDEX IF NOT EXISTS chunks_embedding_hnsw_idx ON chunks USING hnsw (embedding vector_cosine_ops);")
    conn.commit()


def main() -> None:
    files = sorted(DATA_DIR.rglob("*.html.markdown"))
    if not files:
        logger.error("No .html.markdown files found under %s", DATA_DIR)
        sys.exit(1)

    all_chunks = []
    for path in files:
        body = strip_frontmatter(path.read_text(encoding="utf-8", errors="replace"))
        all_chunks.extend(chunk_text(body, str(path.relative_to(DATA_DIR))))

    if len(all_chunks) < MIN_CHUNKS:
        logger.error("Only %d chunks found; expected at least %d", len(all_chunks), MIN_CHUNKS)
        sys.exit(1)
    logger.info("Processing %d chunks across %d files", len(all_chunks), len(files))

    conn = psycopg2.connect(host=PGHOST, port=PGPORT, dbname=PGDATABASE, user=PGUSER, password=DB_PASSWORD)
    setup_db(conn)

    with httpx.Client() as http_client, conn.cursor() as cur:
        for chunk in all_chunks:
            content_hash = hashlib.sha256(chunk["content"].encode()).hexdigest()
            # Idempotency: skip chunks already stored by content_hash
            cur.execute("SELECT 1 FROM chunks WHERE content_hash = %s", (content_hash,))
            if cur.fetchone() is not None:
                continue

            vec_str = "[" + ",".join(str(v) for v in get_embedding(http_client, chunk["content"])) + "]"
            cur.execute(
                """
                INSERT INTO chunks (doc_name, chunk_index, content, content_hash, embedding)
                VALUES (%s, %s, %s, %s, %s::vector)
                ON CONFLICT (content_hash) DO NOTHING
                """,
                (chunk["doc_name"], chunk["chunk_index"], chunk["content"], content_hash, vec_str),
            )
            conn.commit()

    with conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM chunks;")
        logger.info("Ingestion complete; total chunks: %d", cur.fetchone()[0])
    conn.close()


if __name__ == "__main__":
    main()
