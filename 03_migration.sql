-- ============================================================
-- 테크마켓 정제·이관 SQL : techmarket(기존) → shop(신규)
-- 실행 순서: psql -d techmarket -f 02_ddl.sql  →  psql -d techmarket -f 03_migration.sql
-- 처리 구분
--   삭제 : 규칙상 존재할 수 없는 데이터(테스트 결제, 고아 행, 수량 0 이하 등)
--   수정 : 값의 의도가 분명해 기계적으로 고칠 수 있는 데이터(형식, 표기 통일, 계산값)
--   보류 : 사람 판단이 필요해 신규 스키마에 넣지 않은 데이터(원본은 issue_log 에 jsonb 로 보존)
-- 모든 처리는 mig.issue_log 에 (규칙코드, 원본 행) 으로 남는다.
-- ============================================================
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL shop.migrating = 'on';
SET LOCAL client_min_messages = warning;
SET LOCAL search_path TO shop, public;

DROP SCHEMA IF EXISTS mig CASCADE;
CREATE SCHEMA mig;

-- ------------------------------------------------------------
-- 0. 공통 : 처리 규칙 목록, 로그, 파싱 함수
-- ------------------------------------------------------------
CREATE TABLE mig.rule (
  rule_code   VARCHAR(30) PRIMARY KEY,
  entity      VARCHAR(20) NOT NULL,
  action      VARCHAR(4)  NOT NULL CHECK (action IN ('삭제','수정','보류')),
  description TEXT        NOT NULL,
  loaded      BOOLEAN                       -- 처리 후 신규 스키마에 들어갔는가
);
CREATE TABLE mig.issue_log (
  issue_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  rule_code   VARCHAR(30) NOT NULL REFERENCES mig.rule(rule_code),
  legacy_key  TEXT,
  detail      TEXT,
  legacy_row  JSONB
);

