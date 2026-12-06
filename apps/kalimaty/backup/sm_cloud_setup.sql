-- =====================================================================
-- sm_cloud_setup.sql  —  المزامنة السحابية لبيانات الطلاب والمجموعات
-- شغّله في Supabase: SQL Editor -> New query -> الصق الملف كاملاً -> Run
-- آمن للتشغيل أكثر من مرة (idempotent).
--
-- ما يفعله:
--   * ينشئ جدول class_settings (صف واحد لكل فصل، مفتاحه class_code)
--     ويحفظ فيه قائمة الطلاب والمجموعات الخاصة بحساب المعلم.
--   * يفعّل Row Level Security: المعلم يقرأ/يكتب صفّ فصله فقط،
--     والطالب المنضم للفصل يقرأ صفّ فصله فقط (للقراءة).
--   * لا يضيف trigger على updated_at عمداً: التطبيق يقارن الطابع الزمني
--     الذي يرسله، ولو غيّره الخادم لتكرر السحب من السحابة.
--
-- شغّل teacher_setup.sql أيضاً (فيه جدول profiles ودوال المعلم).
-- =====================================================================

-- أعمدة profiles التي تحتاجها سياسات الفصل (لا تفعل شيئاً إن كانت موجودة)
alter table public.profiles add column if not exists role       text;
alter table public.profiles add column if not exists class_code text;

-- كود فصل المستخدم الحالي (security definer لتفادي تكرار سياسات RLS)
create or replace function public.kx_my_class()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select class_code from public.profiles where id = auth.uid()
$$;

-- ---------------------------------------------------------------------
-- الجدول
-- ---------------------------------------------------------------------
create table if not exists public.class_settings (
  class_code  text primary key,
  teacher_id  uuid references auth.users(id) on delete cascade,
  students    jsonb       not null default '[]'::jsonb,
  groups      jsonb       not null default '[]'::jsonb,
  updated_at  timestamptz not null default now()
);

-- لو كان الجدول موجوداً من نسخة أقدم: أكمل الأعمدة الناقصة
alter table public.class_settings add column if not exists teacher_id uuid references auth.users(id) on delete cascade;
alter table public.class_settings add column if not exists students   jsonb       not null default '[]'::jsonb;
alter table public.class_settings add column if not exists groups     jsonb       not null default '[]'::jsonb;
alter table public.class_settings add column if not exists updated_at timestamptz not null default now();

-- أي قيم null قديمة تتحول لقوائم فارغة
update public.class_settings set students = '[]'::jsonb where students is null;
update public.class_settings set groups   = '[]'::jsonb where groups   is null;

create index if not exists class_settings_teacher_idx on public.class_settings (teacher_id);

-- ---------------------------------------------------------------------
-- الأمان (RLS)
-- ---------------------------------------------------------------------
alter table public.class_settings enable row level security;

-- المعلم: كامل الصلاحية على صفّ فصله، ولا يستطيع الكتابة باسم فصل غيره
drop policy if exists kx_cs_teacher_all on public.class_settings;
create policy kx_cs_teacher_all on public.class_settings
  for all to authenticated
  using      (teacher_id = auth.uid())
  with check (teacher_id = auth.uid()
              and class_code = public.kx_my_class());

-- الطالب المنضم للفصل: قراءة فقط (يعرض التطبيق مدفوعاته وحصصه من هذا الصف)
drop policy if exists kx_cs_student_read on public.class_settings;
create policy kx_cs_student_read on public.class_settings
  for select to authenticated
  using (class_code = public.kx_my_class());

revoke all on public.class_settings from anon;
grant select, insert, update, delete on public.class_settings to authenticated;
grant execute on function public.kx_my_class() to authenticated;

-- حدّث كاش واجهة PostgREST ليظهر الجدول فوراً
notify pgrst, 'reload schema';
