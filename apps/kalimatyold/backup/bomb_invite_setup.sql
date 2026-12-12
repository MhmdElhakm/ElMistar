-- دعوات معركة القنابل: شغّل هذا الملف مرة واحدة في Supabase → SQL Editor
create table if not exists public.bomb_invites (
  id         uuid primary key default gen_random_uuid(),
  from_id    uuid not null,
  to_id      uuid not null,
  code       text not null,
  created_at timestamptz not null default now()
);
create index if not exists bomb_invites_to_idx on public.bomb_invites (to_id, created_at desc);
alter table public.bomb_invites enable row level security;  -- لا سياسات: الوصول عبر الدوال فقط

create or replace function public.ar_bomb_invite(p_to uuid, p_code text)
returns void language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c text := upper(left(coalesce(p_code,''), 5));
begin
  if me is null then raise exception 'not_auth'; end if;
  if p_to is null or p_to = me or c !~ '^[A-Z0-9]{3,5}$' then raise exception 'bad_args'; end if;
  delete from public.bomb_invites where created_at < now() - interval '10 minutes';
  delete from public.bomb_invites where from_id = me and to_id = p_to;
  insert into public.bomb_invites(from_id, to_id, code) values (me, p_to, c);
end $$;

create or replace function public.ar_bomb_inbox()
returns jsonb language sql security definer set search_path = public stable as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', i.id, 'code', i.code,
           'from', jsonb_build_object('name', p.name, 'avatar', p.avatar)
         ) order by i.created_at desc), '[]'::jsonb)
  from public.bomb_invites i
  left join public.profiles p on p.id = i.from_id
  where i.to_id = auth.uid() and i.created_at > now() - interval '90 seconds';
$$;

revoke all on function public.ar_bomb_invite(uuid, text) from public, anon;
revoke all on function public.ar_bomb_inbox() from public, anon;
grant execute on function public.ar_bomb_invite(uuid, text) to authenticated;
grant execute on function public.ar_bomb_inbox() to authenticated;
notify pgrst, 'reload schema';
