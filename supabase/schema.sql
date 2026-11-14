-- Dreamy Time: Supabase schema
-- Run this entire file in Supabase SQL Editor. Enable Anonymous sign-ins in Auth settings.

create extension if not exists pgcrypto;

create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[A-Z0-9_-]{4,12}$'),
  created_by uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.room_members (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 24),
  joined_at timestamptz not null default now(),
  unique (room_id, user_id)
);

create index if not exists room_members_room_idx on public.room_members(room_id);

create table if not exists public.study_states (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  total_seconds bigint not null default 0 check (total_seconds >= 0),
  is_running boolean not null default false,
  started_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (room_id, user_id),
  check ((is_running and started_at is not null) or (not is_running and started_at is null))
);

create table if not exists public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  display_name text not null,
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now()
);

create index if not exists chat_room_created_idx on public.chat_messages(room_id, created_at desc);

create table if not exists public.daily_totals (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  day_key date not null default (now() at time zone 'UTC')::date,
  total_seconds bigint not null default 0 check (total_seconds >= 0),
  unique (room_id, user_id, day_key)
);

create or replace function public.create_room(p_code text, p_display_name text)
returns table(room_id uuid, member_id uuid)
language plpgsql
security definer
set search_path = public
as $$
declare v_room uuid; v_member uuid; v_code text;
begin
  if auth.uid() is null then raise exception 'ابتدا وارد حساب مهمان شوید.'; end if;
  v_code := upper(trim(p_code));
  if v_code !~ '^[A-Z0-9_-]{4,12}$' then raise exception 'کد اتاق باید ۴ تا ۱۲ نویسه باشد.'; end if;
  if char_length(trim(p_display_name)) not between 1 and 24 then raise exception 'نام نمایشی معتبر نیست.'; end if;
  insert into rooms(code, created_by) values(v_code, auth.uid()) returning id into v_room;
  insert into room_members(room_id,user_id,display_name) values(v_room,auth.uid(),trim(p_display_name)) returning id into v_member;
  return query select v_room,v_member;
end $$;

create or replace function public.join_room(p_code text, p_display_name text)
returns table(room_id uuid, member_id uuid)
language plpgsql
security definer
set search_path = public
as $$
declare v_room uuid; v_member uuid; v_count integer;
begin
  if auth.uid() is null then raise exception 'ابتدا وارد حساب مهمان شوید.'; end if;
  if char_length(trim(p_display_name)) not between 1 and 24 then raise exception 'نام نمایشی معتبر نیست.'; end if;
  select id into v_room from rooms where code=upper(trim(p_code)) for update;
  if v_room is null then raise exception 'اتاقی با این کد پیدا نشد.'; end if;
  select id into v_member from room_members where room_members.room_id=v_room and user_id=auth.uid();
  if v_member is not null then
    update room_members set display_name=trim(p_display_name) where id=v_member;
    return query select v_room,v_member; return;
  end if;
  select count(*) into v_count from room_members where room_members.room_id=v_room;
  if v_count >= 2 then raise exception 'این اتاق دو عضو دارد و ظرفیت آن تکمیل است.'; end if;
  insert into room_members(room_id,user_id,display_name) values(v_room,auth.uid(),trim(p_display_name)) returning id into v_member;
  return query select v_room,v_member;
end $$;

create or replace function public.account_daily_study_delta()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare v_delta bigint;
begin
  if tg_op = 'INSERT' then
    v_delta := greatest(0, new.total_seconds);
  else
    v_delta := new.total_seconds - old.total_seconds;
  end if;
  if v_delta > 0 then
    insert into daily_totals(room_id,user_id,day_key,total_seconds)
    values(new.room_id,new.user_id,(now() at time zone 'UTC')::date,v_delta)
    on conflict(room_id,user_id,day_key)
    do update set total_seconds = daily_totals.total_seconds + excluded.total_seconds;
  end if;
  return new;
end $$;

drop trigger if exists study_state_daily_delta on public.study_states;
create trigger study_state_daily_delta
after insert or update of total_seconds on public.study_states
for each row execute function public.account_daily_study_delta();

alter table public.rooms enable row level security;
alter table public.room_members enable row level security;
alter table public.study_states enable row level security;
alter table public.chat_messages enable row level security;
alter table public.daily_totals enable row level security;

drop policy if exists "room members can view their room" on public.rooms;
create policy "room members can view their room" on public.rooms for select to authenticated
using (exists(select 1 from room_members m where m.room_id=rooms.id and m.user_id=auth.uid()));

drop policy if exists "members can view room members" on public.room_members;
create policy "members can view room members" on public.room_members for select to authenticated
using (exists(select 1 from room_members mine where mine.room_id=room_members.room_id and mine.user_id=auth.uid()));

drop policy if exists "members can view study states" on public.study_states;
create policy "members can view study states" on public.study_states for select to authenticated
using (exists(select 1 from room_members m where m.room_id=study_states.room_id and m.user_id=auth.uid()));

drop policy if exists "users can insert own study state" on public.study_states;
create policy "users can insert own study state" on public.study_states for insert to authenticated
with check (user_id=auth.uid() and exists(select 1 from room_members m where m.room_id=study_states.room_id and m.user_id=auth.uid()));

drop policy if exists "users can update own study state" on public.study_states;
create policy "users can update own study state" on public.study_states for update to authenticated
using (user_id=auth.uid() and exists(select 1 from room_members m where m.room_id=study_states.room_id and m.user_id=auth.uid()))
with check (user_id=auth.uid() and exists(select 1 from room_members m where m.room_id=study_states.room_id and m.user_id=auth.uid()));

drop policy if exists "members can read room chat" on public.chat_messages;
create policy "members can read room chat" on public.chat_messages for select to authenticated
using (exists(select 1 from room_members m where m.room_id=chat_messages.room_id and m.user_id=auth.uid()));

drop policy if exists "members can send own chat" on public.chat_messages;
create policy "members can send own chat" on public.chat_messages for insert to authenticated
with check (user_id=auth.uid() and exists(select 1 from room_members m where m.room_id=chat_messages.room_id and m.user_id=auth.uid()));

drop policy if exists "members can read daily totals" on public.daily_totals;
create policy "members can read daily totals" on public.daily_totals for select to authenticated
using (exists(select 1 from room_members m where m.room_id=daily_totals.room_id and m.user_id=auth.uid()));

grant usage on schema public to authenticated;
grant select on public.rooms, public.room_members, public.study_states, public.chat_messages, public.daily_totals to authenticated;
grant insert, update on public.study_states to authenticated;
grant insert on public.chat_messages to authenticated;
grant execute on function public.create_room(text,text), public.join_room(text,text) to authenticated;

do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='study_states') then
    alter publication supabase_realtime add table public.study_states;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_members') then
    alter publication supabase_realtime add table public.room_members;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chat_messages') then
    alter publication supabase_realtime add table public.chat_messages;
  end if;
end $$;
