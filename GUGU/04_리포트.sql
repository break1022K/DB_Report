-- ============================================================
-- 04_리포트.sql : 필수 조회 리포트 R1~R7 (TO-BE 스키마 tm_new 기준, PostgreSQL 13+)
-- 기준일은 CURRENT_DATE (결과표는 2026-12-03 기준으로 산출)
-- ============================================================
SET search_path TO tm_new, public;

-- ------------------------------------------------------------
-- R1. 월별 매출(결제완료 기준, 취소·환불 차감)과 전월 대비 증감률
--   결제액은 결제 시각의 월, 취소·환불액은 취소 시각의 월에 차감한다(회계 발생 기준).
-- ------------------------------------------------------------
WITH sales AS (
  SELECT CAST(date_trunc('month', paid_at) AS DATE) AS ym, SUM(amount) AS gross
  FROM tm_new.payment GROUP BY 1
), cancels AS (
  SELECT CAST(date_trunc('month', cancelled_at) AS DATE) AS ym, SUM(cancel_amount) AS cancel_amt
  FROM tm_new.payment_cancel GROUP BY 1
), months AS (
  SELECT ym FROM sales UNION SELECT ym FROM cancels
), m AS (
  SELECT mo.ym,
         COALESCE(s.gross, 0) AS gross,
         COALESCE(c.cancel_amt, 0) AS cancel_amt,
         COALESCE(s.gross, 0) - COALESCE(c.cancel_amt, 0) AS net
  FROM months mo
  LEFT JOIN sales s ON s.ym = mo.ym
  LEFT JOIN cancels c ON c.ym = mo.ym
)
SELECT to_char(ym, 'YYYY-MM')                     AS 월,
       gross                                      AS 결제액,
       cancel_amt                                 AS 취소환불액,
       net                                        AS 순매출,
       LAG(net) OVER w                            AS 전월순매출,
       ROUND((net - LAG(net) OVER w) * 100.0 / NULLIF(ABS(LAG(net) OVER w), 0), 1) AS 전월대비_증감률_pct
FROM m
WINDOW w AS (ORDER BY ym)
ORDER BY ym;

-- ------------------------------------------------------------
-- R2. 카테고리(대분류)별 매출 TOP 5 상품
--   매출 = 취소·환불되지 않은 결제 주문의 주문상품 금액(주문 시점 단가 × 수량)
--   대분류 = 소분류면 부모, 대분류면 자기 자신 (최대 3단계 대비 재귀 CTE)
-- ------------------------------------------------------------
WITH RECURSIVE cat_root AS (
  SELECT category_id, category_id AS root_id FROM tm_new.category WHERE parent_id IS NULL
  UNION ALL
  SELECT c.category_id, r.root_id FROM tm_new.category c JOIN cat_root r ON c.parent_id = r.category_id
), sales AS (
  SELECT cr.root_id, oi.product_id, SUM(oi.line_amount) AS revenue, SUM(oi.qty) AS qty
  FROM tm_new.order_item oi
  JOIN tm_new.orders o   ON o.order_id = oi.order_id
  JOIN tm_new.payment p  ON p.order_id = o.order_id AND p.status = 'PAID'
  JOIN tm_new.product pr ON pr.product_id = oi.product_id
  JOIN cat_root cr       ON cr.category_id = pr.category_id
  GROUP BY cr.root_id, oi.product_id
), ranked AS (
  SELECT s.*, RANK() OVER (PARTITION BY s.root_id ORDER BY s.revenue DESC) AS rk
  FROM sales s
)
SELECT c.category_name AS 대분류, r.rk AS 순위, pr.product_id AS 상품번호, pr.product_name AS 상품명,
       r.qty AS 판매수량, r.revenue AS 매출액
FROM ranked r
JOIN tm_new.category c  ON c.category_id = r.root_id
JOIN tm_new.product pr  ON pr.product_id = r.product_id
WHERE r.rk <= 5
ORDER BY c.category_name, r.rk, pr.product_name;

