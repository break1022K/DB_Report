# 테크마켓 v2 ERD + DDL 설계 근거

- DDL: [02_ddl.sql](02_ddl.sql) (스키마 `shop`, PostgreSQL 15 이상)
- 기존 10개 테이블 → 신규 19개 테이블 + 뷰 2개
  - 업무 테이블 15개: member, point_ledger, category, seller, product, coupon, member_coupon, cart_item, orders, order_item, order_status_history, payment, payment_refund, delivery, review
  - 코드 테이블 4개: grade_policy, payment_method, courier, order_status_transition
  - 뷰 2개: v_login_member, v_review
- 다이어그램은 Mermaid다. GitHub에서는 그대로 보이고, VS Code에서는 Markdown Preview Mermaid Support 확장이 필요하다.

## 1. AS-IS — 기존 techmarket (10개 테이블)

점선은 이름만 같은 컬럼이 있을 뿐 **FK가 없는** 관계다. 컬럼 옆 메모는 발견된 결함이다(번호는 [01_문제점_보고서.md](01_문제점_보고서.md) 기준).

```mermaid
erDiagram
    member {
        SERIAL member_id PK
        VARCHAR email "UNIQUE 없음 → 66행 중복"
        VARCHAR password "평문 500건"
        BIGINT phone "앞자리 0 소실"
        VARCHAR birth "날짜 형식 혼재"
        VARCHAR grade "11종 표기"
        VARCHAR point "'1889P', '-500'"
        VARCHAR coupon_list "'20,53' 콤마 목록"
        VARCHAR join_date "문자열 날짜"
        CHAR is_deleted "Y/N/1/0/NULL"
    }
    category {
        INT cat_id "PK 없음 → 3번 중복"
        VARCHAR cat_name
        INT parent_id "FK 없음 → 순환·고아"
        VARCHAR use_yn "1/Y/y/N"
    }
    product {
        INT product_id PK
        VARCHAR category "cat_id와 중복 저장"
        INT cat_id "FK 없음"
        VARCHAR price "'1,290,000원'"
        INT sale_price "CHECK 없음"
        INT stock "음수 40건"
        VARCHAR seller_name "업체 마스터 없음"
        VARCHAR status "6종 표기"
    }
    coupon {
        INT coupon_id "PK 없음 → 24 중복"
        VARCHAR discount_type "% RATE rate AMT 원"
        INT discount_rate "150%, -10%"
        VARCHAR start_date "시작>종료 7건"
        VARCHAR end_date
    }
    orders {
        INT order_id "PK 없음 → 중복"
        INT member_id "FK 없음 → 회원 없는 주문"
        VARCHAR member_name "회원정보 중복"
        VARCHAR order_date "형식 혼재"
        BIGINT total_price "상세 합계와 불일치"
        INT coupon_id "1장 여러 번 사용"
        BIGINT discount "총액 초과"
        VARCHAR status "12종 표기, 이력 없음"
        VARCHAR ship_address
    }
    order_detail {
        SERIAL detail_id PK
        INT order_id "FK 없음"
        INT product_id "FK 없음 → 없는 상품"
        BIGINT price
        INT qty "0, 음수, 999"
        BIGINT subtotal "계산값 저장 → 889건 오류"
    }
    payment {
        INT pay_id "PK 없음 → 테스트 중복"
        INT order_id "UNIQUE 없음 → 다건"
        VARCHAR pay_method "휴대폰 등 비허용"
        BIGINT amount "0 이하 325건"
        VARCHAR pay_date
        VARCHAR pay_status "6종"
        VARCHAR card_no "전체 번호"
    }
    delivery {
        INT delivery_id
        INT order_id "UNIQUE 없음, 결제 없이 배송"
        VARCHAR courier "CJ / CJ대한통운"
        VARCHAR tracking_no "중복"
        VARCHAR receiver "주문과 중복"
        VARCHAR address "주문과 불일치"
        VARCHAR ship_date
        VARCHAR arrive_date "출고보다 빠름"
    }
    review {
        INT review_id "PK 없음 → 중복"
        INT product_id "FK 없음"
        INT member_id "탈퇴·비구매자"
        VARCHAR writer_name "회원정보 중복"
        INT rating "-1 ~ 10"
    }
    cart {
        INT member_id "PK 없음"
        INT product_id "같은 상품 여러 줄"
        INT qty "0 이하"
        VARCHAR add_date
    }

    member ||..o{ orders : "FK 없음"
    member ||..o{ review : "FK 없음"
    member ||..o{ cart : "FK 없음"
    category ||..o{ category : "FK 없음(순환)"
    category ||..o{ product : "FK 없음"
    product ||..o{ order_detail : "FK 없음"
    product ||..o{ review : "FK 없음"
    product ||..o{ cart : "FK 없음"
    coupon ||..o{ orders : "FK 없음"
    orders ||..o{ order_detail : "FK 없음"
    orders ||..o{ payment : "FK 없음(다건)"
    orders ||..o{ delivery : "FK 없음(다건)"
```

