-- ════════════════════════════════════════════════════════════════
-- 2026-12-29  매장·브랜드 관리 기능 (회원이 본인 계열사의 브랜드·매장을 추가/수정)
-- ────────────────────────────────────────────────────────────────
-- 바뀌는 것
--   1) brands / stores 에 칸 3개 추가: active(사용 여부), updated_at(변경 시각), updated_by(변경한 사람 이름)
--   2) 승인된 회원은 "가입 때 고른 본인 계열사"의 브랜드·매장만 추가/수정 가능 (삭제는 불가, '사용중지'로 숨김)
--      관리자(가비님)는 지금처럼 전부 가능
--   3) 안전장치(서버에서 강제 — 화면을 우회해도 막힘)
--      - 이름 비우기/40자 초과/같은 계열사에 같은 이름 중복 금지
--      - 회원은 계열사를 바꿀 수 없음
--      - 잠금 이름: 외식 브랜드 전체(외식BG 자동연동이 이름으로 매칭),
--        '리테일'·'기타'·'의류'·'하이퍼'(사이트 기능·보고서가 이름으로 사용), '포항'으로 시작하는 매장
--        → 회원은 이름변경·사용중지 불가, 이 이름으로 새로 만들거나 바꾸는 것도 불가 (관리자만 가능)
--      - 변경 시각·변경한 사람은 서버가 자동 기록(화면에서 조작 불가)
--      - 이름에 < > " ' & ` 문자 금지(화면 깨짐·악성 코드 방지)
--   4) 매장을 브랜드 소속으로(stores.brand_id): 모든 계열사·브랜드에서 매장 사용 가능.
--      기존 유통 매장은 '리테일' 소속으로 자동 이동. 같은 브랜드 안에서만 이름 중복 금지
--   SQL Editor에서 직접 고치는 경우(관리자 작업)는 위 잠금이 적용되지 않음.
--
-- 실행: Supabase 대시보드 → SQL Editor → 전체 붙여넣기 → Run  (여러 번 실행해도 안전)
-- 되돌리기: 맨 아래 [되돌리기] 참고
-- ════════════════════════════════════════════════════════════════

-- 1) 칸 추가 ------------------------------------------------------
alter table public.brands add column if not exists active     boolean not null default true;
alter table public.brands add column if not exists updated_at timestamptz;
alter table public.brands add column if not exists updated_by text;
alter table public.stores add column if not exists active     boolean not null default true;
alter table public.stores add column if not exists updated_at timestamptz;
alter table public.stores add column if not exists updated_by text;
-- (추가) 매장을 "브랜드 소속"으로: 모든 계열사·브랜드에서 매장을 쓸 수 있게
alter table public.stores add column if not exists brand_id integer references public.brands(id) on delete set null;
create index if not exists idx_stores_brand on public.stores(brand_id);

-- 2) 내 계열사 번호 (승인 회원의 가입 계열사 → divisions.id, 없으면 null) ------------
create or replace function public.my_division_id()
  returns integer
  language sql stable security definer
  set search_path = public
as $$
  select d.id
  from public.profiles p
  join public.divisions d on d.name = p.division
  where p.id = auth.uid() and p.approved = true
  limit 1
$$;

-- 3) 회원용 추가/수정 권한 (기존 관리자 권한은 그대로) ---------------------------
drop policy if exists "brands_insert_own_div" on public.brands;
create policy "brands_insert_own_div" on public.brands
  for insert to authenticated
  with check ( division_id = (select public.my_division_id()) );

drop policy if exists "brands_update_own_div" on public.brands;
create policy "brands_update_own_div" on public.brands
  for update to authenticated
  using      ( division_id = (select public.my_division_id()) )
  with check ( division_id = (select public.my_division_id()) );

drop policy if exists "stores_insert_own_div" on public.stores;
create policy "stores_insert_own_div" on public.stores
  for insert to authenticated
  with check ( division_id = (select public.my_division_id()) );

drop policy if exists "stores_update_own_div" on public.stores;
create policy "stores_update_own_div" on public.stores
  for update to authenticated
  using      ( division_id = (select public.my_division_id()) )
  with check ( division_id = (select public.my_division_id()) );

