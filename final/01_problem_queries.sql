-- ============================================================
-- 기존 DB(techmarket) 문제점 근거 쿼리
-- 실행: psql -d techmarket -f 01_problem_queries.sql
-- 각 쿼리는 규칙 위반 건수를 반환한다. 결과 요약은 맨 아래 표.
-- ============================================================
SET search_path TO techmarket;
CREATE OR REPLACE FUNCTION pg_temp.d(t TEXT) RETURNS DATE LANGUAGE plpgsql AS $$
BEGIN
  RETURN CASE
    WHEN t ~ '^\d{4}-\d{2}-\d{2}' THEN substr(t,1,10)::date
    WHEN t ~ '^\d{4}/\d{2}/\d{2}' THEN to_date(substr(t,1,10),'YYYY/MM/DD')
    WHEN t ~ '^\d{8}'            THEN to_date(substr(t,1,8),'YYYYMMDD')
    WHEN t ~ '^\d{2}-\d{2}-\d{4}$' THEN to_date(t,'MM-DD-YYYY')
    WHEN t ~ '^\d{2}\.\d{2}\.\d{2}$' THEN to_date(t,'YY.MM.DD') END;
EXCEPTION WHEN OTHERS THEN RETURN NULL;
END $$;
CREATE TEMP TABLE problem_result (id TEXT PRIMARY KEY, area TEXT, problem TEXT, cnt BIGINT);

-- [S01] 구조 | PK 가 없는 테이블
--   위반 규칙: 모든 엔터티 식별 가능
--   해결: 전 테이블 PK 선언(IDENTITY), 연결 테이블은 복합 PK
INSERT INTO problem_result SELECT 'S01', '구조', 'PK 가 없는 테이블', (SELECT count(*) FROM information_schema.tables t WHERE t.table_schema='techmarket' AND NOT EXISTS (SELECT 1 FROM information_schema.table_constraints c WHERE c.table_schema=t.table_schema AND c.table_name=t.table_name AND c.constraint_type='PRIMARY KEY'));

-- [S02] 구조 | FK 제약이 0개 — FK 없는 테이블 수(전체 10개)
--   위반 규칙: 참조 무결성
--   해결: 모든 관계에 FK 선언(주문→회원, 배송→결제 등 24개)
INSERT INTO problem_result SELECT 'S02', '구조', 'FK 제약이 0개 — FK 없는 테이블 수(전체 10개)', (SELECT count(*) FROM information_schema.tables t WHERE t.table_schema='techmarket' AND NOT EXISTS (SELECT 1 FROM information_schema.table_constraints c WHERE c.table_schema=t.table_schema AND c.table_name=t.table_name AND c.constraint_type='FOREIGN KEY'));

-- [S03] 구조 | 날짜·금액·포인트를 문자열(VARCHAR)로 저장
--   위반 규칙: 타입 무결성
--   해결: DATE/TIMESTAMP/INT/BIGINT 로 변경, mig.to_ts()/to_num() 로 변환
INSERT INTO problem_result SELECT 'S03', '구조', '날짜·금액·포인트를 문자열(VARCHAR)로 저장', (SELECT count(*) FROM information_schema.columns WHERE table_schema='techmarket' AND data_type='character varying' AND column_name IN ('join_date','birth','reg_date','start_date','end_date','order_date','pay_date','ship_date','arrive_date','write_date','add_date','price','point'));

-- [S04] 구조 | 반정규화 중복 컬럼(주문자명·연락처, 소계, 작성자명, 카테고리명, 배송주소 등)
--   위반 규칙: 정규화(갱신 이상)
--   해결: 컬럼 제거, 소계·결제금액은 GENERATED 컬럼, coupon_list 는 member_coupon 테이블로 분리
INSERT INTO problem_result SELECT 'S04', '구조', '반정규화 중복 컬럼(주문자명·연락처, 소계, 작성자명, 카테고리명, 배송주소 등)', (SELECT count(*) FROM information_schema.columns WHERE table_schema='techmarket' AND (table_name, column_name) IN (('orders','member_name'),('orders','member_phone'),('order_detail','subtotal'),('review','writer_name'),('product','category'),('delivery','address'),('delivery','receiver'),('member','coupon_list')));

-- [M01] 회원 | 이메일 중복(같은 이메일 2명 이상)
--   위반 규칙: 이메일은 회원마다 하나
--   해결: UNIQUE INDEX (lower(email)); 이관 시 가입일 가장 이른 회원만 유지, 나머지 LOCKED (M02)
INSERT INTO problem_result SELECT 'M01', '회원', '이메일 중복(같은 이메일 2명 이상)', (SELECT count(*) - count(DISTINCT lower(btrim(email))) FROM member);