INSERT INTO mig.rule VALUES
-- 판매자 / 카테고리 / 상품
('S01_SELLER_MERGE',   'seller',   '수정', '공백 차이로 중복 등록된 판매자명을 하나로 통합'),
('C01_CAT_DUP_ID',     'category', '수정', '같은 cat_id(3)가 두 번 등록 → 디지털 하위 "노트북" 하나로 정리'),
('C02_CAT_CYCLE',      'category', '수정', '3↔29 순환 참조. 29("노트북 ")는 3의 중복이므로 3으로 통합'),
('C03_CAT_DUP_NAME',   'category', '수정', '동일 대분류 중복(27 가전→1, 28 디지털기기→2) 통합'),
('C04_CAT_BAD_PARENT', 'category', '수정', '존재하지 않는 부모(99) → 대분류로 승격'),
('C05_CAT_USE_YN',     'category', '수정', 'use_yn 표기(Y/y/1/N) → BOOLEAN'),
('P01_CAT_INVALID',    'product',  '수정', '없는 cat_id → category 텍스트로 카테고리 결정'),
('P02_CAT_MISMATCH',   'product',  '수정', 'category 텍스트와 cat_id 불일치 → cat_id(정규화 컬럼) 우선, 텍스트 컬럼 폐기'),
('P03_PRICE_FORMAT',   'product',  '수정', '정가 문자열("1,290,000원") → 정수'),
('P04_SALE_PRICE_LE0', 'product',  '수정', '판매가 0 이하 → 판매가=정가, 상태 판매중지'),
('P05_SALE_GT_LIST',   'product',  '수정', '판매가 > 정가 → 판매가를 정가로 제한'),
('P06_STOCK_NEG',      'product',  '수정', '음수 재고 → 0 (품절)'),
('P07_STATUS',         'product',  '수정', '상태 표기 6종 → 판매중/품절/판매중지, 재고와 일치시킴'),
('P08_RESTORED',       'product',  '보류', '주문상세에만 존재하는 상품(301~400) → 판매중지 상품으로 복원, 상품정보 확인 필요'),
-- 쿠폰
('CP01_TYPE',          'coupon',   '수정', '할인유형 표기(%/rate/RATE/AMT/원) → RATE/AMOUNT'),
('CP02_DUP_ID',        'coupon',   '수정', 'coupon_id 24 중복 → 두 번째 행(쿠폰 25)을 id 25 로 재부여'),
('CP03_DATE_SWAP',     'coupon',   '수정', '시작일 > 종료일 → 두 날짜 교환'),
('CP04_MIN_NULL',      'coupon',   '수정', '최소주문금액 NULL → 0'),
('CP05_RATE_INVALID',  'coupon',   '보류', '정률 1~100% 범위를 벗어난 쿠폰(150/120/-10%) → 이관 제외, 사용 주문도 보류'),
('CP06_RESTORED',      'coupon',   '보류', '주문에서 사용됐지만 쿠폰 마스터에 없는 쿠폰(51~60) → 정액 쿠폰으로 복원(할인액=사용 이력 최빈값, 기간=사용 기간), 조건 확인 필요'),
-- 회원
('M01_EMAIL_FORMAT',   'member',   '수정', '@ 누락 이메일 → 도메인 앞에 @ 삽입'),
('M02_EMAIL_DUP',      'member',   '보류', '이메일 중복 → 가입일이 가장 이른 회원만 이메일 유지, 나머지는 임시 이메일+잠금(본인확인 필요)'),
('M03_PASSWORD',       'member',   '수정', '평문 비밀번호 → bcrypt 해시'),
('M04_GRADE',          'member',   '수정', '등급 표기 11종 → BRONZE/SILVER/GOLD/VIP (일반·빈값 → BRONZE)'),
('M05_POINT_NEG',      'member',   '수정', '음수 포인트(-500) → 0, 원장에 기록'),
('M06_POINT_FORMAT',   'member',   '수정', '포인트 문자열("35,905", "1889P") → 정수, 원장 MIGRATION 행 생성'),
('M07_BIRTH_FORMAT',   'member',   '수정', '생년월일 5가지 형식 → DATE (YY는 미래가 되면 19YY)'),
('M08_STATUS',         'member',   '수정', 'is_deleted(Y/N/1/0/NULL) → ACTIVE/WITHDRAWN'),
('M09_PHONE',          'member',   '수정', 'BIGINT 로 잘린 휴대폰 번호 → 010-XXXX-XXXX'),
('MC01_LIST_INVALID',  'member_coupon','삭제','coupon_list 의 존재하지 않는/보류 쿠폰 id'),
('MC02_LIST_DUP',      'member_coupon','수정','coupon_list 안의 중복 id 제거'),
('MC03_FROM_ORDER',    'member_coupon','수정','발급 기록 없이 사용된 쿠폰 → 사용 주문 기준으로 발급 이력 복원'),
-- 주문
('O01_DUP_ID',         'orders',   '보류', 'order_id 중복(내용이 다른 2건) → 상세·결제 귀속을 판단할 수 없어 보류'),
('O02_NO_MEMBER',      'orders',   '보류', '회원 없는 주문(member_id NULL/없는 회원) → 보류(법정 보관 대상이므로 삭제 금지)'),
('O03_LINE_QTY',       'order_item','삭제','수량 0 이하 주문상품'),
('O04_LINE_SUBTOTAL',  'order_item','수정','소계 ≠ 단가×수량 → 소계를 계산 컬럼으로 대체'),
('O05_NO_LINES',       'orders',   '보류', '유효한 주문상품이 하나도 없는 주문'),
('O06_TOTAL',          'orders',   '수정', '주문총액 ≠ 주문상품 합계 → 합계로 재계산'),
('O07_STATUS',         'orders',   '수정', '상태 표기 12종(3/5/DONE/PAID/SHIPPING…) → 8개 표준 상태'),
('O08_DISC_NO_COUPON', 'orders',   '보류', '쿠폰 없이 할인액 존재(근거 없는 할인)'),
('O09_COUPON_MISSING', 'orders',   '보류', '보류된 쿠폰(정률 범위 위반) 사용'),
('O10_COUPON_RULE',    'orders',   '보류', '쿠폰 사용기간·최소주문금액·최대할인액 위반 → 과거 거래 사실로 이관하되 정산 검토 목록에 등록'),
('O14_DISC_GT_TOTAL',  'orders',   '보류', '할인액 < 0 또는 할인액 > 주문총액(결제금액 음수)'),
('O15_QTY_OUTLIER',    'orders',   '보류', '수량 999 주문상품 포함(정상 수량 1~4, 입력 오류 의심) → 주문 전체 보류'),
('O11_NEED_PAYMENT',   'orders',   '보류', '결제완료 이후 상태인데 유효한 결제가 없음("배송완료인데 결제 없는 주문")'),
('O12_PROMOTE_PAID',   'orders',   '수정', '주문접수 상태인데 유효 결제 존재 → 결제완료로 정정'),
('O13_SHIP_ADDR',      'orders',   '수정', '배송지 이중 저장 불일치 → 주문 시 입력 배송지(orders.ship_address) 채택'),
-- 결제
('PY01_TEST',          'payment',  '삭제', '테스트 결제(2026-01-01 00:00, 9,900원, pay_id 중복 40건)'),
('PY02_ORPHAN',        'payment',  '삭제', '존재하지 않는 주문의 결제'),
('PY03_NOT_SUCCESS',   'payment',  '삭제', '대기/실패/취소 결제 시도(승인되지 않은 시도는 결제가 아님)'),
('PY04_AMOUNT_LE0',    'payment',  '보류', '결제금액 0 이하'),
('PY05_METHOD',        'payment',  '보류', '허용되지 않은 결제수단(휴대폰)'),
('PY06_BEFORE_ORDER',  'payment',  '보류', '결제시각 < 주문시각'),
('PY07_AMOUNT_DIFF',   'payment',  '보류', '결제금액 ≠ 주문총액−할인액 (정산 불일치)'),
('PY08_DOUBLE',        'payment',  '보류', '한 주문에 승인 결제 2건 이상 → 첫 유효 결제만 이관, 나머지는 이중결제 확인 필요'),
('PY09_CARD_MASK',     'payment',  '수정', '카드번호 전체 → 끝 4자리만 저장'),
('PY10_REFUND',        'payment',  '수정', '취소/반품 주문의 결제 → 전액 환불 기록 생성'),
-- 배송
('D01_ORPHAN',         'delivery', '삭제', '존재하지 않는 주문의 배송'),
('D02_UNPAID',         'delivery', '삭제', '이관된 결제가 없는 주문의 배송(결제 전 배송 불가)'),
('D03_MULTI',          'delivery', '보류', '주문 1건에 배송 2건 → 첫 건만 이관'),
('D04_COURIER',        'delivery', '수정', '택배사 표기(CJ/로젠/쿠팡/우체국) → 택배사 코드'),
('D05_TRACKING_DUP',   'delivery', '보류', '택배사 내 운송장 번호 중복 → 첫 건만 이관'),
('D06_SHIP_BEFORE_PAY','delivery', '보류', '출고일 < 결제일'),
('D07_ARRIVE_BEFORE',  'delivery', '보류', '도착일 < 출고일'),
-- 리뷰
('R01_DUP_ID',         'review',   '수정', 'review_id 중복 → 새 id 부여'),
('R02_RATING',         'review',   '보류', '평점 1~5 범위 밖(-1,0,6~10) → 척도 판단 불가로 보류'),
('R03_ORPHAN',         'review',   '삭제', '없는 회원/상품의 리뷰'),
('R04_NOT_PURCHASED',  'review',   '삭제', '구매·배송완료 이력이 없는 리뷰'),
('R05_DUPLICATE',      'review',   '삭제', '같은 주문상품에 대한 두 번째 이후 리뷰'),
('R06_WITHDRAWN',      'review',   '수정', '탈퇴 회원 리뷰 → 숨김 처리(is_hidden)'),
-- 장바구니
('CT01_ORPHAN',        'cart',     '삭제', '없는 회원/상품의 장바구니'),
('CT02_QTY',           'cart',     '삭제', '수량 1 미만'),
('CT03_INACTIVE',      'cart',     '삭제', '탈퇴/잠금 회원의 장바구니'),
('CT04_MERGE',         'cart',     '수정', '같은 회원·상품 중복 행 → 수량 합산 1행');
-- 삭제=미적재, 수정=적재. 보류는 "이관 후 검토"(적재)와 "제외 후 검토"(미적재)로 나뉜다
UPDATE mig.rule SET loaded = CASE
  WHEN action = '삭제' THEN false
  WHEN action = '수정' THEN true
  WHEN rule_code IN ('P08_RESTORED','CP06_RESTORED','M02_EMAIL_DUP','O10_COUPON_RULE') THEN true
  ELSE false END;

-- 날짜 문자열 9가지 형식 → TIMESTAMP (MM-DD-YYYY, YY.MM.DD 포함)
-- 존재할 수 없는 날짜("0000-00-00")는 NULL
CREATE FUNCTION mig.to_ts(t TEXT) RETURNS TIMESTAMP LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN mig.to_ts_raw(t);
EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
  RETURN NULL;
END $$;
CREATE FUNCTION mig.to_ts_raw(t TEXT) RETURNS TIMESTAMP LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN t IS NULL OR btrim(t) = '' THEN NULL
    WHEN t ~ '^\d{14}$'                              THEN to_timestamp(t, 'YYYYMMDDHH24MISS')::timestamp
    WHEN t ~ '^\d{4}/\d{2}/\d{2} \d{2}:\d{2}$'       THEN to_timestamp(t, 'YYYY/MM/DD HH24:MI')::timestamp
    WHEN t ~ '^\d{4}-\d{2}-\d{2}( \d{2}:\d{2}(:\d{2})?)?$' THEN t::timestamp
    WHEN t ~ '^\d{4}/\d{2}/\d{2}$'                   THEN to_timestamp(t, 'YYYY/MM/DD')::timestamp
    WHEN t ~ '^\d{8}$'                               THEN to_timestamp(t, 'YYYYMMDD')::timestamp
    WHEN t ~ '^\d{2}-\d{2}-\d{4}$'                   THEN to_timestamp(t, 'MM-DD-YYYY')::timestamp
    WHEN t ~ '^\d{2}\.\d{2}\.\d{2}$'                 THEN to_timestamp(t, 'YY.MM.DD')::timestamp
  END $$;