-- 4) 안전장치 + 변경 기록 (브랜드) -------------------------------------------------
create or replace function public.guard_brand_change()
  returns trigger
  language plpgsql security definer
  set search_path = public
as $$
declare
  -- SQL Editor/서버 함수(auth.uid() 없음)는 관리자 작업으로 취급
  is_adm   boolean := public.is_admin() or auth.uid() is null;
  div_name text;
  who      text;
  locked_names text[] := array['리테일','기타','의류','하이퍼'];
begin
  new.name := btrim(coalesce(new.name, ''));
  if new.name = '' then raise exception '이름을 입력해주세요'; end if;
  if char_length(new.name) > 40 then raise exception '이름은 40자 이내로 입력해주세요'; end if;
  -- 화면을 깨뜨리거나 악성 코드가 될 수 있는 문자 차단(이름 변경/추가 시에만 검사 — 기존 이름은 그대로 둠)
  if (tg_op = 'INSERT' or new.name <> old.name) and new.name ~ '[<>"''&`]' then
    raise exception '이름에 < > " '' & ` 문자는 쓸 수 없습니다';
  end if;
  if exists (
    select 1 from public.brands b
    where b.division_id = new.division_id
      and lower(btrim(b.name)) = lower(new.name)
      and b.id is distinct from new.id
  ) then
    raise exception '같은 계열사에 이미 같은 이름의 브랜드가 있습니다: %', new.name;
  end if;

  if not is_adm then
    select name into div_name from public.divisions where id = new.division_id;
    if tg_op = 'INSERT' then
      if new.name = any(locked_names) then
        raise exception '''%'' 이름은 사이트 기능에 쓰여 관리자만 만들 수 있습니다', new.name;
      end if;
      new.active := true;
    else
      if new.division_id <> old.division_id then
        raise exception '계열사는 바꿀 수 없습니다';
      end if;
      if (new.name <> old.name or new.active <> old.active)
         and (div_name = '외식' or old.name = any(locked_names)) then
        raise exception '이 브랜드는 외식BG 자동연동/사이트 기능에 쓰여 관리자만 변경할 수 있습니다';
      end if;
      if new.name <> old.name and new.name = any(locked_names) then
        raise exception '''%'' 이름은 사이트 기능에 쓰여 관리자만 사용할 수 있습니다', new.name;
      end if;
    end if;
  end if;

  select full_name into who from public.profiles where id = auth.uid();
  new.updated_at := now();
  new.updated_by := coalesce(who, case when auth.uid() is null then '관리자(SQL)' else '알 수 없음' end);
  return new;
end $$;

drop trigger if exists trg_guard_brand_change on public.brands;
create trigger trg_guard_brand_change
  before insert or update on public.brands
  for each row execute function public.guard_brand_change();

-- 5) 안전장치 + 변경 기록 (매장) -------------------------------------------------
create or replace function public.guard_store_change()
  returns trigger
  language plpgsql security definer
  set search_path = public
as $$
declare
  is_adm boolean := public.is_admin() or auth.uid() is null;
  who    text;