-- [M02] 회원 | 이메일 형식 오류(@ 누락)
--   위반 규칙: 로그인 ID 유효성
--   해결: CHECK 정규식; @ 삽입 수정 (M01)
INSERT INTO problem_result SELECT 'M02', '회원', '이메일 형식 오류(@ 누락)', (SELECT count(*) FROM member WHERE email !~ '^[^@ ]+@[^@ ]+\.[a-z]+$');

-- [M03] 회원 | 비밀번호 평문 저장
--   위반 규칙: 비밀번호 원문 저장 금지
--   해결: password_hash(bcrypt) + CHECK; crypt() 로 변환 (M03)
INSERT INTO problem_result SELECT 'M03', '회원', '비밀번호 평문 저장', (SELECT count(*) FROM member WHERE password !~ '^\$2[aby]\$');

-- [M04] 회원 | 등급 표기 비표준(11종: 골드/Gold/vip/일반/빈값…)
--   위반 규칙: 등급 4종
--   해결: grade_policy FK; 표기 통일 (M04)
INSERT INTO problem_result SELECT 'M04', '회원', '등급 표기 비표준(11종: 골드/Gold/vip/일반/빈값…)', (SELECT count(*) FROM member WHERE grade IS NULL OR grade NOT IN ('BRONZE','SILVER','GOLD','VIP'));

-- [M05] 회원 | 포인트 음수(-500)
--   위반 규칙: 포인트 ≥ 0
--   해결: CHECK(point_balance ≥ 0); 0 으로 수정 (M05)
INSERT INTO problem_result SELECT 'M05', '회원', '포인트 음수(-500)', (SELECT count(*) FROM member WHERE regexp_replace(point,'[^0-9-]','','g') ~ '^-');

-- [M06] 회원 | 포인트 문자열("35,905","1889P") · 내역 추적 불가
--   위반 규칙: 포인트 정수, 적립·사용 내역 추적
--   해결: point_ledger 원장 + 트리거로 잔액 관리 (M06)
INSERT INTO problem_result SELECT 'M06', '회원', '포인트 문자열("35,905","1889P") · 내역 추적 불가', (SELECT count(*) FROM member WHERE point !~ '^[0-9]+$');

-- [M07] 회원 | 생년월일 형식 5종 혼재 + 불가능한 날짜(0000-00-00)
--   위반 규칙: 타입 무결성
--   해결: DATE 타입; 형식 변환, 불가능 날짜 NULL (M07)
INSERT INTO problem_result SELECT 'M07', '회원', '생년월일 형식 5종 혼재 + 불가능한 날짜(0000-00-00)', (SELECT count(*) FROM member WHERE birth !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR birth = '0000-00-00');

-- [M08] 회원 | 탈퇴 여부 표기 5종(Y/N/1/0/NULL)
--   위반 규칙: 탈퇴 회원 로그인 불가
--   해결: status CHECK(ACTIVE/WITHDRAWN/LOCKED) + v_login_member 뷰 (M08)
INSERT INTO problem_result SELECT 'M08', '회원', '탈퇴 여부 표기 5종(Y/N/1/0/NULL)', (SELECT count(*) FROM member WHERE is_deleted IS NULL OR is_deleted NOT IN ('Y','N'));

-- [M09] 회원 | 휴대폰 번호 BIGINT 저장 → 앞자리 0 소실
--   위반 규칙: 타입 무결성
--   해결: VARCHAR + 형식 CHECK; 010-XXXX-XXXX 변환 (M09)
INSERT INTO problem_result SELECT 'M09', '회원', '휴대폰 번호 BIGINT 저장 → 앞자리 0 소실', (SELECT count(*) FROM member WHERE phone::text !~ '^0');

-- [M10] 회원 | coupon_list 다중값 컬럼에 없는 쿠폰 id 포함
--   위반 규칙: 1정규형·참조 무결성
--   해결: member_coupon 테이블 분리 (MC01~MC03)
INSERT INTO problem_result SELECT 'M10', '회원', 'coupon_list 다중값 컬럼에 없는 쿠폰 id 포함', (SELECT count(DISTINCT member_id) FROM member, unnest(string_to_array(coupon_list, ',')) x WHERE x::int NOT IN (SELECT coupon_id FROM coupon));

-- [C01] 카테고리 | cat_id 중복(3 이 두 번)
--   위반 규칙: PK 유일
--   해결: PK; 하나로 정리 (C01)
INSERT INTO problem_result SELECT 'C01', '카테고리', 'cat_id 중복(3 이 두 번)', (SELECT count(*) - count(DISTINCT cat_id) FROM category);

-- [C02] 카테고리 | 순환 참조(3↔29, 관련 행 수)
--   위반 규칙: 자기·하위를 부모로 금지
--   해결: depth = 부모 depth + 1 트리거 → 순환 원천 불가 (C02)
INSERT INTO problem_result SELECT 'C02', '카테고리', '순환 참조(3↔29, 관련 행 수)', (SELECT count(*) FROM category a JOIN category b ON a.parent_id = b.cat_id AND b.parent_id = a.cat_id);

