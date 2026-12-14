-- Secret Santa v2 schema: tables are closed (RLS, no policies); everything goes through RPC functions.
create extension if not exists pgcrypto;

create table public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  name text not null check (char_length(name) between 1 and 60),
  budget text check (char_length(budget) <= 60),
  event_date text check (char_length(event_date) <= 80),
  admin_token uuid not null default gen_random_uuid(),
  drawn boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.members (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.rooms(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  wish text check (char_length(wish) <= 300),
  token uuid not null default gen_random_uuid() unique,
  recipient_id uuid references public.members(id) on delete set null,
  created_at timestamptz not null default now()
);
create unique index members_room_name on public.members (room_id, lower(name));
create index members_room on public.members (room_id);

alter table public.rooms enable row level security;
alter table public.members enable row level security;
revoke all on public.rooms, public.members from anon, authenticated;

-- create a room
create or replace function public.create_room(p_name text, p_budget text, p_date text)
returns json language plpgsql security definer set search_path = public as $$
declare v_code text; r rooms;
begin
  if coalesce(trim(p_name),'') = '' then raise exception 'Вкажи назву кімнати'; end if;
  loop
    v_code := upper(substr(translate(encode(gen_random_bytes(8),'base64'),'+/=0O1IL','XYZ23456'),1,6));
    exit when not exists (select 1 from rooms where code = v_code);
  end loop;
  insert into rooms(code,name,budget,event_date)
    values (v_code, left(trim(p_name),60), left(nullif(trim(p_budget),''),60), left(nullif(trim(p_date),''),80))
    returning * into r;
  return json_build_object('code', r.code, 'admin_token', r.admin_token);
end $$;

-- public info about a room (for the join page)
create or replace function public.room_info(p_code text)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('name', r.name, 'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'members', coalesce((select json_agg(m.name order by m.created_at) from members m where m.room_id = r.id), '[]'::json))
  from rooms r where r.code = upper(trim(p_code));
$$;

-- join a room
create or replace function public.join_room(p_code text, p_name text, p_wish text)
returns json language plpgsql security definer set search_path = public as $$
declare r rooms; v_token uuid;
begin
  select * into r from rooms where code = upper(trim(p_code));
  if not found then raise exception 'Кімнату не знайдено'; end if;
  if r.drawn then raise exception 'Жеребкування вже відбулося, приєднатися не можна'; end if;
  if (select count(*) from members where room_id = r.id) >= 60 then raise exception 'У кімнаті вже максимум учасників'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'Впиши ім''я'; end if;
  begin
    insert into members(room_id,name,wish) values (r.id, left(trim(p_name),40), left(nullif(trim(p_wish),''),300))
      returning token into v_token;
  exception when unique_violation then
    raise exception 'Таке ім''я вже є в кімнаті. Додай прізвище чи букву';
  end;
  return json_build_object('token', v_token);
end $$;

-- a member's own view
create or replace function public.my_status(p_token uuid)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('name', m.name, 'wish', m.wish, 'code', r.code, 'room', r.name,
    'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'count', (select count(*) from members x where x.room_id = r.id),
    'recipient', case when r.drawn then (select json_build_object('name', t.name, 'wish', t.wish) from members t where t.id = m.recipient_id) end)
  from members m join rooms r on r.id = m.room_id where m.token = p_token;
$$;

-- change own wish (allowed even after the draw, so Santa sees updates)
create or replace function public.update_wish(p_token uuid, p_wish text)
returns void language sql security definer set search_path = public as $$
  update members set wish = left(nullif(trim(p_wish),''),300) where token = p_token;
$$;

-- organizer view
create or replace function public.admin_view(p_admin uuid)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('code', r.code, 'name', r.name, 'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'members', coalesce((select json_agg(json_build_object('id', m.id, 'name', m.name, 'has_wish', m.wish is not null) order by m.created_at)
                         from members m where m.room_id = r.id), '[]'::json))
  from rooms r where r.admin_token = p_admin;
$$;

create or replace function public.remove_member(p_admin uuid, p_member uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where admin_token = p_admin;
  if not found then raise exception 'Немає доступу'; end if;
  if r.drawn then raise exception 'Після жеребкування видаляти не можна. Спочатку скасуй його'; end if;
  delete from members where id = p_member and room_id = r.id;
end $$;

-- draw: shuffle, then everyone gifts the next person in a single circle (nobody gets themselves)
create or replace function public.draw(p_admin uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms; ids uuid[]; n int; i int;
begin
  select * into r from rooms where admin_token = p_admin for update;
  if not found then raise exception 'Немає доступу'; end if;
  select array_agg(id order by random()) into ids from members where room_id = r.id;
  n := coalesce(array_length(ids,1),0);
  if n < 3 then raise exception 'Потрібно мінімум 3 учасники'; end if;
  for i in 1..n loop
    update members set recipient_id = ids[(i % n) + 1] where id = ids[i];
  end loop;
  update rooms set drawn = true where id = r.id;
end $$;

create or replace function public.undo_draw(p_admin uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where admin_token = p_admin;
  if not found then raise exception 'Немає доступу'; end if;
  update members set recipient_id = null where room_id = r.id;
  update rooms set drawn = false where id = r.id;
end $$;

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.create_room(text,text,text), public.room_info(text), public.join_room(text,text,text),
  public.my_status(uuid), public.update_wish(uuid,text), public.admin_view(uuid), public.remove_member(uuid,uuid),
  public.draw(uuid), public.undo_draw(uuid) to anon, authenticated;
