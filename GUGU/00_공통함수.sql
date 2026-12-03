-- ============================================================
-- 00_공통함수.sql  (PostgreSQL 13+)
-- 기존 techmarket 데이터의 지저분한 값(날짜 6종 형식, '1,290,000원', '1889P' 등)을
-- 일관되게 해석하기 위한 공통 함수. 진단 쿼리(01)와 이관 SQL(03)이 모두 사용한다.
-- 실행: psql -d <DB명> -f 00_공통함수.sql
-- ============================================================
CREATE EXTENSION IF NOT EXISTS pgcrypto;          -- 비밀번호 해시(crypt/gen_salt)
CREATE SCHEMA IF NOT EXISTS tm_new;               -- 새 스키마 (TO-BE)
SET search_path TO tm_new, public;

-- ------------------------------------------------------------
-- tm_parse_ts : 원본 날짜/시각 문자열 → timestamp (해석 불가·존재하지 않는 날짜는 NULL)
--   지원 형식 (원본 전수조사 결과 이 6가지뿐)
--   YYYY-MM-DD | YYYY/MM/DD | YYYYMMDD | MM-DD-YYYY | YY.MM.DD
--   YYYY-MM-DD HH:MI:SS | YYYY/MM/DD HH:MI | YYYYMMDDHHMISS
--   YY.MM.DD 는 YY<=26 이면 20YY, 아니면 19YY (생년월일 '60.10.28' → 1960)
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION tm_new.tm_parse_ts(v TEXT) RETURNS TIMESTAMP
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE s TEXT := btrim(v); m TEXT[]; y INT; mo INT; d INT; hh INT := 0; mi INT := 0; ss INT := 0;
BEGIN
  IF s IS NULL OR s = '' THEN RETURN NULL; END IF;
  IF s ~ '^\d{4}[-/]\d{2}[-/]\d{2}( \d{2}:\d{2}(:\d{2})?)?$' THEN
    m := regexp_match(s, '^(\d{4})[-/](\d{2})[-/](\d{2})(?: (\d{2}):(\d{2})(?::(\d{2}))?)?$');
    y := m[1]; mo := m[2]; d := m[3]; hh := COALESCE(m[4],'0'); mi := COALESCE(m[5],'0'); ss := COALESCE(m[6],'0');
  ELSIF s ~ '^\d{8}(\d{6})?$' THEN
    y := substr(s,1,4); mo := substr(s,5,2); d := substr(s,7,2);
    IF length(s) = 14 THEN hh := substr(s,9,2); mi := substr(s,11,2); ss := substr(s,13,2); END IF;
  ELSIF s ~ '^\d{2}-\d{2}-\d{4}$' THEN
    mo := substr(s,1,2); d := substr(s,4,2); y := substr(s,7,4);
  ELSIF s ~ '^\d{2}\.\d{2}\.\d{2}$' THEN
    y := substr(s,1,2); y := CASE WHEN y <= 26 THEN 2000 + y ELSE 1900 + y END;
    mo := substr(s,4,2); d := substr(s,7,2);
  ELSE
    RETURN NULL;
  END IF;
  RETURN make_timestamp(y, mo, d, hh, mi, ss);
EXCEPTION WHEN others THEN
  RETURN NULL;                                     -- 2월 30일 같은 존재하지 않는 날짜
END $$;

CREATE OR REPLACE FUNCTION tm_new.tm_parse_date(v TEXT) RETURNS DATE
LANGUAGE sql IMMUTABLE AS $$ SELECT CAST(tm_new.tm_parse_ts(v) AS DATE) $$;

-- tm_parse_int : '1,290,000원' / '1889P' / '35,905' / '-500' → BIGINT (숫자 외 문자 제거)
CREATE OR REPLACE FUNCTION tm_new.tm_parse_int(v TEXT) RETURNS BIGINT
LANGUAGE sql IMMUTABLE AS $$
  SELECT CAST(NULLIF(regexp_replace(btrim(v), '[^0-9-]', '', 'g'), '') AS BIGINT)
$$;

-- tm_hash_pw : 평문 비밀번호 → bcrypt 해시 (원문 저장 금지 규칙)
CREATE OR REPLACE FUNCTION tm_new.tm_hash_pw(v TEXT) RETURNS TEXT
LANGUAGE sql VOLATILE AS $$ SELECT crypt(v, gen_salt('bf', 10)) $$;
