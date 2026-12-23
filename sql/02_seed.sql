-- 02_seed.sql: 기준 데이터 입력 (fee_rates 8줄, merchants 5만, cards 100만)
-- 빠른 입력: 서버 안에서 INSERT ... SELECT FROM generate_series 문 하나로 생성 (네트워크 왕복 없음)
-- idempotent(다시 실행해도 결과가 같음):
--   - fee_rates: ON CONFLICT DO UPDATE (값만 최신으로 덮어씀)
--   - merchants, cards: id를 1~N으로 고정 + ON CONFLICT DO NOTHING (늘어나지 않고 빠진 id만 채움)
--   - TRUNCATE(전체 삭제)는 쓰지 않음: 나중에 payments가 FK로 참조하기 때문

\set ON_ERROR_STOP on
\timing on

BEGIN;

-- 1. fee_rates: 금융위원회 2026년 우대수수료율, 2026-02-14부터 적용, 끝나는 날 미정(NULL)
INSERT INTO fee_rates (sales_tier, card_type, rate_pct, valid_from, valid_to) VALUES
    ('영세',  '신용', 0.40, DATE '2026-02-14', NULL),
    ('영세',  '체크', 0.15, DATE '2026-02-14', NULL),
    ('중소1', '신용', 1.00, DATE '2026-02-14', NULL),
    ('중소1', '체크', 0.75, DATE '2026-02-14', NULL),
    ('중소2', '신용', 1.15, DATE '2026-02-14', NULL),
    ('중소2', '체크', 0.90, DATE '2026-02-14', NULL),
    ('중소3', '신용', 1.45, DATE '2026-02-14', NULL),
    ('중소3', '체크', 1.15, DATE '2026-02-14', NULL)
ON CONFLICT (sales_tier, card_type, valid_from)
DO UPDATE SET rate_pct = EXCLUDED.rate_pct,
              valid_to = EXCLUDED.valid_to;

-- 2. merchants 50,000개
--    행마다 random()을 뽑아 cumulative weight(누적 비율) 구간에 대응시킨다
--    random()은 FROM 안의 subquery(하위 질의)에서 뽑아야 행마다 새로 계산된다
INSERT INTO merchants (merchant_id, merchant_name, category, district, sales_tier)
SELECT
    g,
    (ARRAY['햇살','바른','온누리','푸른','하늘','새봄','미소','다온','한빛','소담',
           '정다운','행복','늘봄','가온','별빛','우리동네','모아','단골','초록','든든'])[1 + floor(r_name * 20)::int]
        || category || ' ' || district || (1 + floor(r_branch * 30)::int) || '호점',
    category,
    district,
    sales_tier
FROM (
    SELECT
        g, r_name, r_branch,
        CASE                                  -- 음식점25 편의점20 카페18 미용실8 병원8 약국8 베이커리7 세탁소6
            WHEN r_cat < 0.25 THEN '음식점'
            WHEN r_cat < 0.45 THEN '편의점'
            WHEN r_cat < 0.63 THEN '카페'
            WHEN r_cat < 0.71 THEN '미용실'
            WHEN r_cat < 0.79 THEN '병원'
            WHEN r_cat < 0.87 THEN '약국'
            WHEN r_cat < 0.94 THEN '베이커리'
            ELSE                   '세탁소'
        END AS category,
        (ARRAY['강남','서초','송파','종로','마포'])[1 + floor(r_dist * 5)::int] AS district,
        CASE                                  -- 영세75 중소1 9 중소2 9 중소3 7
            WHEN r_tier < 0.75 THEN '영세'
            WHEN r_tier < 0.84 THEN '중소1'
            WHEN r_tier < 0.93 THEN '중소2'
            ELSE                    '중소3'
        END AS sales_tier
    FROM (
        SELECT g, random() AS r_cat, random() AS r_dist, random() AS r_tier,
                  random() AS r_name, random() AS r_branch
        FROM generate_series(1, 50000) AS g
    ) AS r
) AS m
ON CONFLICT (merchant_id) DO NOTHING;

-- 3. cards 1,000,000장
--    card_number = '9' + 15자리
--      (card_id * 736492736491827 + 271828182845904) mod 10^15
--      곱하는 수가 2와 5로 나누어지지 않으므로 mod 10^15에서 bijection(1:1 대응)
--      -> card_id가 다르면 번호도 반드시 다름
--      곱하는 수가 15자리라서 이웃한 card_id끼리도 번호가 크게 달라짐(겉보기엔 무작위)
--      bigint로 곱하면 넘치므로 numeric(임의 정밀도 숫자)으로 계산
--    phone = 010-0XXX-XXXX
--      010 번호는 가운데 자리가 0으로 시작하게 발급되지 않아 실제 번호와 겹치지 않음
--      7자리 = (card_id * 4632917 + 1234567) mod 10^7 -> 같은 원리로 카드마다 서로 다름
INSERT INTO cards (card_id, card_number, card_company, card_type, phone)
SELECT
    g,
    '9' || lpad(((g::numeric * 736492736491827 + 271828182845904) % 1000000000000000)::text, 15, '0'),
    (ARRAY['신한','삼성','KB국민','현대','롯데','하나','농협(NH)','우리','BC'])[1 + floor(r_company * 9)::int],
    CASE WHEN r_type < 0.70 THEN '신용' ELSE '체크' END,    -- 신용70 체크30
    '010-0' || substr(p, 1, 3) || '-' || substr(p, 4, 4)
FROM (
    SELECT g,
           random() AS r_company,
           random() AS r_type,
           lpad(((g::bigint * 4632917 + 1234567) % 10000000)::text, 7, '0') AS p
    FROM generate_series(1, 1000000) AS g
) AS c
ON CONFLICT (card_id) DO NOTHING;

COMMIT;

-- statistics(통계 정보) 갱신: 이후 조회 계획이 정확해짐
ANALYZE merchants;
ANALYZE fee_rates;
ANALYZE cards;
ANALYZE payments;
