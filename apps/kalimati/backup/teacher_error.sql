-- =====================================================================
-- teacher_setup.sql  —  ميزات المعلم: الحساب، كود الفصل، الدروس والاختبارات
-- شغّله في Supabase: SQL Editor -> New query -> الصق الملف كاملاً -> Run
-- آمن للتشغيل أكثر من مرة (idempotent).
--
-- قبل التشغيل، في Supabase: Authentication -> Sign In / Providers -> Email
--   * فعّل "Enable Email signups"
--   * أوقف "Confirm email"
-- (التطبيق ينشئ حساب المعلم بإيميل مشتق من رقم الهاتف).
--
-- يحتاج جدول public.profiles موجوداً (أعمدته الأساسية: id, name, ...).
-- شغّل بعده sm_cloud_setup.sql لحفظ بيانات الطلاب في السحابة.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) أعمدة الملف الشخصي
-- ---------------------------------------------------------------------
alter table public.profiles add column if not exists role       text not null default 'student';
alter table public.profiles add column if not exists class_code text;
alter table public.profiles add column if not exists class_name text;
alter table public.profiles add column if not exists avatar     text;

create index if not exists profiles_class_code_idx on public.profiles (class_code);
-- كود الفصل فريد بين المعلمين
create unique index if not exists profiles_teacher_code_uq
  on public.profiles (class_code) where role = 'teacher';

-- ---------------------------------------------------------------------
-- 2) دوال مساعدة (security definer حتى لا تتكرر سياسات RLS على نفسها)
-- ---------------------------------------------------------------------
create or replace function public.kx_my_class()
returns text language sql stable security definer set search_path = public as $$
  select class_code from public.profiles where id = auth.uid()
$$;

create or replace function public.kx_is_teacher()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'teacher' from public.profiles where id = auth.uid()), false)
$$;

-- معرّف معلم فصل المستخدم الحالي (للطالب)
create or replace function public.kx_class_teacher()
returns uuid language sql stable security definer set search_path = public as $$
  select t.id
  from public.profiles me
  join public.profiles t on t.class_code = me.class_code and t.role = 'teacher'
  where me.id = auth.uid()
  limit 1
$$;

-- معرّفات طلاب فصل المعلم الحالي
create or replace function public.kx_class_student_ids()
returns setof uuid language sql stable security definer set search_path = public as $$
  select s.id
  from public.profiles me
  join public.profiles s on s.class_code = me.class_code and s.role = 'student'
  where me.id = auth.uid() and me.role = 'teacher'
$$;

-- ---------------------------------------------------------------------
-- 3) صلاحيات المعلم على ملفات طلاب فصله
-- ---------------------------------------------------------------------
drop policy if exists kx_profiles_teacher_read on public.profiles;
create policy kx_profiles_teacher_read on public.profiles
  for select to authenticated
  using (role = 'student'
         and class_code is not null
         and class_code = public.kx_my_class()
         and public.kx_is_teacher());

do $$
begin
  if to_regclass('public.user_data') is not null then
    execute 'drop policy if exists kx_user_data_teacher_read on public.user_data';
    execute $p$
      create policy kx_user_data_teacher_read on public.user_data
        for select to authenticated
        using (public.kx_is_teacher() and user_id in (select public.kx_class_student_ids()))
    $p$;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 4) إنشاء حساب المعلم + كود الفصل
--    التطبيق: rpc/teacher_create_profile  { p_name, p_class_name }
-- ---------------------------------------------------------------------
drop function if exists public.teacher_create_profile(text, text);
create function public.teacher_create_profile(p_name text, p_class_name text default '')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid   uuid := auth.uid();
  v_name  text := nullif(btrim(coalesce(p_name, '')), '');
  v_cls   text := btrim(coalesce(p_class_name, ''));
  v_code  text;
  v_try   int  := 0;
  v_alpha constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  r       record;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;

  select * into r from public.profiles where id = v_uid;

  if found and r.role = 'teacher' and r.class_code is not null then
    -- معلم موجود: لا نغيّر الكود أبداً (حتى لا يضيع ربط الطلاب)
    update public.profiles
       set name       = coalesce(v_name, name),
           class_name = case when v_cls <> '' then v_cls else class_name end
     where id = v_uid;
  else
    loop
      v_code := '';
      for i in 1..6 loop
        v_code := v_code || substr(v_alpha, 1 + floor(random() * length(v_alpha))::int, 1);
      end loop;
      exit when not exists (select 1 from public.profiles where class_code = v_code);
      v_try := v_try + 1;
      if v_try > 40 then raise exception 'code_generation_failed'; end if;
    end loop;

    insert into public.profiles (id, name, role, class_code, class_name)
    values (v_uid, coalesce(v_name, 'معلم'), 'teacher', v_code, v_cls)
    on conflict (id) do update
      set name       = coalesce(v_name, public.profiles.name),
          role       = 'teacher',
          class_code = excluded.class_code,
          class_name = excluded.class_name;
  end if;

  select id, name, role, class_code, class_name, avatar into r from public.profiles where id = v_uid;
  return jsonb_build_object('id', r.id, 'name', r.name, 'role', r.role,
                            'class_code', r.class_code, 'class_name', r.class_name, 'avatar', r.avatar);
