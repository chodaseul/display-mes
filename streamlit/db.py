"""DB 연결 도우미. DATABASE_URL 은 저장소 루트의 .env 에서 읽는다."""
from contextlib import contextmanager
from pathlib import Path
import os
import queue
import time

import pandas as pd
import psycopg
from psycopg.types.numeric import FloatLoader
from dotenv import load_dotenv

load_dotenv(Path(__file__).resolve().parent.parent / ".env")


class DbError(Exception):
    """인터락 등 DB가 거절한 이유를 화면에 그대로 보여주기 위한 예외."""


def _url() -> str:
    url = os.getenv("DATABASE_URL")
    if not url:                                   # 배포(Streamlit Cloud)에서는 Secrets 에서 읽는다
        try:
            import streamlit as st
            url = st.secrets.get("DATABASE_URL")
        except Exception:
            url = None
    if not url:
        raise DbError("DATABASE_URL 이 없습니다. 내 PC: .env 에 넣기 / 배포: Streamlit 앱 Settings → Secrets 에 DATABASE_URL = \"...\" 넣기")
    url = url.strip().strip('"').strip("'").strip()
    if url.upper().startswith("DATABASE_URL"):   # 'DATABASE_URL=' 까지 같이 붙여넣은 경우
        url = url.split("=", 1)[1].strip().strip('"').strip("'").strip()
    if not url.startswith(("postgresql://", "postgres://")):
        raise DbError("DATABASE_URL 형식이 이상합니다. postgresql:// 로 시작해야 합니다 (Secrets 값 확인)")
    return url


def _friendly(e: Exception) -> str:
    text = str(e)
    if "invalid dsn" in text or "missing \"=\"" in text or "invalid connection option" in text:
        return "DATABASE_URL 형식이 이상합니다. 비밀번호에 @ # / 같은 특수문자가 있으면 Supabase 에서 비밀번호를 바꿔주세요."
    if "password authentication failed" in text:
        return "DB 비밀번호가 틀렸어. .env 의 DATABASE_URL 에서 ':' 와 '@' 사이 비밀번호를 확인해줘."
    if "could not translate host" in text or "resolve host" in text or "timeout" in text.lower():
        return "Supabase 서버에 연결이 안 돼. 인터넷, 또는 프로젝트가 Paused 상태인지 확인해줘."
    return text.splitlines()[0][:300]


# 연결 재사용: 조회마다 새로 접속하면 한 화면에 5~10번 접속하느라 느리다 (배포 서버 ↔ 서울 DB)
_idle: "queue.LifoQueue" = queue.LifoQueue(maxsize=4)


def _connect():
    conn = psycopg.connect(_url(), autocommit=True, connect_timeout=10, prepare_threshold=None)
    conn.adapters.register_loader("numeric", FloatLoader)           # 소수는 float로 (화면 계산용)
    return conn


@contextmanager
def _conn():
    conn = None
    while conn is None:
        try:
            c, used = _idle.get_nowait()
        except queue.Empty:
            conn = _connect()
            break
        if c.closed:
            continue
        if time.monotonic() - used > 30:                            # 오래 쉰 연결은 살아 있는지 먼저 확인 (실행 도중 끊겨 두 번 실행되는 일이 없게)
            try:
                c.execute("select 1")
            except psycopg.Error:
                c.close()
                continue
        conn = c
    try:
        yield conn
    finally:
        try:
            if conn.closed:
                pass
            else:
                _idle.put_nowait((conn, time.monotonic()))
        except queue.Full:
            conn.close()


def query(sql: str, params=None) -> pd.DataFrame:
    try:
        with _conn() as conn, conn.cursor() as cur:
            cur.execute(sql, params)
            cols = [d.name for d in cur.description] if cur.description else []
            return pd.DataFrame(cur.fetchall(), columns=cols)
    except (psycopg.OperationalError, psycopg.ProgrammingError) as e:
        raise DbError(_friendly(e)) from None


class _Undo(Exception):
    pass


def call(sql: str, params=None, save=True):
    """함수 하나를 실행하고 첫 값을 돌려준다. DB 에러 메시지는 DbError 로 바꾼다.
    save=False: 실제로 실행해 인터락과 결과는 그대로 보여 주되, 끝에서 되돌려 아무것도 남기지 않는다 (둘러보기 모드)."""
    out = [None]
    try:
        with _conn() as conn, conn.transaction(), conn.cursor() as cur:
            if not save:
                cur.execute("set local statement_timeout = 8000; set local lock_timeout = 2000")
            cur.execute(sql, params)
            row = cur.fetchone()
            out[0] = row[0] if row else None
            if not save:
                raise _Undo
        return out[0]
    except _Undo:
        return out[0]
    except (psycopg.OperationalError, psycopg.ProgrammingError) as e:
        raise DbError(_friendly(e)) from None
    except psycopg.Error as e:
        msg = e.diag.message_primary if getattr(e, "diag", None) and e.diag.message_primary else str(e)
        raise DbError(msg) from None


def query_readonly(sql: str) -> pd.DataFrame:
    """AI가 만든 SQL 전용: 읽기 전용 트랜잭션 + 5초 제한 + 최대 200행"""
    try:
        with psycopg.connect(_url(), connect_timeout=10) as conn:
            conn.read_only = True
            conn.adapters.register_loader("numeric", FloatLoader)
            with conn.cursor() as cur:
                cur.execute("set local statement_timeout = 5000")
                cur.execute(sql)
                cols = [d.name for d in cur.description] if cur.description else []
                rows = cur.fetchmany(200)
            conn.rollback()
            return pd.DataFrame(rows, columns=cols)
    except psycopg.Error as e:
        msg = e.diag.message_primary if getattr(e, "diag", None) and e.diag.message_primary else str(e)
        raise DbError(msg) from None