### AS-IS 구조 결함 요약

| 결함 | 해당 테이블 | 결과 |
|---|---|---|
| PK 없음 | category, coupon, orders, payment, delivery, review, cart | ID 중복(카테고리 3, 쿠폰 24, 주문 3건, 결제 40건, 리뷰 17건), 장바구니 중복 줄 |
| FK 0개 | 전 테이블 | 회원 없는 주문 254, 없는 상품 주문상세 590, 고아 상세 8, 주문 없는 결제 122·배송 83 |
| 1:1이어야 할 관계가 1:N | orders–payment, orders–delivery | 결제 다건 265주문, 배송 다건 121주문 |
| 쿠폰 발급 엔터티 없음 | member.coupon_list | "1장 = 주문 1건" 강제 불가 |
| 이력 엔터티 없음 | 주문 상태, 포인트, 부분취소 | 상태 이력·포인트 적립/사용·환불 추적 불가 |
| 마스터 없음 | 판매자, 택배사, 등급 | 같은 업체 다른 이름, `CJ`/`CJ대한통운`, 등급 11종 |
| 계산값·중복값 저장 | subtotal, total_price, member_name, writer_name, receiver/address, category 텍스트 | 서로 불일치 |
| 타입 | 날짜·금액·포인트 VARCHAR, 전화 BIGINT | 정렬·계산·비교 불가 |

## 2. TO-BE — 신규 shop 스키마 ERD

