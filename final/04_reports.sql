-- ============================================================
-- 필수 조회 리포트 R1~R7 (shop 스키마)
-- 실행: psql -d techmarket -f 04_reports.sql
-- 팀원 간 결과 일치를 위한 공통 정의
--   * 기준일(base_date) = 2026-12-03 (고정값. 운영 시 current_date 로 교체)
--   * 매출 = payment.amount (결제 승인 금액, 할인 후)  −  payment_refund.amount
--   * 동점은 id 오름차순으로 정렬
-- ============================================================
SET search_path TO shop;

-- ------------------------------------------------------------
-- R1. 월별 매출(결제완료 기준, 취소·환불 차감)과 전월 대비 증감률
--     결제는 결제월, 환불은 환불월에 반영. 거래가 없는 달도 0 으로 표시.
-- ------------------------------------------------------------
\echo '== R1. 월별 매출 =='
WITH flow AS (
  SELECT date_trunc('month', paid_at)::date AS ym, amount AS paid, 0::bigint AS refunded FROM payment
  UNION ALL
  SELECT date_trunc('month', refunded_at)::date, 0, amount FROM payment_refund
), months AS (
  SELECT generate_series(min(ym), max(ym), interval '1 month')::date AS ym FROM flow
), m AS (
  SELECT months.ym,
         coalesce(sum(f.paid), 0)                          AS paid_amount,
         coalesce(sum(f.refunded), 0)                      AS refund_amount,
         coalesce(sum(f.paid), 0) - coalesce(sum(f.refunded), 0) AS net_sales
    FROM months LEFT JOIN flow f USING (ym)
   GROUP BY months.ym
)
SELECT to_char(ym, 'YYYY-MM') AS month,
       paid_amount, refund_amount, net_sales,
       lag(net_sales) OVER (ORDER BY ym) AS prev_net_sales,
       round(100.0 * (net_sales - lag(net_sales) OVER (ORDER BY ym))
             / nullif(lag(net_sales) OVER (ORDER BY ym), 0), 1) AS mom_pct
  FROM m ORDER BY ym;

-- ------------------------------------------------------------
-- R2. 카테고리(대분류)별 매출 TOP 5 상품
--     상품 매출 = 결제된 주문의 주문상품 금액(단가×수량) 합계, 취소·반품 주문 제외
-- ------------------------------------------------------------
\echo '== R2. 대분류별 매출 TOP 5 상품 =='
WITH RECURSIVE root AS (
  SELECT category_id, category_id AS root_id FROM category WHERE parent_id IS NULL
  UNION ALL
  SELECT c.category_id, r.root_id FROM category c JOIN root r ON c.parent_id = r.category_id
), sales AS (
  SELECT oi.product_id, sum(oi.line_amount) AS sales_amount, sum(oi.qty) AS sales_qty
    FROM order_item oi
    JOIN orders o  USING (order_id)
    JOIN payment p USING (order_id)
   WHERE o.status NOT IN ('취소','반품')
   GROUP BY oi.product_id
), ranked AS (
  SELECT rc.category_name AS root_category, p.product_id, p.product_name, s.sales_qty, s.sales_amount,
         row_number() OVER (PARTITION BY r.root_id ORDER BY s.sales_amount DESC, p.product_id) AS rnk
    FROM sales s
    JOIN product p   USING (product_id)
    JOIN root r      ON r.category_id = p.category_id
    JOIN category rc ON rc.category_id = r.root_id
)
SELECT root_category, rnk, product_id, product_name, sales_qty, sales_amount
  FROM ranked WHERE rnk <= 5
 ORDER BY root_category, rnk;

