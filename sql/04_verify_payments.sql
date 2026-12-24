-- 04_verify_payments.sql: payments(결제) 검사 (읽기만 함)
-- result 열이 전부 OK면 통과. CHECK가 있으면 그 줄을 확인
-- 생성기가 실행 중이어도 됨: REPEATABLE READ(같은 시점의 데이터만 보는 모드)로 읽음

\set ON_ERROR_STOP on
\pset null '(null)'

BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL work_mem = '64MB';

\echo '== 1. 건수 =='
SELECT s.started_from, s.filled_until, s.completed_at,
       p.total, p.backfill_rows, p.realtime_rows,
       (extract(epoch FROM s.filled_until - s.started_from) * 10)::bigint AS backfill_expected,
       CASE WHEN s.completed_at IS NOT NULL
             AND p.backfill_rows = s.inserted_rows
             AND p.backfill_rows = (extract(epoch FROM s.filled_until - s.started_from) * 10)::bigint
            THEN 'OK' ELSE 'CHECK' END AS result
FROM generator_backfill_state s
CROSS JOIN LATERAL (
    SELECT count(*) AS total,
           count(*) FILTER (WHERE approved_at <  s.filled_until) AS backfill_rows,
           count(*) FILTER (WHERE approved_at >= s.filled_until) AS realtime_rows
    FROM payments) p;

\echo '== 2. 기간과 분포 =='
SELECT min(approved_at) AS min_approved_at, max(approved_at) AS max_approved_at, now() AS checked_at
FROM payments;

WITH s AS (SELECT * FROM generator_backfill_state),
per_second AS (     -- backfill 구간의 초별 건수. 마지막 초는 중간에 끝날 수 있어 제외
    SELECT date_trunc('second', approved_at) AS sec, count(*) AS n
    FROM payments
    WHERE approved_at < (SELECT date_trunc('second', filled_until) FROM s)
    GROUP BY 1
)
SELECT check_name, bad, CASE WHEN bad = 0 THEN 'OK' ELSE 'CHECK' END AS result
FROM (VALUES
    ('시작이 backfill 실행일의 7일 전 00:00(KST)이 아님',
        (SELECT count(*) FROM s WHERE started_from <>
            (date_trunc('day', created_at AT TIME ZONE 'Asia/Seoul') - interval '7 days') AT TIME ZONE 'Asia/Seoul')),
    ('첫 결제가 시작 시각 후 1초 안에 없음',
        (SELECT count(*) FROM s WHERE (SELECT min(approved_at) FROM payments)
            NOT BETWEEN started_from AND started_from + interval '1 second')),
    ('미래 시각 (승인 또는 취소)',
        (SELECT count(*) FROM payments WHERE approved_at > now() OR canceled_at > now())),
    ('backfill에서 10건이 아닌 초',
        (SELECT count(*) FROM per_second WHERE n <> 10)),
    ('backfill에서 결제가 없는 초',
        (SELECT extract(epoch FROM date_trunc('second', filled_until) - started_from)::bigint FROM s)
        - (SELECT count(*) FROM per_second))
) AS v(check_name, bad);

\echo '== 3. 비율 (허용 오차 ±0.3%p) =='
\echo '   할부는 신용카드이면서 50,000원 이상인 결제만 대상'
WITH expected(dim, val, pct) AS (VALUES
    ('1 amount', '1) 500~30,000', 60.0),       ('1 amount', '2) 30,001~100,000', 25.0),
    ('1 amount', '3) 100,001~200,000', 9.0),   ('1 amount', '4) 200,001~250,000', 4.0),
    ('1 amount', '5) 250,001~300,000', 2.0),
    ('2 installment', '0', 20.0), ('2 installment', '2', 20.0), ('2 installment', '3', 20.0),
    ('2 installment', '6', 20.0), ('2 installment', '12', 20.0),
    ('3 pay_method', '간편결제', 60.0), ('3 pay_method', '실물카드', 40.0),
    ('4 easy_pay_service', '삼성페이', 25.0),   ('4 easy_pay_service', '카카오페이', 25.0),
    ('4 easy_pay_service', '네이버페이', 25.0), ('4 easy_pay_service', '토스페이', 25.0),
    ('5 status', 'APPROVED', 95.0), ('5 status', 'CANCELED', 5.0)
),
counts(dim, val, n) AS (
    SELECT '1 amount',
           CASE WHEN amount BETWEEN 500    AND 30000  THEN '1) 500~30,000'
                WHEN amount BETWEEN 30001  AND 100000 THEN '2) 30,001~100,000'
                WHEN amount BETWEEN 100001 AND 200000 THEN '3) 100,001~200,000'
                WHEN amount BETWEEN 200001 AND 250000 THEN '4) 200,001~250,000'
                WHEN amount BETWEEN 250001 AND 300000 THEN '5) 250,001~300,000'
                ELSE '범위 밖' END,
           count(*)
    FROM payments GROUP BY 2
    UNION ALL
    SELECT '2 installment', installment_months::text, count(*)
    FROM payments WHERE card_type = '신용' AND amount >= 50000 GROUP BY 2
    UNION ALL
    SELECT '3 pay_method', pay_method, count(*) FROM payments GROUP BY 2
    UNION ALL
    SELECT '4 easy_pay_service', easy_pay_service, count(*)
    FROM payments WHERE pay_method = '간편결제' GROUP BY 2
    UNION ALL
    SELECT '5 status', status, count(*) FROM payments GROUP BY 2
),
actual AS (
    SELECT dim, val, n, 100.0 * n / sum(n) OVER (PARTITION BY dim) AS pct FROM counts
)
SELECT coalesce(a.dim, e.dim) AS dim, coalesce(a.val, e.val) AS val,
       coalesce(a.n, 0) AS n,
       round(coalesce(a.pct, 0), 2) AS actual_pct, round(e.pct, 2) AS expected_pct,
       CASE WHEN abs(a.pct - e.pct) <= 0.3 THEN 'OK' ELSE 'CHECK' END AS result