-- [C03] 카테고리 | 존재하지 않는 부모(99)
--   위반 규칙: 참조 무결성
--   해결: FK; 대분류로 승격 (C04)
INSERT INTO problem_result SELECT 'C03', '카테고리', '존재하지 않는 부모(99)', (SELECT count(*) FROM category c WHERE parent_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM category p WHERE p.cat_id = c.parent_id));

-- [C04] 카테고리 | 중복 등록 카테고리(가전 27, 디지털기기 28, "노트북 " 29)
--   위반 규칙: 중복 금지
--   해결: UNIQUE NULLS NOT DISTINCT(parent_id, name); 통합 (C03)
INSERT INTO problem_result SELECT 'C04', '카테고리', '중복 등록 카테고리(가전 27, 디지털기기 28, "노트북 " 29)', (SELECT count(*) FROM category WHERE cat_id IN (27, 28, 29));

-- [C05] 카테고리 | use_yn 표기 혼재(Y/y/1/N)
--   위반 규칙: 타입 무결성
--   해결: BOOLEAN (C05)
INSERT INTO problem_result SELECT 'C05', '카테고리', 'use_yn 표기 혼재(Y/y/1/N)', (SELECT count(*) FROM category WHERE use_yn NOT IN ('Y','N'));

-- [P01] 상품 | category 텍스트와 cat_id 불일치
--   cat_id 3 은 '노트북'과 '노트북(중복ID)' 두 행이다. 중복ID 행은 C01 에서 지우는 행이므로 비교에서 뺀다.
--   위반 규칙: 상품은 하나의 카테고리
--   해결: category 텍스트 컬럼 제거, category_id FK 하나만 (P02)
INSERT INTO problem_result SELECT 'P01', '상품', 'category 텍스트와 cat_id 불일치', (SELECT count(*) FROM product p JOIN category c USING (cat_id) WHERE c.cat_name NOT LIKE '%(중복ID)%' AND btrim(c.cat_name) <> p.category);

-- [P02] 상품 | 존재하지 않는 cat_id
--   위반 규칙: 참조 무결성
--   해결: FK NOT NULL; 텍스트로 결정 (P01)
INSERT INTO problem_result SELECT 'P02', '상품', '존재하지 않는 cat_id', (SELECT count(*) FROM product WHERE cat_id NOT IN (SELECT cat_id FROM category));

-- [P03] 상품 | 정가가 문자열("1,290,000원")
--   위반 규칙: 정가 > 0 정수
--   해결: INT + CHECK > 0 (P03)
INSERT INTO problem_result SELECT 'P03', '상품', '정가가 문자열("1,290,000원")', (SELECT count(*) FROM product WHERE price !~ '^[0-9]+$');

-- [P04] 상품 | 판매가 0 이하
--   위반 규칙: 판매가 > 0
--   해결: CHECK; 정가로 수정 + 판매중지 (P04)
INSERT INTO problem_result SELECT 'P04', '상품', '판매가 0 이하', (SELECT count(*) FROM product WHERE sale_price <= 0);

-- [P05] 상품 | 판매가 > 정가
--   위반 규칙: 판매가 ≤ 정가
--   해결: CHECK(sale_price ≤ list_price); 정가로 제한 (P05)
INSERT INTO problem_result SELECT 'P05', '상품', '판매가 > 정가', (SELECT count(*) FROM product WHERE sale_price > regexp_replace(price,'[^0-9]','','g')::int);

-- [P06] 상품 | 재고 음수
--   위반 규칙: 재고 ≥ 0
--   해결: CHECK; 0 으로 수정 (P06)
INSERT INTO problem_result SELECT 'P06', '상품', '재고 음수', (SELECT count(*) FROM product WHERE stock < 0);

-- [P07] 상품 | 재고가 있는데 품절 표시
--   위반 규칙: 재고 0 ⇔ 품절
--   해결: CHECK + 상태 자동전환 트리거 (P07)
INSERT INTO problem_result SELECT 'P07', '상품', '재고가 있는데 품절 표시', (SELECT count(*) FROM product WHERE stock > 0 AND status IN ('품절','soldout'));

-- [P08] 상품 | 상태 표기 6종(SALE/soldout/1/중지…)
--   위반 규칙: 상태 3종
--   해결: CHECK IN (판매중, 품절, 판매중지) (P07)
INSERT INTO problem_result SELECT 'P08', '상품', '상태 표기 6종(SALE/soldout/1/중지…)', (SELECT count(*) FROM product WHERE status NOT IN ('판매중','품절','판매중지'));

