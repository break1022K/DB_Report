-- ============================================================
-- 01_진단쿼리.sql  : 기존 DB(techmarket)의 비즈니스 규칙 위반 근거 쿼리
-- 선행: 00_공통함수.sql (tm_parse_ts / tm_parse_date / tm_parse_int)
-- 각 쿼리는 (코드, 건수) 한 줄을 돌려준다. 코드는 01_문제점_보고서.md 와 같다.
-- ============================================================
SET search_path TO tm_new, public;

-- ---------------- [회원] ----------------
-- P01 이메일 중복 (대소문자·공백 무시) : 중복 그룹에 속한 행 수
SELECT 'P01' AS code, COUNT(*) AS cnt FROM techmarket.member m
WHERE (SELECT COUNT(*) FROM techmarket.member x WHERE LOWER(TRIM(x.email)) = LOWER(TRIM(m.email))) > 1;
-- P02 이메일 형식 오류 (@ 없음)
SELECT 'P02', COUNT(*) FROM techmarket.member WHERE email IS NULL OR email NOT LIKE '%@%.%';
-- P03 비밀번호 평문 저장 (해시 형식 아님)
SELECT 'P03', COUNT(*) FROM techmarket.member WHERE password NOT LIKE '$2%';
-- P04 등급 값이 4종(BRONZE/SILVER/GOLD/VIP) 밖 (NULL·''·'Gold'·'vip'·'골드'·'실버'·'일반')
SELECT 'P04', COUNT(*) FROM techmarket.member
WHERE grade IS NULL OR grade NOT IN ('BRONZE','SILVER','GOLD','VIP');
-- P05 포인트가 숫자가 아님 ('1889P','35,905') 또는 음수
SELECT 'P05a', COUNT(*) FROM techmarket.member WHERE point IS NULL OR CAST(tm_parse_int(point) AS TEXT) <> TRIM(point);
SELECT 'P05b', COUNT(*) FROM techmarket.member WHERE tm_parse_int(point) < 0;
-- P06 쿠폰 목록을 콤마 문자열로 저장 (1NF 위반, 발급/사용 추적 불가)
SELECT 'P06', COUNT(*) FROM techmarket.member WHERE coupon_list IS NOT NULL AND coupon_list <> '';
-- P07 탈퇴여부 값 혼재 (Y/N/1/0/NULL) 중 NULL
SELECT 'P07', COUNT(*) FROM techmarket.member WHERE is_deleted IS NULL;
-- P08 전화번호 BIGINT 저장 → 앞자리 0 소실
SELECT 'P08', COUNT(*) FROM techmarket.member WHERE CAST(phone AS TEXT) NOT LIKE '0%';
-- P09 생년월일 해석 불가('미입력', 존재하지 않는 날짜)
SELECT 'P09a', COUNT(*) FROM techmarket.member WHERE tm_parse_date(birth) IS NULL;
-- P09b 가입일이 ISO(YYYY-MM-DD) 형식이 아님
SELECT 'P09b', COUNT(*) FROM techmarket.member WHERE join_date NOT LIKE '____-__-__';

-- ---------------- [카테고리] ----------------
-- P10 PK 없음 → cat_id 중복
SELECT 'P10', COUNT(*) - COUNT(DISTINCT cat_id) FROM techmarket.category;
-- P11 순환 참조 (A의 부모가 B, B의 부모가 A)
SELECT 'P11', COUNT(*) FROM techmarket.category a JOIN techmarket.category b
  ON a.parent_id = b.cat_id AND b.parent_id = a.cat_id;
-- P12 존재하지 않는 부모
SELECT 'P12', COUNT(*) FROM techmarket.category c
WHERE c.parent_id IS NOT NULL AND c.parent_id NOT IN (SELECT cat_id FROM techmarket.category);
-- P13 같은 이름 카테고리 중복 (공백 무시)
SELECT 'P13', COUNT(*) FROM techmarket.category c
WHERE (SELECT COUNT(*) FROM techmarket.category x WHERE TRIM(x.cat_name) = TRIM(c.cat_name)) > 1;
-- P14 사용여부 값 혼재 ('1','Y','y','N')
SELECT 'P14', COUNT(*) FROM techmarket.category WHERE use_yn NOT IN ('Y','N');