FROM actual a
FULL JOIN expected e ON a.dim = e.dim AND a.val = e.val
ORDER BY dim, expected_pct DESC NULLS LAST, val;

\echo '== 4. 규칙 위반 건수 =='
SELECT v.check_name, v.bad_rows, CASE WHEN v.bad_rows = 0 THEN 'OK' ELSE 'CHECK' END AS result
FROM (
    SELECT
        count(*) FILTER (WHERE amount % 100 <> 0)                                          AS b1,
        count(*) FILTER (WHERE installment_months <> 0
                           AND (card_type = '체크' OR amount < 50000))                     AS b2,
        count(*) FILTER (WHERE installment_months NOT IN (0, 2, 3, 6, 12))                 AS b3,
        count(*) FILTER (WHERE (pay_method = '간편결제') <> (easy_pay_service IS NOT NULL)) AS b4,
        count(*) FILTER (WHERE (status = 'CANCELED') <> (canceled_at IS NOT NULL))         AS b5,
        count(*) FILTER (WHERE canceled_at < approved_at
                            OR canceled_at > approved_at + interval '1 hour')              AS b6,
        count(*) FILTER (WHERE updated_at <> coalesce(canceled_at, approved_at))           AS b7
    FROM payments
) AS t
CROSS JOIN LATERAL (VALUES
    (1, '금액이 100원 단위가 아님', b1),
    (2, '체크카드 또는 50,000원 미만인데 할부', b2),
    (3, '할부 개월이 0/2/3/6/12가 아님', b3),
    (4, '결제 수단과 간편결제 서비스가 안 맞음', b4),
    (5, '취소 상태와 취소 시각이 안 맞음', b5),
    (6, '취소가 승인 후 1시간 안이 아님', b6),
    (7, 'updated_at이 취소 시각(없으면 승인 시각)과 다름', b7)
) AS v(ord, check_name, bad_rows)
ORDER BY v.ord;

\echo '== 5. 결제 행과 원본(cards, merchants) 일치 =='
-- parallel query(병렬 조회)를 끔: 병렬 결합은 컨테이너의 공유 메모리(기본 64MB)를 넘을 수 있음
SET LOCAL max_parallel_workers_per_gather = 0;
SELECT v.check_name, v.bad_rows, CASE WHEN v.bad_rows = 0 THEN 'OK' ELSE 'CHECK' END AS result
FROM (
    SELECT
        count(*) FILTER (WHERE (p.card_number, p.phone, p.card_company, p.card_type)
              IS DISTINCT FROM (c.card_number, c.phone, c.card_company, c.card_type)) AS card_bad,
        count(*) FILTER (WHERE (p.category, p.district, p.sales_tier)
              IS DISTINCT FROM (m.category, m.district, m.sales_tier))                AS merchant_bad
    FROM payments p
    LEFT JOIN cards     c USING (card_id)
    LEFT JOIN merchants m USING (merchant_id)
) AS t
CROSS JOIN LATERAL (VALUES
    ('카드 정보 불일치', card_bad),
    ('매장 정보 불일치', merchant_bad)
) AS v(check_name, bad_rows);

COMMIT;