-- [P09] 상품 | 같은 판매자가 다른 이름으로 등록(디지털몰/디지털 몰, "테크샵 ")
--   위반 규칙: 판매자 중복 금지
--   해결: seller 테이블 + 정규화 키 UNIQUE (S01)
INSERT INTO problem_result SELECT 'P09', '상품', '같은 판매자가 다른 이름으로 등록(디지털몰/디지털 몰, "테크샵 ")', (SELECT count(DISTINCT seller_name) - count(DISTINCT lower(regexp_replace(seller_name,'\s','','g'))) FROM product);

-- [CP01] 쿠폰 | 할인유형 표기 6종(%/rate/RATE/AMT/원)
--   위반 규칙: 정률/정액
--   해결: CHECK IN (RATE, AMOUNT) (CP01)
INSERT INTO problem_result SELECT 'CP01', '쿠폰', '할인유형 표기 6종(%/rate/RATE/AMT/원)', (SELECT count(*) FROM coupon WHERE discount_type NOT IN ('RATE','AMOUNT'));

-- [CP02] 쿠폰 | 정률 할인 1~100% 범위 밖(150, 120, -10)
--   위반 규칙: 정률 1~100%
--   해결: CHECK; 쿠폰·사용 주문 보류 (CP05, O09)
INSERT INTO problem_result SELECT 'CP02', '쿠폰', '정률 할인 1~100% 범위 밖(150, 120, -10)', (SELECT count(*) FROM coupon WHERE upper(discount_type) IN ('%','RATE') AND discount_rate NOT BETWEEN 1 AND 100);

-- [CP03] 쿠폰 | 시작일 > 종료일
--   위반 규칙: 시작일 ≤ 종료일
--   해결: CHECK; 날짜 교환 (CP03)
INSERT INTO problem_result SELECT 'CP03', '쿠폰', '시작일 > 종료일', (SELECT count(*) FROM coupon WHERE pg_temp.d(start_date) > pg_temp.d(end_date));

-- [CP04] 쿠폰 | coupon_id 중복(24)
--   위반 규칙: PK 유일
--   해결: PK; 25 로 재부여 (CP02)
INSERT INTO problem_result SELECT 'CP04', '쿠폰', 'coupon_id 중복(24)', (SELECT count(*) - count(DISTINCT coupon_id) FROM coupon);

-- [CP05] 쿠폰 | 주문에 쓰였지만 쿠폰 마스터에 없는 쿠폰(51~60)
--   위반 규칙: 참조 무결성
--   해결: FK; 복원 후 검토 (CP06)
INSERT INTO problem_result SELECT 'CP05', '쿠폰', '주문에 쓰였지만 쿠폰 마스터에 없는 쿠폰(51~60)', (SELECT count(*) FROM orders WHERE coupon_id IS NOT NULL AND coupon_id NOT IN (SELECT coupon_id FROM coupon));

-- [CT01] 장바구니 | 같은 회원·상품이 여러 줄
--   위반 규칙: 같은 상품은 한 줄
--   해결: PK(member_id, product_id); 수량 합산 (CT04)
INSERT INTO problem_result SELECT 'CT01', '장바구니', '같은 회원·상품이 여러 줄', (SELECT count(*) FROM (SELECT member_id, product_id FROM cart GROUP BY 1, 2 HAVING count(*) > 1) x);

-- [CT02] 장바구니 | 수량 1 미만(0, -3)
--   위반 규칙: 수량 ≥ 1
--   해결: CHECK; 삭제 (CT02)
INSERT INTO problem_result SELECT 'CT02', '장바구니', '수량 1 미만(0, -3)', (SELECT count(*) FROM cart WHERE qty < 1);

-- [CT03] 장바구니 | 없는 회원·상품의 장바구니
--   위반 규칙: 회원만 사용
--   해결: FK; 삭제 (CT01)
INSERT INTO problem_result SELECT 'CT03', '장바구니', '없는 회원·상품의 장바구니', (SELECT count(*) FROM cart c WHERE NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = c.member_id) OR NOT EXISTS (SELECT 1 FROM product p WHERE p.product_id = c.product_id));

-- [O01] 주문 | order_id 중복(내용이 다른 2건씩)
--   위반 규칙: PK 유일
--   해결: PK; 귀속 판단 불가로 보류 (O01)
INSERT INTO problem_result SELECT 'O01', '주문', 'order_id 중복(내용이 다른 2건씩)', (SELECT count(*) FROM (SELECT order_id FROM orders GROUP BY 1 HAVING count(*) > 1) x);

-- [O02] 주문 | 회원 없는 주문(member_id NULL 36건 포함)
--   위반 규칙: 주문은 회원만
--   해결: FK NOT NULL; 법정 보관 위해 보류 (O02)
INSERT INTO problem_result SELECT 'O02', '주문', '회원 없는 주문(member_id NULL 36건 포함)', (SELECT count(*) FROM orders o WHERE member_id IS NULL OR NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = o.member_id));