-- ------------------------------------------------------------
-- R3. 회원 등급 재산정 — 현재 등급과 규칙상 등급이 다른 회원
--   규칙: 최근 1년(기준일-1년 ~ 기준일) 구매확정 주문의 결제금액(취소·환불 차감) 합계
--   등급 기준은 grade_policy 테이블(BRONZE 0 / SILVER 100만 / GOLD 500만 / VIP 1,000만)
--   탈퇴 회원은 제외
-- ------------------------------------------------------------
WITH confirmed AS (
  SELECT o.member_id,
         SUM(p.amount - COALESCE((SELECT SUM(pc.cancel_amount) FROM tm_new.payment_cancel pc
                                  WHERE pc.payment_id = p.payment_id), 0)) AS amt_1y
  FROM tm_new.orders o
  JOIN tm_new.payment p ON p.order_id = o.order_id
  WHERE o.status = '구매확정'
    AND o.ordered_at >= CURRENT_DATE - INTERVAL '1 year'
  GROUP BY o.member_id
), calc AS (
  SELECT m.member_id, m.name, m.grade_code AS current_grade,
         COALESCE(c.amt_1y, 0) AS amt_1y,
         (SELECT g.grade_code FROM tm_new.grade_policy g
          WHERE g.min_amount <= COALESCE(c.amt_1y, 0)
          ORDER BY g.min_amount DESC LIMIT 1) AS rule_grade
  FROM tm_new.member m
  LEFT JOIN confirmed c ON c.member_id = m.member_id
  WHERE m.status <> 'WITHDRAWN'
)
SELECT member_id AS 회원번호, name AS 이름, current_grade AS 현재등급, rule_grade AS 규칙상등급,
       amt_1y AS 최근1년_구매확정금액,
       CASE WHEN gc.sort_order > gr.sort_order THEN '하향' ELSE '상향' END AS 조정방향
FROM calc
JOIN tm_new.grade_policy gc ON gc.grade_code = calc.current_grade
JOIN tm_new.grade_policy gr ON gr.grade_code = calc.rule_grade
WHERE current_grade <> rule_grade
ORDER BY amt_1y DESC, member_id;

-- R3 요약 (현재등급 × 규칙상등급 교차표)
WITH confirmed AS (
  SELECT o.member_id,
         SUM(p.amount - COALESCE((SELECT SUM(pc.cancel_amount) FROM tm_new.payment_cancel pc
                                  WHERE pc.payment_id = p.payment_id), 0)) AS amt_1y
  FROM tm_new.orders o JOIN tm_new.payment p ON p.order_id = o.order_id
  WHERE o.status = '구매확정' AND o.ordered_at >= CURRENT_DATE - INTERVAL '1 year'
  GROUP BY o.member_id
), calc AS (
  SELECT m.grade_code AS current_grade,
         (SELECT g.grade_code FROM tm_new.grade_policy g WHERE g.min_amount <= COALESCE(c.amt_1y, 0)
          ORDER BY g.min_amount DESC LIMIT 1) AS rule_grade
  FROM tm_new.member m LEFT JOIN confirmed c ON c.member_id = m.member_id
  WHERE m.status <> 'WITHDRAWN'
)
SELECT current_grade AS 현재등급,
       SUM(CASE WHEN rule_grade = 'BRONZE' THEN 1 ELSE 0 END) AS "→BRONZE",
       SUM(CASE WHEN rule_grade = 'SILVER' THEN 1 ELSE 0 END) AS "→SILVER",
       SUM(CASE WHEN rule_grade = 'GOLD'   THEN 1 ELSE 0 END) AS "→GOLD",
       SUM(CASE WHEN rule_grade = 'VIP'    THEN 1 ELSE 0 END) AS "→VIP",
       SUM(CASE WHEN rule_grade <> current_grade THEN 1 ELSE 0 END) AS 불일치
FROM calc GROUP BY current_grade
ORDER BY MIN(CASE current_grade WHEN 'BRONZE' THEN 1 WHEN 'SILVER' THEN 2 WHEN 'GOLD' THEN 3 ELSE 4 END);