-- ---------------- [상품 / 판매자] ----------------
-- P15 존재하지 않는 카테고리
SELECT 'P15', COUNT(*) FROM techmarket.product
WHERE cat_id IS NULL OR cat_id NOT IN (SELECT cat_id FROM techmarket.category);
-- P16 category(이름 텍스트)와 cat_id 불일치 (같은 정보 중복 저장)
SELECT 'P16', COUNT(*) FROM techmarket.product p JOIN techmarket.category c ON c.cat_id = p.cat_id
WHERE TRIM(c.cat_name) <> p.category AND c.cat_name NOT LIKE '%(중복ID)%';
-- P17 정가가 문자열('49,000원')
SELECT 'P17', COUNT(*) FROM techmarket.product WHERE CAST(tm_parse_int(price) AS TEXT) <> price;
-- P18 판매가 > 정가 / 판매가 <= 0
SELECT 'P18a', COUNT(*) FROM techmarket.product WHERE sale_price > tm_parse_int(price);
SELECT 'P18b', COUNT(*) FROM techmarket.product WHERE sale_price IS NULL OR sale_price <= 0;
-- P19 재고 음수
SELECT 'P19', COUNT(*) FROM techmarket.product WHERE stock < 0;
-- P20 상태값 비표준 ('1','SALE','soldout','중지')
SELECT 'P20a', COUNT(*) FROM techmarket.product WHERE status NOT IN ('판매중','품절','판매중지');
-- P20b 재고 음수/0인데 '판매중'
SELECT 'P20b', COUNT(*) FROM techmarket.product WHERE stock <= 0 AND status IN ('판매중','SALE');
-- P21 같은 판매자가 다른 이름으로 등록 ('테크샵' vs '테크샵 ', '디지털몰' vs '디지털 몰')
SELECT 'P21', COUNT(*) FROM techmarket.product p
WHERE (SELECT COUNT(DISTINCT x.seller_name) FROM techmarket.product x
       WHERE REPLACE(TRIM(x.seller_name), ' ', '') = REPLACE(TRIM(p.seller_name), ' ', '')) > 1;

-- ---------------- [쿠폰] ----------------
SELECT 'P22', COUNT(*) - COUNT(DISTINCT coupon_id) FROM techmarket.coupon;            -- coupon_id 중복
SELECT 'P23a', COUNT(*) FROM techmarket.coupon WHERE discount_type NOT IN ('RATE','AMOUNT'); -- 유형 표기 혼재
SELECT 'P23b', COUNT(*) FROM techmarket.coupon                                          -- 정률 1~100 위반
WHERE UPPER(discount_type) IN ('%','RATE') AND (discount_rate < 1 OR discount_rate > 100);
SELECT 'P24', COUNT(*) FROM techmarket.coupon WHERE tm_parse_date(start_date) > tm_parse_date(end_date);
SELECT 'P25', COUNT(*) FROM techmarket.coupon WHERE min_order IS NULL;

-- ---------------- [주문] ----------------
SELECT 'P26', COUNT(*) FROM techmarket.orders o                                         -- order_id 중복
WHERE (SELECT COUNT(*) FROM techmarket.orders x WHERE x.order_id = o.order_id) > 1;
SELECT 'P27a', COUNT(*) FROM techmarket.orders WHERE member_id IS NULL;                 -- 비회원 주문
SELECT 'P27b', COUNT(*) FROM techmarket.orders                                          -- 없는 회원
WHERE member_id IS NOT NULL AND member_id NOT IN (SELECT member_id FROM techmarket.member);
SELECT 'P28', COUNT(*) FROM techmarket.orders o                                         -- 총액 ≠ 상세 합계
WHERE o.total_price <> (SELECT SUM(d.price * d.qty) FROM techmarket.order_detail d WHERE d.order_id = o.order_id);
SELECT 'P29a', COUNT(*) FROM techmarket.orders WHERE discount > total_price;            -- 할인 > 총액
SELECT 'P29b', COUNT(*) FROM techmarket.orders WHERE discount < 0;                      -- 할인 음수
SELECT 'P30a', COUNT(*) FROM techmarket.orders                                          -- 없는 쿠폰
WHERE coupon_id IS NOT NULL AND coupon_id NOT IN (SELECT coupon_id FROM techmarket.coupon);
SELECT 'P30b', COUNT(*) FROM techmarket.orders WHERE coupon_id IS NULL AND discount > 0; -- 쿠폰 없이 할인
SELECT 'P31', COUNT(*) FROM (SELECT member_id, coupon_id FROM techmarket.orders          -- 같은 쿠폰 재사용
  WHERE coupon_id IS NOT NULL GROUP BY member_id, coupon_id HAVING COUNT(*) > 1) t;