end $$;

-- ---------------------------------------------------------------------
-- 5) ربط الطالب بالمعلم بالكود
--    rpc/join_class { code }  /  rpc/my_class {}  /  rpc/leave_class {}
-- ---------------------------------------------------------------------
-- ملاحظة: إن كانت هذه الدوال موجودة عندك من ملف آخر (مثل account_setup.sql)
-- فلا نلمسها (Postgres لا يسمح بتغيير نوع إرجاعها)، وتُنشأ فقط إن كانت ناقصة.
do $do$
begin
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'public' and p.proname = 'join_class') then
    execute $f$
      create function public.join_class(code text)
      returns jsonb
      language plpgsql
      security definer
      set search_path = public
      as $b$
      declare
        v_uid uuid := auth.uid();
        v_in  text := upper(btrim(coalesce(code, '')));
        t     record;
      begin
        if v_uid is null then raise exception 'not_authenticated' using errcode = '28000'; end if;
        select * into t from public.profiles where class_code = v_in and role = 'teacher' limit 1;
        if not found then raise exception 'invalid_code'; end if;
        if not exists (select 1 from public.profiles where id = v_uid) then raise exception 'no_profile'; end if;
        if v_uid = t.id then raise exception 'invalid_code'; end if;
        update public.profiles set class_code = t.class_code where id = v_uid and role is distinct from 'teacher';
        return jsonb_build_object('code', t.class_code, 'teacher', t.name, 'photo', t.avatar, 'name', t.class_name);
      end $b$
    $f$;
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'public' and p.proname = 'my_class') then
    execute $f$
      create function public.my_class()
      returns jsonb
      language sql
      stable
      security definer
      set search_path = public
      as $b$
        select jsonb_build_object('code', t.class_code, 'teacher', t.name, 'photo', t.avatar, 'name', t.class_name)
        from public.profiles me
        join public.profiles t on t.class_code = me.class_code and t.role = 'teacher'
        where me.id = auth.uid() and me.role is distinct from 'teacher'
        limit 1
      $b$
    $f$;
  end if;

  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                 where n.nspname = 'public' and p.proname = 'leave_class') then
    execute $f$
      create function public.leave_class()
      returns void
      language sql
      security definer
      set search_path = public
      as $b$
        update public.profiles set class_code = null
         where id = auth.uid() and role is distinct from 'teacher'
      $b$
    $f$;
  end if;
end $do$;

-- المعلم يزيل طالباً من فصله   rpc/teacher_remove_student { target }
drop function if exists public.teacher_remove_student(uuid);
create function public.teacher_remove_student(target uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.kx_is_teacher() then raise exception 'not_teacher' using errcode = '42501'; end if;
  update public.profiles
     set class_code = null
   where id = target and role = 'student' and class_code = public.kx_my_class();
end $$;

-- ---------------------------------------------------------------------
-- 6) الدروس والاختبارات
-- ---------------------------------------------------------------------
create table if not exists public.quizzes (
  id          uuid primary key default gen_random_uuid(),
  teacher_id  uuid not null references auth.users(id) on delete cascade,
  kind        text,
  title       text not null default '',
  description text,
  questions   jsonb not null default '[]'::jsonb,
  settings    jsonb not null default '{}'::jsonb,
  status      text  not null default 'draft',
  created_at  timestamptz not null default now()
);
alter table public.quizzes add column if not exists kind        text;
alter table public.quizzes add column if not exists description text;
alter table public.quizzes add column if not exists settings    jsonb not null default '{}'::jsonb;
alter table public.quizzes add column if not exists status      text  not null default 'draft';
create index if not exists quizzes_teacher_idx on public.quizzes (teacher_id, created_at desc);
create index if not exists quizzes_status_idx  on public.quizzes (status);

