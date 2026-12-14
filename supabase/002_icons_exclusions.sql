-- v2: room icon, exclusions (pairs that must not draw each other), general random draw
alter table public.rooms add column if not exists icon text not null default '🎁' check (char_length(icon) <= 8);

create table if not exists public.exclusions (
  room_id uuid not null references public.rooms(id) on delete cascade,
  a uuid not null references public.members(id) on delete cascade,
  b uuid not null references public.members(id) on delete cascade,
  primary key (a, b),
  check (a < b)
);
create index if not exists exclusions_room on public.exclusions (room_id);
create index if not exists exclusions_b on public.exclusions (b);
alter table public.exclusions enable row level security;
revoke all on public.exclusions from anon, authenticated;

drop function if exists public.create_room(text,text,text);
create or replace function public.create_room(p_name text, p_budget text, p_date text, p_icon text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare v_code text; r rooms;
begin
  if coalesce(trim(p_name),'') = '' then raise exception 'Вкажи назву кімнати'; end if;
  loop
    v_code := upper(substr(translate(encode(gen_random_bytes(8),'base64'),'+/=0O1IlLo','XYZ2345678'),1,6));
    exit when not exists (select 1 from rooms where code = v_code);
  end loop;
  insert into rooms(code,name,budget,event_date,icon)
    values (v_code, left(trim(p_name),60), left(nullif(trim(p_budget),''),60), left(nullif(trim(p_date),''),80),
            coalesce(nullif(left(trim(p_icon),8),''),'🎁'))
    returning * into r;
  return json_build_object('code', r.code, 'admin_token', r.admin_token);
end $$;

create or replace function public.room_info(p_code text)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('name', r.name, 'icon', r.icon, 'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'members', coalesce((select json_agg(m.name order by m.created_at) from members m where m.room_id = r.id), '[]'::json))
  from rooms r where r.code = upper(trim(p_code));
$$;

create or replace function public.my_status(p_token uuid)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('name', m.name, 'wish', m.wish, 'code', r.code, 'room', r.name, 'icon', r.icon,
    'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'count', (select count(*) from members x where x.room_id = r.id),
    'recipient', case when r.drawn then (select json_build_object('name', t.name, 'wish', t.wish) from members t where t.id = m.recipient_id) end)
  from members m join rooms r on r.id = m.room_id where m.token = p_token;
$$;

create or replace function public.admin_view(p_admin uuid)
returns json language sql security definer set search_path = public stable as $$
  select json_build_object('code', r.code, 'name', r.name, 'icon', r.icon, 'budget', r.budget, 'date', r.event_date, 'drawn', r.drawn,
    'members', coalesce((select json_agg(json_build_object('id', m.id, 'name', m.name, 'has_wish', m.wish is not null) order by m.created_at)
                         from members m where m.room_id = r.id), '[]'::json),
    'exclusions', coalesce((select json_agg(json_build_object('a', e.a, 'b', e.b)) from exclusions e where e.room_id = r.id), '[]'::json))
  from rooms r where r.admin_token = p_admin;
$$;

create or replace function public.add_exclusion(p_admin uuid, p_a uuid, p_b uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where admin_token = p_admin;
  if not found then raise exception 'Немає доступу'; end if;
  if r.drawn then raise exception 'Спочатку скасуй жеребкування'; end if;
  if p_a = p_b then raise exception 'Обери двох різних людей'; end if;
  if (select count(*) from members where room_id = r.id and id in (p_a, p_b)) <> 2 then raise exception 'Учасника не знайдено'; end if;
  insert into exclusions(room_id,a,b) values (r.id, least(p_a,p_b), greatest(p_a,p_b)) on conflict do nothing;
end $$;

create or replace function public.remove_exclusion(p_admin uuid, p_a uuid, p_b uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where admin_token = p_admin;
  if not found then raise exception 'Немає доступу'; end if;
  delete from exclusions where room_id = r.id and a = least(p_a,p_b) and b = greatest(p_a,p_b);
end $$;

-- draw: random permutations until one has nobody drawing themselves or an excluded partner
create or replace function public.draw(p_admin uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r rooms; ids uuid[]; perm uuid[]; n int; i int; k int; ok boolean; ex text[];
begin
  select * into r from rooms where admin_token = p_admin for update;
  if not found then raise exception 'Немає доступу'; end if;
  select array_agg(id order by created_at) into ids from members where room_id = r.id;
  n := coalesce(array_length(ids,1),0);
  if n < 3 then raise exception 'Потрібно мінімум 3 учасники'; end if;
  select coalesce(array_agg(a::text||b::text),'{}') into ex from exclusions where room_id = r.id;
  for k in 1..3000 loop
    select array_agg(x order by random()) into perm from unnest(ids) x;
    ok := true;
    for i in 1..n loop
      if perm[i] = ids[i] or (least(ids[i],perm[i])::text||greatest(ids[i],perm[i])::text) = any(ex) then ok := false; exit; end if;
    end loop;
    if ok then
      for i in 1..n loop update members set recipient_id = perm[i] where id = ids[i]; end loop;
      update rooms set drawn = true where id = r.id;
      return;
    end if;
  end loop;
  raise exception 'З такими винятками розподілити неможливо. Прибери якийсь виняток';
end $$;

revoke execute on function public.create_room(text,text,text,text), public.add_exclusion(uuid,uuid,uuid), public.remove_exclusion(uuid,uuid,uuid) from public;
grant execute on function public.create_room(text,text,text,text), public.add_exclusion(uuid,uuid,uuid), public.remove_exclusion(uuid,uuid,uuid),
  public.room_info(text), public.my_status(uuid), public.admin_view(uuid), public.draw(uuid) to anon, authenticated;
