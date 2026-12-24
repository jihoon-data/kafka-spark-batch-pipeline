"""결제 1건의 규칙. backfill과 realtime이 모두 이 파일의 SQL을 사용한다.

할부 규칙에 cards.card_type이 필요하므로 규칙을 SQL로 만들어 DB 안에서 계산한다.
카드와 매장 정보도 DB에서 JOIN(결합)으로 채워서, 생성기는 카드 목록을 들고 있지 않는다.
"""

PER_SECOND = 10             # 초당 승인 건수
CANCEL_RATE = 0.05          # 승인 1건당 취소 확률
CANCEL_WINDOW = "1 hour"    # 취소는 승인 후 이 시간 안에만

CARD_COUNT = 1_000_000      # card_id: 1 ~ 1,000,000
MERCHANT_COUNT = 50_000     # merchant_id: 1 ~ 50,000

AMOUNT_UNIT = 100           # 100원 단위
AMOUNT_BANDS = [            # (최소, 최대, 비율). 단위에 맞춰 30,001은 30,100부터가 된다
    (500, 30_000, 0.60),
    (30_001, 100_000, 0.25),
    (100_001, 200_000, 0.09),
    (200_001, 250_000, 0.04),
    (250_001, 300_000, 0.02),
]

INSTALLMENT_MIN_AMOUNT = 50_000         # 이 금액 미만은 일시불
INSTALLMENT_CHOICES = [0, 2, 3, 6, 12]  # 0 = 일시불

EASY_PAY_RATE = 0.60        # 간편결제 비율. 나머지는 실물카드
EASY_PAY_SERVICES = ["삼성페이", "카카오페이", "네이버페이", "토스페이"]


def _amount_sql():
    """r_band로 구간을 고르고, r_amount로 구간 안에서 100원 단위로 균등하게 뽑는다."""
    whens, cumulative = [], 0.0
    for i, (low, high, rate) in enumerate(AMOUNT_BANDS):
        cumulative += rate
        first = -(-low // AMOUNT_UNIT)      # 올림
        count = high // AMOUNT_UNIT - first + 1
        value = f"({first} + floor(r_amount * {count}))::bigint * {AMOUNT_UNIT}"
        last = i == len(AMOUNT_BANDS) - 1
        whens.append(f"ELSE {value}" if last else f"WHEN r_band < {cumulative:.6f} THEN {value}")
    return "CASE " + " ".join(whens) + " END"


def _pick_sql(values, random_column):
    """배열에서 하나를 같은 확률로 고른다."""
    items = ", ".join(f"'{v}'" if isinstance(v, str) else str(v) for v in values)
    return f"(ARRAY[{items}])[1 + floor({random_column} * {len(values)})::int]"


def _insert_sql(source, cancel_rate):
    """source: 순번 g와 승인 시각 approved_at을 돌려주는 SELECT."""
    return f"""
WITH raw AS MATERIALIZED (      -- MATERIALIZED(먼저 계산해 고정): 무작위 값이 행마다 한 번만 계산됨
    SELECT g, approved_at,
           1 + floor(random() * {CARD_COUNT})::int     AS card_id,
           1 + floor(random() * {MERCHANT_COUNT})::int AS merchant_id,
           random() AS r_band, random() AS r_amount, random() AS r_installment,
           random() AS r_pay,  random() AS r_service,
           random() AS r_cancel, random() AS r_cancel_delay
    FROM ({source}) AS s
),
valued AS (
    SELECT raw.*,
           {_amount_sql()} AS amount,
           CASE WHEN r_pay < {EASY_PAY_RATE} THEN '간편결제' ELSE '실물카드' END AS pay_method,
           -- 취소 시각이 아직 오지 않은 시각이면 취소하지 않음 (CASE 결과가 NULL)
           CASE WHEN r_cancel < {cancel_rate}
                 AND approved_at + r_cancel_delay * interval '{CANCEL_WINDOW}' <= now()
                THEN approved_at + r_cancel_delay * interval '{CANCEL_WINDOW}' END AS canceled_at
    FROM raw
),
inserted AS (
    INSERT INTO payments (
        card_id, merchant_id,
        card_number, phone, card_company, card_type,
        category, district, sales_tier,
        amount, installment_months, pay_method, easy_pay_service,
        status, approved_at, canceled_at, updated_at)
    SELECT
        v.card_id, v.merchant_id,
        c.card_number, c.phone, c.card_company, c.card_type,
        m.category, m.district, m.sales_tier,
        v.amount,
        CASE WHEN c.card_type = '체크' OR v.amount < {INSTALLMENT_MIN_AMOUNT} THEN 0
             ELSE {_pick_sql(INSTALLMENT_CHOICES, 'v.r_installment')} END,
        v.pay_method,
        CASE WHEN v.pay_method = '간편결제'
             THEN {_pick_sql(EASY_PAY_SERVICES, 'v.r_service')} END,
        CASE WHEN v.canceled_at IS NULL THEN 'APPROVED' ELSE 'CANCELED' END,
        v.approved_at,
        v.canceled_at,
        coalesce(v.canceled_at, v.approved_at)      -- trigger는 UPDATE 때만 동작하므로 직접 넣음
    FROM valued v
    JOIN cards     c USING (card_id)
    JOIN merchants m USING (merchant_id)
    ORDER BY v.g                                    -- 거래 번호가 시간순으로 매겨지게
    RETURNING status
)
SELECT count(*), count(*) FILTER (WHERE status = 'CANCELED') FROM inserted
"""


# 한 칸의 길이(microsecond, 백만분의 1초). 정수로 뽑아야 반올림으로 다음 칸에 넘어가지 않음
SLOT_US = 1_000_000 // PER_SECOND

# backfill: chunk_start부터 0.1초 칸마다 1건, 칸 안에서 무작위 시각
BACKFILL_INSERT_SQL = _insert_sql(
    f"""SELECT g, %(chunk_start)s::timestamptz
                  + (g * {SLOT_US}::bigint + floor(random() * {SLOT_US})) * interval '1 microsecond' AS approved_at
        FROM generate_series(0, %(rows)s::int - 1) AS g""",
    cancel_rate=CANCEL_RATE,
)

# realtime: 지금 시각으로 1건. 취소는 아래 CANCEL_SQL이 따로 처리하므로 0
REALTIME_INSERT_SQL = _insert_sql("SELECT 1 AS g, now() AS approved_at", cancel_rate=0)

# 최근 1시간 안의 APPROVED 결제 하나를 무작위로 취소. updated_at은 trigger가 갱신
CANCEL_SQL = f"""
UPDATE payments
SET status = 'CANCELED', canceled_at = now()
WHERE status = 'APPROVED'
  AND tx_id = (
    SELECT tx_id FROM payments
    WHERE status = 'APPROVED'
      AND approved_at >= now() - interval '{CANCEL_WINDOW}'
      AND approved_at <= now()
    ORDER BY random()
    LIMIT 1)
"""
