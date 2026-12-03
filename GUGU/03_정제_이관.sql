-- ============================================================
-- 03_정제_이관.sql : techmarket(AS-IS) → tm_new(TO-BE) 데이터 정제·이관
-- 선행: 00_공통함수.sql, TO-BE 스키마(02_ERD_비교.md 의 TO-BE ERD 기준)가 tm_new 에 생성되어 있을 것
--
-- 원칙
--   1) 원본 techmarket 스키마는 수정하지 않는다 → 읽기 전용 아카이브(법정 보관기간 동안 보존)
--   2) 모든 조치는 tm_new.migration_log 에 행 단위로 남긴다
--        DELETE : 새 스키마로 옮기지 않고 폐기 (테스트 데이터, 고아 데이터, 결제 미완료 시도 등)
--        FIX    : 근거가 분명한 규칙으로 값을 고쳐서 이관
--        HOLD   : 옳은 값을 데이터만으로 판단할 수 없음 → 이관 보류, 원본에 남겨 운영/정산팀 확인
--   3) rule_code 는 01_문제점_보고서.md 의 문제 번호(P01~P60)
--   4) 전체를 한 트랜잭션으로 실행 → 중간 실패 시 전부 롤백
-- ============================================================
BEGIN;
SET search_path TO tm_new, public;

-- ------------------------------------------------------------
-- STEP 0. 기준(코드) 데이터
-- ------------------------------------------------------------
INSERT INTO tm_new.grade_policy (grade_code, min_amount, sort_order) VALUES
  ('BRONZE', 0, 1), ('SILVER', 1000000, 2), ('GOLD', 5000000, 3), ('VIP', 10000000, 4);

INSERT INTO tm_new.courier (courier_code, courier_name) VALUES
  ('CJ', 'CJ대한통운'), ('HANJIN', '한진택배'), ('LOTTE', '롯데택배'),
  ('LOGEN', '로젠택배'), ('EPOST', '우체국택배'), ('COUPANG', '쿠팡로지스틱스');

-- ------------------------------------------------------------
-- STEP 1. 카테고리 (31행: 수작업 판단이 필요한 마스터 데이터라 규칙을 명시적으로 적는다)
--   - cat_id 3 이 두 번 존재(P10) → '노트북(중복ID)' 행 삭제, 그 행의 부모(2=디지털)를 3번에 채택
--   - 3 ↔ 29 순환참조(P11) → 3의 부모를 2로 고치고, 29('노트북 ')는 3으로 병합
--   - 27 '가전' = 1 '가전', 28 '디지털기기' = 2 '디지털' 중복(P13) → 병합
--   - 30 '기타' 부모 99 없음(P12) → 대분류로 승격
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_category_map AS
SELECT cat_id AS old_id,
       CASE cat_id WHEN 27 THEN 1 WHEN 28 THEN 2 WHEN 29 THEN 3 ELSE cat_id END AS new_id
FROM techmarket.category
WHERE cat_name NOT LIKE '%(중복ID)%';

INSERT INTO tm_new.category (category_id, parent_id, category_name, depth, is_active)
SELECT c.cat_id,
       CASE WHEN c.cat_id = 3 THEN 2 WHEN c.cat_id = 30 THEN NULL ELSE c.parent_id END,
       TRIM(c.cat_name),
       CASE WHEN c.parent_id IS NULL OR c.cat_id = 30 THEN 1 ELSE 2 END,
       CASE WHEN UPPER(c.use_yn) IN ('Y', '1') THEN TRUE ELSE FALSE END