alter table public.quizzes enable row level security;

drop policy if exists kx_quizzes_teacher_all on public.quizzes;
create policy kx_quizzes_teacher_all on public.quizzes
  for all to authenticated
  using (teacher_id = auth.uid())
  with check (teacher_id = auth.uid());

-- الطالب يرى المنشور من معلم فصله فقط
drop policy if exists kx_quizzes_student_read on public.quizzes;
create policy kx_quizzes_student_read on public.quizzes
  for select to authenticated
  using (status = 'published' and teacher_id = public.kx_class_teacher());

create table if not exists public.quiz_results (
  id           uuid primary key default gen_random_uuid(),
  quiz_id      uuid not null references public.quizzes(id) on delete cascade,
  student_id   uuid not null references auth.users(id)     on delete cascade,
  student_name text,
  score        numeric not null default 0,
  max_score    numeric not null default 0,
  correct      int,
  total        int,
  duration_ms  int,
  answers      jsonb,
  created_at   timestamptz not null default now(),
  unique (quiz_id, student_id)
);
alter table public.quiz_results add column if not exists student_name text;
alter table public.quiz_results add column if not exists max_score    numeric not null default 0;
alter table public.quiz_results add column if not exists correct      int;
alter table public.quiz_results add column if not exists total        int;
alter table public.quiz_results add column if not exists duration_ms  int;
alter table public.quiz_results add column if not exists answers      jsonb;
create index if not exists quiz_results_quiz_idx    on public.quiz_results (quiz_id);
create index if not exists quiz_results_student_idx on public.quiz_results (student_id);

alter table public.quiz_results enable row level security;

-- الطالب: يقرأ نتائجه، ويسجّل/يحسّن نتيجته على اختبار يراه فقط
drop policy if exists kx_qr_student_read on public.quiz_results;
create policy kx_qr_student_read on public.quiz_results
  for select to authenticated using (student_id = auth.uid());

drop policy if exists kx_qr_student_insert on public.quiz_results;
create policy kx_qr_student_insert on public.quiz_results
  for insert to authenticated
  with check (student_id = auth.uid()
              and exists (select 1 from public.quizzes q where q.id = quiz_id));

drop policy if exists kx_qr_student_update on public.quiz_results;
create policy kx_qr_student_update on public.quiz_results
  for update to authenticated
  using (student_id = auth.uid())
  with check (student_id = auth.uid());

-- المعلم: يقرأ ويحذف نتائج اختباراته
drop policy if exists kx_qr_teacher_read on public.quiz_results;
create policy kx_qr_teacher_read on public.quiz_results
  for select to authenticated
  using (exists (select 1 from public.quizzes q where q.id = quiz_id and q.teacher_id = auth.uid()));

drop policy if exists kx_qr_teacher_delete on public.quiz_results;
create policy kx_qr_teacher_delete on public.quiz_results
  for delete to authenticated
  using (exists (select 1 from public.quizzes q where q.id = quiz_id and q.teacher_id = auth.uid()));

-- ترتيب الطلاب في اختبار   rpc/quiz_ranking { p_quiz_id }
drop function if exists public.quiz_ranking(uuid);
create function public.quiz_ranking(p_quiz_id uuid)
returns table (student_id uuid, student_name text, score numeric, max_score numeric, duration_ms int)
language sql
stable
security definer
set search_path = public
as $$
  select r.student_id, r.student_name, r.score, r.max_score, r.duration_ms
  from public.quiz_results r
  join public.quizzes q on q.id = r.quiz_id
  where r.quiz_id = p_quiz_id
    and (q.teacher_id = auth.uid() or q.teacher_id = public.kx_class_teacher())
  order by r.score desc, r.duration_ms asc nulls last
  limit 100
$$;

-- ---------------------------------------------------------------------
-- 7) الصلاحيات
-- ---------------------------------------------------------------------
revoke all on public.quizzes, public.quiz_results from anon;
grant select, insert, update, delete on public.quizzes, public.quiz_results to authenticated;

revoke all on function
  public.teacher_create_profile(text, text), public.teacher_remove_student(uuid), public.quiz_ranking(uuid)
from public, anon;
grant execute on function
  public.kx_my_class(), public.kx_is_teacher(), public.kx_class_teacher(), public.kx_class_student_ids(),
  public.teacher_create_profile(text, text), public.teacher_remove_student(uuid), public.quiz_ranking(uuid),
  public.join_class(text), public.my_class(), public.leave_class()
to authenticated;

notify pgrst, 'reload schema';