-- 숫자 문자열("1,290,000원", "1889P", "-500") → BIGINT
CREATE FUNCTION mig.to_num(t TEXT) RETURNS BIGINT LANGUAGE sql IMMUTABLE AS $$
  SELECT nullif(regexp_replace(t, '[^0-9-]', '', 'g'), '')::bigint $$;
-- 10자리 BIGINT 휴대폰 → 010-XXXX-XXXX
CREATE FUNCTION mig.to_phone(t TEXT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN d ~ '^01\d{9}$' THEN substr(d,1,3)||'-'||substr(d,4,4)||'-'||substr(d,8,4)
              WHEN d ~ '^01\d{8}$' THEN substr(d,1,3)||'-'||substr(d,4,3)||'-'||substr(d,7,4) END
  FROM (SELECT CASE WHEN regexp_replace(t,'\D','','g') ~ '^1' THEN '0' ELSE '' END
               || regexp_replace(t,'\D','','g') AS d) x $$;

-- ------------------------------------------------------------
-- 1. 판매자
-- ------------------------------------------------------------
CREATE TABLE mig.seller_map AS
SELECT seller_name AS legacy_name,
       lower(regexp_replace(seller_name, '\s', '', 'g')) AS seller_key
  FROM (SELECT DISTINCT seller_name FROM techmarket.product) s;

INSERT INTO seller (seller_name)
SELECT DISTINCT ON (m.seller_key) btrim(p.seller_name)            -- 그룹에서 가장 많이 쓰인 표기 채택
  FROM techmarket.product p JOIN mig.seller_map m ON m.legacy_name = p.seller_name
 GROUP BY m.seller_key, btrim(p.seller_name)
 ORDER BY m.seller_key, count(*) DESC, btrim(p.seller_name);
INSERT INTO seller (seller_name) VALUES ('미상(이관복원)');

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'S01_SELLER_MERGE', m.legacy_name, '→ ' || s.seller_name
  FROM mig.seller_map m JOIN seller s USING (seller_key)
 WHERE m.legacy_name <> s.seller_name;

-- ------------------------------------------------------------
-- 2. 카테고리
-- ------------------------------------------------------------
CREATE TABLE mig.cat_map (legacy_id INT PRIMARY KEY, new_id INT NOT NULL);
INSERT INTO mig.cat_map
SELECT DISTINCT cat_id, CASE cat_id WHEN 27 THEN 1 WHEN 28 THEN 2 WHEN 29 THEN 3 ELSE cat_id END
  FROM techmarket.category;

-- 대분류 (부모 없음 또는 부모가 존재하지 않음)
INSERT INTO category (category_id, category_name, parent_id, depth, is_active)
SELECT cat_id, btrim(cat_name), NULL, 1, use_yn IN ('Y','y','1')
  FROM techmarket.category
 WHERE cat_id NOT IN (27, 28, 29)
   AND (parent_id IS NULL OR parent_id NOT IN (SELECT cat_id FROM techmarket.category))
 ORDER BY cat_id;
-- 중분류 (중복 id 3 은 "디지털 > 노트북" 하나로)
INSERT INTO category (category_id, category_name, parent_id, depth, is_active)
SELECT cat_id, CASE WHEN cat_id = 3 THEN '노트북' ELSE btrim(cat_name) END,
       m.new_id, 2, bool_or(use_yn IN ('Y','y','1'))
  FROM techmarket.category c JOIN mig.cat_map m ON m.legacy_id = c.parent_id
 WHERE c.cat_id NOT IN (27, 28, 29)
   AND c.parent_id IN (SELECT cat_id FROM techmarket.category)
   AND NOT (c.cat_id = 3 AND c.parent_id = 29)                    -- 순환을 만드는 행 제외
 GROUP BY cat_id, 2, m.new_id
 ORDER BY cat_id;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT CASE WHEN c.cat_id = 3                   THEN 'C01_CAT_DUP_ID'
            WHEN c.cat_id = 29                  THEN 'C02_CAT_CYCLE'
            WHEN c.cat_id IN (27, 28)           THEN 'C03_CAT_DUP_NAME'
            WHEN c.cat_id = 30                  THEN 'C04_CAT_BAD_PARENT' END,
       c.cat_id::text, '→ category_id ' || m.new_id, to_jsonb(c)
  FROM techmarket.category c JOIN mig.cat_map m ON m.legacy_id = c.cat_id
 WHERE c.cat_id IN (3, 27, 28, 29, 30);
INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'C05_CAT_USE_YN', cat_id::text, use_yn || ' → ' || (use_yn IN ('Y','y','1'))
  FROM techmarket.category WHERE use_yn <> 'Y';

-- ------------------------------------------------------------
-- 3. 상품 (+ 주문에만 남은 상품 복원)
-- ------------------------------------------------------------
CREATE TABLE mig.product_stage AS
SELECT p.*,
       mig.to_num(p.price)::int AS list_price_n,
       coalesce(cm.new_id,
                (SELECT category_id FROM category c
                  WHERE c.category_name = CASE p.category WHEN 'PC' THEN '노트북' WHEN '옷' THEN '의류'
                                                          WHEN '책' THEN '도서'   WHEN '전자' THEN '디지털'
                                                          ELSE p.category END)) AS category_id_n,
       s.seller_id
  FROM techmarket.product p
  LEFT JOIN mig.cat_map cm ON cm.legacy_id = p.cat_id
  JOIN mig.seller_map sm ON sm.legacy_name = p.seller_name
  JOIN seller s ON s.seller_key = sm.seller_key;

INSERT INTO product (product_id, category_id, seller_id, product_name, list_price, sale_price,
                     stock, status, registered_at)
SELECT product_id, category_id_n, seller_id, product_name, list_price_n,
       CASE WHEN sale_price <= 0 THEN list_price_n ELSE least(sale_price, list_price_n) END,
       greatest(stock, 0),
       CASE WHEN status = '중지' OR sale_price <= 0 THEN '판매중지' ELSE '판매중' END,  -- 품절은 트리거가 재고로 결정
       mig.to_ts(reg_date)
  FROM mig.product_stage;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT r.rule_code, ps.product_id::text, r.detail, to_jsonb(p)
  FROM mig.product_stage ps
  JOIN techmarket.product p USING (product_id)
  JOIN product n USING (product_id)
  CROSS JOIN LATERAL (VALUES
    ('P01_CAT_INVALID',    ps.cat_id NOT IN (SELECT cat_id FROM techmarket.category),
                           format('cat_id %s 없음, 텍스트 "%s" → %s', ps.cat_id, ps.category, n.category_id)),
    ('P02_CAT_MISMATCH',   ps.cat_id IN (SELECT cat_id FROM techmarket.category)
                           AND ps.category <> (SELECT category_name FROM category WHERE category_id = n.category_id),
                           format('텍스트 "%s" vs cat_id %s → %s', ps.category, ps.cat_id, n.category_id)),
    ('P03_PRICE_FORMAT',   ps.price !~ '^\d+$', format('"%s" → %s', ps.price, n.list_price)),
    ('P04_SALE_PRICE_LE0', ps.sale_price <= 0, format('판매가 %s → %s, 판매중지', ps.sale_price, n.sale_price)),
    ('P05_SALE_GT_LIST',   ps.sale_price > ps.list_price_n, format('판매가 %s > 정가 %s', ps.sale_price, ps.list_price_n)),
    ('P06_STOCK_NEG',      ps.stock < 0, format('재고 %s → 0', ps.stock)),
    ('P07_STATUS',         ps.status <> n.status, format('"%s"(재고 %s) → %s', ps.status, ps.stock, n.status))
  ) r(rule_code, hit, detail)
 WHERE r.hit;

-- 주문상세에만 있는 상품 → 판매중지 상품으로 복원(주문 이력 보존 목적)
INSERT INTO product (product_id, category_id, seller_id, product_name, list_price, sale_price, stock, status, registered_at)
SELECT d.product_id, 30, (SELECT seller_id FROM seller WHERE seller_name = '미상(이관복원)'),
       min(d.product_name), max(d.price), max(d.price), 0, '판매중지', '2024-01-01'
  FROM techmarket.order_detail d
 WHERE d.product_id NOT IN (SELECT product_id FROM techmarket.product) AND d.price > 0
 GROUP BY d.product_id;
INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'P08_RESTORED', product_id::text, product_name || ' (판매중지로 복원)'
  FROM product WHERE seller_id = (SELECT seller_id FROM seller WHERE seller_name = '미상(이관복원)');

-- ------------------------------------------------------------
-- 4. 쿠폰
-- ------------------------------------------------------------
CREATE TABLE mig.coupon_stage AS
SELECT c.*,
       CASE WHEN coupon_id = 24 AND coupon_name LIKE '%25' THEN 25 ELSE coupon_id END AS new_id,
       CASE WHEN upper(discount_type) IN ('%','RATE') THEN 'RATE' ELSE 'AMOUNT' END   AS type_n,
       mig.to_ts(start_date)::date AS sd, mig.to_ts(end_date)::date AS ed
  FROM techmarket.coupon c;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT 'CP05_RATE_INVALID', coupon_id::text, format('%s %s%%', coupon_name, discount_rate), to_jsonb(c)
  FROM mig.coupon_stage c WHERE type_n = 'RATE' AND discount_rate NOT BETWEEN 1 AND 100;

INSERT INTO coupon (coupon_id, coupon_name, discount_type, discount_value, min_order_amount, start_date, end_date)
SELECT new_id, coupon_name, type_n, discount_rate, coalesce(min_order, 0), least(sd, ed), greatest(sd, ed)
  FROM mig.coupon_stage
 WHERE NOT (type_n = 'RATE' AND discount_rate NOT BETWEEN 1 AND 100);

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'CP01_TYPE',      coupon_id::text, discount_type || ' → ' || type_n FROM mig.coupon_stage WHERE discount_type NOT IN ('RATE','AMOUNT')
UNION ALL
SELECT 'CP02_DUP_ID',    coupon_id::text, coupon_name || ' → id ' || new_id FROM mig.coupon_stage WHERE new_id <> coupon_id
UNION ALL
SELECT 'CP03_DATE_SWAP', coupon_id::text, format('%s ~ %s → 교환', sd, ed) FROM mig.coupon_stage WHERE sd > ed
UNION ALL
SELECT 'CP04_MIN_NULL',  coupon_id::text, 'NULL → 0' FROM mig.coupon_stage WHERE min_order IS NULL;

-- 주문에서 사용된 미등록 쿠폰 복원 (정률 범위 위반으로 보류한 쿠폰은 제외)
INSERT INTO coupon (coupon_id, coupon_name, discount_type, discount_value, min_order_amount, start_date, end_date)
SELECT o.coupon_id, format('미상 쿠폰 %s(이관복원)', o.coupon_id), 'AMOUNT',
       coalesce(mode() WITHIN GROUP (ORDER BY o.discount) FILTER (WHERE o.discount > 0 AND o.discount <= o.total_price), 1000),
       0, min(mig.to_ts(o.order_date))::date, max(mig.to_ts(o.order_date))::date
  FROM techmarket.orders o
 WHERE o.coupon_id IS NOT NULL
   AND o.coupon_id NOT IN (SELECT coupon_id FROM coupon)
   AND o.coupon_id NOT IN (SELECT coupon_id FROM mig.coupon_stage)
 GROUP BY o.coupon_id;
INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'CP06_RESTORED', coupon_id::text, format('정액 %s원, %s ~ %s', discount_value, start_date, end_date)
  FROM coupon WHERE coupon_name LIKE '%(이관복원)';

-- ------------------------------------------------------------
-- 5. 회원
-- ------------------------------------------------------------
CREATE TABLE mig.member_stage AS
SELECT m.*,
       e.email_n,
       mig.to_ts(join_date)            AS joined_at_n,
       CASE WHEN mig.to_ts(birth) > '2026-12-31' THEN mig.to_ts(birth) - interval '100 years'
            ELSE mig.to_ts(birth) END::date AS birth_n,
       CASE WHEN upper(grade) = 'VIP'               THEN 'VIP'
            WHEN upper(grade) = 'GOLD'  OR grade = '골드' THEN 'GOLD'
            WHEN upper(grade) = 'SILVER' OR grade = '실버' THEN 'SILVER'
            ELSE 'BRONZE' END          AS grade_n,
       greatest(coalesce(mig.to_num(point), 0), 0)::int AS point_n,
       CASE WHEN is_deleted IN ('Y','1') THEN 'WITHDRAWN' ELSE 'ACTIVE' END AS status_n,
       row_number() OVER (PARTITION BY e.email_n ORDER BY mig.to_ts(join_date), member_id) AS email_rank
  FROM techmarket.member m
  CROSS JOIN LATERAL (
    SELECT lower(btrim(CASE WHEN email !~ '@'
                            THEN regexp_replace(email, '(kakao\.com|naver\.com|daum\.net|gmail\.com)$', '@\1')
                            ELSE email END)) AS email_n) e;

INSERT INTO member (member_id, email, password_hash, name, phone, birth_date, grade,
                    point_balance, status, joined_at)
SELECT member_id,
       CASE WHEN email_rank = 1 THEN email_n
            ELSE format('dup%s.%s@invalid.techmarket.kr', member_id, split_part(email_n, '@', 1)) END,
       crypt(password, gen_salt('bf', 6)),
       name, mig.to_phone(phone::text),
       CASE WHEN birth_n <= joined_at_n::date THEN birth_n END,
       grade_n, 0,
       CASE WHEN status_n = 'WITHDRAWN' THEN 'WITHDRAWN' WHEN email_rank > 1 THEN 'LOCKED' ELSE 'ACTIVE' END,
       joined_at_n
  FROM mig.member_stage;

-- 포인트는 원장으로만 반영 (트리거가 잔액 갱신)
INSERT INTO point_ledger (member_id, change_amount, reason, created_at, memo, balance_after)
SELECT member_id, point_n, 'MIGRATION', joined_at_n, '기존 DB 잔액 이관: ' || coalesce(point, 'NULL'), 0
  FROM mig.member_stage WHERE point_n > 0 ORDER BY member_id;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT r.rule_code, ms.member_id::text, r.detail, CASE WHEN r.keep_row THEN to_jsonb(m) END
  FROM mig.member_stage ms JOIN techmarket.member m USING (member_id) JOIN member n USING (member_id)
  CROSS JOIN LATERAL (VALUES
    ('M01_EMAIL_FORMAT', ms.email !~ '@',                 ms.email || ' → ' || ms.email_n, false),
    ('M02_EMAIL_DUP',    ms.email_rank > 1,               ms.email_n || ' → ' || n.email || ' (LOCKED)', true),
    ('M03_PASSWORD',     true,                            '평문 → bcrypt', false),
    ('M04_GRADE',        ms.grade IS DISTINCT FROM ms.grade_n, coalesce(ms.grade, 'NULL') || ' → ' || ms.grade_n, false),
    ('M05_POINT_NEG',    mig.to_num(ms.point) < 0,        ms.point || ' → 0', false),
    ('M06_POINT_FORMAT', ms.point !~ '^\d+$',             ms.point || ' → ' || ms.point_n, false),
    ('M07_BIRTH_FORMAT', ms.birth !~ '^\d{4}-\d{2}-\d{2}$', ms.birth || ' → ' || coalesce(n.birth_date::text, 'NULL'), false),
    ('M08_STATUS',       ms.is_deleted IS DISTINCT FROM 'N', coalesce(ms.is_deleted, 'NULL') || ' → ' || n.status, false),
    ('M09_PHONE',        true,                            ms.phone || ' → ' || n.phone, false)
  ) r(rule_code, hit, detail, keep_row)
 WHERE r.hit;

-- 발급 쿠폰 (coupon_list 문자열 → 행)
CREATE TABLE mig.coupon_list_stage AS
SELECT m.member_id, x.cid::int AS legacy_coupon_id, x.ord, n.joined_at
  FROM techmarket.member m
  JOIN member n USING (member_id)
  CROSS JOIN LATERAL unnest(string_to_array(m.coupon_list, ',')) WITH ORDINALITY x(cid, ord)
 WHERE m.coupon_list IS NOT NULL;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'MC01_LIST_INVALID', member_id::text, 'coupon_id ' || legacy_coupon_id
  FROM mig.coupon_list_stage WHERE legacy_coupon_id NOT IN (SELECT coupon_id FROM coupon)
UNION ALL
SELECT 'MC02_LIST_DUP', member_id::text, 'coupon_id ' || legacy_coupon_id || ' 중복'
  FROM (SELECT member_id, legacy_coupon_id, count(*) c FROM mig.coupon_list_stage GROUP BY 1, 2) x WHERE c > 1;

INSERT INTO member_coupon (member_id, coupon_id, issued_at)
SELECT DISTINCT ON (s.member_id, s.legacy_coupon_id) s.member_id, c.coupon_id,
       greatest(s.joined_at, c.start_date::timestamp)
  FROM mig.coupon_list_stage s JOIN coupon c ON c.coupon_id = s.legacy_coupon_id
 ORDER BY s.member_id, s.legacy_coupon_id;

-- ------------------------------------------------------------
-- 6. 주문 — 판정용 스테이징
-- ------------------------------------------------------------
-- 6-1 주문상품
CREATE TABLE mig.line_stage AS
SELECT d.*, (d.qty >= 1 AND d.price > 0) AS valid
  FROM techmarket.order_detail d;

-- 6-2 결제 후보 (테스트 결제 제외)
CREATE TABLE mig.pay_stage AS
SELECT p.*, mig.to_ts(p.pay_date) AS paid_at,
       CASE WHEN pay_method IN ('카드','CARD','card') THEN 'CARD'
            WHEN pay_method IN ('계좌이체','무통장')    THEN 'BANK'
            WHEN pay_method IN ('카카오페이','kakaopay') THEN 'KAKAOPAY'
            WHEN pay_method = '네이버페이'              THEN 'NAVERPAY'
            WHEN pay_method = '토스'                    THEN 'TOSSPAY' END AS method_n,
       pay_status IN ('완료','SUCCESS','Y') AS approved,
       (pay_date = '2026-01-01 00:00:00' AND amount = 9900
        AND pay_id IN (SELECT pay_id FROM techmarket.payment GROUP BY 1 HAVING count(*) > 1)) AS is_test
  FROM techmarket.payment p;

-- 6-3 주문 헤더 판정
CREATE TABLE mig.order_stage AS
WITH o AS (
  SELECT o.*, mig.to_ts(o.order_date) AS ordered_at,
         count(*) OVER (PARTITION BY order_id) AS id_cnt,
         CASE o.status WHEN '주문완료' THEN '주문접수' WHEN 'PAID' THEN '결제완료' WHEN '3' THEN '배송준비'
                       WHEN 'SHIPPING' THEN '배송중'   WHEN '5' THEN '배송완료' WHEN 'DONE' THEN '구매확정'
                       ELSE o.status END AS status_n
    FROM techmarket.orders o
), l AS (
  SELECT order_id, sum(price * qty) FILTER (WHERE valid) AS total_n, count(*) FILTER (WHERE valid) AS n_valid
    FROM mig.line_stage GROUP BY order_id
)
SELECT o.*, l.total_n, coalesce(l.n_valid, 0) AS n_valid,
       c.coupon_id AS coupon_ok, c.discount_type, c.discount_value, c.min_order_amount, c.start_date, c.end_date
  FROM o LEFT JOIN l USING (order_id)
  LEFT JOIN coupon c ON c.coupon_id = o.coupon_id;

ALTER TABLE mig.order_stage ADD COLUMN hold_rule VARCHAR(30), ADD COLUMN flag_rule VARCHAR(30),
                            ADD COLUMN pay_id INT, ADD COLUMN final_status VARCHAR(10);

UPDATE mig.order_stage os SET hold_rule = CASE
   WHEN id_cnt > 1                                         THEN 'O01_DUP_ID'
   WHEN member_id IS NULL OR member_id NOT IN (SELECT member_id FROM member) THEN 'O02_NO_MEMBER'
   WHEN EXISTS (SELECT 1 FROM mig.line_stage l WHERE l.order_id = os.order_id AND l.qty >= 999) THEN 'O15_QTY_OUTLIER'
   WHEN n_valid = 0                                        THEN 'O05_NO_LINES'
   WHEN coupon_id IS NULL AND discount <> 0                THEN 'O08_DISC_NO_COUPON'
   WHEN coupon_id IS NOT NULL AND coupon_ok IS NULL        THEN 'O09_COUPON_MISSING'
   WHEN discount < 0 OR discount > total_n                 THEN 'O14_DISC_GT_TOTAL'
 END;
-- 쿠폰 정책 위반은 이관하되 검토 목록에 올림 (거래·결제는 이미 일어난 사실)
UPDATE mig.order_stage SET flag_rule = 'O10_COUPON_RULE'
 WHERE hold_rule IS NULL AND coupon_ok IS NOT NULL AND (
          ordered_at::date NOT BETWEEN start_date AND end_date
       OR total_n < min_order_amount
       OR discount > CASE discount_type WHEN 'RATE' THEN floor(total_n * discount_value / 100.0)
                                        ELSE least(discount_value, total_n) END);

-- 6-4 유효 결제 선택: 승인 + 금액>0 + 허용수단 + 주문시각 이후 + 금액 일치, 가장 이른 1건
UPDATE mig.order_stage os SET pay_id = (
  SELECT p.pay_id FROM mig.pay_stage p
   WHERE p.order_id = os.order_id AND NOT p.is_test AND p.approved AND p.amount > 0
     AND p.method_n IS NOT NULL AND p.paid_at >= os.ordered_at
     AND p.amount = os.total_n - os.discount
   ORDER BY p.paid_at, p.pay_id LIMIT 1)
 WHERE hold_rule IS NULL;

UPDATE mig.order_stage SET
  hold_rule    = CASE WHEN pay_id IS NULL AND status_n IN ('결제완료','배송준비','배송중','배송완료','구매확정','반품')
                      THEN 'O11_NEED_PAYMENT' END,
  final_status = CASE WHEN status_n = '주문접수' AND pay_id IS NOT NULL THEN '결제완료' ELSE status_n END
 WHERE hold_rule IS NULL;

-- 6-5 보류/수정 로그 (주문 단위)
INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT hold_rule, order_id::text,
       format('상태 %s, 총액 %s(재계산 %s), 할인 %s, 쿠폰 %s', status, total_price, total_n, discount, coalesce(coupon_id::text,'-'))
       || CASE WHEN hold_rule = 'O11_NEED_PAYMENT' THEN
            ' / ' || coalesce((
              SELECT CASE WHEN p.amount <= 0 THEN '승인결제 금액 0 이하'
                          WHEN p.method_n IS NULL THEN '승인결제 수단 불허(' || p.pay_method || ')'
                          WHEN p.paid_at < os.ordered_at THEN '승인결제가 주문보다 이름'
                          ELSE format('승인결제 %s원 ≠ 결제해야 할 금액 %s원', p.amount, os.total_n - os.discount) END
                FROM mig.pay_stage p
               WHERE p.order_id = os.order_id AND p.approved AND NOT p.is_test
               ORDER BY p.paid_at LIMIT 1), '승인된 결제 없음')
          ELSE '' END,
       to_jsonb(os) - 'ordered_at' - 'id_cnt' - 'status_n' - 'total_n' - 'n_valid' - 'coupon_ok' - 'discount_type'
         - 'discount_value' - 'min_order_amount' - 'start_date' - 'end_date' - 'hold_rule' - 'flag_rule' - 'pay_id' - 'final_status'
  FROM mig.order_stage os WHERE hold_rule IS NOT NULL;

-- ------------------------------------------------------------
-- 7. 주문 / 주문상품 / 쿠폰 사용 적재
-- ------------------------------------------------------------
-- 7-1 사용 쿠폰 → 발급 쿠폰 연결 (같은 회원·쿠폰의 미사용 발급분 우선, 없으면 발급 이력 복원)
CREATE TABLE mig.coupon_use AS
SELECT os.order_id, os.member_id, os.coupon_ok AS coupon_id, os.ordered_at,
       row_number() OVER (PARTITION BY os.member_id, os.coupon_ok ORDER BY os.ordered_at, os.order_id) AS use_seq
  FROM mig.order_stage os
 WHERE os.hold_rule IS NULL AND os.coupon_ok IS NOT NULL;
ALTER TABLE mig.coupon_use ADD COLUMN member_coupon_id BIGINT;

UPDATE mig.coupon_use u SET member_coupon_id = mc.member_coupon_id
  FROM member_coupon mc
 WHERE mc.member_id = u.member_id AND mc.coupon_id = u.coupon_id AND u.use_seq = 1;

WITH ins AS (
  INSERT INTO member_coupon (member_id, coupon_id, issued_at)
  SELECT member_id, coupon_id, least(ordered_at, (SELECT joined_at FROM member m WHERE m.member_id = u.member_id) + interval '0 sec')
    FROM mig.coupon_use u WHERE member_coupon_id IS NULL
   ORDER BY order_id
  RETURNING member_coupon_id, member_id, coupon_id, issued_at
)
UPDATE mig.coupon_use u SET member_coupon_id = x.member_coupon_id
  FROM (SELECT ins.*, row_number() OVER (PARTITION BY member_id, coupon_id ORDER BY member_coupon_id) rn FROM ins) x
  JOIN (SELECT order_id, member_id, coupon_id,
               row_number() OVER (PARTITION BY member_id, coupon_id ORDER BY order_id) rn
          FROM mig.coupon_use WHERE member_coupon_id IS NULL) y
    ON y.member_id = x.member_id AND y.coupon_id = x.coupon_id AND y.rn = x.rn
 WHERE u.order_id = y.order_id;

-- 발급일은 가입일 이후여야 의미가 있으므로 주문시각으로 맞춤
UPDATE member_coupon mc SET issued_at = u.ordered_at
  FROM mig.coupon_use u
 WHERE u.member_coupon_id = mc.member_coupon_id AND mc.issued_at > u.ordered_at;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'MC03_FROM_ORDER', order_id::text, format('회원 %s 쿠폰 %s 발급 이력 복원', member_id, coupon_id)
  FROM mig.coupon_use u
 WHERE NOT EXISTS (SELECT 1 FROM mig.coupon_list_stage s
                    WHERE s.member_id = u.member_id AND s.legacy_coupon_id = u.coupon_id)
    OR use_seq > 1;

-- 7-2 주문 헤더 (배송 수령인은 배송 테이블 값 우선)
INSERT INTO orders (order_id, member_id, ordered_at, status, total_amount, discount_amount,
                    member_coupon_id, receiver_name, receiver_phone, ship_address)
SELECT os.order_id, os.member_id, os.ordered_at, os.final_status, os.total_n, os.discount,
       u.member_coupon_id,
       coalesce((SELECT d.receiver FROM techmarket.delivery d WHERE d.order_id = os.order_id
                  ORDER BY d.delivery_id LIMIT 1), os.member_name),
       mig.to_phone(os.member_phone), os.ship_address
  FROM mig.order_stage os
  LEFT JOIN mig.coupon_use u USING (order_id)
 WHERE os.hold_rule IS NULL
 ORDER BY os.order_id;

UPDATE order_status_history h SET memo = '이관: 기존 DB 최종 상태(중간 이력 없음)'
 WHERE h.order_id IN (SELECT order_id FROM orders);

-- 7-3 주문상품
INSERT INTO order_item (order_item_id, order_id, product_id, product_name, unit_price, qty)
SELECT l.detail_id, l.order_id, l.product_id, l.product_name, l.price, l.qty
  FROM mig.line_stage l JOIN orders o USING (order_id)
 WHERE l.valid
 ORDER BY l.detail_id;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT 'O03_LINE_QTY', l.detail_id::text, format('주문 %s 수량 %s', l.order_id, l.qty), to_jsonb(d)
  FROM mig.line_stage l JOIN techmarket.order_detail d USING (detail_id) WHERE NOT l.valid
UNION ALL
SELECT 'O04_LINE_SUBTOTAL', detail_id::text, format('소계 %s → %s', subtotal, price * qty), NULL
  FROM mig.line_stage WHERE valid AND subtotal <> price * qty;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'O06_TOTAL', order_id::text, format('%s → %s', total_price, total_n)
  FROM mig.order_stage WHERE hold_rule IS NULL AND total_price <> total_n
UNION ALL
SELECT 'O07_STATUS', order_id::text, status || ' → ' || final_status
  FROM mig.order_stage WHERE hold_rule IS NULL AND status <> final_status AND status_n = final_status
UNION ALL
SELECT 'O12_PROMOTE_PAID', order_id::text, status || ' → 결제완료'
  FROM mig.order_stage WHERE hold_rule IS NULL AND status_n <> final_status;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'O10_COUPON_RULE', os.order_id::text,
       format('쿠폰 %s(%s %s, 최소 %s, %s~%s) / 주문 %s, 총액 %s, 할인 %s', os.coupon_ok, os.discount_type, os.discount_value,
              os.min_order_amount, os.start_date, os.end_date, os.ordered_at::date, os.total_n, os.discount)
  FROM mig.order_stage os JOIN orders o USING (order_id)
 WHERE os.flag_rule = 'O10_COUPON_RULE';

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'O13_SHIP_ADDR', d.order_id::text, format('배송테이블 "%s" ↔ 주문 "%s" → 주문 배송지 채택', d.address, o.ship_address)
  FROM techmarket.delivery d JOIN orders o USING (order_id)
 WHERE d.address <> o.ship_address;

-- ------------------------------------------------------------
-- 8. 결제 / 환불
-- ------------------------------------------------------------
INSERT INTO payment (payment_id, order_id, method_code, amount, paid_at, card_last4)
SELECT p.pay_id, p.order_id, p.method_n, p.amount, p.paid_at, right(regexp_replace(p.card_no, '\D', '', 'g'), 4)
  FROM mig.order_stage os
  JOIN mig.pay_stage p ON p.pay_id = os.pay_id AND p.order_id = os.order_id AND NOT p.is_test
 WHERE os.hold_rule IS NULL AND os.pay_id IS NOT NULL
 ORDER BY p.pay_id;

-- 취소/반품 주문 → 전액 환불 (환불일 미상: 취소=결제시각, 반품=도착일과 결제시각 중 늦은 날)
INSERT INTO payment_refund (payment_id, amount, refund_type, refunded_at, memo)
SELECT p.payment_id, p.amount, o.status,
       CASE WHEN o.status = '반품'
            THEN greatest(p.paid_at, (SELECT max(mig.to_ts(d.arrive_date)) FROM techmarket.delivery d WHERE d.order_id = o.order_id))
            ELSE p.paid_at END,
       '이관: 주문상태 기준 전액 환불(환불일 추정)'
  FROM payment p JOIN orders o USING (order_id)
 WHERE o.status IN ('취소','반품');

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT rule_code, pay_id::text, detail, row
  FROM (
    SELECT p.pay_id, to_jsonb(t) AS row,
           CASE WHEN p.is_test                                              THEN 'PY01_TEST'
                WHEN NOT EXISTS (SELECT 1 FROM techmarket.orders o WHERE o.order_id = p.order_id) THEN 'PY02_ORPHAN'
                WHEN NOT p.approved                                         THEN 'PY03_NOT_SUCCESS'
                WHEN os.pay_id = p.pay_id                                   THEN NULL      -- 이관됨
                WHEN os.hold_rule IS NOT NULL                               THEN NULL      -- 주문 보류에 포함
                WHEN p.amount <= 0                                          THEN 'PY04_AMOUNT_LE0'
                WHEN p.method_n IS NULL                                     THEN 'PY05_METHOD'
                WHEN p.paid_at < os.ordered_at                              THEN 'PY06_BEFORE_ORDER'
                WHEN p.amount <> os.total_n - os.discount                   THEN 'PY07_AMOUNT_DIFF'
                ELSE 'PY08_DOUBLE' END AS rule_code,
           format('주문 %s, %s, %s원, %s', p.order_id, p.pay_method, p.amount, p.pay_status) AS detail
      FROM mig.pay_stage p
      JOIN techmarket.payment t ON t.ctid = (SELECT ctid FROM techmarket.payment x
                                              WHERE x.pay_id = p.pay_id AND x.order_id = p.order_id AND x.pay_date = p.pay_date LIMIT 1)
      LEFT JOIN (SELECT DISTINCT ON (order_id) * FROM mig.order_stage ORDER BY order_id, hold_rule NULLS FIRST) os
             ON os.order_id = p.order_id
  ) x
 WHERE rule_code IS NOT NULL;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail)