```mermaid
erDiagram
    grade_policy ||--o{ member : "등급"
    member ||--o{ point_ledger : "포인트 원장"
    member ||--o{ member_coupon : "발급"
    coupon ||--o{ member_coupon : "발급"
    member ||--o{ cart_item : "담기"
    product ||--o{ cart_item : "담김"
    member ||--o{ orders : "주문"
    member_coupon |o--o| orders : "쿠폰 1장 = 주문 1건"
    orders ||--|{ order_item : "주문상품 1개 이상"
    product ||--o{ order_item : "판매"
    orders ||--o{ order_status_history : "상태 이력"
    orders ||--o| payment : "결제 1건"
    payment_method ||--o{ payment : "수단"
    payment ||--o{ payment_refund : "취소/환불"
    payment ||--o| delivery : "결제된 주문만 배송"
    courier ||--o{ delivery : "택배사"
    order_item ||--o| review : "주문상품당 리뷰 1개"
    category ||--o{ category : "부모(최대 3단계)"
    category ||--o{ product : "분류"
    seller ||--o{ product : "판매"
    orders ||--o{ point_ledger : "적립/사용"

    member {
        int member_id PK
        varchar email UK "lower(email) 유일"
        varchar password_hash "bcrypt 만"
        varchar name
        varchar phone "010-XXXX-XXXX"
        date birth_date
        varchar grade FK
        int point_balance "≥ 0"
        varchar status "ACTIVE/WITHDRAWN/LOCKED"
        timestamp joined_at
        timestamp withdrawn_at
    }
    point_ledger {
        bigint ledger_id PK
        int member_id FK
        int change_amount "≠ 0"
        varchar reason "EARN/USE/EXPIRE/ADJUST/MIGRATION"
        int order_id FK
        int balance_after "≥ 0"
        timestamp created_at
    }
    grade_policy {
        varchar grade PK "BRONZE/SILVER/GOLD/VIP"
        bigint min_amount UK
        smallint grade_rank UK
    }
    category {
        int category_id PK
        varchar category_name
        int parent_id FK
        smallint depth "1~3"
        boolean is_active
    }
    seller {
        int seller_id PK
        varchar seller_name
        varchar seller_key UK "공백 제거·소문자"
        varchar business_no UK
    }
    product {
        int product_id PK
        int category_id FK
        int seller_id FK
        varchar product_name
        int list_price "> 0"
        int sale_price "0 < sale ≤ list"
        int stock "≥ 0"
        varchar status "판매중/품절/판매중지"
        timestamp registered_at
    }
    coupon {
        int coupon_id PK
        varchar coupon_name
        varchar discount_type "RATE/AMOUNT"
        int discount_value "RATE 1~100"
        int min_order_amount "≥ 0"
        date start_date "≤ end_date"
        date end_date
    }
    member_coupon {
        bigint member_coupon_id PK
        int member_id FK
        int coupon_id FK
        timestamp issued_at
    }
    cart_item {
        int member_id PK,FK
        int product_id PK,FK
        int qty "≥ 1"
        timestamp added_at
        timestamp updated_at
    }
    orders {
        int order_id PK
        int member_id FK
        timestamp ordered_at
        varchar status "8개 상태"
        bigint total_amount "= Σ line_amount"
        bigint discount_amount "0 ≤ d ≤ total"
        bigint pay_amount "GENERATED total − discount"
        bigint member_coupon_id FK,UK
        varchar receiver_name
        varchar receiver_phone
        varchar ship_address
    }
    order_item {
        bigint order_item_id PK
        int order_id FK
        int product_id FK
        varchar product_name "주문 시점 스냅샷"
        int unit_price "주문 시점 판매가"
        int qty "≥ 1"
        bigint line_amount "GENERATED"
    }
    order_status_history {
        bigint history_id PK
        int order_id FK
        varchar from_status
        varchar to_status
        timestamp changed_at
    }
    order_status_transition {
        varchar from_status PK
        varchar to_status PK
    }
    payment {
        bigint payment_id PK
        int order_id FK,UK
        varchar method_code FK
        bigint amount "> 0, = pay_amount"
        timestamp paid_at "≥ ordered_at"
        char card_last4 "끝 4자리"
    }
    payment_method {
        varchar method_code PK
        varchar method_name UK
        varchar method_group "카드/계좌이체/간편결제"
    }
    payment_refund {
        bigint refund_id PK
        bigint payment_id FK
        bigint amount "Σ ≤ payment.amount"
        varchar refund_type "취소/반품/부분취소"
        timestamp refunded_at "≥ paid_at"
    }
    delivery {
        bigint delivery_id PK
        int order_id FK,UK "→ payment.order_id"
        smallint courier_id FK
        varchar tracking_no "UK(courier, tracking)"
        date shipped_at "≥ 결제일"
        date delivered_at "≥ shipped_at"
        boolean is_returned
    }
    courier {
        smallint courier_id PK
        varchar courier_name UK
    }
    review {
        bigint review_id PK
        bigint order_item_id FK,UK
        smallint rating "1~5"
        text content
        timestamp created_at
        boolean is_hidden
    }
```

## 3. 기존 → 신규 주요 변경

### 구조 지표

개수는 [02_ddl.sql](02_ddl.sql)에서 주석을 빼고 선언을 센 값이다.

| 지표 | 기존 | 신규 |
|---|---:|---:|
| 테이블 | 10 | 19 (+ 뷰 2) |
| PK가 있는 테이블 | 3 / 10 | 19 / 19 |
| FK (`REFERENCES`) | 0 | 21 |
| UNIQUE (유일 인덱스 포함) | 0 | 14 |
| CHECK | 0 | 45 |
| GENERATED 계산 컬럼 | 0 | 3 (`seller_key`, `line_amount`, `pay_amount`) |
| 트리거 | 0 | 11 (지연 제약 트리거 2 포함) |
| 문자열로 저장한 날짜·숫자 컬럼 | 13 | 0 |
| 평문 비밀번호 / 전체 카드번호 컬럼 | 1 / 1 | 0 / 0 |

### 테이블·컬럼 변경