-- ------------------------------------------------------------
-- R3. 회원 등급 재산정 — 현재 등급과 규칙상 등급이 다른 회원
--     규칙상 등급 = 최근 1년(기준일 포함 365일) 구매확정 주문의 결제금액 합계로 grade_policy 적용
--     구매확정 시각 = 주문상태 이력의 '구매확정' 진입 시각. 탈퇴 회원 제외.
-- ------------------------------------------------------------
\echo '== R3. 등급 재산정 불일치 회원 =='
WITH params AS (SELECT DATE '2026-12-03' AS base_date),
confirmed AS (
  SELECT o.member_id, sum(o.pay_amount) AS confirmed_amount, count(*) AS confirmed_orders
    FROM orders o
    JOIN order_status_history h ON h.order_id = o.order_id AND h.to_status = '구매확정'
    CROSS JOIN params
   WHERE o.status = '구매확정'
     AND h.changed_at >= base_date - interval '1 year' AND h.changed_at < base_date + 1
   GROUP BY o.member_id
), calc AS (
  SELECT m.member_id, m.name, m.grade AS current_grade,
         coalesce(c.confirmed_amount, 0) AS confirmed_amount_1y,
         coalesce(c.confirmed_orders, 0) AS confirmed_orders_1y,
         (SELECT g.grade FROM grade_policy g WHERE g.min_amount <= coalesce(c.confirmed_amount, 0)
           ORDER BY g.min_amount DESC LIMIT 1) AS rule_grade
    FROM member m LEFT JOIN confirmed c USING (member_id)
   WHERE m.status <> 'WITHDRAWN'
)
SELECT c.member_id, c.name, c.current_grade, c.rule_grade, c.confirmed_orders_1y, c.confirmed_amount_1y,
       CASE WHEN gr.grade_rank > gc.grade_rank THEN '상향' ELSE '하향' END AS change
  FROM calc c
  JOIN grade_policy gc ON gc.grade = c.current_grade
  JOIN grade_policy gr ON gr.grade = c.rule_grade
 WHERE c.current_grade <> c.rule_grade
 ORDER BY gr.grade_rank DESC, c.confirmed_amount_1y DESC, c.member_id;

\echo '-- R3 요약 (현재 등급 × 규칙상 등급)'
WITH params AS (SELECT DATE '2026-12-03' AS base_date),
confirmed AS (
  SELECT o.member_id, sum(o.pay_amount) AS amt
    FROM orders o JOIN order_status_history h ON h.order_id = o.order_id AND h.to_status = '구매확정'
    CROSS JOIN params
   WHERE o.status = '구매확정' AND h.changed_at >= base_date - interval '1 year' AND h.changed_at < base_date + 1
   GROUP BY o.member_id
), calc AS (
  SELECT m.grade AS current_grade,
         (SELECT g.grade FROM grade_policy g WHERE g.min_amount <= coalesce(c.amt, 0) ORDER BY g.min_amount DESC LIMIT 1) AS rule_grade
    FROM member m LEFT JOIN confirmed c USING (member_id) WHERE m.status <> 'WITHDRAWN'
)
SELECT current_grade,
       count(*) FILTER (WHERE rule_grade = 'BRONZE') AS to_bronze,
       count(*) FILTER (WHERE rule_grade = 'SILVER') AS to_silver,
       count(*) FILTER (WHERE rule_grade = 'GOLD')   AS to_gold,
       count(*) FILTER (WHERE rule_grade = 'VIP')    AS to_vip,
       count(*) FILTER (WHERE rule_grade <> current_grade) AS mismatched,
       count(*) AS members
  FROM calc JOIN grade_policy g ON g.grade = current_grade
 GROUP BY current_grade, g.grade_rank ORDER BY g.grade_rank;

-- ------------------------------------------------------------
-- R4. 쿠폰별 사용 건수, 총 할인액, 쿠폰 사용 주문의 평균 객단가
--     사용 = 쿠폰이 적용되고 결제까지 완료된 주문(취소 제외). 객단가 = 결제금액(할인 후) 평균
-- ------------------------------------------------------------
\echo '== R4. 쿠폰별 사용 실적 =='
SELECT c.coupon_id, c.coupon_name, c.discount_type, c.discount_value,
       count(o.order_id)                 AS use_count,
       coalesce(sum(o.discount_amount), 0) AS total_discount,
       round(avg(o.pay_amount))          AS avg_order_value,
       round(avg(o.total_amount))        AS avg_order_value_before_discount
  FROM coupon c
  JOIN member_coupon mc USING (coupon_id)
  JOIN orders o  ON o.member_coupon_id = mc.member_coupon_id
  JOIN payment p ON p.order_id = o.order_id
 WHERE o.status <> '취소'
 GROUP BY c.coupon_id
 ORDER BY use_count DESC, total_discount DESC, c.coupon_id;