SELECT 'PY09_CARD_MASK', payment_id::text, '카드번호 → ****' || card_last4 FROM payment WHERE card_last4 IS NOT NULL
UNION ALL
SELECT 'PY10_REFUND', payment_id::text, refund_type || ' ' || amount || '원' FROM payment_refund;

-- ------------------------------------------------------------
-- 9. 배송
-- ------------------------------------------------------------
CREATE TABLE mig.deliv_stage AS
SELECT d.*,
       CASE WHEN courier IN ('CJ','CJ대한통운') THEN 1 WHEN courier = '한진택배' THEN 2
            WHEN courier = '롯데택배' THEN 3 WHEN courier = '로젠' THEN 4
            WHEN courier = '우체국' THEN 5 WHEN courier = '쿠팡' THEN 6 END AS courier_id,
       mig.to_ts(ship_date)::date   AS shipped_at,
       mig.to_ts(arrive_date)::date AS delivered_at,
       row_number() OVER (PARTITION BY order_id ORDER BY delivery_id) AS order_seq
  FROM techmarket.delivery d;
ALTER TABLE mig.deliv_stage ADD COLUMN rule_code VARCHAR(30);

UPDATE mig.deliv_stage d SET rule_code = CASE
   WHEN NOT EXISTS (SELECT 1 FROM techmarket.orders o WHERE o.order_id = d.order_id) THEN 'D01_ORPHAN'
   WHEN NOT EXISTS (SELECT 1 FROM payment p WHERE p.order_id = d.order_id)          THEN 'D02_UNPAID'
   WHEN d.order_seq > 1                                                             THEN 'D03_MULTI'
   WHEN d.shipped_at < (SELECT paid_at::date FROM payment p WHERE p.order_id = d.order_id) THEN 'D06_SHIP_BEFORE_PAY'
   WHEN d.delivered_at < d.shipped_at                                               THEN 'D07_ARRIVE_BEFORE'
 END;
