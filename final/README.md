# 테크마켓 DB 재설계 — 팀 최종 산출물

팀원 세 명의 브랜치(`leere`, `GUGU`, `luckyjjang`)를 하나로 합친 최종본이다. 어느 부분을 어디서 가져왔는지는 [00_병합_근거.md](00_병합_근거.md)에 있다.

## 제출물

| # | 기획서 제출물 | 파일 |
|---|---|---|
| 1 | 기존 DB 문제점 보고서 (문제 / 근거 쿼리 / 건수 / 해결 방안) | [01_문제점_보고서.md](01_문제점_보고서.md), [01_problem_queries.sql](01_problem_queries.sql) |
| 2 | 새 ERD + DDL (PK·FK·UNIQUE·CHECK·NOT NULL 근거 포함) | [02_ERD.md](02_ERD.md) (AS-IS / TO-BE), [02_ddl.sql](02_ddl.sql) |
| 3 | 데이터 정제·이관 SQL (삭제 / 수정 / 보류 + 근거) | [03_migration.sql](03_migration.sql), [03_정제_이관_요약.md](03_정제_이관_요약.md), 검증 [03_verify.sql](03_verify.sql) |
| 4 | R1~R7 리포트 SQL과 결과 | [04_reports.sql](04_reports.sql), [04_리포트_결과.md](04_리포트_결과.md) |
| 5 | 발표 자료 (10분) | https://claude.ai/artifact/6Kt5haxXeAaNtsMBm5TJdq (leere 작성, 슬라이드 17장) |
| – | 원본 | [비즈니스_기획서.txt](비즈니스_기획서.txt), [techmarket.sql](techmarket.sql) |

## 처음부터 재현하기

PostgreSQL 15 이상이 필요하다(`UNIQUE NULLS NOT DISTINCT` 사용). `pgcrypto` 확장을 쓴다.

```bash
createdb -E UTF8 -T template0 techmarket
psql -d techmarket -f techmarket.sql          # 기존 DB (techmarket 스키마)
psql -d techmarket -f 01_problem_queries.sql  # 문제점 78개 건수
psql -d techmarket -f 02_ddl.sql              # 신규 스키마 (shop)
psql -d techmarket -f 03_migration.sql        # 정제·이관 (mig 스키마에 처리 로그)
psql -d techmarket -f 03_verify.sql           # 무결성 검증: A 28개 0건, B 31종 거부, C 대사
psql -d techmarket -f 04_reports.sql          # R1~R7
```

`02_ddl.sql` → `03_migration.sql`은 몇 번을 다시 돌려도 결과가 같다. 두 스크립트 모두 자기 스키마를 지우고 새로 만든다.

## 스키마

| 스키마 | 내용 |
|---|---|
| `techmarket` | 넘겨받은 기존 DB (그대로 둔다) |
| `shop` | 신규 스키마. 테이블 19개(업무 15 + 코드 4), 뷰 2개 |
| `mig` | 이관 작업용. `mig.rule`(처리 규칙 74개), `mig.issue_log`(처리 내역과 원본 행 JSONB), 스테이징 테이블 |

## 결과를 맞추기 위한 공통 조건

- 기준일은 **2026-12-03**으로 고정한다(R3, R7).
- 매출은 **결제 승인 금액 − 환불**로 계산한다. 결제는 결제월, 환불은 환불월에 넣는다.
- 동점이면 id 오름차순으로 정렬한다.

## 가정 (운영팀 확인 필요)

기획서에 없어서 팀이 정한 값이다.

| 항목 | 정한 값 | 바꾸려면 |
|---|---|---|
| 등급 기준 금액 | SILVER 100만 / GOLD 500만 / VIP 1,000만 원 | `shop.grade_policy`만 고치면 R3에 반영 |
| 주문상태 코드 | `주문완료`→주문접수, `PAID`→결제완료, `3`→배송준비, `SHIPPING`→배송중, `5`→배송완료, `DONE`→구매확정 (숫자는 기획서 상태 순서로 해석) | `03_migration.sql` 상태 매핑 |
| 결제수단 | `무통장` → 계좌이체. `휴대폰`은 허용 목록 밖이라 보류 | `03_migration.sql` 결제수단 매핑 |
| 환불 시각 | 원본에 없어 취소 = 결제 시각, 반품 = 도착일(없으면 결제 시각). 추정값이며 memo에 표시 | — |
| 평점 6~10 | 10점 척도일 수 있지만 근거가 없어 보류 | `R02_RATING` 보류 건 재처리 |