SELECT 'P61', COUNT(*) FROM techmarket.orders o JOIN techmarket.coupon c ON c.coupon_id = o.coupon_id  -- 쿠폰 사용조건 위반
WHERE tm_parse_date(o.order_date) NOT BETWEEN LEAST(tm_parse_date(c.start_date), tm_parse_date(c.end_date))
                                          AND GREATEST(tm_parse_date(c.start_date), tm_parse_date(c.end_date))
   OR o.total_price < COALESCE(c.min_order, 0);
SELECT 'P32', COUNT(*) FROM techmarket.orders                                           -- 상태값 비표준
WHERE status NOT IN ('주문접수','결제완료','배송준비','배송중','배송완료','구매확정','취소','반품');
SELECT 'P33', COUNT(*) FROM techmarket.orders o JOIN techmarket.member m ON m.member_id = o.member_id
WHERE o.member_name <> m.name;                                                         -- 회원 이름 중복 저장·불일치

-- ---------------- [주문상세] ----------------
SELECT 'P34', COUNT(*) FROM techmarket.order_detail d                                   -- 주문 없는 상세
WHERE NOT EXISTS (SELECT 1 FROM techmarket.orders o WHERE o.order_id = d.order_id);
SELECT 'P35', COUNT(*) FROM techmarket.order_detail                                     -- 없는 상품
WHERE product_id NOT IN (SELECT product_id FROM techmarket.product);
SELECT 'P36', COUNT(*) FROM techmarket.order_detail WHERE qty <= 0;                     -- 수량 0 이하
SELECT 'P36b', COUNT(*) FROM techmarket.order_detail WHERE qty >= 999;                   -- 수량 999 이상치(5~998 없음)
SELECT 'P37', COUNT(*) FROM techmarket.order_detail WHERE subtotal <> price * qty;      -- 소계 계산 오류
SELECT 'P37b', COUNT(*) FROM (SELECT order_id, product_id FROM techmarket.order_detail  -- 같은 주문에 같은 상품 여러 줄
  GROUP BY order_id, product_id HAVING COUNT(*) > 1) t;

-- ---------------- [결제] ----------------
SELECT 'P38', COUNT(*) FROM techmarket.payment                                          -- 테스트 데이터(pay_id 중복)
WHERE pay_date = '2026-01-01 00:00:00' AND amount = 9900;
SELECT 'P39', COUNT(*) FROM (SELECT order_id FROM techmarket.payment GROUP BY order_id HAVING COUNT(*) > 1) t;
SELECT 'P40', COUNT(*) FROM techmarket.payment                                          -- 주문 없는 결제
WHERE order_id NOT IN (SELECT order_id FROM techmarket.orders);
SELECT 'P41', COUNT(*) FROM techmarket.payment WHERE amount <= 0;                       -- 결제금액 0 이하
SELECT 'P42a', COUNT(*) FROM techmarket.payment WHERE card_no IS NOT NULL;              -- 카드번호 전체 저장
SELECT 'P42b', COUNT(*) FROM techmarket.payment                                         -- 카드 아닌 결제에 카드번호
WHERE card_no IS NOT NULL AND pay_method NOT IN ('CARD','card','카드');
SELECT 'P43', COUNT(*) FROM techmarket.payment WHERE pay_method IN ('휴대폰','무통장');   -- 허용 안 된 결제수단
SELECT 'P44', COUNT(*) FROM techmarket.payment p JOIN techmarket.orders o ON o.order_id = p.order_id
WHERE tm_parse_ts(p.pay_date) < tm_parse_ts(o.order_date);                              -- 결제 < 주문
SELECT 'P45', COUNT(*) FROM techmarket.payment p JOIN techmarket.orders o ON o.order_id = p.order_id
WHERE p.amount <> o.total_price - o.discount;                                          -- 결제 ≠ 총액-할인
SELECT 'P46', COUNT(*) FROM techmarket.orders o                                         -- 결제 이후 상태인데 결제 없음
WHERE o.status IN ('결제완료','PAID','배송준비','3','배송중','SHIPPING','배송완료','5','DONE','반품')
  AND NOT EXISTS (SELECT 1 FROM techmarket.payment p WHERE p.order_id = o.order_id);
SELECT 'P46b', COUNT(*) FROM techmarket.payment WHERE pay_status NOT IN ('완료','취소');  -- 결제상태 표기 혼재