-- [O03] 주문 | 없는 주문을 가리키는 주문상세
--   위반 규칙: 참조 무결성
--   해결: FK
INSERT INTO problem_result SELECT 'O03', '주문', '없는 주문을 가리키는 주문상세', (SELECT count(*) FROM order_detail d WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = d.order_id));

-- [O04] 주문 | 없는 상품을 가리키는 주문상세(상품 301~400)
--   위반 규칙: 참조 무결성
--   해결: FK; 판매중지 상품으로 복원 (P08)
INSERT INTO problem_result SELECT 'O04', '주문', '없는 상품을 가리키는 주문상세(상품 301~400)', (SELECT count(*) FROM order_detail d WHERE NOT EXISTS (SELECT 1 FROM product p WHERE p.product_id = d.product_id));

-- [O05] 주문 | 수량 0 이하 주문상품
--   위반 규칙: 주문 상품 1개 이상
--   해결: CHECK(qty ≥ 1); 삭제 (O03)
INSERT INTO problem_result SELECT 'O05', '주문', '수량 0 이하 주문상품', (SELECT count(*) FROM order_detail WHERE qty <= 0);

-- [O06] 주문 | 수량 999 이상치(정상 1~4)
--   위반 규칙: 입력값 유효성
--   해결: 주문 전체 보류 (O15)
INSERT INTO problem_result SELECT 'O06', '주문', '수량 999 이상치(정상 1~4)', (SELECT count(*) FROM order_detail WHERE qty >= 999);

-- [O07] 주문 | 소계 ≠ 단가 × 수량
--   위반 규칙: 파생값 정합성
--   해결: line_amount GENERATED 컬럼 (O04)
INSERT INTO problem_result SELECT 'O07', '주문', '소계 ≠ 단가 × 수량', (SELECT count(*) FROM order_detail WHERE subtotal <> price * qty);

-- [O08] 주문 | 주문총액 ≠ 주문상품 합계
--   위반 규칙: 총액 = Σ주문상품
--   해결: 지연 제약 트리거로 강제; 재계산 (O06)
INSERT INTO problem_result SELECT 'O08', '주문', '주문총액 ≠ 주문상품 합계', (SELECT count(*) FROM orders o JOIN (SELECT order_id, sum(price * qty) s FROM order_detail GROUP BY 1) d USING (order_id) WHERE o.total_price <> d.s);

-- [O09] 주문 | 할인액 > 주문총액 또는 음수
--   위반 규칙: 할인액 ≤ 주문금액
--   해결: CHECK; 보류 (O14)
INSERT INTO problem_result SELECT 'O09', '주문', '할인액 > 주문총액 또는 음수', (SELECT count(*) FROM orders WHERE discount > total_price OR discount < 0);

-- [O10] 주문 | 쿠폰 없이 할인액 존재
--   위반 규칙: 할인 근거
--   해결: CHECK(쿠폰 없으면 할인 0); 보류 (O08)
INSERT INTO problem_result SELECT 'O10', '주문', '쿠폰 없이 할인액 존재', (SELECT count(*) FROM orders WHERE coupon_id IS NULL AND discount <> 0);

-- [O11] 주문 | 쿠폰 사용기간 밖 주문 또는 최소주문금액 미달
--   위반 규칙: 쿠폰 사용 조건
--   해결: 쿠폰 검사 트리거; 이관 후 정산 검토 (O10)
INSERT INTO problem_result SELECT 'O11', '주문', '쿠폰 사용기간 밖 주문 또는 최소주문금액 미달', (SELECT count(*) FROM orders o JOIN coupon c USING (coupon_id) WHERE pg_temp.d(o.order_date) NOT BETWEEN least(pg_temp.d(c.start_date), pg_temp.d(c.end_date)) AND greatest(pg_temp.d(c.start_date), pg_temp.d(c.end_date)) OR o.total_price < coalesce(c.min_order, 0));

-- [O12] 주문 | 같은 회원이 같은 쿠폰을 여러 주문에 사용
--   위반 규칙: 쿠폰 1장 = 주문 1건
--   해결: orders.member_coupon_id UNIQUE (MC03)
INSERT INTO problem_result SELECT 'O12', '주문', '같은 회원이 같은 쿠폰을 여러 주문에 사용', (SELECT count(*) FROM (SELECT member_id, coupon_id FROM orders WHERE coupon_id IS NOT NULL GROUP BY 1, 2 HAVING count(*) > 1) x);

-- [O13] 주문 | 상태 표기 12종(3/5/DONE/PAID/SHIPPING/주문완료…)
--   위반 규칙: 상태 8종 + 이력
--   해결: CHECK + 전이표 + order_status_history (O07)
INSERT INTO problem_result SELECT 'O13', '주문', '상태 표기 12종(3/5/DONE/PAID/SHIPPING/주문완료…)', (SELECT count(*) FROM orders WHERE status NOT IN ('주문접수','결제완료','배송준비','배송중','배송완료','구매확정','취소','반품'));

