-- 01_schema.sql: 표 4개와 index(인덱스), trigger(자동 실행 함수) 생성
-- idempotent(다시 실행해도 결과가 같음): IF NOT EXISTS / CREATE OR REPLACE 사용
-- 값 목록 컬럼은 ENUM 대신 text + CHECK constraint(허용값 검사)로 만든다.
--   - 값 추가가 쉽고, Debezium에서 그냥 문자열로 나간다

\set ON_ERROR_STOP on

BEGIN;

-- 1. merchants(가맹점)
CREATE TABLE IF NOT EXISTS merchants (
    merchant_id   integer PRIMARY KEY,
    merchant_name text    NOT NULL,
    category      text    NOT NULL
        CHECK (category IN ('음식점','편의점','카페','미용실','병원','약국','베이커리','세탁소')),
    district      text    NOT NULL
        CHECK (district IN ('강남','서초','송파','종로','마포')),
    sales_tier    text    NOT NULL
        CHECK (sales_tier IN ('영세','중소1','중소2','중소3'))
);

-- 2. fee_rates(우대수수료율)
--    valid_to IS NULL = 끝나는 날이 정해지지 않음(현재 적용 중)
--    조회: valid_from <= 결제일 AND (valid_to IS NULL OR valid_to >= 결제일)
CREATE TABLE IF NOT EXISTS fee_rates (
    sales_tier text         NOT NULL
        CHECK (sales_tier IN ('영세','중소1','중소2','중소3')),
    card_type  text         NOT NULL
        CHECK (card_type IN ('신용','체크')),
    rate_pct   numeric(4,2) NOT NULL CHECK (rate_pct >= 0),   -- 0.40 = 0.40%
    valid_from date         NOT NULL,
    valid_to   date,
    PRIMARY KEY (sales_tier, card_type, valid_from),
    CHECK (valid_to IS NULL OR valid_to >= valid_from)
);

-- 3. cards(카드)
CREATE TABLE IF NOT EXISTS cards (
    card_id      integer  PRIMARY KEY,
    card_number  char(16) NOT NULL UNIQUE CHECK (card_number ~ '^9[0-9]{15}$'),
    card_company text     NOT NULL
        CHECK (card_company IN ('신한','삼성','KB국민','현대','롯데','하나','농협(NH)','우리','BC')),
    card_type    text     NOT NULL CHECK (card_type IN ('신용','체크')),
    phone        text     NOT NULL CHECK (phone ~ '^010-0[0-9]{3}-[0-9]{4}$')
);

-- 4. payments(결제): 데이터는 생성기가 넣음
--    card_number ~ sales_tier: 결제 시점 snapshot(복사본). 원본이 바뀌어도 당시 값 유지
CREATE TABLE IF NOT EXISTS payments (
    tx_id              bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,  -- identity(자동 증가)
    card_id            integer     NOT NULL REFERENCES cards (card_id),
    merchant_id        integer     NOT NULL REFERENCES merchants (merchant_id),

    card_number        char(16)    NOT NULL,
    phone              text        NOT NULL,
    card_company       text        NOT NULL,
    card_type          text        NOT NULL CHECK (card_type IN ('신용','체크')),
    category           text        NOT NULL,
    district           text        NOT NULL,
    sales_tier         text        NOT NULL CHECK (sales_tier IN ('영세','중소1','중소2','중소3')),

    amount             bigint      NOT NULL CHECK (amount > 0),               -- 원 단위
    installment_months smallint    NOT NULL DEFAULT 0                         -- 0 = 일시불
        CHECK (installment_months = 0 OR installment_months BETWEEN 2 AND 36),
    pay_method         text        NOT NULL CHECK (pay_method IN ('간편결제','실물카드')),
    easy_pay_service   text,

    status             text        NOT NULL DEFAULT 'APPROVED'
        CHECK (status IN ('APPROVED','CANCELED')),
    approved_at        timestamptz NOT NULL DEFAULT now(),
    canceled_at        timestamptz,
    updated_at         timestamptz NOT NULL DEFAULT now(),

    -- 간편결제일 때만 서비스 이름이 있음
    CONSTRAINT payments_easy_pay_chk
        CHECK ((pay_method = '간편결제') = (easy_pay_service IS NOT NULL)),
    -- 취소된 건만 취소 시각이 있고, 승인보다 앞설 수 없음
    CONSTRAINT payments_cancel_chk
        CHECK ((status = 'CANCELED') = (canceled_at IS NOT NULL)
               AND (canceled_at IS NULL OR canceled_at >= approved_at))
);

-- 취소 대상 고르기용 partial index(조건부 인덱스)
--   WHERE status = 'APPROVED' AND approved_at >= now() - interval '1 hour'
--   취소된 건은 index에 들어가지 않음
CREATE INDEX IF NOT EXISTS payments_approved_recent_idx
    ON payments (approved_at)
    WHERE status = 'APPROVED';

-- UPDATE 때 updated_at 자동 갱신 (취소 처리에서 빠뜨리지 않게)
CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS payments_set_updated_at ON payments;
CREATE TRIGGER payments_set_updated_at
    BEFORE UPDATE ON payments
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

COMMIT;