-- 운송장 중복: 남은 후보 중 택배사·운송장별 첫 건만
UPDATE mig.deliv_stage d SET rule_code = 'D05_TRACKING_DUP'
 WHERE rule_code IS NULL
   AND EXISTS (SELECT 1 FROM mig.deliv_stage e
                WHERE e.rule_code IS NULL AND e.courier_id = d.courier_id
                  AND e.tracking_no = d.tracking_no AND e.delivery_id < d.delivery_id);

INSERT INTO delivery (delivery_id, order_id, courier_id, tracking_no, shipped_at, delivered_at, is_returned)
SELECT delivery_id, order_id, courier_id, tracking_no, shipped_at, delivered_at, status = '반송'
  FROM mig.deliv_stage WHERE rule_code IS NULL ORDER BY delivery_id;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT d.rule_code, d.delivery_id::text, format('주문 %s, %s %s', d.order_id, d.courier, d.tracking_no), to_jsonb(t)
  FROM mig.deliv_stage d JOIN techmarket.delivery t USING (delivery_id) WHERE d.rule_code IS NOT NULL
UNION ALL
SELECT 'D04_COURIER', d.delivery_id::text, d.courier || ' → ' || c.courier_name, NULL
  FROM mig.deliv_stage d JOIN courier c USING (courier_id)
 WHERE d.rule_code IS NULL AND d.courier <> c.courier_name;