begin
  new.name := btrim(coalesce(new.name, ''));
  if new.name = '' then raise exception '이름을 입력해주세요'; end if;
  if char_length(new.name) > 40 then raise exception '이름은 40자 이내로 입력해주세요'; end if;
  if (tg_op = 'INSERT' or new.name <> old.name) and new.name ~ '[<>"''&`]' then
    raise exception '이름에 < > " '' & ` 문자는 쓸 수 없습니다';
  end if;
  -- 매장의 브랜드는 반드시 같은 계열사 소속이어야 함
  if new.brand_id is not null and not exists (
    select 1 from public.brands b where b.id = new.brand_id and b.division_id = new.division_id
  ) then
    raise exception '매장의 브랜드가 해당 계열사 소속이 아닙니다';
  end if;
  -- 같은 브랜드 안에서 같은 이름 금지(브랜드가 다르면 같은 이름 가능 — 예: 서로 다른 외식 브랜드의 '강남점')
  if exists (
    select 1 from public.stores s
    where s.division_id = new.division_id
      and s.brand_id is not distinct from new.brand_id
      and lower(btrim(s.name)) = lower(new.name)
      and s.id is distinct from new.id
  ) then
    raise exception '같은 브랜드에 이미 같은 이름의 매장이 있습니다: %', new.name;
  end if;

  if not is_adm then
    if tg_op = 'INSERT' then
      if new.brand_id is null then
        raise exception '매장을 등록할 브랜드/조직을 골라주세요';
      end if;
      if new.name like '포항%' then
        raise exception '''포항''으로 시작하는 매장은 관리자만 만들 수 있습니다';
      end if;
      new.active := true;
    else
      if new.division_id <> old.division_id then
        raise exception '계열사는 바꿀 수 없습니다';
      end if;
      if (new.name <> old.name or new.active <> old.active
          or new.brand_id is distinct from old.brand_id) and old.name like '포항%' then
        raise exception '''포항'' 매장은 측정판 제외 규칙에 쓰여 관리자만 변경할 수 있습니다';
      end if;
      if new.name <> old.name and new.name like '포항%' then
        raise exception '''포항''으로 시작하는 이름은 관리자만 사용할 수 있습니다';
      end if;
    end if;
  end if;

  select full_name into who from public.profiles where id = auth.uid();
  new.updated_at := now();
  new.updated_by := coalesce(who, case when auth.uid() is null then '관리자(SQL)' else '알 수 없음' end);
  return new;
end $$;


drop trigger if exists trg_guard_store_change on public.stores;
create trigger trg_guard_store_change
  before insert or update on public.stores
  for each row execute function public.guard_store_change();

-- 5-1) 기존 매장(유통)은 브랜드가 비어 있으므로 '유통 → 리테일' 소속으로 채움 (브랜드가 이미 있으면 건드리지 않음)
update public.stores s
set brand_id = b.id
from public.brands b
join public.divisions d on d.id = b.division_id
where s.brand_id is null
  and s.division_id = d.id
  and d.name = '유통'
  and b.name = '리테일';

-- 6) 새로 추가하는 행의 번호가 기존 번호와 부딪히지 않도록 번호표(sequence)를 현재 최댓값 뒤로 맞춤
--    (예전에 SQL로 번호를 직접 넣은 적이 있으면 "duplicate key" 오류가 날 수 있어서 미리 정리)
select setval(pg_get_serial_sequence('public.brands','id'), coalesce((select max(id) from public.brands),0)+1, false)
where pg_get_serial_sequence('public.brands','id') is not null;
select setval(pg_get_serial_sequence('public.stores','id'), coalesce((select max(id) from public.stores),0)+1, false)
where pg_get_serial_sequence('public.stores','id') is not null;

-- 확인용: 칸이 추가됐는지 (active/updated_at/updated_by, stores의 brand_id 가 보이면 성공)
select table_name, column_name, data_type
from information_schema.columns
where table_schema='public' and table_name in ('brands','stores')
  and column_name in ('active','updated_at','updated_by','brand_id')
order by table_name, column_name;


-- ════════════════════════════════════════════════════════════════
-- [되돌리기] (추가한 칸의 값은 사라지지만 기존 브랜드·매장·리스크 데이터는 그대로)
--   drop trigger if exists trg_guard_brand_change on public.brands;
--   drop trigger if exists trg_guard_store_change on public.stores;
--   drop policy if exists "brands_insert_own_div" on public.brands;
--   drop policy if exists "brands_update_own_div" on public.brands;
--   drop policy if exists "stores_insert_own_div" on public.stores;
--   drop policy if exists "stores_update_own_div" on public.stores;
--   -- 사용중지 기능까지 없애려면(사용중지했던 항목이 다시 보이게 됨):
--   -- alter table public.brands drop column if exists active, drop column if exists updated_at, drop column if exists updated_by;
--   -- alter table public.stores drop column if exists active, drop column if exists updated_at, drop column if exists updated_by;
--   -- 매장-브랜드 연결 제거(다시 유통-리테일 전용처럼 동작): alter table public.stores drop column if exists brand_id;
-- ════════════════════════════════════════════════════════════════