-- [O14] 주문 | 주문 테이블의 주문자명이 회원명과 다름
--   위반 규칙: 정규화
--   해결: 주문자명 컬럼 제거(수령인만 보관)
INSERT INTO problem_result SELECT 'O14', '주문', '주문 테이블의 주문자명이 회원명과 다름', (SELECT count(*) FROM orders o JOIN member m USING (member_id) WHERE o.member_name <> m.name);

-- [O15] 주문 | 배송지가 orders 와 delivery 에 이중 저장되고 서로 다름
--   위반 규칙: 배송지는 주문 시 입력
--   해결: orders.ship_address 하나만 보관 (O13)
INSERT INTO problem_result SELECT 'O15', '주문', '배송지가 orders 와 delivery 에 이중 저장되고 서로 다름', (SELECT count(*) FROM delivery d JOIN orders o USING (order_id) WHERE d.address <> o.ship_address);

-- [O16] 주문 | 결제완료 이후 상태인데 승인된 결제가 없음("배송완료인데 결제 없는 주문")
--   위반 규칙: 결제 끝난 주문만 진행
--   해결: 배송 FK → payment; 보류 (O11)
INSERT INTO problem_result SELECT 'O16', '주문', '결제완료 이후 상태인데 승인된 결제가 없음("배송완료인데 결제 없는 주문")', (SELECT count(*) FROM orders o WHERE status IN ('결제완료','PAID','배송준비','3','배송중','SHIPPING','배송완료','5','DONE','반품') AND NOT EXISTS (SELECT 1 FROM payment p WHERE p.order_id = o.order_id AND p.pay_status IN ('완료','SUCCESS','Y') AND p.amount > 0));

-- [PY01] 결제 | pay_id 중복
--   위반 규칙: PK 유일
--   해결: PK
INSERT INTO problem_result SELECT 'PY01', '결제', 'pay_id 중복', (SELECT count(*) - count(DISTINCT pay_id) FROM payment);

-- [PY02] 결제 | 테스트 결제 잔존(2026-01-01 00:00, 9,900원)
--   위반 규칙: 운영 데이터 정합성
--   해결: 삭제 (PY01)
INSERT INTO problem_result SELECT 'PY02', '결제', '테스트 결제 잔존(2026-01-01 00:00, 9,900원)', (SELECT count(*) FROM payment WHERE pay_date = '2026-01-01 00:00:00' AND amount = 9900);

-- [PY03] 결제 | 주문 1건에 결제 여러 건
--   위반 규칙: 주문 1건 = 결제 1건
--   해결: payment.order_id UNIQUE; 승인 1건만 (PY03, PY08)
INSERT INTO problem_result SELECT 'PY03', '결제', '주문 1건에 결제 여러 건', (SELECT count(*) FROM (SELECT order_id FROM payment GROUP BY 1 HAVING count(*) > 1) x);

-- [PY04] 결제 | 한 주문에 승인 결제 2건 이상(이중결제)
--   위반 규칙: 주문 1건 = 결제 1건
--   해결: 보류(환불 확인) (PY08)
INSERT INTO problem_result SELECT 'PY04', '결제', '한 주문에 승인 결제 2건 이상(이중결제)', (SELECT count(*) FROM (SELECT order_id FROM payment WHERE pay_status IN ('완료','SUCCESS','Y') AND amount > 0 AND NOT (pay_date = '2026-01-01 00:00:00' AND amount = 9900) GROUP BY 1 HAVING count(*) > 1) x);

-- [PY05] 결제 | 결제금액 0 이하
--   위반 규칙: 결제 금액 > 0
--   해결: CHECK (PY04)
INSERT INTO problem_result SELECT 'PY05', '결제', '결제금액 0 이하', (SELECT count(*) FROM payment WHERE amount <= 0);

-- [PY06] 결제 | 결제시각 < 주문시각
--   위반 규칙: 결제 ≥ 주문
--   해결: 트리거 (PY06)
INSERT INTO problem_result SELECT 'PY06', '결제', '결제시각 < 주문시각', (SELECT count(*) FROM payment p JOIN orders o USING (order_id) WHERE p.pay_date::timestamp < CASE WHEN o.order_date ~ '^[0-9]{14}$' THEN to_timestamp(o.order_date,'YYYYMMDDHH24MISS')::timestamp WHEN o.order_date ~ '/' THEN to_timestamp(o.order_date,'YYYY/MM/DD HH24:MI')::timestamp ELSE o.order_date::timestamp END);