FROM techmarket.category c
WHERE c.cat_id NOT IN (27, 28, 29) AND c.cat_name NOT LIKE '%(중복ID)%'
ORDER BY CASE WHEN c.parent_id IS NULL OR c.cat_id IN (3, 30) THEN 0 ELSE 1 END, c.cat_id;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason) VALUES
  ('category', '3(노트북(중복ID))', 'DELETE', 'P10', 'cat_id 중복 행 삭제 (부모=2 정보는 3번 행에 반영)'),
  ('category', '3',  'FIX', 'P11', '부모 29 → 2 (3↔29 순환참조 해소)'),
  ('category', '29', 'FIX', 'P11', '''노트북 ''(공백) = 3 노트북 → 3으로 병합'),
  ('category', '27', 'FIX', 'P13', '가전 중복 → 1로 병합'),
  ('category', '28', 'FIX', 'P13', '디지털기기 = 디지털 → 2로 병합'),
  ('category', '30', 'FIX', 'P12', '존재하지 않는 부모 99 → 대분류로 승격'),
  ('category', '*',  'FIX', 'P14', 'use_yn(1/Y/y/N) → is_active BOOLEAN');

-- ------------------------------------------------------------
-- STEP 2. 판매자 (P21: '테크샵'/'테크샵 ', '디지털몰'/'디지털 몰' → 공백 제거 키로 하나의 업체)
-- ------------------------------------------------------------
INSERT INTO tm_new.seller (seller_id, seller_name, name_key)
SELECT ROW_NUMBER() OVER (ORDER BY k), k, k
FROM (SELECT DISTINCT REPLACE(TRIM(seller_name), ' ', '') AS k FROM techmarket.product) t;

-- 주문상세에만 남은 상품(P35)의 판매자를 담을 '미확인' 업체
INSERT INTO tm_new.seller (seller_id, seller_name, name_key)
SELECT MAX(seller_id) + 1, '미확인 판매자(이관)', '미확인판매자(이관)' FROM tm_new.seller;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P21', '판매자명 ''' || seller_name || ''' → 업체 마스터로 통합'
FROM techmarket.product WHERE seller_name <> REPLACE(TRIM(seller_name), ' ', '');

-- ------------------------------------------------------------
-- STEP 3. 상품
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_product AS
SELECT p.product_id,
       TRIM(p.product_name) AS product_name,
       p.cat_id AS raw_cat_id,
       m.new_id AS mapped_cat_id,
       -- P15/P16: category 텍스트가 실제 소분류명이면 텍스트 우선(상품명과 일치함을 확인),
       --          'PC'·'옷'·'책'·'전자'처럼 없는 이름이면 cat_id 사용
       COALESCE((SELECT c.category_id FROM tm_new.category c
                 WHERE c.category_name = TRIM(p.category) AND c.depth = 2),
                m.new_id) AS category_id,
       s.seller_id,
       tm_parse_int(p.price) AS list_price,
       p.sale_price AS raw_sale_price,
       p.stock AS raw_stock,
       p.status AS raw_status,
       tm_parse_ts(p.reg_date) AS registered_at
FROM techmarket.product p
LEFT JOIN tm_new.stg_category_map m ON m.old_id = p.cat_id
JOIN tm_new.seller s ON s.name_key = REPLACE(TRIM(p.seller_name), ' ', '');

INSERT INTO tm_new.product (product_id, category_id, seller_id, product_name, list_price, sale_price, stock, status, registered_at)
SELECT product_id, category_id, seller_id, product_name, list_price,
       CASE WHEN raw_sale_price IS NULL OR raw_sale_price <= 0 OR raw_sale_price > list_price
            THEN list_price ELSE raw_sale_price END,                                     -- P18
       CASE WHEN raw_stock < 0 THEN 0 ELSE raw_stock END,                                -- P19
       CASE WHEN raw_status IN ('중지', '판매중지') THEN 'STOPPED'
            WHEN raw_stock <= 0 THEN 'SOLD_OUT'                                          -- 재고 0 = 자동 품절
            WHEN raw_status IN ('품절', 'soldout') THEN 'SOLD_OUT'
            ELSE 'ON_SALE' END,                                                          -- '판매중','SALE','1'
       registered_at
FROM tm_new.stg_product
WHERE category_id IS NOT NULL;

-- P35: 주문상세에는 있으나 상품 마스터에서 사라진 상품(301~400, '알수없는상품')
--   원본 주문총액에 정상 포함된 실제 구매 품목 → 주문·결제 기록 보존을 위해 '판매중지' 상품으로 복원
INSERT INTO tm_new.product (product_id, category_id, seller_id, product_name, list_price, sale_price, stock, status, registered_at)
SELECT d.product_id,
       30,                                                                               -- '기타'
       (SELECT seller_id FROM tm_new.seller WHERE name_key = '미확인판매자(이관)'),
       MIN(TRIM(d.product_name)), MAX(d.price), MAX(d.price), 0, 'STOPPED', NULL
FROM techmarket.order_detail d
WHERE d.product_id NOT IN (SELECT product_id FROM techmarket.product)
GROUP BY d.product_id;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P35', '주문상세에만 남은 상품 → 판매중지 상품으로 복원(카테고리 기타, 판매자 미확인)'
FROM tm_new.product WHERE seller_id = (SELECT seller_id FROM tm_new.seller WHERE name_key = '미확인판매자(이관)')
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'HOLD', 'P15', '카테고리를 결정할 수 없음'
FROM tm_new.stg_product WHERE category_id IS NULL
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P15', '없는 cat_id ' || CAST(raw_cat_id AS TEXT) || ' → category 텍스트로 소분류 지정'
FROM tm_new.stg_product WHERE category_id IS NOT NULL AND raw_cat_id NOT IN (SELECT cat_id FROM techmarket.category)
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P16', 'cat_id ' || CAST(raw_cat_id AS TEXT) || ' 와 category 텍스트 불일치 → 텍스트의 소분류 ' || CAST(category_id AS TEXT)
FROM tm_new.stg_product WHERE mapped_cat_id IS NOT NULL AND category_id <> mapped_cat_id
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P18', '판매가 ' || CAST(raw_sale_price AS TEXT) || ' 이(가) 0 이하이거나 정가 초과 → 판매가 = 정가'
FROM tm_new.stg_product WHERE raw_sale_price IS NULL OR raw_sale_price <= 0 OR raw_sale_price > list_price
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P19', '재고 ' || CAST(raw_stock AS TEXT) || ' → 0, 품절 처리 (재고 실사 필요)'
FROM tm_new.stg_product WHERE raw_stock < 0
UNION ALL
SELECT 'product', CAST(product_id AS TEXT), 'FIX', 'P20', '상태 ''1''(의미 불명) → 재고 기준으로 판매중/품절'
FROM tm_new.stg_product WHERE raw_status = '1'
UNION ALL
SELECT 'product', '*', 'FIX', 'P17', '정가 문자열(콤마·원) → 정수 변환 ' || CAST(COUNT(*) AS TEXT) || '건'
FROM techmarket.product WHERE CAST(tm_parse_int(price) AS TEXT) <> price;

-- ------------------------------------------------------------
-- STEP 4. 회원
--   이메일 중복(P01): 같은 이메일 중 '탈퇴 아님 → 회원번호 작은 순' 1명만 로그인 계정으로 유지.
--   나머지는 다른 사람일 수 있으므로(이름이 다름) 주문 기록 보존을 위해 이관하되 LOCKED + 이메일 치환.
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_member AS
SELECT x.*,
       ROW_NUMBER() OVER (PARTITION BY email_fixed ORDER BY is_withdrawn, member_id) AS email_rank
FROM (
  SELECT m.*,
         CASE WHEN m.email LIKE '%@%' THEN LOWER(TRIM(m.email))                          -- P02: '@' 누락 복원
              WHEN m.email LIKE '%kakao.com' THEN LOWER(SUBSTR(TRIM(m.email), 1, LENGTH(TRIM(m.email)) - 9)) || '@kakao.com'
              WHEN m.email LIKE '%naver.com' THEN LOWER(SUBSTR(TRIM(m.email), 1, LENGTH(TRIM(m.email)) - 9)) || '@naver.com'
              WHEN m.email LIKE '%gmail.com' THEN LOWER(SUBSTR(TRIM(m.email), 1, LENGTH(TRIM(m.email)) - 9)) || '@gmail.com'
              WHEN m.email LIKE '%daum.net'  THEN LOWER(SUBSTR(TRIM(m.email), 1, LENGTH(TRIM(m.email)) - 8)) || '@daum.net'
         END AS email_fixed,
         CASE WHEN UPPER(COALESCE(m.is_deleted, 'N')) IN ('Y', '1') THEN 1 ELSE 0 END AS is_withdrawn,
         tm_parse_int(m.point) AS point_num
  FROM techmarket.member m
) x;

INSERT INTO tm_new.member (member_id, email, password_hash, name, phone, birth_date, address,
                           grade_code, point_balance, status, joined_at, withdrawn_at)
SELECT member_id,
       CASE WHEN email_rank = 1 THEN email_fixed ELSE 'dup' || CAST(member_id AS TEXT) || '+' || email_fixed END,
       tm_hash_pw(password),                                                             -- P03
       TRIM(name),
       SUBSTR('0' || CAST(phone AS TEXT), 1, 3) || '-' || SUBSTR('0' || CAST(phone AS TEXT), 4, 4)
         || '-' || SUBSTR('0' || CAST(phone AS TEXT), 8, 4),                             -- P08
       tm_parse_date(birth),                                                             -- P09 ('미입력' → NULL)
       TRIM(address),
       CASE WHEN UPPER(TRIM(grade)) = 'VIP' THEN 'VIP'
            WHEN UPPER(TRIM(grade)) IN ('GOLD', '골드') THEN 'GOLD'
            WHEN UPPER(TRIM(grade)) IN ('SILVER', '실버') THEN 'SILVER'
            ELSE 'BRONZE' END,                                                           -- P04 (NULL·''·'일반' → BRONZE)
       CASE WHEN point_num IS NULL OR point_num < 0 THEN 0 ELSE point_num END,           -- P05
       CASE WHEN email_rank > 1 THEN 'LOCKED' WHEN is_withdrawn = 1 THEN 'WITHDRAWN' ELSE 'ACTIVE' END,
       tm_parse_ts(join_date),
       NULL                                                                              -- 원본에 탈퇴일 없음
FROM tm_new.stg_member;

-- 포인트는 잔액만 있던 구조 → 적립/사용 추적을 위해 기초잔액을 이력 1건으로 기록
INSERT INTO tm_new.point_history (member_id, change_amount, balance_after, reason, order_id, created_at)
SELECT member_id, point_balance, point_balance, '이관 기초잔액', NULL, CURRENT_TIMESTAMP
FROM tm_new.member WHERE point_balance > 0;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'member', CAST(member_id AS TEXT), 'HOLD', 'P01',
       '이메일 ' || email_fixed || ' 중복 → LOCKED(로그인 차단), 본인확인 후 이메일 재등록 필요'
FROM tm_new.stg_member WHERE email_rank > 1
UNION ALL
SELECT 'member', CAST(member_id AS TEXT), 'FIX', 'P02', '이메일 ''' || email || ''' → ''' || email_fixed || ''''
FROM tm_new.stg_member WHERE email NOT LIKE '%@%'
UNION ALL
SELECT 'member', CAST(member_id AS TEXT), 'HOLD', 'P05', '포인트 ' || point || ' (음수) → 0 으로 이관, 차감 원인 확인 필요'
FROM tm_new.stg_member WHERE point_num < 0
UNION ALL
SELECT 'member', CAST(member_id AS TEXT), 'FIX', 'P09', '생년월일 ''' || COALESCE(birth, 'NULL') || ''' 해석 불가 → NULL'
FROM tm_new.stg_member WHERE tm_parse_date(birth) IS NULL
UNION ALL
SELECT 'member', '*', 'FIX', 'P03', '평문 비밀번호 → bcrypt 해시 ' || CAST(COUNT(*) AS TEXT) || '건' FROM tm_new.stg_member
UNION ALL
SELECT 'member', '*', 'FIX', 'P04', '등급 표기(Gold/vip/골드/실버/일반/NULL) → 4종 코드 ' || CAST(COUNT(*) AS TEXT) || '건'
FROM tm_new.stg_member WHERE grade IS NULL OR grade NOT IN ('BRONZE', 'SILVER', 'GOLD', 'VIP')
UNION ALL
SELECT 'member', '*', 'FIX', 'P08', '전화번호 BIGINT → ''010-0000-0000'' 문자열 ' || CAST(COUNT(*) AS TEXT) || '건' FROM tm_new.stg_member;

-- ------------------------------------------------------------
-- STEP 5. 쿠폰
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_coupon AS
SELECT x.*,
       CASE WHEN (discount_type_new = 'RATE' AND discount_rate BETWEEN 1 AND 100)
              OR (discount_type_new = 'AMOUNT' AND discount_rate > 0) THEN 1 ELSE 0 END AS is_valid
FROM (
  SELECT c.*,
         CASE WHEN c.coupon_id = 24 AND c.coupon_name LIKE '%25' THEN 25 ELSE c.coupon_id END AS coupon_id_new, -- P22
         CASE WHEN UPPER(c.discount_type) IN ('%', 'RATE') THEN 'RATE'
              WHEN UPPER(c.discount_type) IN ('AMT', '원') THEN 'AMOUNT' END AS discount_type_new,          -- P23
         tm_parse_date(c.start_date) AS s_date,
         tm_parse_date(c.end_date) AS e_date
  FROM techmarket.coupon c
) x;

INSERT INTO tm_new.coupon (coupon_id, coupon_name, discount_type, discount_value, min_order_amount, start_date, end_date)
SELECT coupon_id_new, TRIM(coupon_name), discount_type_new, discount_rate, COALESCE(min_order, 0),
       CASE WHEN s_date > e_date THEN e_date ELSE s_date END,                           -- P24: 시작/종료 뒤바뀜
       CASE WHEN s_date > e_date THEN s_date ELSE e_date END
FROM tm_new.stg_coupon WHERE is_valid = 1;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'coupon', CAST(coupon_id AS TEXT), 'FIX', 'P22', '중복 coupon_id 24 → 쿠폰명 번호에 맞춰 25'
FROM tm_new.stg_coupon WHERE coupon_id_new <> coupon_id
UNION ALL
SELECT 'coupon', CAST(coupon_id AS TEXT), 'HOLD', 'P23', '정률 ' || CAST(discount_rate AS TEXT) || '% (1~100 위반) → 이관 보류, 사용 주문은 쿠폰 연결 해제'
FROM tm_new.stg_coupon WHERE is_valid = 0
UNION ALL
SELECT 'coupon', CAST(coupon_id AS TEXT), 'FIX', 'P24', '시작일 > 종료일 → 두 값을 맞바꿈'
FROM tm_new.stg_coupon WHERE is_valid = 1 AND s_date > e_date
UNION ALL
SELECT 'coupon', CAST(coupon_id AS TEXT), 'FIX', 'P25', '최소주문금액 NULL → 0'
FROM tm_new.stg_coupon WHERE is_valid = 1 AND min_order IS NULL;

-- ------------------------------------------------------------
-- STEP 6. 주문 (판단용 스테이징)
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_order AS
SELECT o.*,
       tm_parse_ts(o.order_date) AS ordered_at,
       CASE WHEN o.status = '주문완료' THEN '주문접수'
            WHEN o.status IN ('결제완료', 'PAID') THEN '결제완료'
            WHEN o.status IN ('배송준비', '3') THEN '배송준비'
            WHEN o.status IN ('배송중', 'SHIPPING') THEN '배송중'
            WHEN o.status IN ('배송완료', '5') THEN '배송완료'
            WHEN o.status = 'DONE' THEN '구매확정'
            WHEN o.status IN ('취소', '반품') THEN o.status END AS status_new,          -- P32
       (SELECT COUNT(*) FROM techmarket.orders x WHERE x.order_id = o.order_id) AS dup_cnt,
       (SELECT SUM(d.price * d.qty) FROM techmarket.order_detail d WHERE d.order_id = o.order_id) AS total_calc,
       (SELECT COUNT(*) FROM techmarket.order_detail d WHERE d.order_id = o.order_id AND d.qty <= 0) AS bad_qty_lines,
       (SELECT COUNT(*) FROM techmarket.order_detail d WHERE d.order_id = o.order_id AND d.qty >= 999) AS outlier_qty_lines,
       (SELECT COUNT(*) FROM techmarket.order_detail d WHERE d.order_id = o.order_id
          AND d.product_id NOT IN (SELECT product_id FROM tm_new.product)) AS unknown_product_lines,
       (SELECT COUNT(*) FROM techmarket.order_detail d1 JOIN techmarket.order_detail d2
          ON d2.order_id = d1.order_id AND d2.product_id = d1.product_id AND d2.price <> d1.price
        WHERE d1.order_id = o.order_id) AS price_conflict_lines,
       CAST(NULL AS VARCHAR(10)) AS hold_code
FROM techmarket.orders o;

UPDATE tm_new.stg_order SET hold_code =
  CASE WHEN dup_cnt > 1 THEN 'P26'                         -- 같은 order_id 두 건: 상세·결제가 어느 주문 것인지 판단 불가
       WHEN member_id IS NULL THEN 'P27a'                  -- 비회원 주문
       WHEN member_id NOT IN (SELECT member_id FROM tm_new.member) THEN 'P27b'
       WHEN unknown_product_lines > 0 THEN 'P35'           -- (STEP 3에서 복원했으므로 0건이어야 함: 안전장치)
       WHEN bad_qty_lines > 0 THEN 'P36'                   -- 수량 0 이하 줄 포함(원본 총액에 음수로 반영됨) → 금액 확정 불가
       WHEN outlier_qty_lines > 0 THEN 'P36b'              -- 수량 999: 분포가 1~4 다음 바로 999(5~998 없음) → 입력 상한값 이상치
       WHEN price_conflict_lines > 0 THEN 'P37c'           -- 같은 상품이 다른 단가로 두 줄 → 단가 확정 불가
       WHEN total_calc IS NULL OR total_calc <= 0 THEN 'P28'
       WHEN discount < 0 THEN 'P29b'
       WHEN discount >= total_calc THEN 'P29a'             -- 결제금액이 0 이하가 됨
  END;

-- 쿠폰 사용 판단: ① 이관된 쿠폰인가 ② 사용기간·최소주문금액을 지켰나 ③ (회원,쿠폰)별 첫 사용인가(발급 1장 = 주문 1건)
CREATE TABLE tm_new.stg_order_coupon AS
SELECT x.*,
       ROW_NUMBER() OVER (PARTITION BY member_id, coupon_id, coupon_exists * cond_ok
                          ORDER BY ordered_at, order_id) AS use_seq
FROM (
  SELECT o.order_id, o.member_id, o.coupon_id, o.ordered_at, o.total_calc,
         CASE WHEN c.coupon_id IS NOT NULL THEN 1 ELSE 0 END AS coupon_exists,
         CASE WHEN tm_parse_date(o.order_date) BETWEEN c.start_date AND c.end_date
               AND o.total_calc >= c.min_order_amount THEN 1 ELSE 0 END AS cond_ok
  FROM tm_new.stg_order o
  LEFT JOIN tm_new.coupon c ON c.coupon_id = o.coupon_id
  WHERE o.hold_code IS NULL AND o.coupon_id IS NOT NULL
) x;

-- 회원별 쿠폰 발급: 콤마 목록(P06) + 목록엔 없지만 실제 사용된 쿠폰
CREATE TABLE tm_new.stg_issue AS
SELECT member_id, coupon_id, MIN(src) AS src
FROM (
  SELECT m.member_id, c.coupon_id, 'LIST' AS src
  FROM techmarket.member m JOIN tm_new.coupon c
    ON ',' || REPLACE(m.coupon_list, ' ', '') || ',' LIKE '%,' || CAST(c.coupon_id AS TEXT) || ',%'
  WHERE m.member_id IN (SELECT member_id FROM tm_new.member)
  UNION ALL
  SELECT member_id, coupon_id, 'ORDER' FROM tm_new.stg_order_coupon WHERE coupon_exists = 1 AND cond_ok = 1 AND use_seq = 1
) t
GROUP BY member_id, coupon_id;

INSERT INTO tm_new.member_coupon (member_coupon_id, member_id, coupon_id, issued_at, used_at)
SELECT ROW_NUMBER() OVER (ORDER BY member_id, coupon_id), member_id, coupon_id, NULL, NULL
FROM tm_new.stg_issue;

INSERT INTO tm_new.orders (order_id, member_id, ordered_at, status, total_amount, discount_amount,
                           member_coupon_id, receiver_name, receiver_phone, ship_address)
SELECT o.order_id, o.member_id, o.ordered_at, o.status_new, o.total_calc, o.discount,
       mc.member_coupon_id,
       TRIM(o.member_name),
       CASE WHEN LENGTH(REPLACE(o.member_phone, '-', '')) = 10
            THEN '0' || REPLACE(o.member_phone, '-', '') ELSE REPLACE(o.member_phone, '-', '') END,
       TRIM(o.ship_address)
FROM tm_new.stg_order o
LEFT JOIN tm_new.stg_order_coupon oc ON oc.order_id = o.order_id AND oc.coupon_exists = 1 AND oc.cond_ok = 1 AND oc.use_seq = 1
LEFT JOIN tm_new.member_coupon mc ON mc.member_id = oc.member_id AND mc.coupon_id = oc.coupon_id
WHERE o.hold_code IS NULL;

-- 전화번호 표기 통일 (010-0000-0000)
UPDATE tm_new.orders
SET receiver_phone = SUBSTR(receiver_phone, 1, 3) || '-' || SUBSTR(receiver_phone, 4, 4) || '-' || SUBSTR(receiver_phone, 8, 4)
WHERE LENGTH(receiver_phone) = 11;

UPDATE tm_new.member_coupon
SET used_at = (SELECT o.ordered_at FROM tm_new.orders o WHERE o.member_coupon_id = tm_new.member_coupon.member_coupon_id)
WHERE member_coupon_id IN (SELECT member_coupon_id FROM tm_new.orders WHERE member_coupon_id IS NOT NULL);

INSERT INTO tm_new.order_item (order_item_id, order_id, product_id, product_name, unit_price, qty)
SELECT MIN(d.detail_id), d.order_id, d.product_id, MIN(TRIM(d.product_name)), MIN(d.price), SUM(d.qty)
FROM techmarket.order_detail d
WHERE d.order_id IN (SELECT order_id FROM tm_new.orders)
GROUP BY d.order_id, d.product_id;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'orders', CAST(order_id AS TEXT), 'HOLD', hold_code,
       CASE hold_code WHEN 'P26'  THEN 'order_id 중복 → 상세/결제 귀속 판단 불가'
                      WHEN 'P27a' THEN '회원번호 없음(비회원 주문)'
                      WHEN 'P27b' THEN '존재하지 않는 회원 ' || CAST(member_id AS TEXT)
                      WHEN 'P35'  THEN '존재하지 않는 상품(알수없는상품) 포함'
                      WHEN 'P36'  THEN '수량 0 이하 상세 포함'
                      WHEN 'P37c' THEN '같은 상품이 다른 단가로 두 줄'
                      WHEN 'P36b' THEN '수량 999 이상치 상세 포함(실수량 확인 필요)'
                      WHEN 'P28'  THEN '상세 합계 0 이하'
                      WHEN 'P29b' THEN '할인액 음수'
                      WHEN 'P29a' THEN '할인액 ' || CAST(discount AS TEXT) || ' ≥ 주문총액 ' || CAST(total_calc AS TEXT) END
FROM tm_new.stg_order WHERE hold_code IS NOT NULL
UNION ALL
SELECT 'orders', CAST(order_id AS TEXT), 'FIX', 'P28',
       '총액 ' || CAST(total_price AS TEXT) || ' → 상세 합계 ' || CAST(total_calc AS TEXT)
FROM tm_new.stg_order WHERE hold_code IS NULL AND total_price <> total_calc
UNION ALL
SELECT 'orders', CAST(order_id AS TEXT), 'FIX', 'P30a', '존재하지 않거나 보류된 쿠폰 ' || CAST(coupon_id AS TEXT) || ' → 쿠폰 연결 해제(할인액 유지)'
FROM tm_new.stg_order_coupon WHERE coupon_exists = 0
UNION ALL
SELECT 'orders', CAST(order_id AS TEXT), 'HOLD', 'P31', '쿠폰 ' || CAST(coupon_id AS TEXT) || ' 재사용(' || CAST(use_seq AS TEXT) || '번째) → 쿠폰 연결 해제, 부당 할인 여부 확인'
FROM tm_new.stg_order_coupon WHERE coupon_exists = 1 AND cond_ok = 1 AND use_seq > 1
UNION ALL
SELECT 'orders', CAST(order_id AS TEXT), 'HOLD', 'P61', '쿠폰 ' || CAST(coupon_id AS TEXT) || ' 사용조건(기간·최소주문금액) 위반 → 쿠폰 연결 보류(할인액 유지), 부당 할인 확인'
FROM tm_new.stg_order_coupon WHERE coupon_exists = 1 AND cond_ok = 0
UNION ALL
SELECT 'orders', '*', 'FIX', 'P32', '주문상태 12종 표기 → 8종 코드 (3→배송준비, 5→배송완료, DONE→구매확정, 주문완료→주문접수)'
UNION ALL
SELECT 'order_detail', CAST(MIN(detail_id) AS TEXT), 'FIX', 'P37b', '같은 주문의 같은 상품 ' || CAST(COUNT(*) AS TEXT) || '줄 → 1줄로 합침(수량 합산)'
FROM techmarket.order_detail WHERE order_id IN (SELECT order_id FROM tm_new.orders)
GROUP BY order_id, product_id HAVING COUNT(*) > 1
UNION ALL
SELECT 'order_detail', CAST(detail_id AS TEXT), 'DELETE', 'P34', '주문 없는 상세(고아 데이터)'
FROM techmarket.order_detail d WHERE NOT EXISTS (SELECT 1 FROM techmarket.orders o WHERE o.order_id = d.order_id)
UNION ALL
SELECT 'order_detail', '*', 'FIX', 'P37', 'subtotal 컬럼 폐지 → line_amount = unit_price × qty 계산 컬럼 (오류 ' || CAST(COUNT(*) AS TEXT) || '건 해소)'
FROM techmarket.order_detail WHERE subtotal <> price * qty;

-- ------------------------------------------------------------
-- STEP 7. 결제 (주문 1건 = 결제 1건)
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_payment AS
SELECT p.*,
       CASE WHEN p.pay_status IN ('완료', 'SUCCESS', 'Y') THEN 'PAID'
            WHEN p.pay_status = '취소' THEN 'CANCELLED' ELSE 'ATTEMPT' END AS status_new,
       CASE WHEN UPPER(p.pay_method) IN ('CARD', '카드') THEN 'CARD'
            WHEN p.pay_method IN ('계좌이체', '무통장') THEN 'BANK_TRANSFER'
            WHEN UPPER(p.pay_method) IN ('KAKAOPAY', '카카오페이') THEN 'KAKAOPAY'
            WHEN p.pay_method = '네이버페이' THEN 'NAVERPAY'
            WHEN p.pay_method = '토스' THEN 'TOSS' END AS method_new,              -- '휴대폰' → NULL
       tm_parse_ts(p.pay_date) AS paid_at,
       tm_parse_date(p.pay_date) AS paid_date,
       CAST(NULL AS VARCHAR(10)) AS reject_code,
       CAST(NULL AS VARCHAR(10)) AS reject_action
FROM techmarket.payment p;

UPDATE tm_new.stg_payment SET
  reject_code = CASE
    WHEN pay_date = '2026-01-01 00:00:00' AND amount = 9900 THEN 'P38'                  -- 테스트 데이터
    WHEN status_new = 'ATTEMPT' THEN 'P46b'                                             -- 대기/실패 = 결제 아님
    WHEN order_id NOT IN (SELECT order_id FROM techmarket.orders) THEN 'P40'
    WHEN order_id NOT IN (SELECT order_id FROM tm_new.orders) THEN 'ORD'                -- 주문이 보류됨
    WHEN amount <= 0 THEN 'P41'
    WHEN method_new IS NULL THEN 'P43'
    WHEN paid_at < (SELECT o.ordered_at FROM tm_new.orders o WHERE o.order_id = tm_new.stg_payment.order_id) THEN 'P44'
    WHEN amount <> (SELECT o.total_amount - o.discount_amount FROM tm_new.orders o
                    WHERE o.order_id = tm_new.stg_payment.order_id) THEN 'P45'          -- 정산 불일치
  END;
UPDATE tm_new.stg_payment SET reject_action = CASE WHEN reject_code IN ('P38', 'P46b') THEN 'DELETE' ELSE 'HOLD' END
WHERE reject_code IS NOT NULL;

-- 남은 후보 중 주문별 1건: 정상결제(PAID) 우선 → 먼저 결제된 것
CREATE TABLE tm_new.stg_payment_pick AS
SELECT pay_id, order_id,
       ROW_NUMBER() OVER (PARTITION BY order_id
                          ORDER BY CASE status_new WHEN 'PAID' THEN 0 ELSE 1 END, paid_at, pay_id) AS rn
FROM tm_new.stg_payment WHERE reject_code IS NULL;

UPDATE tm_new.stg_payment SET reject_code = 'P39', reject_action = 'HOLD'
WHERE reject_code IS NULL
  AND pay_id IN (SELECT pay_id FROM tm_new.stg_payment_pick WHERE rn > 1);

INSERT INTO tm_new.payment (payment_id, order_id, method, amount, paid_at, status, card_last4)
SELECT pay_id, order_id, method_new, amount, paid_at, 'PAID',
       CASE WHEN method_new = 'CARD' AND card_no IS NOT NULL
            THEN SUBSTR(REPLACE(card_no, '-', ''), 13, 4) END                            -- P42: 끝 4자리만
FROM tm_new.stg_payment WHERE reject_code IS NULL;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'payment', CAST(pay_id AS TEXT) || '/order ' || CAST(order_id AS TEXT), reject_action,
       CASE reject_code WHEN 'ORD' THEN 'P26~P36' ELSE reject_code END,
       CASE reject_code WHEN 'P38'  THEN '2026-01-01 00:00 9,900원 테스트 결제(pay_id 중복)'
                        WHEN 'P46b' THEN '결제 미완료 시도(' || pay_status || ')'
                        WHEN 'P40'  THEN '존재하지 않는 주문의 결제'
                        WHEN 'ORD'  THEN '주문이 보류되어 결제도 함께 보류'
                        WHEN 'P41'  THEN '결제금액 ' || CAST(amount AS TEXT) || ' (0 이하)'
                        WHEN 'P43'  THEN '허용되지 않은 결제수단(' || pay_method || ')'
                        WHEN 'P44'  THEN '결제시각이 주문시각보다 이름'
                        WHEN 'P45'  THEN '결제금액 ' || CAST(amount AS TEXT) || ' ≠ 주문 결제예정액'
                        WHEN 'P39'  THEN '한 주문의 추가 결제(중복결제 의심, 환불 여부 확인)' END
FROM tm_new.stg_payment WHERE reject_code IS NOT NULL
UNION ALL
SELECT 'payment', CAST(pay_id AS TEXT), 'FIX', 'P42', '카드번호 전체 → 끝 4자리만 저장'
FROM tm_new.stg_payment WHERE reject_code IS NULL AND method_new = 'CARD' AND card_no IS NOT NULL
UNION ALL
SELECT 'payment', CAST(pay_id AS TEXT), 'FIX', 'P42b', '카드 결제가 아닌데 카드번호 보유 → 삭제'
FROM tm_new.stg_payment WHERE reject_code IS NULL AND method_new <> 'CARD' AND card_no IS NOT NULL
UNION ALL
SELECT 'payment', CAST(pay_id AS TEXT), 'FIX', 'P43', '무통장 → BANK_TRANSFER(계좌이체)로 분류'
FROM tm_new.stg_payment WHERE reject_code IS NULL AND pay_method = '무통장';

-- ------------------------------------------------------------
-- STEP 8. 배송 (결제가 끝난 주문만, 주문 1건 = 배송 1건)
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_delivery AS
SELECT d.*,
       CASE WHEN d.courier IN ('CJ', 'CJ대한통운') THEN 'CJ' WHEN d.courier = '한진택배' THEN 'HANJIN'
            WHEN d.courier = '롯데택배' THEN 'LOTTE' WHEN d.courier = '로젠' THEN 'LOGEN'
            WHEN d.courier = '우체국' THEN 'EPOST' WHEN d.courier = '쿠팡' THEN 'COUPANG' END AS courier_code, -- P50
       tm_parse_date(d.ship_date) AS shipped_at,
       tm_parse_date(d.arrive_date) AS delivered_at,
       CASE WHEN d.status = '반송' THEN 'RETURNED'
            WHEN d.arrive_date IS NOT NULL THEN 'DELIVERED'
            ELSE 'IN_TRANSIT' END AS status_new,
       (SELECT p.paid_date FROM tm_new.stg_payment p
        WHERE p.order_id = d.order_id AND p.reject_code IS NULL) AS paid_date,
       CAST(NULL AS VARCHAR(10)) AS reject_code
FROM techmarket.delivery d;

UPDATE tm_new.stg_delivery SET reject_code = CASE
    WHEN order_id NOT IN (SELECT order_id FROM techmarket.orders) THEN 'P49'
    WHEN order_id NOT IN (SELECT order_id FROM tm_new.orders) THEN 'ORD'                -- 주문이 보류됨
    WHEN paid_date IS NULL THEN 'P48'                                                   -- 결제 없는 배송
    WHEN shipped_at < paid_date THEN 'P52a'                                             -- 출고 < 결제
    WHEN delivered_at < shipped_at THEN 'P52b'                                          -- 도착 < 출고
  END;

CREATE TABLE tm_new.stg_delivery_pick AS
SELECT delivery_id,
       ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY delivery_id) AS rn_order
FROM tm_new.stg_delivery WHERE reject_code IS NULL;
UPDATE tm_new.stg_delivery SET reject_code = 'P47'
WHERE reject_code IS NULL AND delivery_id IN (SELECT delivery_id FROM tm_new.stg_delivery_pick WHERE rn_order > 1);

DELETE FROM tm_new.stg_delivery_pick;
INSERT INTO tm_new.stg_delivery_pick (delivery_id, rn_order)
SELECT delivery_id, ROW_NUMBER() OVER (PARTITION BY courier_code, tracking_no ORDER BY delivery_id)
FROM tm_new.stg_delivery WHERE reject_code IS NULL;
UPDATE tm_new.stg_delivery SET reject_code = 'P51'
WHERE reject_code IS NULL AND delivery_id IN (SELECT delivery_id FROM tm_new.stg_delivery_pick WHERE rn_order > 1);

INSERT INTO tm_new.delivery (delivery_id, order_id, courier_code, tracking_no, status, shipped_at, delivered_at)
SELECT delivery_id, order_id, courier_code, TRIM(tracking_no), status_new, shipped_at, delivered_at
FROM tm_new.stg_delivery WHERE reject_code IS NULL;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'delivery', CAST(delivery_id AS TEXT) || '/order ' || CAST(order_id AS TEXT), 'HOLD',
       CASE reject_code WHEN 'ORD' THEN 'P26~P36' ELSE reject_code END,
       CASE reject_code WHEN 'P49'  THEN '존재하지 않는 주문의 배송'
                        WHEN 'ORD'  THEN '주문이 보류되어 배송도 함께 보류'
                        WHEN 'P48'  THEN '유효한 결제가 없는 주문의 배송(' || status || ')'
                        WHEN 'P52a' THEN '출고일 ' || ship_date || ' < 결제일'
                        WHEN 'P52b' THEN '도착일 ' || arrive_date || ' < 출고일 ' || ship_date
                        WHEN 'P47'  THEN '한 주문의 두 번째 이후 배송(분할배송 범위 밖)'
                        WHEN 'P51'  THEN '같은 택배사 운송장 번호 중복 ' || tracking_no END
FROM tm_new.stg_delivery WHERE reject_code IS NOT NULL
UNION ALL
SELECT 'delivery', CAST(delivery_id AS TEXT), 'FIX', 'P50', '택배사 ''CJ'' → CJ대한통운(CJ)'
FROM tm_new.stg_delivery WHERE reject_code IS NULL AND courier = 'CJ'
UNION ALL
SELECT 'delivery', CAST(delivery_id AS TEXT), 'FIX', 'P53', '배송상태 ''' || status || '''인데 도착일 없음 → IN_TRANSIT'
FROM tm_new.stg_delivery WHERE reject_code IS NULL AND status IN ('완료', '배송완료', 'DELIVERED') AND arrive_date IS NULL
UNION ALL
SELECT 'delivery', '*', 'FIX', 'P53', '배송지·수령인 컬럼 폐지 → 주문(orders)의 배송지가 단일 원천';

-- ------------------------------------------------------------
-- STEP 9. 주문-결제-배송 정합성 (상태가 요구하는 기록이 없으면 주문 전체 보류)
-- ------------------------------------------------------------
-- 9-1. 결제·배송 기록을 근거로 상태 보정 (FIX)
--   결제가 '취소' 기록이면 → 취소 / 배송 도착 기록이 있으면 → 배송완료 / 출고 기록 → 배송중 / 결제만 → 결제완료
CREATE TABLE tm_new.stg_status_fix AS
SELECT o.order_id, o.status AS old_status,
       CASE WHEN sp.status_new = 'CANCELLED' AND o.status NOT IN ('취소', '반품') THEN '취소'
            WHEN d.status = 'DELIVERED' AND o.status IN ('주문접수', '결제완료', '배송준비', '배송중') THEN '배송완료'
            WHEN d.status = 'IN_TRANSIT' AND o.status IN ('주문접수', '결제완료', '배송준비') THEN '배송중'
            WHEN p.order_id IS NOT NULL AND o.status = '주문접수' THEN '결제완료' END AS new_status
FROM tm_new.orders o
LEFT JOIN tm_new.payment p ON p.order_id = o.order_id
LEFT JOIN tm_new.stg_payment sp ON sp.pay_id = p.payment_id AND sp.reject_code IS NULL
LEFT JOIN tm_new.delivery d ON d.order_id = o.order_id;
DELETE FROM tm_new.stg_status_fix WHERE new_status IS NULL;

UPDATE tm_new.orders
SET status = (SELECT f.new_status FROM tm_new.stg_status_fix f WHERE f.order_id = tm_new.orders.order_id)
WHERE order_id IN (SELECT order_id FROM tm_new.stg_status_fix);

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'orders', CAST(order_id AS TEXT), 'FIX', 'P46c', '상태 ' || old_status || ' → ' || new_status || ' (결제/배송 기록 기준)'
FROM tm_new.stg_status_fix;

-- 9-2. 상태가 요구하는 결제/배송이 없거나 모순 → 보류
CREATE TABLE tm_new.stg_order_hold2 AS
SELECT o.order_id,
       CASE WHEN p.order_id IS NULL AND o.status IN ('결제완료', '배송준비', '배송중', '배송완료', '구매확정', '반품')
              THEN 'P46'                                                                -- 결제 없는 결제후 상태
            WHEN d.order_id IS NULL AND o.status IN ('배송중', '배송완료', '구매확정', '반품')
              THEN 'P46d'                                                               -- 배송 없는 배송후 상태
            WHEN (o.status IN ('배송완료', '구매확정') AND d.status <> 'DELIVERED')
              OR (o.status = '반품' AND d.status = 'IN_TRANSIT')
              THEN 'P46e'                                                               -- 배송완료(반품)인데 반송/미도착
            WHEN o.status = '취소' AND d.status = 'DELIVERED'
              THEN 'P46g'                                                               -- 배송완료 후엔 '반품'이어야 함
       END AS hold_code
FROM tm_new.orders o
LEFT JOIN tm_new.payment p ON p.order_id = o.order_id
LEFT JOIN tm_new.delivery d ON d.order_id = o.order_id;
DELETE FROM tm_new.stg_order_hold2 WHERE hold_code IS NULL;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'orders', CAST(h.order_id AS TEXT), 'HOLD', h.hold_code,
       CASE h.hold_code WHEN 'P46'  THEN '상태 ' || o.status || '인데 유효한 결제 없음 (주문·결제·배송 함께 보류)'
                        WHEN 'P46d' THEN '상태 ' || o.status || '인데 유효한 배송 없음'
                        WHEN 'P46e' THEN '상태 ' || o.status || '인데 배송은 ' || d.status
                        WHEN 'P46g' THEN '취소인데 배송완료(도착) 기록 존재 → 취소/반품 판단 불가' END
FROM tm_new.stg_order_hold2 h
JOIN tm_new.orders o ON o.order_id = h.order_id
LEFT JOIN tm_new.delivery d ON d.order_id = h.order_id;

DELETE FROM tm_new.delivery   WHERE order_id IN (SELECT order_id FROM tm_new.stg_order_hold2);
DELETE FROM tm_new.payment    WHERE order_id IN (SELECT order_id FROM tm_new.stg_order_hold2);
DELETE FROM tm_new.order_item WHERE order_id IN (SELECT order_id FROM tm_new.stg_order_hold2);
UPDATE tm_new.member_coupon SET used_at = NULL
WHERE member_coupon_id IN (SELECT member_coupon_id FROM tm_new.orders
                           WHERE order_id IN (SELECT order_id FROM tm_new.stg_order_hold2));
DELETE FROM tm_new.orders     WHERE order_id IN (SELECT order_id FROM tm_new.stg_order_hold2);

-- ------------------------------------------------------------
-- STEP 10. 취소·환불 (부분 취소/환불은 별도 기록 → payment_cancel)
--   원본 '취소' 결제, 또는 주문상태 취소/반품인 주문의 결제 → 전액 취소/환불 1건
--   원본에 취소 시각이 없으므로: 취소 = 결제기록 시각, 반품 = 도착일(없으면 결제 시각)
-- ------------------------------------------------------------
INSERT INTO tm_new.payment_cancel (payment_id, cancel_amount, cancel_type, reason, cancelled_at)
SELECT p.payment_id, p.amount,
       CASE WHEN o.status = '반품' THEN 'REFUND' ELSE 'CANCEL' END,
       CASE WHEN o.status = '반품' THEN '반품 환불(이관)' ELSE '결제 취소(이관)' END,
       CASE WHEN o.status = '반품' AND d.delivered_at IS NOT NULL THEN d.delivered_at ELSE p.paid_at END
FROM tm_new.payment p
JOIN tm_new.orders o ON o.order_id = p.order_id
JOIN tm_new.stg_payment sp ON sp.pay_id = p.payment_id AND sp.reject_code IS NULL
LEFT JOIN tm_new.delivery d ON d.order_id = p.order_id
WHERE sp.status_new = 'CANCELLED' OR o.status IN ('취소', '반품');

UPDATE tm_new.payment SET status = 'CANCELLED'
WHERE payment_id IN (SELECT payment_id FROM tm_new.payment_cancel);

-- ------------------------------------------------------------
-- STEP 11. 주문 상태 이력 복원 (원본엔 이력이 없음 → 남아 있는 시각으로 복원, 미상 시점은 이관 시각)
-- ------------------------------------------------------------
INSERT INTO tm_new.order_status_history (order_id, from_status, to_status, changed_at, changed_by)
SELECT order_id, NULL, '주문접수', ordered_at, 'MIGRATION' FROM tm_new.orders
UNION ALL
SELECT p.order_id, '주문접수', '결제완료', p.paid_at, 'MIGRATION' FROM tm_new.payment p
UNION ALL
SELECT d.order_id, '결제완료', '배송중', d.shipped_at, 'MIGRATION' FROM tm_new.delivery d WHERE d.shipped_at IS NOT NULL
UNION ALL
SELECT d.order_id, '배송중', '배송완료', d.delivered_at, 'MIGRATION' FROM tm_new.delivery d WHERE d.delivered_at IS NOT NULL
UNION ALL
SELECT o.order_id,
       CASE o.status WHEN '배송준비' THEN '결제완료' WHEN '구매확정' THEN '배송완료'
                     WHEN '반품' THEN '배송완료'
                     ELSE CASE WHEN p.order_id IS NULL THEN '주문접수' ELSE '결제완료' END END,
       o.status,
       COALESCE(c.cancelled_at, CURRENT_TIMESTAMP), 'MIGRATION'
FROM tm_new.orders o
LEFT JOIN tm_new.payment p ON p.order_id = o.order_id
LEFT JOIN tm_new.payment_cancel c ON c.payment_id = p.payment_id
WHERE o.status IN ('배송준비', '구매확정', '취소', '반품');

-- ------------------------------------------------------------
-- STEP 12. 리뷰 (배송완료된 주문상품 1개당 1번)
-- ------------------------------------------------------------
CREATE TABLE tm_new.stg_review AS
SELECT r.*,
       tm_parse_ts(r.write_date) AS created_at,
       ROW_NUMBER() OVER (PARTITION BY r.review_id ORDER BY r.member_id, r.product_id) AS id_seq,
       CASE WHEN r.member_id IS NULL OR r.member_id NOT IN (SELECT member_id FROM tm_new.member) THEN 'P59a'
            WHEN r.product_id NOT IN (SELECT product_id FROM tm_new.product) THEN 'P59b'
            WHEN r.rating NOT BETWEEN 1 AND 5 THEN 'P54' END AS reject_code,
       CAST(NULL AS BIGINT) AS order_item_id,
       CAST(NULL AS BIGINT) AS new_review_id
FROM techmarket.review r;

-- 배송완료(구매확정 포함)된 주문상품 후보
CREATE TABLE tm_new.stg_review_slot AS
SELECT o.member_id, oi.product_id, oi.order_item_id, d.delivered_at,
       ROW_NUMBER() OVER (PARTITION BY o.member_id, oi.product_id ORDER BY o.ordered_at, oi.order_item_id) AS slot_seq
FROM tm_new.order_item oi
JOIN tm_new.orders o ON o.order_id = oi.order_id
JOIN tm_new.delivery d ON d.order_id = o.order_id
WHERE o.status IN ('배송완료', '구매확정') AND d.status = 'DELIVERED';

-- 같은 회원·상품 리뷰 k번째 ↔ 배송완료 주문상품 k번째
CREATE TABLE tm_new.stg_review_match AS
SELECT r.review_id, r.member_id, r.product_id, r.id_seq, s.order_item_id, s.delivered_at
FROM (SELECT review_id, member_id, product_id, id_seq, created_at,
             ROW_NUMBER() OVER (PARTITION BY member_id, product_id ORDER BY created_at, review_id, id_seq) AS seq
      FROM tm_new.stg_review WHERE reject_code IS NULL) r
JOIN tm_new.stg_review_slot s
  ON s.member_id = r.member_id AND s.product_id = r.product_id AND s.slot_seq = r.seq;

UPDATE tm_new.stg_review SET order_item_id = (
  SELECT m.order_item_id FROM tm_new.stg_review_match m
  WHERE m.review_id = tm_new.stg_review.review_id AND m.id_seq = tm_new.stg_review.id_seq
    AND m.member_id = tm_new.stg_review.member_id AND m.product_id = tm_new.stg_review.product_id)
WHERE reject_code IS NULL;

UPDATE tm_new.stg_review SET reject_code = CASE
    WHEN EXISTS (SELECT 1 FROM techmarket.orders o JOIN techmarket.order_detail d ON d.order_id = o.order_id
                 WHERE o.member_id = tm_new.stg_review.member_id AND d.product_id = tm_new.stg_review.product_id)
      THEN 'P57b'                                                                       -- 사긴 했지만 배송완료 확인 불가
    ELSE 'P57a' END                                                                     -- 산 적 없음
WHERE reject_code IS NULL AND order_item_id IS NULL;

UPDATE tm_new.stg_review SET reject_code = 'P57c'                                       -- 도착 전에 쓴 리뷰
WHERE reject_code IS NULL
  AND created_at < (SELECT d.delivered_at FROM tm_new.order_item oi JOIN tm_new.delivery d ON d.order_id = oi.order_id
                    WHERE oi.order_item_id = tm_new.stg_review.order_item_id);

-- review_id 중복(P55) → 두 번째 행은 새 번호
UPDATE tm_new.stg_review SET new_review_id = review_id WHERE id_seq = 1;
CREATE TABLE tm_new.stg_review_newid AS
SELECT review_id, id_seq,
       (SELECT MAX(review_id) FROM techmarket.review)
         + ROW_NUMBER() OVER (ORDER BY review_id, id_seq) AS new_id
FROM tm_new.stg_review WHERE id_seq > 1;
UPDATE tm_new.stg_review SET new_review_id = (
  SELECT n.new_id FROM tm_new.stg_review_newid n
  WHERE n.review_id = tm_new.stg_review.review_id AND n.id_seq = tm_new.stg_review.id_seq)
WHERE id_seq > 1;

INSERT INTO tm_new.review (review_id, order_item_id, member_id, product_id, rating, content, is_hidden, created_at)
SELECT r.new_review_id, r.order_item_id, r.member_id, r.product_id, r.rating, NULLIF(TRIM(r.content), ''),
       CASE WHEN m.status = 'WITHDRAWN' THEN TRUE ELSE FALSE END,                      -- P56: 탈퇴회원 리뷰 비노출
       r.created_at
FROM tm_new.stg_review r JOIN tm_new.member m ON m.member_id = r.member_id
WHERE r.reject_code IS NULL;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'review', CAST(review_id AS TEXT), CASE WHEN reject_code IN ('P54', 'P57b', 'P57c') THEN 'HOLD' ELSE 'DELETE' END, reject_code,
       CASE reject_code WHEN 'P59a' THEN '존재하지 않는 회원의 리뷰'
                        WHEN 'P59b' THEN '존재하지 않는 상품의 리뷰'
                        WHEN 'P54'  THEN '평점 ' || CAST(rating AS TEXT) || ' (1~5 밖, 10점 척도 여부 확인)'
                        WHEN 'P57a' THEN '구매 이력 없는 리뷰'
                        WHEN 'P57b' THEN '구매는 했으나 배송완료된 주문상품이 없음(또는 리뷰 수 > 구매 수)'
                        WHEN 'P57c' THEN '도착일 전에 작성된 리뷰' END
FROM tm_new.stg_review WHERE reject_code IS NOT NULL
UNION ALL
SELECT 'review', CAST(review_id AS TEXT), 'FIX', 'P55', 'review_id 중복 → 새 번호 ' || CAST(new_review_id AS TEXT)
FROM tm_new.stg_review WHERE id_seq > 1 AND reject_code IS NULL
UNION ALL
SELECT 'review', CAST(r.review_id AS TEXT), 'FIX', 'P56', '탈퇴 회원 리뷰 → is_hidden = TRUE (기록은 보존)'
FROM tm_new.stg_review r JOIN tm_new.member m ON m.member_id = r.member_id
WHERE r.reject_code IS NULL AND m.status = 'WITHDRAWN';

-- ------------------------------------------------------------
-- STEP 13. 장바구니 (회원·상품당 1줄, 수량 ≥ 1, 활성 회원만)
-- ------------------------------------------------------------
INSERT INTO tm_new.cart_item (member_id, product_id, qty, added_at)
SELECT c.member_id, c.product_id, SUM(c.qty), MIN(tm_parse_ts(c.add_date))
FROM techmarket.cart c
WHERE c.qty >= 1
  AND c.member_id IN (SELECT member_id FROM tm_new.member WHERE status = 'ACTIVE')
  AND c.product_id IN (SELECT product_id FROM tm_new.product)
GROUP BY c.member_id, c.product_id;

INSERT INTO tm_new.migration_log (source_table, source_key, action, rule_code, reason)
SELECT 'cart', CAST(member_id AS TEXT) || '-' || CAST(product_id AS TEXT), 'DELETE',
       CASE WHEN qty < 1 THEN 'P60b' ELSE 'P60c' END,
       CASE WHEN qty < 1 THEN '수량 ' || CAST(qty AS TEXT)
            WHEN member_id IS NULL OR member_id NOT IN (SELECT member_id FROM tm_new.member) THEN '존재하지 않는 회원'
            WHEN product_id NOT IN (SELECT product_id FROM tm_new.product) THEN '존재하지 않는 상품'
            ELSE '탈퇴/잠금 회원의 장바구니' END
FROM techmarket.cart c
WHERE qty < 1
   OR member_id IS NULL
   OR member_id NOT IN (SELECT member_id FROM tm_new.member WHERE status = 'ACTIVE')
   OR product_id NOT IN (SELECT product_id FROM tm_new.product)
UNION ALL
SELECT 'cart', CAST(member_id AS TEXT) || '-' || CAST(product_id AS TEXT), 'FIX', 'P60a',
       '같은 상품 ' || CAST(COUNT(*) AS TEXT) || '줄 → 1줄(수량 합산)'
FROM techmarket.cart
WHERE qty >= 1
  AND member_id IN (SELECT member_id FROM tm_new.member WHERE status = 'ACTIVE')
  AND product_id IN (SELECT product_id FROM tm_new.product)
GROUP BY member_id, product_id HAVING COUNT(*) > 1;

-- ------------------------------------------------------------
-- STEP 14. 스테이징 정리
-- ------------------------------------------------------------
DROP TABLE tm_new.stg_category_map;
DROP TABLE tm_new.stg_product;
DROP TABLE tm_new.stg_member;
DROP TABLE tm_new.stg_coupon;
DROP TABLE tm_new.stg_order;
DROP TABLE tm_new.stg_order_coupon;
DROP TABLE tm_new.stg_issue;
DROP TABLE tm_new.stg_payment_pick;
DROP TABLE tm_new.stg_delivery_pick;
DROP TABLE tm_new.stg_delivery;
DROP TABLE tm_new.stg_status_fix;
DROP TABLE tm_new.stg_order_hold2;
DROP TABLE tm_new.stg_review_slot;
DROP TABLE tm_new.stg_review_match;
DROP TABLE tm_new.stg_review_newid;
DROP TABLE tm_new.stg_review;
DROP TABLE tm_new.stg_payment;

COMMIT;

-- ------------------------------------------------------------
-- 이관 결과 확인
-- ------------------------------------------------------------
SELECT source_table, action, COUNT(*) AS cnt
FROM tm_new.migration_log GROUP BY source_table, action ORDER BY source_table, action;
