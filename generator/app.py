"""결제 생성기: 필요하면 backfill(과거 데이터 채우기)을 한 뒤 realtime(실시간)으로 넘어간다."""
import logging
import os
import random
import signal
import threading
import time
from datetime import timedelta

import psycopg

import rules

BACKFILL_DAYS = 7
CHUNK_ROWS = 3 * 3600 * rules.PER_SECOND    # chunk(나눠 넣는 단위): 3시간 분량
LOG_INTERVAL = 60                           # 진행 로그 간격(초)
MAX_LAG = 1.0                               # realtime이 이보다 밀리면 몰아넣지 않고 건너뜀(초)
LOCK_KEY = 20260001                         # advisory lock(실행 잠금) 번호

log = logging.getLogger("generator")
stop = threading.Event()

# backfill 진행 상태. chunk와 같은 transaction(한 묶음 처리)으로 갱신해서 어긋나지 않는다
STATE_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS generator_backfill_state (
    id            smallint    PRIMARY KEY DEFAULT 1 CHECK (id = 1),  -- 항상 한 줄
    started_from  timestamptz NOT NULL,                -- backfill 기간의 시작
    filled_until  timestamptz NOT NULL,                -- 여기 직전까지 채움
    inserted_rows bigint      NOT NULL DEFAULT 0,
    canceled_rows bigint      NOT NULL DEFAULT 0,
    created_at    timestamptz NOT NULL DEFAULT now(),
    completed_at  timestamptz                          -- NULL = 아직 끝나지 않음
)
"""


class Progress:
    """프로그램 시작 후 넣은 건수와 취소 건수를 세고 1분마다 출력한다."""

    def __init__(self):
        self.inserted = self.canceled = 0
        self.last = (0, 0)
        self.last_time = time.monotonic()

    def add(self, inserted=0, canceled=0):
        self.inserted += inserted
        self.canceled += canceled

    def report(self, mode, force=False, extra=""):
        elapsed = time.monotonic() - self.last_time
        if not force and elapsed < LOG_INTERVAL:
            return
        log.info("[%s] 최근 %.0f초: 승인 %s건, 취소 %s건 | 시작 후 누적: 승인 %s건, 취소 %s건%s",
                 mode, elapsed,
                 f"{self.inserted - self.last[0]:,}", f"{self.canceled - self.last[1]:,}",
                 f"{self.inserted:,}", f"{self.canceled:,}", extra)
        self.last = (self.inserted, self.canceled)
        self.last_time = time.monotonic()


def connect():
    """접속 정보는 환경변수에서만 읽는다. autocommit(문장마다 바로 확정) 모드."""
    return psycopg.connect(
        host=os.environ["POSTGRES_HOST"],
        port=os.environ.get("POSTGRES_PORT", "5432"),
        user=os.environ["POSTGRES_USER"],
        password=os.environ["POSTGRES_PASSWORD"],
        dbname=os.environ["POSTGRES_DB"],
        options="-c timezone=Asia/Seoul",
        application_name="payment-generator",
        connect_timeout=10,
        autocommit=True,
    )


def acquire_lock(conn):
    """생성기가 동시에 2개 도는 것을 막는다. 접속이 끊기면 잠금은 자동으로 풀린다."""
    while not stop.is_set():
        if conn.execute("SELECT pg_try_advisory_lock(%s)", (LOCK_KEY,)).fetchone()[0]:
            return
        log.warning("다른 생성기가 실행 중입니다. 5초 뒤 다시 확인합니다")
        stop.wait(5)


def backfill(conn, progress):
    conn.execute(STATE_TABLE_SQL)
    state = conn.execute(
        "SELECT filled_until, completed_at FROM generator_backfill_state").fetchone()

    if state and state[1]:
        log.info("backfill은 이미 끝났습니다 (완료: %s). 건너뜁니다", state[1])
        return
    if state:
        filled_until = state[0]
        log.info("backfill을 이어서 합니다: %s부터", filled_until)
    else:
        if conn.execute("SELECT EXISTS (SELECT 1 FROM payments)").fetchone()[0]:
            log.warning("진행 기록은 없는데 payments에 데이터가 있습니다. 중복을 막기 위해 backfill을 건너뜁니다")
            return
        filled_until = conn.execute("""
            INSERT INTO generator_backfill_state (started_from, filled_until)
            SELECT t, t FROM (
                SELECT (date_trunc('day', now() AT TIME ZONE 'Asia/Seoul') - %s * interval '1 day')
                       AT TIME ZONE 'Asia/Seoul' AS t) AS s
            RETURNING filled_until""", (BACKFILL_DAYS,)).fetchone()[0]
        log.info("backfill 시작: %s부터", filled_until)

    conn.execute("SET work_mem = '64MB'")     # work_mem(정렬·결합용 메모리): 이 접속에만 적용
    slot = timedelta(seconds=1) / rules.PER_SECOND

    # backfill이 도는 동안 지난 시간까지 채우고, 남은 간격이 1초 미만이면 끝낸다
    while not stop.is_set():
        now = conn.execute("SELECT clock_timestamp()").fetchone()[0]
        rows = min((now - filled_until) // slot, CHUNK_ROWS)
        if rows < rules.PER_SECOND:
            conn.execute("UPDATE generator_backfill_state SET completed_at = now()")
            conn.execute("RESET work_mem")
            progress.report("backfill", force=True, extra=f" | {filled_until:%m-%d %H:%M:%S} 직전까지 완료")
            conn.execute("ANALYZE payments")  # statistics(통계 정보) 갱신
            return

        next_until = filled_until + rows * slot
        with conn.transaction():
            inserted, canceled = conn.execute(
                rules.BACKFILL_INSERT_SQL, {"chunk_start": filled_until, "rows": rows}).fetchone()
            if inserted != rows:
                raise RuntimeError(f"{rows}건을 넣어야 하는데 {inserted}건입니다. cards/merchants에 빠진 id가 있는지 확인하세요")
            conn.execute("""
                UPDATE generator_backfill_state
                SET filled_until = %s, inserted_rows = inserted_rows + %s, canceled_rows = canceled_rows + %s
                """, (next_until, inserted, canceled))
        filled_until = next_until
        progress.add(inserted, canceled)
        progress.report("backfill", extra=f" | {filled_until:%m-%d %H:%M} 직전까지 채움")


def realtime(conn, progress):
    log.info("realtime 시작: 초당 %d건", rules.PER_SECOND)
    interval = 1 / rules.PER_SECOND
    next_time = time.monotonic()
    while not stop.is_set():
        conn.execute(rules.REALTIME_INSERT_SQL)
        progress.add(inserted=1)
        if random.random() < rules.CANCEL_RATE:
            progress.add(canceled=conn.execute(rules.CANCEL_SQL).rowcount)
        progress.report("realtime")

        next_time += interval
        wait = next_time - time.monotonic()
        if wait > 0:
            stop.wait(wait)
        elif wait < -MAX_LAG:
            log.warning("%.1f초 밀렸습니다. 밀린 만큼은 건너뜁니다", -wait)
            next_time = time.monotonic()


def on_signal(signum, _frame):
    log.info("%s 신호를 받았습니다. 처리 중인 작업을 마치고 종료합니다", signal.Signals(signum).name)
    stop.set()


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    progress = Progress()
    delay = 1
    while not stop.is_set():
        try:
            with connect() as conn:
                log.info("DB에 접속했습니다")
                acquire_lock(conn)
                delay = 1
                if not stop.is_set():
                    backfill(conn, progress)
                if not stop.is_set():
                    realtime(conn, progress)
        except (psycopg.OperationalError, psycopg.InterfaceError) as e:
            log.warning("DB 연결 문제: %s | %d초 뒤 다시 접속합니다", str(e).strip(), delay)
            stop.wait(delay)
            delay = min(delay * 2, 30)
    progress.report("종료", force=True)


if __name__ == "__main__":
    main()