-- ------------------------------------------------------------
-- 10. 리뷰
-- ------------------------------------------------------------
CREATE TABLE mig.review_stage AS
SELECT r.*, row_number() OVER (ORDER BY r.review_id, r.ctid) AS seq,
       count(*) OVER (PARTITION BY r.review_id) AS id_cnt,
       mig.to_ts(r.write_date) AS created_at_n
  FROM techmarket.review r;
ALTER TABLE mig.review_stage ADD COLUMN rule_code VARCHAR(30), ADD COLUMN order_item_id BIGINT;

UPDATE mig.review_stage r SET rule_code = CASE
   WHEN NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = r.member_id)
     OR NOT EXISTS (SELECT 1 FROM product p WHERE p.product_id = r.product_id) THEN 'R03_ORPHAN'
   WHEN r.rating NOT BETWEEN 1 AND 5                                           THEN 'R02_RATING' END;

-- 회원·상품이 같은 배송완료 주문상품에 순서대로 1:1 배정
WITH items AS (
  SELECT oi.order_item_id, o.member_id, oi.product_id,
         row_number() OVER (PARTITION BY o.member_id, oi.product_id ORDER BY o.ordered_at, oi.order_item_id) AS rn_i
    FROM orders o JOIN order_item oi USING (order_id)
   WHERE o.status IN ('배송완료','구매확정','반품')
), revs AS (
  SELECT r.seq, r.member_id, r.product_id,
         row_number() OVER (PARTITION BY r.member_id, r.product_id ORDER BY r.created_at_n, r.seq) AS rn_r
    FROM mig.review_stage r WHERE r.rule_code IS NULL
)
UPDATE mig.review_stage r SET order_item_id = i.order_item_id
  FROM revs v JOIN items i ON i.member_id = v.member_id AND i.product_id = v.product_id AND i.rn_i = v.rn_r
 WHERE r.seq = v.seq;

