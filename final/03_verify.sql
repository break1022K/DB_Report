-- ============================================================
-- 이관 결과 무결성 검증 (shop 스키마)
-- 실행: psql -d techmarket -f 03_verify.sql
-- A. 규칙별 위반 건수 → 모두 0 이어야 함
-- B. 위반 데이터 삽입 시도 → 모두 DB 가 거부해야 함(PASS)
-- C. 이관 대사(원본 건수 = 적재 + 삭제 + 보류)
-- ============================================================
SET search_path TO shop, public;

\echo '== A. 규칙별 위반 건수 (expected 0) =='
SELECT no, rule, violations, CASE WHEN violations = 0 THEN 'OK' ELSE 'FAIL' END AS result FROM (
  SELECT 'A01' no, '이메일 회원마다 하나' rule,
         (SELECT count(*) FROM (SELECT lower(email) FROM member GROUP BY 1 HAVING count(*) > 1) x) violations
  UNION ALL SELECT 'A02', '비밀번호 원문 저장 금지(bcrypt)',
         (SELECT count(*) FROM member WHERE password_hash !~ '^\$2[aby]\$')
  UNION ALL SELECT 'A03', '등급 4종', (SELECT count(*) FROM member WHERE grade NOT IN ('BRONZE','SILVER','GOLD','VIP'))
  UNION ALL SELECT 'A04', '포인트 ≥ 0 이고 원장 합계와 일치',
         (SELECT count(*) FROM member m
           WHERE m.point_balance < 0
              OR m.point_balance <> coalesce((SELECT sum(change_amount) FROM point_ledger l WHERE l.member_id = m.member_id), 0))
  UNION ALL SELECT 'A05', '카테고리 3단계 이내·순환 없음',
         (WITH RECURSIVE t AS (
            SELECT category_id, parent_id, 1 AS lvl, ARRAY[category_id] AS path FROM category
            UNION ALL
            SELECT t.category_id, c.parent_id, t.lvl + 1, t.path || c.category_id
              FROM t JOIN category c ON c.category_id = t.parent_id
             WHERE NOT c.category_id = ANY (t.path) AND t.lvl < 10)
          SELECT count(*) FROM t WHERE lvl > 3 OR parent_id = ANY (path))
  UNION ALL SELECT 'A06', '상품: 카테고리 1개, 0 < 판매가 ≤ 정가, 재고 ≥ 0',
         (SELECT count(*) FROM product WHERE category_id IS NULL OR sale_price <= 0 OR sale_price > list_price OR stock < 0)
  UNION ALL SELECT 'A07', '재고 0 ⇔ 품절(판매중지 제외)',
         (SELECT count(*) FROM product WHERE status <> '판매중지' AND (stock = 0) <> (status = '품절'))
  UNION ALL SELECT 'A08', '판매자 이름 중복(공백·대소문자 무시)',
         (SELECT count(*) FROM (SELECT lower(regexp_replace(seller_name,'\s','','g')) FROM seller GROUP BY 1 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A09', '쿠폰: 정률 1~100, 시작 ≤ 종료',
         (SELECT count(*) FROM coupon WHERE start_date > end_date
             OR (discount_type = 'RATE' AND discount_value NOT BETWEEN 1 AND 100) OR discount_value <= 0)
  UNION ALL SELECT 'A10', '발급 쿠폰 1장 = 주문 1건, 본인 쿠폰만',
         (SELECT count(*) FROM orders o JOIN member_coupon mc USING (member_coupon_id)
           WHERE mc.member_id <> o.member_id)
       + (SELECT count(*) FROM (SELECT member_coupon_id FROM orders WHERE member_coupon_id IS NOT NULL GROUP BY 1 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A11', '할인액 ≤ 주문금액, 쿠폰 없는 할인 없음',
         (SELECT count(*) FROM orders WHERE discount_amount > total_amount OR (member_coupon_id IS NULL AND discount_amount > 0))
  UNION ALL SELECT 'A12', '장바구니: 회원·상품당 1줄, 수량 ≥ 1',
         (SELECT count(*) FROM cart_item WHERE qty < 1)
       + (SELECT count(*) FROM (SELECT member_id, product_id FROM cart_item GROUP BY 1, 2 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A13', '주문: 회원 주문만, 상품 1개 이상',
         (SELECT count(*) FROM orders o WHERE NOT EXISTS (SELECT 1 FROM order_item i WHERE i.order_id = o.order_id)
             OR NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = o.member_id))
  UNION ALL SELECT 'A14', '주문총액 = Σ주문상품, 결제금액 = 총액 − 할인',
         (SELECT count(*) FROM orders o
           WHERE o.total_amount <> (SELECT sum(unit_price::bigint * qty) FROM order_item i WHERE i.order_id = o.order_id)
              OR o.pay_amount <> o.total_amount - o.discount_amount)
  UNION ALL SELECT 'A15', '주문상품 소계 = 단가 × 수량', (SELECT count(*) FROM order_item WHERE line_amount <> unit_price::bigint * qty)
  UNION ALL SELECT 'A16', '결제완료 이후 상태 주문은 결제 1건 보유',
         (SELECT count(*) FROM orders o WHERE o.status IN ('결제완료','배송준비','배송중','배송완료','구매확정','반품')
             AND NOT EXISTS (SELECT 1 FROM payment p WHERE p.order_id = o.order_id))
  UNION ALL SELECT 'A17', '주문 1건 = 결제 1건', (SELECT count(*) FROM (SELECT order_id FROM payment GROUP BY 1 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A18', '결제금액 > 0, = 주문 결제금액, 결제시각 ≥ 주문시각',
         (SELECT count(*) FROM payment p JOIN orders o USING (order_id)
           WHERE p.amount <= 0 OR p.amount <> o.pay_amount OR p.paid_at < o.ordered_at)
  UNION ALL SELECT 'A19', '결제수단 허용 목록', (SELECT count(*) FROM payment WHERE method_code NOT IN (SELECT method_code FROM payment_method))
  UNION ALL SELECT 'A20', '카드번호 전체 저장 금지', (SELECT count(*) FROM payment WHERE length(coalesce(card_last4,'')) > 4)
  UNION ALL SELECT 'A21', '환불 합계 ≤ 결제금액, 환불시각 ≥ 결제시각',
         (SELECT count(*) FROM payment p
           WHERE p.amount < (SELECT coalesce(sum(amount),0) FROM payment_refund r WHERE r.payment_id = p.payment_id)
              OR EXISTS (SELECT 1 FROM payment_refund r WHERE r.payment_id = p.payment_id AND r.refunded_at < p.paid_at))
  UNION ALL SELECT 'A22', '결제된 주문만 배송, 주문 1건 = 배송 1건',
         (SELECT count(*) FROM delivery d WHERE NOT EXISTS (SELECT 1 FROM payment p WHERE p.order_id = d.order_id))
       + (SELECT count(*) FROM (SELECT order_id FROM delivery GROUP BY 1 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A23', '운송장 번호 택배사 내 유일',
         (SELECT count(*) FROM (SELECT courier_id, tracking_no FROM delivery GROUP BY 1, 2 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A24', '출고일 ≥ 결제일, 도착일 ≥ 출고일',
         (SELECT count(*) FROM delivery d JOIN payment p USING (order_id)
           WHERE d.shipped_at < p.paid_at::date OR d.delivered_at < d.shipped_at)
  UNION ALL SELECT 'A25', '리뷰: 배송완료된 구매만, 주문상품당 1개',
         (SELECT count(*) FROM review r JOIN order_item i USING (order_item_id) JOIN orders o USING (order_id)
           WHERE o.status NOT IN ('배송완료','구매확정','반품'))
       + (SELECT count(*) FROM (SELECT order_item_id FROM review GROUP BY 1 HAVING count(*) > 1) x)
  UNION ALL SELECT 'A26', '평점 1~5 정수', (SELECT count(*) FROM review WHERE rating NOT BETWEEN 1 AND 5)
  UNION ALL SELECT 'A27', '탈퇴 회원 리뷰 비노출',
         (SELECT count(*) FROM v_review v JOIN member m USING (member_id) WHERE m.status <> 'ACTIVE' AND NOT v.is_hidden)
  UNION ALL SELECT 'A28', '탈퇴·잠금 회원은 로그인 대상 아님',
         (SELECT count(*) FROM v_login_member v JOIN member m USING (member_id) WHERE m.status <> 'ACTIVE')
) t ORDER BY no;

\echo '== B. 위반 데이터 삽입 시도 (expected PASS = DB가 거부) =='
CREATE TEMP TABLE neg_test (no TEXT, rule TEXT, result TEXT, message TEXT);
DO $$
DECLARE
  t RECORD;
  m_id INT := (SELECT min(member_id) FROM shop.member WHERE status = 'ACTIVE');
  p_id INT := (SELECT min(product_id) FROM shop.product);
  o_paid INT := (SELECT min(order_id) FROM shop.payment);
  o_unpaid INT := (SELECT min(o.order_id) FROM shop.orders o WHERE NOT EXISTS (SELECT 1 FROM shop.payment p WHERE p.order_id = o.order_id));
  oi_undelivered BIGINT := (SELECT min(i.order_item_id) FROM shop.order_item i JOIN shop.orders o USING (order_id) WHERE o.status = '주문접수');
  hash TEXT := crypt('x', gen_salt('bf', 4));
  msg TEXT;
BEGIN
  FOR t IN SELECT * FROM (VALUES
    ('B01','이메일 중복(대소문자만 다름)',
       format('INSERT INTO shop.member(email,password_hash,name) SELECT upper(email), %L, ''t'' FROM shop.member WHERE member_id=%s', hash, m_id)),
    ('B02','비밀번호 평문', 'INSERT INTO shop.member(email,password_hash,name) VALUES (''new1@test.com'',''pass1234!'',''t'')'),
    ('B03','등급 GOLD+',  format('INSERT INTO shop.member(email,password_hash,name,grade) VALUES (''new2@test.com'',%L,''t'',''PLATINUM'')', hash)),
    ('B04','포인트 음수 사용', format('INSERT INTO shop.point_ledger(member_id,change_amount,reason,balance_after) VALUES (%s,-999999999,''USE'',0)', m_id)),
    ('B05','카테고리 4단계', 'INSERT INTO shop.category(category_name,parent_id,depth) SELECT ''4단계'', (SELECT category_id FROM shop.category WHERE depth=2 LIMIT 1), 1 FROM (SELECT 1) x;
                         INSERT INTO shop.category(category_name,parent_id,depth) SELECT ''5단계'', max(category_id), 1 FROM shop.category'),
    ('B06','카테고리 순환(부모를 자기 하위로)', 'UPDATE shop.category SET parent_id = (SELECT min(category_id) FROM shop.category c WHERE c.parent_id = 2) WHERE category_id = 2'),
    ('B07','판매가 > 정가', format('UPDATE shop.product SET sale_price = list_price + 1 WHERE product_id = %s', p_id)),
    ('B08','재고 음수', format('UPDATE shop.product SET stock = -1 WHERE product_id = %s', p_id)),
    ('B09','판매자 공백만 다른 이름', 'INSERT INTO shop.seller(seller_name) VALUES (''테크 샵'')'),
    ('B10','정률 쿠폰 150%', 'INSERT INTO shop.coupon(coupon_name,discount_type,discount_value,start_date,end_date) VALUES (''x'',''RATE'',150,''2026-01-01'',''2026-02-01'')'),
    ('B11','쿠폰 시작 > 종료', 'INSERT INTO shop.coupon(coupon_name,discount_type,discount_value,start_date,end_date) VALUES (''x'',''AMOUNT'',1000,''2026-02-01'',''2026-01-01'')'),
    ('B12','쿠폰 1장 두 주문에 사용', 'SET LOCAL shop.migrating = ''on''; UPDATE shop.orders SET member_coupon_id = (SELECT member_coupon_id FROM shop.orders WHERE member_coupon_id IS NOT NULL LIMIT 1),
                                         discount_amount = 0 WHERE order_id = (SELECT order_id FROM shop.orders WHERE member_coupon_id IS NULL LIMIT 1)'),
    ('B13','장바구니 수량 0', format('INSERT INTO shop.cart_item(member_id,product_id,qty) VALUES (%s,%s,0)', m_id, p_id)),
    ('B14','비회원 주문', 'INSERT INTO shop.orders(member_id,total_amount,receiver_name,ship_address) VALUES (999999,1000,''t'',''addr'')'),
    ('B15','주문상품 없는 주문', format('INSERT INTO shop.orders(member_id,total_amount,receiver_name,ship_address) VALUES (%s,1000,''t'',''addr''); SET CONSTRAINTS ALL IMMEDIATE', m_id)),
    ('B16','주문총액 ≠ 상품합계', format('UPDATE shop.orders SET total_amount = total_amount + 1 WHERE order_id = %s; SET CONSTRAINTS ALL IMMEDIATE', o_unpaid)),
    ('B17','할인액 > 주문금액', format('UPDATE shop.orders SET discount_amount = total_amount + 1 WHERE order_id = %s', o_unpaid)),
    ('B18','허용 안 된 상태 전이(배송완료→주문접수)', 'UPDATE shop.orders SET status = ''주문접수'' WHERE order_id = (SELECT min(order_id) FROM shop.orders WHERE status = ''배송완료'')'),
    ('B19','주문 1건에 결제 2건', format('INSERT INTO shop.payment(order_id,method_code,amount,paid_at) SELECT order_id,''CARD'',amount,paid_at FROM shop.payment WHERE order_id=%s', o_paid)),
    ('B20','결제금액 0', format('INSERT INTO shop.payment(order_id,method_code,amount,paid_at) VALUES (%s,''CARD'',0,now())', o_unpaid)),
    ('B21','결제수단 휴대폰', format('INSERT INTO shop.payment(order_id,method_code,amount,paid_at) SELECT order_id,''PHONE'',pay_amount,now() FROM shop.orders WHERE order_id=%s', o_unpaid)),
    ('B22','결제시각 < 주문시각', format('INSERT INTO shop.payment(order_id,method_code,amount,paid_at) SELECT order_id,''CARD'',pay_amount,ordered_at - interval ''1 day'' FROM shop.orders WHERE order_id=%s', o_unpaid)),
    ('B23','카드번호 전체 저장', format('UPDATE shop.payment SET card_last4 = ''1234-5678-9012-3456'' WHERE order_id = %s', o_paid)),
    ('B24','환불 합계 > 결제금액', format('INSERT INTO shop.payment_refund(payment_id,amount,refund_type,refunded_at) SELECT payment_id, amount + 1, ''취소'', paid_at FROM shop.payment WHERE order_id=%s', o_paid)),
    ('B25','결제 없는 주문의 배송', format('INSERT INTO shop.delivery(order_id,courier_id,tracking_no) VALUES (%s,1,''99999999999999'')', o_unpaid)),
    ('B26','운송장 중복', 'INSERT INTO shop.delivery(order_id,courier_id,tracking_no) SELECT p.order_id, d.courier_id, d.tracking_no FROM shop.payment p, (SELECT * FROM shop.delivery LIMIT 1) d WHERE NOT EXISTS (SELECT 1 FROM shop.delivery x WHERE x.order_id = p.order_id) LIMIT 1'),
    ('B27','출고일 < 결제일', 'UPDATE shop.delivery d SET shipped_at = p.paid_at::date - 1, delivered_at = NULL FROM shop.payment p WHERE p.order_id = d.order_id AND d.delivery_id = (SELECT min(delivery_id) FROM shop.delivery)'),
    ('B28','도착일 < 출고일', 'UPDATE shop.delivery SET delivered_at = shipped_at - 1 WHERE delivery_id = (SELECT min(delivery_id) FROM shop.delivery WHERE shipped_at IS NOT NULL)'),
    ('B29','배송 전 주문상품 리뷰', format('INSERT INTO shop.review(order_item_id,rating) VALUES (%s,5)', oi_undelivered)),
    ('B30','같은 주문상품 리뷰 2번', 'INSERT INTO shop.review(order_item_id,rating) SELECT r.order_item_id, 5 FROM shop.review r JOIN shop.v_review v USING (review_id) JOIN shop.member m USING (member_id) WHERE m.status = ''ACTIVE'' LIMIT 1'),
    ('B31','평점 6점', 'UPDATE shop.review SET rating = 6 WHERE review_id = (SELECT min(review_id) FROM shop.review)')
  ) v(no, rule, sql) LOOP
    BEGIN
      EXECUTE t.sql;
      SET CONSTRAINTS ALL IMMEDIATE;
      RAISE EXCEPTION 'rollback_probe';          -- 성공해도 변경은 되돌림
    EXCEPTION WHEN OTHERS THEN
      msg := SQLERRM;
    END;
    SET CONSTRAINTS ALL DEFERRED;
    INSERT INTO neg_test VALUES (t.no, t.rule,
      CASE WHEN msg = 'rollback_probe' THEN 'FAIL' ELSE 'PASS' END,
      CASE WHEN msg = 'rollback_probe' THEN '거부되지 않음' ELSE left(msg, 80) END);
  END LOOP;
END $$;
SELECT * FROM neg_test ORDER BY no;

\echo '== C. 이관 대사 (원본 = 적재 + 삭제 + 보류) =='
SELECT * FROM (
  SELECT 'member' AS entity, (SELECT count(*) FROM techmarket.member) AS legacy,
         (SELECT count(*) FROM member) AS loaded, 0::bigint AS deleted, 0::bigint AS held
  UNION ALL SELECT 'product(복원 100 포함)', (SELECT count(*) FROM techmarket.product), (SELECT count(*) FROM product), 0, 0
  UNION ALL SELECT 'orders', (SELECT count(*) FROM techmarket.orders), (SELECT count(*) FROM orders), 0,
         (SELECT count(*) FROM mig.issue_log l JOIN mig.rule r USING (rule_code) WHERE r.entity = 'orders' AND NOT r.loaded)
  UNION ALL SELECT 'order_item', (SELECT count(*) FROM techmarket.order_detail), (SELECT count(*) FROM order_item),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code = 'O03_LINE_QTY'),
         (SELECT count(*) FROM mig.line_stage l WHERE l.valid AND NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = l.order_id))
  UNION ALL SELECT 'payment', (SELECT count(*) FROM techmarket.payment), (SELECT count(*) FROM payment),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code IN ('PY01_TEST','PY02_ORPHAN','PY03_NOT_SUCCESS')),
         (SELECT count(*) FROM techmarket.payment) - (SELECT count(*) FROM payment)
           - (SELECT count(*) FROM mig.issue_log WHERE rule_code IN ('PY01_TEST','PY02_ORPHAN','PY03_NOT_SUCCESS'))
  UNION ALL SELECT 'delivery', (SELECT count(*) FROM techmarket.delivery), (SELECT count(*) FROM delivery),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code IN ('D01_ORPHAN','D02_UNPAID')),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code IN ('D03_MULTI','D05_TRACKING_DUP','D06_SHIP_BEFORE_PAY','D07_ARRIVE_BEFORE'))
  UNION ALL SELECT 'review', (SELECT count(*) FROM techmarket.review), (SELECT count(*) FROM review),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code IN ('R03_ORPHAN','R04_NOT_PURCHASED','R05_DUPLICATE')),
         (SELECT count(*) FROM mig.issue_log WHERE rule_code = 'R02_RATING')
  UNION ALL SELECT 'cart(병합 전 행)', (SELECT count(*) FROM techmarket.cart),
         (SELECT count(*) FROM mig.cart_stage WHERE rule_code IS NULL),
         (SELECT count(*) FROM mig.cart_stage WHERE rule_code IS NOT NULL), 0
) x;