-- ------------------------------------------------------------
-- R5. 평균 배송 소요일(결제 → 도착) 택배사별 비교
--     도착일이 있는 배송만. 소요일 = 도착일 − 결제일(일 단위)
-- ------------------------------------------------------------
\echo '== R5. 택배사별 평균 배송 소요일 =='
SELECT c.courier_name,
       count(*)                                              AS delivered_cnt,
       round(avg(d.delivered_at - p.paid_at::date), 2)       AS avg_days_pay_to_arrive,
       round(avg(d.shipped_at - p.paid_at::date), 2)         AS avg_days_pay_to_ship,
       round(avg(d.delivered_at - d.shipped_at), 2)          AS avg_days_ship_to_arrive,
       min(d.delivered_at - p.paid_at::date)                 AS min_days,
       max(d.delivered_at - p.paid_at::date)                 AS max_days
  FROM delivery d
  JOIN payment p USING (order_id)
  JOIN courier c USING (courier_id)
 WHERE d.delivered_at IS NOT NULL
 GROUP BY c.courier_id, c.courier_name
 ORDER BY avg_days_pay_to_arrive, c.courier_id;

-- ------------------------------------------------------------
-- R6. 평점 4.5 이상 + 리뷰 10개 이상 상품 (숨김 리뷰 제외)
-- ------------------------------------------------------------
\echo '== R6. 평점 4.5 이상 + 리뷰 10개 이상 상품 =='
SELECT p.product_id, p.product_name, count(*) AS review_cnt, round(avg(v.rating), 2) AS avg_rating
  FROM v_review v JOIN product p USING (product_id)
 WHERE NOT v.is_hidden
 GROUP BY p.product_id
HAVING count(*) >= 10 AND avg(v.rating) >= 4.5
 ORDER BY avg_rating DESC, review_cnt DESC, p.product_id;

\echo '-- R6 참고: 리뷰 수 상위 상품 (조건 충족 여부 확인용)'
SELECT p.product_id, p.product_name, count(*) AS review_cnt, round(avg(v.rating), 2) AS avg_rating
  FROM v_review v JOIN product p USING (product_id)
 WHERE NOT v.is_hidden
 GROUP BY p.product_id
 ORDER BY review_cnt DESC, avg_rating DESC, p.product_id
 LIMIT 5;

-- ------------------------------------------------------------
-- R7. 장바구니에 7일 이상 담겨 있지만 구매하지 않은 상품 TOP 10
--     담은 지 7일 이상(added_at ≤ 기준일 − 7일) 이고, 그 회원이 담은 이후 해당 상품을
--     주문(취소 제외)한 적이 없는 장바구니 행을 상품별로 집계
-- ------------------------------------------------------------
\echo '== R7. 장기 미구매 장바구니 상품 TOP 10 =='
WITH params AS (SELECT DATE '2026-12-03' AS base_date),
stale AS (
  SELECT ci.*
    FROM cart_item ci CROSS JOIN params
   WHERE ci.added_at < base_date - 6          -- 2026-11-26 이전에 담음 = 7일 이상 경과
     AND NOT EXISTS (SELECT 1 FROM orders o JOIN order_item oi USING (order_id)
                      WHERE o.member_id = ci.member_id AND oi.product_id = ci.product_id
                        AND o.ordered_at >= ci.added_at AND o.status <> '취소')
)
SELECT p.product_id, p.product_name, p.status,
       count(*)                                      AS cart_members,
       sum(s.qty)                                    AS cart_qty,
       sum(s.qty * p.sale_price)                     AS potential_sales,
       round(avg((SELECT base_date FROM params) - s.added_at::date)) AS avg_days_in_cart
  FROM stale s JOIN product p USING (product_id)
 GROUP BY p.product_id
 ORDER BY cart_members DESC, cart_qty DESC, p.product_id
 LIMIT 10;