UPDATE mig.review_stage r SET rule_code = CASE
   WHEN EXISTS (SELECT 1 FROM orders o JOIN order_item oi USING (order_id)
                 WHERE o.member_id = r.member_id AND oi.product_id = r.product_id
                   AND o.status IN ('배송완료','구매확정','반품')) THEN 'R05_DUPLICATE'
   ELSE 'R04_NOT_PURCHASED' END
 WHERE r.rule_code IS NULL AND r.order_item_id IS NULL;

INSERT INTO review (review_id, order_item_id, rating, content, created_at, is_hidden)
SELECT CASE WHEN r.id_cnt > 1 AND r.seq > (SELECT min(seq) FROM mig.review_stage x WHERE x.review_id = r.review_id)
            THEN 100000 + r.seq ELSE r.review_id END,
       r.order_item_id, r.rating, r.content, r.created_at_n,
       m.status <> 'ACTIVE'
  FROM mig.review_stage r JOIN member m USING (member_id)
 WHERE r.rule_code IS NULL
 ORDER BY r.seq;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT r.rule_code, r.review_id::text, format('회원 %s 상품 %s 평점 %s', r.member_id, r.product_id, r.rating),
       to_jsonb(r) - 'seq' - 'id_cnt' - 'created_at_n' - 'rule_code' - 'order_item_id'
  FROM mig.review_stage r WHERE r.rule_code IS NOT NULL
