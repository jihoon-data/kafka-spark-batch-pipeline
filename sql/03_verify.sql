-- 03_verify.sql: 건수, 비율, 형식, 중복 검사 (읽기만 함)
-- result 열이 전부 OK면 통과. CHECK가 있으면 그 줄을 확인

\set ON_ERROR_STOP on
\pset null '(null)'

\echo '== 1. 건수 =='
SELECT t AS table_name, actual, expected,
       CASE WHEN actual = expected THEN 'OK' ELSE 'CHECK' END AS result
FROM (VALUES
    ('merchants', (SELECT count(*) FROM merchants), 50000),
    ('fee_rates', (SELECT count(*) FROM fee_rates), 8),
    ('cards',     (SELECT count(*) FROM cards),     1000000),
    ('payments',  (SELECT count(*) FROM payments),  0)
) AS v(t, actual, expected);

\echo '== 2. 비율 (actual_pct vs expected_pct, 허용 오차: merchants ±1.0%p, cards ±0.3%p) =='
WITH expected(dim, val, pct) AS (VALUES
    ('merchants.category', '음식점', 25.0), ('merchants.category', '편의점', 20.0),
    ('merchants.category', '카페', 18.0),   ('merchants.category', '미용실', 8.0),
    ('merchants.category', '병원', 8.0),    ('merchants.category', '약국', 8.0),
    ('merchants.category', '베이커리', 7.0), ('merchants.category', '세탁소', 6.0),
    ('merchants.district', '강남', 20.0), ('merchants.district', '서초', 20.0),
    ('merchants.district', '송파', 20.0), ('merchants.district', '종로', 20.0),
    ('merchants.district', '마포', 20.0),
    ('merchants.sales_tier', '영세', 75.0), ('merchants.sales_tier', '중소1', 9.0),
    ('merchants.sales_tier', '중소2', 9.0), ('merchants.sales_tier', '중소3', 7.0),
    ('cards.card_company', '신한', 100.0/9), ('cards.card_company', '삼성', 100.0/9),
    ('cards.card_company', 'KB국민', 100.0/9), ('cards.card_company', '현대', 100.0/9),
    ('cards.card_company', '롯데', 100.0/9), ('cards.card_company', '하나', 100.0/9),
    ('cards.card_company', '농협(NH)', 100.0/9), ('cards.card_company', '우리', 100.0/9),
    ('cards.card_company', 'BC', 100.0/9),
    ('cards.card_type', '신용', 70.0), ('cards.card_type', '체크', 30.0)
),
counts(dim, val, n) AS (
              SELECT 'merchants.category',   category,     count(*) FROM merchants GROUP BY category
    UNION ALL SELECT 'merchants.district',   district,     count(*) FROM merchants GROUP BY district
    UNION ALL SELECT 'merchants.sales_tier', sales_tier,   count(*) FROM merchants GROUP BY sales_tier
    UNION ALL SELECT 'cards.card_company',   card_company, count(*) FROM cards     GROUP BY card_company
    UNION ALL SELECT 'cards.card_type',      card_type,    count(*) FROM cards     GROUP BY card_type
),
actual AS (
    SELECT dim, val, n, 100.0 * n / sum(n) OVER (PARTITION BY dim) AS pct
    FROM counts
)
SELECT
    coalesce(a.dim, e.dim)           AS dim,
    coalesce(a.val, e.val)           AS val,
    coalesce(a.n, 0)                 AS n,
    round(coalesce(a.pct, 0), 2)     AS actual_pct,
    round(e.pct, 2)                  AS expected_pct,
    round(coalesce(a.pct, 0) - coalesce(e.pct, 0), 2) AS diff_pp,
    CASE
        WHEN e.pct IS NULL OR a.pct IS NULL THEN 'CHECK'   -- 설정에 없는 값 / 아예 없는 값
        WHEN abs(a.pct - e.pct) <= CASE WHEN coalesce(a.dim, e.dim) LIKE 'cards.%' THEN 0.3 ELSE 1.0 END
            THEN 'OK'
        ELSE 'CHECK'
    END AS result
FROM actual a
FULL JOIN expected e ON a.dim = e.dim AND a.val = e.val
ORDER BY dim, expected_pct DESC NULLS LAST, val;

\echo '== 3. 형식과 중복 =='
SELECT check_name, bad_rows, CASE WHEN bad_rows = 0 THEN 'OK' ELSE 'CHECK' END AS result
FROM (VALUES
    ('card_number 형식 (^9 + 15자리)',
        (SELECT count(*) FROM cards WHERE card_number !~ '^9[0-9]{15}$')),
    ('card_number 중복',
        (SELECT count(*) - count(DISTINCT card_number) FROM cards)),
    ('phone 형식 (010-0XXX-XXXX)',
        (SELECT count(*) FROM cards WHERE phone !~ '^010-0[0-9]{3}-[0-9]{4}$')),
    ('phone 중복',
        (SELECT count(*) - count(DISTINCT phone) FROM cards)),
    ('merchant_name 빈 값',
        (SELECT count(*) FROM merchants WHERE merchant_name IS NULL OR merchant_name = '')),
    ('fee_rates 빠진 조합 (4구간 x 2종류)',
        (SELECT count(*) FROM (VALUES ('영세'),('중소1'),('중소2'),('중소3')) t(tier)
                              CROSS JOIN (VALUES ('신용'),('체크')) k(ctype)
         WHERE NOT EXISTS (SELECT 1 FROM fee_rates f
                           WHERE f.sales_tier = t.tier AND f.card_type = k.ctype))),
    ('fee_rates 오늘 날짜로 못 찾는 조합',
        (8 - (SELECT count(*) FROM fee_rates
              WHERE valid_from <= current_date
                AND (valid_to IS NULL OR valid_to >= current_date))))
) AS v(check_name, bad_rows);

\echo '== 4. fee_rates 내용 =='
SELECT sales_tier, card_type, rate_pct, valid_from, valid_to
FROM fee_rates
ORDER BY sales_tier, card_type;