-- ---------------- [배송] ----------------
SELECT 'P47', COUNT(*) FROM (SELECT order_id FROM techmarket.delivery GROUP BY order_id HAVING COUNT(*) > 1) t;
SELECT 'P48', COUNT(*) FROM techmarket.delivery d                                       -- 결제 없는 배송
WHERE NOT EXISTS (SELECT 1 FROM techmarket.payment p WHERE p.order_id = d.order_id);
SELECT 'P48b', COUNT(*) FROM techmarket.delivery d                                      -- 그 중 '배송완료'
WHERE d.status IN ('완료','배송완료','DELIVERED')
  AND NOT EXISTS (SELECT 1 FROM techmarket.payment p WHERE p.order_id = d.order_id);
SELECT 'P49', COUNT(*) FROM techmarket.delivery WHERE order_id NOT IN (SELECT order_id FROM techmarket.orders);
SELECT 'P50', COUNT(*) FROM techmarket.delivery WHERE courier = 'CJ';                   -- 택배사 표기 혼재
SELECT 'P51', COUNT(*) FROM (SELECT courier, tracking_no FROM techmarket.delivery        -- 같은 택배사 운송장 중복
  GROUP BY courier, tracking_no HAVING COUNT(*) > 1) t;
SELECT 'P52a', COUNT(*) FROM techmarket.delivery d JOIN techmarket.payment p ON p.order_id = d.order_id
WHERE tm_parse_date(d.ship_date) < tm_parse_date(p.pay_date);              -- 출고 < 결제
SELECT 'P52b', COUNT(*) FROM techmarket.delivery
WHERE tm_parse_date(arrive_date) < tm_parse_date(ship_date);                            -- 도착 < 출고
SELECT 'P53', COUNT(*) FROM techmarket.delivery d JOIN techmarket.orders o ON o.order_id = d.order_id
WHERE TRIM(d.address) <> TRIM(o.ship_address);                                          -- 배송지 이중 저장·불일치

-- ---------------- [리뷰] ----------------
SELECT 'P54', COUNT(*) FROM techmarket.review WHERE rating NOT BETWEEN 1 AND 5;
SELECT 'P55', COUNT(*) - COUNT(DISTINCT review_id) FROM techmarket.review;
SELECT 'P56', COUNT(*) FROM techmarket.review r JOIN techmarket.member m ON m.member_id = r.member_id
WHERE UPPER(m.is_deleted) IN ('Y','1');                                                 -- 탈퇴 회원 리뷰
SELECT 'P57a', COUNT(*) FROM techmarket.review r                                        -- 산 적 없는 상품 리뷰
WHERE NOT EXISTS (SELECT 1 FROM techmarket.orders o JOIN techmarket.order_detail d ON d.order_id = o.order_id
                  WHERE o.member_id = r.member_id AND d.product_id = r.product_id);
SELECT 'P57b', COUNT(*) FROM techmarket.review r                                        -- 배송완료 주문이 없는 리뷰
WHERE NOT EXISTS (SELECT 1 FROM techmarket.orders o JOIN techmarket.order_detail d ON d.order_id = o.order_id
                  JOIN techmarket.delivery v ON v.order_id = o.order_id
                  WHERE o.member_id = r.member_id AND d.product_id = r.product_id
                    AND v.arrive_date IS NOT NULL);
SELECT 'P58', COUNT(*) FROM (SELECT member_id, product_id FROM techmarket.review GROUP BY member_id, product_id HAVING COUNT(*) > 1) t;
SELECT 'P59a', COUNT(*) FROM techmarket.review
WHERE member_id IS NULL OR member_id NOT IN (SELECT member_id FROM techmarket.member);
SELECT 'P59b', COUNT(*) FROM techmarket.review WHERE product_id NOT IN (SELECT product_id FROM techmarket.product);

-- ---------------- [장바구니] ----------------
SELECT 'P60a', COUNT(*) FROM (SELECT member_id, product_id FROM techmarket.cart GROUP BY member_id, product_id HAVING COUNT(*) > 1) t;
SELECT 'P60b', COUNT(*) FROM techmarket.cart WHERE qty <= 0;
SELECT 'P60c', COUNT(*) FROM techmarket.cart
WHERE member_id IS NULL OR member_id NOT IN (SELECT member_id FROM techmarket.member)
   OR product_id NOT IN (SELECT product_id FROM techmarket.product);