-- ------------------------------------------------------------
-- R4. 쿠폰별 사용 건수, 총 할인액, 쿠폰 사용 주문의 평균 객단가
--   사용 = 주문에 연결된 발급쿠폰(취소·반품 주문은 사용으로 보지 않음)
--   객단가 = 주문 1건당 결제금액(총액 − 할인)
-- ------------------------------------------------------------
SELECT c.coupon_id AS 쿠폰번호, c.coupon_name AS 쿠폰명,
       CASE c.discount_type WHEN 'RATE' THEN CAST(c.discount_value AS TEXT) || '%'
                            ELSE CAST(c.discount_value AS TEXT) || '원' END AS 할인,
       COUNT(o.order_id)              AS 사용건수,
       SUM(o.discount_amount)         AS 총할인액,
       ROUND(AVG(o.pay_amount))       AS 평균객단가,
       ROUND(AVG(o.total_amount))     AS 평균주문총액
FROM tm_new.coupon c
JOIN tm_new.member_coupon mc ON mc.coupon_id = c.coupon_id
JOIN tm_new.orders o         ON o.member_coupon_id = mc.member_coupon_id
WHERE o.status NOT IN ('취소', '반품')
GROUP BY c.coupon_id, c.coupon_name, c.discount_type, c.discount_value
ORDER BY 사용건수 DESC, 총할인액 DESC;

-- ------------------------------------------------------------
-- R5. 평균 배송 소요일(결제 → 도착) 택배사별 비교
-- ------------------------------------------------------------
SELECT cr.courier_name AS 택배사,
       COUNT(*) AS 도착건수,
       ROUND(AVG(d.delivered_at - CAST(p.paid_at AS DATE)), 2) AS 평균소요일,
       MIN(d.delivered_at - CAST(p.paid_at AS DATE)) AS 최소,
       MAX(d.delivered_at - CAST(p.paid_at AS DATE)) AS 최대,
       ROUND(AVG(d.shipped_at - CAST(p.paid_at AS DATE)), 2) AS 평균_결제후출고일,
       ROUND(AVG(d.delivered_at - d.shipped_at), 2) AS 평균_출고후도착일
FROM tm_new.delivery d
JOIN tm_new.payment p  ON p.order_id = d.order_id
JOIN tm_new.courier cr ON cr.courier_code = d.courier_code
WHERE d.delivered_at IS NOT NULL
GROUP BY cr.courier_name
ORDER BY 평균소요일;

-- ------------------------------------------------------------
-- R6. 평점 4.5 이상 + 리뷰 10개 이상 상품
--   (비노출 처리된 탈퇴회원 리뷰도 평점 통계에는 포함: 실제 구매자의 평가이므로)
-- ------------------------------------------------------------
SELECT pr.product_id AS 상품번호, pr.product_name AS 상품명,
       COUNT(*) AS 리뷰수, ROUND(AVG(CAST(r.rating AS NUMERIC)), 2) AS 평균평점
FROM tm_new.review r
JOIN tm_new.product pr ON pr.product_id = r.product_id
GROUP BY pr.product_id, pr.product_name
HAVING AVG(CAST(r.rating AS NUMERIC)) >= 4.5 AND COUNT(*) >= 10
ORDER BY 평균평점 DESC, 리뷰수 DESC;

-- ------------------------------------------------------------
-- R7. 장바구니에 7일 이상 담겨 있지만 구매하지 않은 상품 TOP 10
--   구매하지 않음 = 담은 시각 이후 같은 회원이 그 상품을 주문(취소 제외)한 적이 없음
-- ------------------------------------------------------------
SELECT pr.product_id AS 상품번호, pr.product_name AS 상품명,
       COUNT(*) AS 담아둔_회원수, SUM(ci.qty) AS 총수량,
       ROUND(AVG(CURRENT_DATE - CAST(ci.added_at AS DATE))) AS 평균_경과일
FROM tm_new.cart_item ci
JOIN tm_new.product pr ON pr.product_id = ci.product_id
WHERE ci.added_at <= CURRENT_DATE - INTERVAL '7 days'
  AND NOT EXISTS (
        SELECT 1 FROM tm_new.orders o JOIN tm_new.order_item oi ON oi.order_id = o.order_id
        WHERE o.member_id = ci.member_id AND oi.product_id = ci.product_id
          AND o.ordered_at >= ci.added_at AND o.status <> '취소')
GROUP BY pr.product_id, pr.product_name
ORDER BY 담아둔_회원수 DESC, 총수량 DESC, pr.product_id
LIMIT 10;