-- [PY07] 결제 | 허용되지 않은 결제수단(휴대폰)
--   위반 규칙: 카드/계좌이체/간편결제
--   해결: payment_method FK (PY05)
INSERT INTO problem_result SELECT 'PY07', '결제', '허용되지 않은 결제수단(휴대폰)', (SELECT count(*) FROM payment WHERE pay_method = '휴대폰');

-- [PY08] 결제 | 결제수단 표기 혼재(카드/CARD/card, 무통장/계좌이체…)
--   위반 규칙: 정해진 목록
--   해결: payment_method 코드 (PY 단계 매핑)
INSERT INTO problem_result SELECT 'PY08', '결제', '결제수단 표기 혼재(카드/CARD/card, 무통장/계좌이체…)', (SELECT count(*) FROM payment WHERE pay_method IN ('CARD','card','kakaopay','무통장'));

-- [PY09] 결제 | 카드번호 전체 저장
--   위반 규칙: 카드번호 전체 저장 금지
--   해결: card_last4 CHAR(4) (PY09)
INSERT INTO problem_result SELECT 'PY09', '결제', '카드번호 전체 저장', (SELECT count(*) FROM payment WHERE card_no ~ '^[0-9]{4}-[0-9]{4}-[0-9]{4}-[0-9]{4}$');

-- [PY10] 결제 | 없는 주문의 결제
--   위반 규칙: 참조 무결성
--   해결: FK; 삭제 (PY02)
INSERT INTO problem_result SELECT 'PY10', '결제', '없는 주문의 결제', (SELECT count(*) FROM payment p WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = p.order_id));

-- [PY11] 결제 | 결제금액 ≠ 주문총액 − 할인액(정산 불일치)
--   위반 규칙: 결제금액 = 총액 − 할인
--   해결: 트리거; 보류 (PY07)
INSERT INTO problem_result SELECT 'PY11', '결제', '결제금액 ≠ 주문총액 − 할인액(정산 불일치)', (SELECT count(*) FROM payment p JOIN orders o USING (order_id) WHERE p.pay_status IN ('완료','SUCCESS','Y') AND p.amount > 0 AND p.amount <> o.total_price - o.discount);

-- [PY12] 결제 | 취소·반품 주문의 환불을 기록할 테이블이 없음(대상 주문 수)
--   위반 규칙: 부분 취소/환불 별도 기록
--   해결: payment_refund 테이블 + 합계 ≤ 결제금액 트리거 (PY10)
INSERT INTO problem_result SELECT 'PY12', '결제', '취소·반품 주문의 환불을 기록할 테이블이 없음(대상 주문 수)', (SELECT count(*) FROM orders WHERE status IN ('취소','반품'));

-- [D01] 배송 | 없는 주문의 배송
--   위반 규칙: 참조 무결성
--   해결: FK; 삭제 (D01)
INSERT INTO problem_result SELECT 'D01', '배송', '없는 주문의 배송', (SELECT count(*) FROM delivery d WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.order_id = d.order_id));

-- [D02] 배송 | 주문 1건에 배송 2건
--   위반 규칙: 주문 1건 = 배송 1건
--   해결: delivery.order_id UNIQUE (D03)
INSERT INTO problem_result SELECT 'D02', '배송', '주문 1건에 배송 2건', (SELECT count(*) FROM (SELECT order_id FROM delivery GROUP BY 1 HAVING count(*) > 1) x);

-- [D03] 배송 | 승인 결제가 없는 주문의 배송
--   위반 규칙: 결제 끝난 주문만 배송
--   해결: delivery.order_id → payment(order_id) FK (D02)
INSERT INTO problem_result SELECT 'D03', '배송', '승인 결제가 없는 주문의 배송', (SELECT count(*) FROM delivery d WHERE NOT EXISTS (SELECT 1 FROM payment p WHERE p.order_id = d.order_id AND p.pay_status IN ('완료','SUCCESS','Y') AND p.amount > 0));

-- [D04] 배송 | 택배사 내 운송장 번호 중복
--   위반 규칙: 운송장 유일
--   해결: UNIQUE(courier_id, tracking_no) (D05)
INSERT INTO problem_result SELECT 'D04', '배송', '택배사 내 운송장 번호 중복', (SELECT count(*) FROM (SELECT courier, tracking_no FROM delivery GROUP BY 1, 2 HAVING count(*) > 1) x);

-- [D05] 배송 | 택배사 표기 혼재(CJ/CJ대한통운, 로젠, 쿠팡…)
--   위반 규칙: 정해진 목록
--   해결: courier 코드 테이블 FK (D04)
INSERT INTO problem_result SELECT 'D05', '배송', '택배사 표기 혼재(CJ/CJ대한통운, 로젠, 쿠팡…)', (SELECT count(*) FROM delivery WHERE courier IN ('CJ','로젠','쿠팡','우체국'));