| 기존 | 문제 | 신규 |
|---|---|---|
| `member.coupon_list` "20,53" | 다중값, 없는 쿠폰 id | `member_coupon` (발급 1장 = 1행) |
| `member.point` "35,905", "1889P" | 문자열, 내역 추적 불가 | `member.point_balance INT ≥ 0` + `point_ledger` 원장(트리거로 잔액 갱신, 수정·삭제 금지) |
| `member.password` 평문 | 원문 저장 | `password_hash` (bcrypt, CHECK 로 해시 형식 강제) |
| `member.grade` 11가지 표기 | 등급 4종 위반 | `grade_policy` FK (등급 기준 금액도 이 테이블에) |
| `member.is_deleted` Y/N/1/0/NULL | 탈퇴 판별 불가 | `status` + `v_login_member`(ACTIVE 만) |
| `product.category` 텍스트 + `cat_id` | 둘이 서로 다름 | `category_id` FK 하나 |
| `product.seller_name` | 같은 업체가 여러 이름 | `seller` 테이블 + `seller_key` UNIQUE |
| `orders.member_name / member_phone` | 회원 정보 중복 | 제거. 수령인(`receiver_*`)만 주문에 보관 |
| `order_detail.subtotal` | 단가×수량과 불일치 | `line_amount` GENERATED |
| `orders.total_price` | 상세 합계와 불일치 | 지연 제약 트리거로 Σ`line_amount`와 같음을 강제 |
| `orders.status` 12가지 표기 | 상태 이력 없음 | 8개 상태 CHECK + `order_status_transition` + `order_status_history` |
| `payment` 주문당 여러 건 | 1:1 위반, 환불 기록 없음 | `payment.order_id` UNIQUE + `payment_refund` |
| `payment.card_no` 전체 | 카드번호 저장 금지 | `card_last4 CHAR(4)` |
| `delivery.address / receiver` | 주문 배송지와 이중 저장 | 제거(주문의 배송지 사용) |
| `delivery.order_id` | 결제 없는 주문에도 배송 | `REFERENCES payment(order_id)` |
| `review.member_id / product_id / writer_name` | 구매 안 한 리뷰, 탈퇴 회원 리뷰 | `order_item_id` FK UNIQUE (작성자·상품은 주문상품에서 파생) + `is_hidden` |
| 날짜·금액 VARCHAR | 형식 9종 혼재 | DATE / TIMESTAMP / INT / BIGINT |

## 4. 제약 근거 (규칙 → 어떻게 지키는가)

선언적 제약(PK·FK·UNIQUE·CHECK·NOT NULL)으로 표현할 수 있는 규칙은 모두 선언으로 처리했다. 여러 행이나 여러 테이블을 봐야 하는 규칙만 트리거로 처리했다.

### 회원

| 규칙 | 제약 | 종류 |
|---|---|---|
| 이메일로 로그인, 회원마다 하나 | `email NOT NULL`, `ux_member_email UNIQUE (lower(email))`, 형식 CHECK | NOT NULL·UNIQUE·CHECK |
| 비밀번호 원문 저장 금지 | `password_hash CHECK (~ '^\$2[aby]\$\d{2}\$')` → 평문은 들어갈 수 없음 | CHECK |
| 등급 4종 | `grade REFERENCES grade_policy`, grade_policy 에 `CHECK IN (4종)` | FK·CHECK |
| 포인트 0 이상 정수, 내역 추적 | `point_balance INT CHECK ≥ 0`, `point_ledger` 원장 + 잔액 갱신 트리거, 원장 UPDATE/DELETE 금지 RULE | CHECK·트리거 |
| 탈퇴 회원 로그인 불가, 기록은 보관 | `status CHECK`, 로그인은 `v_login_member`(ACTIVE)만 조회. 회원 행은 지우지 않으므로 주문 FK 유지 | CHECK·뷰 |

### 카테고리 / 상품

| 규칙 | 제약 | 종류 |
|---|---|---|
| 최대 3단계 | `depth CHECK BETWEEN 1 AND 3`, `CHECK ((parent_id IS NULL) = (depth = 1))` | CHECK |
| 자기 자신이나 하위를 부모로 금지 | `CHECK (parent_id <> category_id)` + 트리거가 `depth = 부모 depth + 1` 강제 → 부모 체인에서 depth 가 매번 줄어드니 순환이 생길 수 없음. 하위가 있는 노드의 부모 변경 금지 | CHECK·트리거 |
| 상품은 반드시 카테고리 하나 | `category_id INT NOT NULL REFERENCES category` | NOT NULL·FK |
| 0 < 판매가 ≤ 정가 | `list_price CHECK > 0`, `sale_price CHECK > 0`, `CHECK (sale_price <= list_price)` | CHECK |
| 재고 ≥ 0, 재고 0 이면 자동 품절 | `stock CHECK ≥ 0`, `CHECK (status='판매중지' OR (stock=0) = (status='품절'))` + 재고 변경 시 상태 자동 전환 트리거 | CHECK·트리거 |
| 판매자 별도 관리, 같은 업체 중복 금지 | `seller` 테이블, `seller_key GENERATED (공백 제거·소문자) UNIQUE`, `business_no UNIQUE` | UNIQUE |