UNION ALL
SELECT 'R01_DUP_ID', review_id::text, '→ 새 review_id ' || (100000 + seq), NULL
  FROM mig.review_stage r
 WHERE id_cnt > 1 AND rule_code IS NULL AND seq > (SELECT min(seq) FROM mig.review_stage x WHERE x.review_id = r.review_id)
UNION ALL
SELECT 'R06_WITHDRAWN', rv.review_id::text, '탈퇴/잠금 회원 리뷰 숨김', NULL
  FROM review rv WHERE rv.is_hidden;

-- ------------------------------------------------------------
-- 11. 장바구니
-- ------------------------------------------------------------
CREATE TABLE mig.cart_stage AS
SELECT c.*, mig.to_ts(add_date) AS added_at_n,
       CASE WHEN NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = c.member_id)
              OR NOT EXISTS (SELECT 1 FROM product p WHERE p.product_id = c.product_id) THEN 'CT01_ORPHAN'
            WHEN c.qty < 1 THEN 'CT02_QTY'
            WHEN (SELECT status FROM member m WHERE m.member_id = c.member_id) <> 'ACTIVE' THEN 'CT03_INACTIVE'
       END AS rule_code
  FROM techmarket.cart c;

INSERT INTO cart_item (member_id, product_id, qty, added_at, updated_at)
SELECT member_id, product_id, sum(qty), min(added_at_n), max(added_at_n)
  FROM mig.cart_stage WHERE rule_code IS NULL
 GROUP BY member_id, product_id;

INSERT INTO mig.issue_log (rule_code, legacy_key, detail, legacy_row)
SELECT rule_code, member_id || '/' || product_id, format('수량 %s, %s', qty, add_date), to_jsonb(c) - 'added_at_n' - 'rule_code'
  FROM mig.cart_stage c WHERE rule_code IS NOT NULL
UNION ALL
SELECT 'CT04_MERGE', member_id || '/' || product_id, count(*) || '행 → 1행, 수량 합 ' || sum(qty), NULL
  FROM mig.cart_stage WHERE rule_code IS NULL GROUP BY member_id, product_id HAVING count(*) > 1;

-- ------------------------------------------------------------
-- 12. 시퀀스 재설정
-- ------------------------------------------------------------
DO $$
DECLARE r RECORD; mx BIGINT;
BEGIN
  FOR r IN SELECT table_name, column_name FROM information_schema.columns
            WHERE table_schema = 'shop' AND is_identity = 'YES' AND identity_generation = 'BY DEFAULT' LOOP
    EXECUTE format('SELECT coalesce(max(%I), 0) FROM shop.%I', r.column_name, r.table_name) INTO mx;
    EXECUTE format('SELECT setval(pg_get_serial_sequence(%L, %L), %s)', 'shop.' || r.table_name, r.column_name, greatest(mx, 1));
  END LOOP;
END $$;

COMMIT;

-- 처리 결과 요약
SELECT r.entity, r.action, r.rule_code, count(l.issue_id) AS cnt
  FROM mig.rule r LEFT JOIN mig.issue_log l USING (rule_code)
 GROUP BY r.entity, r.action, r.rule_code
 ORDER BY r.rule_code;