-- [D06] 배송 | 도착일 < 출고일
--   위반 규칙: 도착일 ≥ 출고일
--   해결: CHECK (D07)
INSERT INTO problem_result SELECT 'D06', '배송', '도착일 < 출고일', (SELECT count(*) FROM delivery WHERE pg_temp.d(arrive_date) < pg_temp.d(ship_date));

-- [D07] 배송 | 날짜 형식 5종 혼재(MM-DD-YYYY, YY.MM.DD 등)
--   위반 규칙: 타입 무결성
--   해결: DATE 타입
INSERT INTO problem_result SELECT 'D07', '배송', '날짜 형식 5종 혼재(MM-DD-YYYY, YY.MM.DD 등)', (SELECT count(*) FROM delivery WHERE ship_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$');

-- [R01] 리뷰 | review_id 중복
--   위반 규칙: PK 유일
--   해결: PK; 새 id (R01)
INSERT INTO problem_result SELECT 'R01', '리뷰', 'review_id 중복', (SELECT count(*) - count(DISTINCT review_id) FROM review);

-- [R02] 리뷰 | 평점 1~5 범위 밖(-1, 0, 6~10)
--   위반 규칙: 평점 1~5 정수
--   해결: CHECK; 보류 (R02)
INSERT INTO problem_result SELECT 'R02', '리뷰', '평점 1~5 범위 밖(-1, 0, 6~10)', (SELECT count(*) FROM review WHERE rating NOT BETWEEN 1 AND 5);

-- [R03] 리뷰 | 탈퇴 회원의 리뷰가 그대로 노출
--   위반 규칙: 탈퇴 회원 민원
--   해결: is_hidden (R06)
INSERT INTO problem_result SELECT 'R03', '리뷰', '탈퇴 회원의 리뷰가 그대로 노출', (SELECT count(*) FROM review r JOIN member m USING (member_id) WHERE m.is_deleted IN ('Y','1'));

-- [R04] 리뷰 | 해당 상품을 산 적이 없는 회원의 리뷰
--   위반 규칙: 실제 구매자만
--   해결: review.order_item_id FK (R04)
INSERT INTO problem_result SELECT 'R04', '리뷰', '해당 상품을 산 적이 없는 회원의 리뷰', (SELECT count(*) FROM review r WHERE NOT EXISTS (SELECT 1 FROM orders o JOIN order_detail d USING (order_id) WHERE o.member_id = r.member_id AND d.product_id = r.product_id));

-- [R05] 리뷰 | 배송완료된 구매 이력이 없는 리뷰(미구매 포함)
--   위반 규칙: 배송완료된 회원만
--   해결: 리뷰 트리거(주문 상태 검사) (R04)
INSERT INTO problem_result SELECT 'R05', '리뷰', '배송완료된 구매 이력이 없는 리뷰(미구매 포함)', (SELECT count(*) FROM review r WHERE NOT EXISTS (SELECT 1 FROM orders o JOIN order_detail d USING (order_id) WHERE o.member_id = r.member_id AND d.product_id = r.product_id AND o.status IN ('배송완료','5','DONE','반품')));

-- [R06] 리뷰 | 같은 회원이 같은 상품에 리뷰 여러 개
--   위반 규칙: 주문상품당 1번
--   해결: review.order_item_id UNIQUE (R05)
INSERT INTO problem_result SELECT 'R06', '리뷰', '같은 회원이 같은 상품에 리뷰 여러 개', (SELECT count(*) FROM (SELECT member_id, product_id FROM review GROUP BY 1, 2 HAVING count(*) > 1) x);

-- [R07] 리뷰 | 없는 회원·상품의 리뷰
--   위반 규칙: 참조 무결성
--   해결: FK; 삭제 (R03)
INSERT INTO problem_result SELECT 'R07', '리뷰', '없는 회원·상품의 리뷰', (SELECT count(*) FROM review r WHERE NOT EXISTS (SELECT 1 FROM member m WHERE m.member_id = r.member_id) OR NOT EXISTS (SELECT 1 FROM product p WHERE p.product_id = r.product_id));

SELECT id, area, problem, cnt FROM problem_result ORDER BY array_position(ARRAY['S01','S02','S03','S04','M01','M02','M03','M04','M05','M06','M07','M08','M09','M10','C01','C02','C03','C04','C05','P01','P02','P03','P04','P05','P06','P07','P08','P09','CP01','CP02','CP03','CP04','CP05','CT01','CT02','CT03','O01','O02','O03','O04','O05','O06','O07','O08','O09','O10','O11','O12','O13','O14','O15','O16','PY01','PY02','PY03','PY04','PY05','PY06','PY07','PY08','PY09','PY10','PY11','PY12','D01','D02','D03','D04','D05','D06','D07','R01','R02','R03','R04','R05','R06','R07'], id);