### 쿠폰 / 장바구니

| 규칙 | 제약 | 종류 |
|---|---|---|
| 정률 1~100% 또는 정액 | `CHECK ((type='RATE' AND value BETWEEN 1 AND 100) OR (type='AMOUNT' AND value > 0))` | CHECK |
| 시작일 ≤ 종료일, 최소 주문금액 | `CHECK (start_date <= end_date)`, `min_order_amount NOT NULL DEFAULT 0 CHECK ≥ 0` | CHECK |
| 회원별 발급, 1장 = 주문 1건 | `member_coupon` 행 1개 = 1장, `orders.member_coupon_id UNIQUE` | UNIQUE |
| 본인 쿠폰만 사용 | `FOREIGN KEY (member_coupon_id, member_id) REFERENCES member_coupon (member_coupon_id, member_id)` | 복합 FK |
| 할인액 ≤ 주문금액, 사용 조건 | `CHECK (discount_amount <= total_amount)`, 쿠폰 없으면 할인 0 CHECK, 기간·최소금액·최대할인 트리거 | CHECK·트리거 |
| 회원만, 같은 상품 한 줄, 수량 ≥ 1 | `PRIMARY KEY (member_id, product_id)`, FK, `qty CHECK ≥ 1` | PK·FK·CHECK |

### 주문 / 결제 / 배송 / 리뷰

| 규칙 | 제약 | 종류 |
|---|---|---|
| 회원만 주문, 상품 1개 이상 | `member_id NOT NULL FK`, 지연 제약 트리거(커밋 시 주문상품 0개면 거부) | FK·트리거 |
| 주문 시점 가격 기록 | `order_item.unit_price`, `product_name` 스냅샷 (상품 테이블을 참조만 하고 가격은 복사) | 설계 |
| 총액 = Σ상품금액, 결제금액 = 총액 − 할인 | `line_amount`·`pay_amount` GENERATED, 지연 제약 트리거로 `total_amount = Σline_amount` | GENERATED·트리거 |
| 상태 흐름과 이력 | 8개 상태 CHECK, `order_status_transition` 전이표에 없는 변경은 트리거가 거부, 변경마다 `order_status_history` 자동 기록 | CHECK·트리거 |
| 배송지는 주문 시 별도 입력 | `orders.ship_address / receiver_name NOT NULL` | NOT NULL |
| 주문 1건 = 결제 1건, 부분취소는 별도 | `payment.order_id UNIQUE`, `payment_refund` 테이블 + 환불 합계 ≤ 결제금액 트리거 | UNIQUE·트리거 |
| 결제수단 목록 | `method_code REFERENCES payment_method` (카드·계좌이체·카카오페이·네이버페이·토스페이) | FK |
| 결제금액 > 0, 결제시각 ≥ 주문시각 | `amount CHECK > 0`, 금액 일치·시각 트리거 | CHECK·트리거 |
| 카드번호 전체 저장 금지 | `card_last4 CHAR(4) CHECK (~ '^\d{4}$')` | CHECK |
| 결제 끝난 주문만 배송, 1:1 | `delivery.order_id UNIQUE REFERENCES payment(order_id)` → 결제 행이 없으면 배송 행을 만들 수 없음 | FK·UNIQUE |
| 택배사 목록, 운송장 택배사 내 유일 | `courier_id REFERENCES courier`, `UNIQUE (courier_id, tracking_no)` | FK·UNIQUE |
| 출고일 ≥ 결제일, 도착일 ≥ 출고일 | `CHECK (delivered_at >= shipped_at)`, 출고일 트리거 | CHECK·트리거 |
| 산 사람만, 배송완료 후, 주문상품당 1번 | `review.order_item_id UNIQUE FK` + 주문 상태(배송완료·구매확정·반품) 검사 트리거 | UNIQUE·FK·트리거 |
| 평점 1~5 정수 | `rating SMALLINT CHECK BETWEEN 1 AND 5` | CHECK |

## 5. 무결성 검증

[03_verify.sql](03_verify.sql)에서 두 가지로 확인한다.

- **A. 이관 데이터 검사**: 규칙 28개의 위반 건수를 센다. 결과는 모두 0이다.
- **B. 음성 테스트**: 위반 데이터 31종을 실제로 넣어 본다. 31종 모두 의도한 제약에서 거부된다.
