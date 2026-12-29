-- ════════════════════════════════════════════════════════════════
-- 2026-12-29  보안규칙(RLS) 속도 개선 + 정렬용 인덱스
-- ────────────────────────────────────────────────────────────────
-- 왜?
--   보안규칙이 `is_approved() or is_admin()` 형태로 되어 있으면, DB가 "이 사람 승인 회원인가?"를
--   데이터 "한 줄마다" 다시 확인할 수 있다(Supabase 공식 문서의 대표적인 느려짐 원인).
--   risks를 읽을 때 계열사·브랜드·영역 표도 함께 확인되므로, 수천 줄이면 확인이 수만 번 일어남.
--   `(select is_approved())` 처럼 괄호+select로 감싸면 "요청 1번에 1번만" 확인한다.
--
-- 무엇이 바뀌나?
--   누가 무엇을 볼 수 있는지(규칙의 의미)는 전혀 바뀌지 않음. 확인하는 "횟수"만 줄어듦.
--   이미 감싸져 있는 규칙은 건드리지 않으므로 여러 번 실행해도 안전함.
--
-- 실행 방법: Supabase 대시보드 → SQL Editor → 이 파일 내용 전체 붙여넣기 → Run
-- 되돌리기: 맨 아래 [되돌리기] 참고
-- ════════════════════════════════════════════════════════════════

do $$
declare
  p record;
  new_qual text;
  new_check text;
  sql text;
begin
  for p in
    select schemaname, tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'public'
      and (
        coalesce(qual,'')       ~ 'is_approved\(\)|is_admin\(\)'
        or coalesce(with_check,'') ~ 'is_approved\(\)|is_admin\(\)'
      )
  loop
    new_qual  := p.qual;
    new_check := p.with_check;

    -- 아직 (select ...)로 감싸지 않은 호출만 감싼다
    if new_qual is not null and new_qual !~* 'select\s+(public\.)?is_(approved|admin)\(\)' then
      new_qual := regexp_replace(new_qual, '(public\.)?is_approved\(\)', '(select public.is_approved())', 'g');
      new_qual := regexp_replace(new_qual, '(public\.)?is_admin\(\)',    '(select public.is_admin())',    'g');
    end if;
    if new_check is not null and new_check !~* 'select\s+(public\.)?is_(approved|admin)\(\)' then
      new_check := regexp_replace(new_check, '(public\.)?is_approved\(\)', '(select public.is_approved())', 'g');
      new_check := regexp_replace(new_check, '(public\.)?is_admin\(\)',    '(select public.is_admin())',    'g');
    end if;

    if new_qual is not distinct from p.qual and new_check is not distinct from p.with_check then
      continue; -- 이미 처리된 규칙
    end if;

    sql := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    if new_qual  is not null then sql := sql || ' using (' || new_qual || ')'; end if;
    if new_check is not null then sql := sql || ' with check (' || new_check || ')'; end if;

    raise notice '%', sql;
    execute sql;
  end loop;
end $$;

-- 화면이 risks를 "최신 등록순(created_at) → id" 순서로 1000건씩 나눠 받으므로, 그 순서 그대로의 색인을 만들어 둠
create index if not exists risks_created_at_id_idx on public.risks (created_at desc, id);


-- ── 확인용 (실행 후 아래 결과에서 using/with_check에 "SELECT is_approved()" 형태가 보이면 성공) ──
select tablename, policyname, cmd, qual, with_check
from pg_policies
where schemaname = 'public'
order by tablename, policyname;


-- ════════════════════════════════════════════════════════════════
-- [되돌리기] 문제가 생기면: migration_2026-06-01_security_rls.sql 과
-- migration_2026-07-06_area_notes.sql 을 다시 실행하면 원래 형태의 규칙으로 돌아감.
-- 인덱스 제거: drop index if exists public.risks_created_at_id_idx;
-- ════════════════════════════════════════════════════════════════
