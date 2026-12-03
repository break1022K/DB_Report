# 02. ERD 비교 — AS-IS(기존 오류 구조) vs TO-BE(재설계)

> DDL은 제출 범위에서 제외했다. TO-BE ERD의 PK·FK·UK 표기와 아래 "제약 근거" 표가 설계 명세다.
> (VS Code에서는 Markdown Preview Mermaid Support 확장, GitHub에서는 그대로 다이어그램으로 보인다.)

---

## 1. AS-IS — 기존 techmarket (10개 테이블)

점선 = 이름만 같은 컬럼이 있을 뿐 **FK가 없는** 암묵적 관계. 빨간 메모는 결함.

```mermaid
erDiagram
    member {
        SERIAL member_id PK
        VARCHAR email "UNIQUE 없음 → 66행 중복"
        VARCHAR password "평문 500건"
        BIGINT phone "앞자리 0 소실"
        VARCHAR birth "날짜 형식 6종"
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
        INT coupon_id "PK 없음 → 중복"
        VARCHAR discount_type "% RATE rate AMT 원"
        INT discount_rate "150%, -10%"
        VARCHAR start_date "시작>종료 7건"
        VARCHAR end_date
    }
    orders {
        INT order_id "PK 없음 → 중복"
        INT member_id "FK 없음 → 비회원 주문"
        VARCHAR member_name "회원정보 중복"
        VARCHAR order_date "형식 4종"
        BIGINT total_price "상세합계와 불일치"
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
| FK 0개 | 전 테이블 | 비회원 주문 254, 없는 상품 주문 590, 고아 상세 8, 주문 없는 결제 122·배송 83 |
| 1:1이어야 할 관계가 1:N | orders–payment, orders–delivery | 결제 다건 265주문, 배송 다건 121주문 |
| 쿠폰 발급 엔티티 없음 | member.coupon_list | "1장 = 주문 1건" 강제 불가 |
| 이력 엔티티 없음 | 주문 상태, 포인트, 부분취소 | 상태 이력·포인트 적립/사용·환불 추적 불가 |
| 마스터 없음 | 판매자, 택배사, 등급 | 같은 업체 다른 이름, `CJ`/`CJ대한통운`, 등급 11종 |
| 계산값·중복값 저장 | subtotal, total_price, member_name, writer_name, receiver/address, category 텍스트 | 서로 불일치 |
| 타입 | 날짜·금액·포인트 VARCHAR, 전화 BIGINT | 정렬·계산·비교 불가 |

---

## 2. TO-BE — 재설계 tm_new (18개 테이블)

```mermaid
erDiagram
    grade_policy ||--o{ member : "등급"
    member ||--o{ point_history : "포인트 원장"
    member ||--o{ member_coupon : "발급"
    coupon ||--o{ member_coupon : "발급"
    member ||--o{ cart_item : "담기"
    product ||--o{ cart_item : "담김"
    member ||--o{ orders : "주문"
    member_coupon |o--o| orders : "1장 = 1주문"
    orders ||--|{ order_item : "1개 이상"
    product ||--o{ order_item : "판매"
    orders ||--o{ order_status_history : "상태 이력"
    orders ||--o| payment : "1:1"
    payment ||--o{ payment_cancel : "부분취소·환불"
    orders ||--o| delivery : "1:1"
    courier ||--o{ delivery : "택배사"
    category |o--o{ category : "부모(최대 3단계)"
    category ||--o{ product : "분류"
    seller ||--o{ product : "판매"
    order_item ||--o| review : "주문상품당 1번"
    member ||--o{ review : "작성"
    product ||--o{ review : "대상"

    grade_policy {
        VARCHAR grade_code PK "BRONZE SILVER GOLD VIP"
        BIGINT min_amount "최근1년 구매확정 기준액"
        INT sort_order UK
    }
    member {
        BIGINT member_id PK
        VARCHAR email UK "NOT NULL, 로그인 ID"
        VARCHAR password_hash "NOT NULL, bcrypt"
        VARCHAR name "NOT NULL"
        VARCHAR phone "010-0000-0000"
        DATE birth_date
        VARCHAR address
        VARCHAR grade_code FK "NOT NULL DEFAULT BRONZE"
        INT point_balance "CHECK >= 0"
        VARCHAR status "ACTIVE WITHDRAWN LOCKED"
        TIMESTAMP joined_at "NOT NULL"
        TIMESTAMP withdrawn_at
    }
    point_history {
        BIGINT point_history_id PK
        BIGINT member_id FK
        INT change_amount "CHECK <> 0 (+적립 -사용)"
        INT balance_after "CHECK >= 0"
        VARCHAR reason
        BIGINT order_id FK "nullable"
        TIMESTAMP created_at
    }
    category {
        INT category_id PK
        INT parent_id FK "self, CHECK <> category_id"
        VARCHAR category_name "UK(parent_id, name)"
        SMALLINT depth "CHECK 1~3"
        BOOLEAN is_active
    }
    seller {
        INT seller_id PK
        VARCHAR seller_name
        VARCHAR name_key UK "공백 제거 키"
        VARCHAR business_no UK "사업자번호"
    }
    product {
        BIGINT product_id PK
        INT category_id FK "NOT NULL"
        INT seller_id FK "NOT NULL"
        VARCHAR product_name "NOT NULL"
        INT list_price "CHECK > 0"
        INT sale_price "CHECK > 0, <= list_price"
        INT stock "CHECK >= 0"
        VARCHAR status "ON_SALE SOLD_OUT STOPPED"
        TIMESTAMP registered_at
    }
    coupon {
        INT coupon_id PK
        VARCHAR coupon_name
        VARCHAR discount_type "RATE AMOUNT"
        INT discount_value "RATE 1~100, AMOUNT > 0"
        INT min_order_amount "CHECK >= 0"
        DATE start_date "CHECK start <= end"
        DATE end_date
    }
    member_coupon {
        BIGINT member_coupon_id PK
        BIGINT member_id FK
        INT coupon_id FK
        TIMESTAMP issued_at
        TIMESTAMP used_at
    }
    cart_item {
        BIGINT member_id PK, FK
        BIGINT product_id PK, FK
        INT qty "CHECK >= 1"
        TIMESTAMP added_at
    }
    orders {
        BIGINT order_id PK
        BIGINT member_id FK "NOT NULL"
        TIMESTAMP ordered_at "NOT NULL"
        VARCHAR status "8개 상태 CHECK"
        BIGINT total_amount "CHECK > 0"
        BIGINT discount_amount "CHECK >= 0, < total"
        BIGINT pay_amount "계산 컬럼 = total - discount"
        BIGINT member_coupon_id FK, UK "nullable"
        VARCHAR receiver_name "NOT NULL"
        VARCHAR receiver_phone
        VARCHAR ship_address "NOT NULL"
    }
    order_item {
        BIGINT order_item_id PK
        BIGINT order_id FK "UK(order_id, product_id)"
        BIGINT product_id FK
        VARCHAR product_name "주문 시점 스냅샷"
        INT unit_price "주문 시점 판매가, CHECK > 0"
        INT qty "CHECK >= 1"
        BIGINT line_amount "계산 컬럼"
    }
    order_status_history {
        BIGINT history_id PK
        BIGINT order_id FK
        VARCHAR from_status
        VARCHAR to_status "NOT NULL"
        TIMESTAMP changed_at
        VARCHAR changed_by
    }
    payment {
        BIGINT payment_id PK
        BIGINT order_id FK, UK "주문 1건 = 결제 1건"
        VARCHAR method "CARD BANK_TRANSFER KAKAOPAY NAVERPAY TOSS"
        BIGINT amount "CHECK > 0"
        TIMESTAMP paid_at "트리거: >= ordered_at"
        VARCHAR status "PAID PARTIAL_CANCELLED CANCELLED"
        CHAR card_last4 "CARD일 때만"
    }
    payment_cancel {
        BIGINT cancel_id PK
        BIGINT payment_id FK
        BIGINT cancel_amount "CHECK > 0, 합계 <= amount"
        VARCHAR cancel_type "CANCEL REFUND"
        VARCHAR reason
        TIMESTAMP cancelled_at
    }
    courier {
        VARCHAR courier_code PK
        VARCHAR courier_name UK
    }
    delivery {
        BIGINT delivery_id PK
        BIGINT order_id FK, UK "주문 1건 = 배송 1건"
        VARCHAR courier_code FK "UK(courier_code, tracking_no)"
        VARCHAR tracking_no
        VARCHAR status "READY IN_TRANSIT DELIVERED RETURNED"
        DATE shipped_at "트리거: >= 결제일"
        DATE delivered_at "CHECK >= shipped_at"
    }
    review {
        BIGINT review_id PK
        BIGINT order_item_id FK, UK "주문상품 1개당 1번"
        BIGINT member_id FK
        BIGINT product_id FK
        SMALLINT rating "CHECK 1~5"
        TEXT content
        BOOLEAN is_hidden "탈퇴 회원 비노출"
        TIMESTAMP created_at
    }
```

※ 이관 추적용 `migration_log`(log_id, source_table, source_key, action, rule_code, reason)는 업무 ERD에서 생략.

---

## 3. 무엇이 바뀌었나 — 나란히 비교

| 영역 | AS-IS | TO-BE | 해결하는 규칙 |
|---|---|---|---|
| 키 | PK 3개, FK 0개 | 전 테이블 PK, FK 22개 | 고아·중복 데이터 원천 차단 |
| 회원 로그인 | `email` 중복 허용, 평문 `password` | `email UNIQUE NOT NULL`, `password_hash` | 이메일 1인 1개, 원문 저장 금지 |
| 탈퇴 | `is_deleted` Y/N/1/0/NULL | `status` + `withdrawn_at`, 주문 FK는 회원 행을 지우지 않음(소프트 삭제) | 탈퇴 후 로그인 불가 + 기록 보존 |
| 등급 | 자유 문자열 11종 | `grade_policy` 마스터 FK + 기준금액 | 4종뿐, 금액 기준 재산정(R3) |
| 포인트 | 문자열 잔액 하나 | `point_balance CHECK>=0` + `point_history` 원장 | 0 이상 정수, 적립·사용 추적 |
| 쿠폰 | `member.coupon_list` 콤마 문자열, `orders.coupon_id` | `member_coupon`(발급 1장=1행), `orders.member_coupon_id UNIQUE` | 회원별 발급, 1장 = 주문 1건 |
| 카테고리 | PK 없음, 순환 | 자기참조 FK + `depth 1~3` + `CHECK(parent_id <> category_id)` | 최대 3단계, 자기·하위 부모 금지 |
| 판매자 | `product.seller_name` 문자열 | `seller` 마스터, `name_key UNIQUE` | 같은 업체 중복 등록 금지 |
| 가격 | `price VARCHAR` | `list_price`, `sale_price` 정수 + CHECK | 0 초과, 판매가 ≤ 정가 |
| 재고·상태 | 음수 가능, 상태 6종 | `CHECK(stock>=0)`, `CHECK(NOT(stock=0 AND status='ON_SALE'))` | 재고 0 = 자동 품절 |
| 주문 금액 | `total_price`, `subtotal` 저장값 | `line_amount`·`pay_amount` 계산 컬럼 | 총액 = 합계, 결제 = 총액 − 할인 |
| 주문 가격 | `order_detail.price` (의미 불명확) | `order_item.unit_price` + `product_name` 스냅샷 | 주문 시점 판매가 유지 |
| 주문 상태 | 12종, 현재값만 | 8종 CHECK + `order_status_history` | 상태 흐름·이력 |
| 결제 | 주문당 다건, 음수 금액 | `payment.order_id UNIQUE`, `amount>0`, `payment_cancel` 분리 | 1주문 1결제, 부분취소 별도 기록 |
| 카드 | 전체 번호 | `card_last4` + `CHECK(method='CARD' OR card_last4 IS NULL)` | 전체 저장 금지 |
| 배송 | 주문당 다건, 결제 없이 생성 | `delivery.order_id UNIQUE`, `courier` 마스터, `UNIQUE(courier_code, tracking_no)` | 1주문 1배송, 택배사 목록, 운송장 유일 |
| 배송지 | orders·delivery 양쪽 | `orders`에만 (수령인·연락처·주소) | 주문 시 따로 받음 |
| 리뷰 | 회원·상품만 연결 | `order_item_id UNIQUE` FK | 구매·배송완료자만, 주문상품당 1번 |
| 장바구니 | PK 없음 | `PK(member_id, product_id)`, `qty>=1` | 같은 상품 한 줄 |

---

## 4. 제약 근거 (PK · FK · UNIQUE · CHECK · NOT NULL)

| 제약 | 위치 | 근거(비즈니스 규칙 / 발견된 결함) |
|---|---|---|
| **PK** 대리키 BIGINT | member, orders, order_item, payment, delivery, review … | 원본의 업무키(order_id 등)가 중복됨(P26·P38·P55) → 시스템이 발급하는 대리키로 유일성 보장 |
| **PK** 복합키 | cart_item(member_id, product_id) | "같은 상품은 한 줄로 합쳐지고 수량만 바뀐다" → 행 자체가 유일해야 함 (P60a 156쌍) |
| **PK** 코드값 | grade_policy, courier | 값 목록이 고정된 마스터 → 코드 자체가 식별자 |
| **FK** orders.member_id NOT NULL | orders → member | "주문은 회원만" (P27 254건) |
| **FK** product.category_id NOT NULL | product → category | "반드시 하나의 카테고리" (P15) |
| **FK** category.parent_id (self) | category → category | 존재하지 않는 부모 차단 (P12). 순환은 FK로 못 막으므로 `depth` + 트리거 |
| **FK** payment.order_id **UNIQUE** | payment → orders | "주문 1건에 결제 1건" (P39 265주문) |
| **FK** delivery.order_id **UNIQUE** | delivery → orders | "주문 1건에 배송 1건" (P47 121주문) |
| **FK** orders.member_coupon_id **UNIQUE** | orders → member_coupon | "발급 쿠폰 1장은 주문 1건에만" (P31) |
| **FK** review.order_item_id **UNIQUE** | review → order_item | "주문 상품 1개당 1번" + 실제 구매 증명 (P57·P58) |
| **FK** delivery.courier_code | delivery → courier | "택배사는 정해진 목록에서" (P50) |
| **UNIQUE** member.email | member | "이메일은 회원마다 하나" (P01) |
| **UNIQUE** seller.name_key | seller | "같은 업체가 여러 이름으로 등록되면 안 된다" (P21) |
| **UNIQUE** (courier_code, tracking_no) | delivery | "운송장 번호는 택배사 안에서 중복되지 않는다" (P51) — 택배사가 다르면 같은 번호 허용 |
| **UNIQUE** (parent_id, category_name) | category | 같은 부모 아래 같은 이름 금지 (P13) |
| **UNIQUE** (order_id, product_id) | order_item | 같은 주문의 같은 상품은 한 줄 (P37b) |
| **CHECK** grade_code IN 4종 | grade_policy | "등급은 4가지뿐" (P04) |
| **CHECK** point_balance >= 0 | member, point_history | "포인트는 0 이상" (P05b) |
| **CHECK** depth BETWEEN 1 AND 3, parent_id <> category_id | category | "최대 3단계, 자기 자신을 부모로 둘 수 없다" (P11) |
| **CHECK** list_price > 0, sale_price > 0, sale_price <= list_price | product | 가격 규칙 (P18) |
| **CHECK** stock >= 0, NOT(stock = 0 AND status = 'ON_SALE') | product | "재고 음수 불가, 0이면 품절" (P19·P20b) |
| **CHECK** discount_type/value 조합 | coupon | "정률 1~100%, 정액 원" (P23) |
| **CHECK** start_date <= end_date | coupon | 사용기간 (P24) |
| **CHECK** qty >= 1 | order_item, cart_item | 수량 1 이상 (P36·P60b) |
| **CHECK** discount_amount < total_amount | orders | "할인액은 주문금액을 넘을 수 없다" + 결제금액 > 0 (P29a) |
| **CHECK** status IN 8개 | orders | 정해진 상태 흐름 (P32) |
| **CHECK** amount > 0 | payment, payment_cancel | "결제 금액은 0보다 크다" (P41) |
| **CHECK** method IN 5개 | payment | 카드/계좌이체/카카오·네이버·토스 (P43) |
| **CHECK** method='CARD' OR card_last4 IS NULL | payment | 카드번호 전체 저장 금지, 카드 외 결제에 카드정보 금지 (P42) |
| **CHECK** delivered_at >= shipped_at | delivery | "도착일 ≥ 출고일" (P52b) |
| **CHECK** rating BETWEEN 1 AND 5 | review | "평점 1~5" (P54) |
| **계산 컬럼** pay_amount, line_amount | orders, order_item | 저장값 불일치(P28·P37) → 계산식으로만 존재 |
| **NOT NULL** email, password_hash, name | member | 로그인·본인 식별 필수 |
| **NOT NULL** ordered_at, ship_address, receiver_name | orders | "배송지는 주문할 때 따로 받는다" |
| **NOT NULL** paid_at, amount, method | payment | 정산·법정 보관 필수 항목 |

### 테이블 간 규칙이라 CHECK로는 못 막는 것 → 트리거로 강제

| 규칙 | 트리거 |
|---|---|
| 결제 시각 ≥ 주문 시각 (P44) | `payment` INSERT/UPDATE 시 `orders.ordered_at` 비교 |
| 결제가 끝난 주문만 배송 생성, 출고일 ≥ 결제일 (P48·P52a) | `delivery` INSERT 시 `payment` 존재·`paid_at` 비교 |
| 리뷰는 배송완료된 본인 주문상품만 (P57) | `review` INSERT 시 order_item → orders.member_id = review.member_id, delivery.status = DELIVERED |
| 카테고리 순환 금지·depth = 부모 depth + 1 | `category` INSERT/UPDATE |
| 부분취소 합계 ≤ 결제금액 | `payment_cancel` INSERT |
| 쿠폰 사용기간·최소주문금액 (P61) | `orders` INSERT 시 coupon 조건 검사 |
| 재고 0 → 자동 품절 | `product` UPDATE OF stock |
| 상태 변경 시 이력 적재 | `orders` UPDATE OF status → `order_status_history` |
