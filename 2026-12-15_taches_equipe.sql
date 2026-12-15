-- AMINE · Tâches de l'équipe (administrateurs et personnel des dépôts)
-- Une tâche : titre, note, personne chargée, échéance, priorité, état (à faire / faite / archivée).
-- Rien n'est supprimé : une tâche retirée passe à l'état « archivée ».

create table if not exists amine.team_tasks (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 1 and 140),
  notes text check (notes is null or char_length(notes) <= 500),
  assignee_id uuid references amine.profiles(id) on delete set null,
  due_on date,
  priority text not null default 'normal' check (priority in ('normal', 'high')),
  status text not null default 'open' check (status in ('open', 'done', 'archived')),
  created_by uuid references amine.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  done_at timestamptz,
  done_by uuid references amine.profiles(id) on delete set null
);
create index if not exists team_tasks_status_due on amine.team_tasks (status, due_on);
alter table amine.team_tasks enable row level security;
revoke all on amine.team_tasks from public, anon, authenticated;

-- Membre de l'équipe : administrateur ou personnel d'un dépôt.
create or replace function amine.is_team(p_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from amine.profiles p where p.id = p_id and p.status = 'active'
                 and (p.is_admin or exists (select 1 from amine.store_staff s where s.user_id = p.id)))
$$;

create or replace function amine.require_team()
returns amine.profiles language plpgsql security definer set search_path = '' as $$
declare p amine.profiles := amine.me();
begin
  if not amine.is_team(p.id) then perform amine.err('FORBIDDEN'); end if;
  return p;
end $$;

create or replace function amine.person_name(p_id uuid)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce(nullif(btrim(p.full_name), ''), split_part(p.email, '@', 1), '—') from amine.profiles p where p.id = p_id
$$;

create or replace function amine.team_task_json(t amine.team_tasks)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', t.id, 'title', t.title, 'notes', t.notes,
    'assignee', case when t.assignee_id is null then null else jsonb_build_object('id', t.assignee_id, 'name', amine.person_name(t.assignee_id)) end,
    'due_on', t.due_on, 'priority', t.priority, 'status', t.status,
    'created_at', t.created_at, 'created_by', amine.person_name(t.created_by),
    'done_at', t.done_at, 'done_by', amine.person_name(t.done_by))
$$;

create or replace function public.team_members()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p amine.profiles := amine.require_team();
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', x.id, 'name', amine.person_name(x.id), 'me', x.id = p.id) order by x.id <> p.id, amine.person_name(x.id))
    from amine.profiles x where amine.is_team(x.id)), '[]'::jsonb);
end $$;

create or replace function public.team_tasks(p_scope text default 'open')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p amine.profiles := amine.require_team();
begin
  if p_scope is null or p_scope not in ('open', 'done') then perform amine.err('INVALID_INPUT', 'scope'); end if;
  if p_scope = 'open' then
    return coalesce((select jsonb_agg(amine.team_task_json(t) order by t.due_on nulls last, (t.priority = 'high') desc, t.created_at)
                     from amine.team_tasks t where t.status = 'open'), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(amine.team_task_json(x) order by x.done_at desc)
                   from (select * from amine.team_tasks t where t.status = 'done' and t.done_at > now() - interval '30 days'
                         order by t.done_at desc limit 100) x), '[]'::jsonb);
end $$;

create or replace function public.team_task_save(p_id uuid, p_data jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  p amine.profiles := amine.require_team();
  t amine.team_tasks;
  v_title text; v_notes text; v_assignee uuid; v_due date; v_prio text;
  v_today date := (now() at time zone 'Africa/Tunis')::date;
begin
  perform amine.hit('task:' || p.id, 300, 3600);
  if p_data is null or jsonb_typeof(p_data) <> 'object' then perform amine.err('INVALID_INPUT', 'data'); end if;
  if p_id is not null then
    select * into t from amine.team_tasks where id = p_id and status <> 'archived' for update;
    if not found then perform amine.err('NOT_FOUND'); end if;
  elsif (select count(*) from amine.team_tasks where status = 'open') >= 500 then
    perform amine.err('INVALID_INPUT', 'too_many');
  end if;

  v_title := case when p_id is null or p_data ? 'title' then amine.txt(p_data ->> 'title', 'title', 140, true) else t.title end;
  v_notes := case when p_data ? 'notes' then amine.txt(p_data ->> 'notes', 'notes', 500, false, 1, true) else t.notes end;
  if p_data ? 'assignee_id' then
    v_assignee := amine.uuid_in(p_data, 'assignee_id');
    if v_assignee is not null and not amine.is_team(v_assignee) then perform amine.err('INVALID_INPUT', 'assignee_id'); end if;
  else v_assignee := t.assignee_id; end if;
  if p_data ? 'due_on' then
    if nullif(p_data ->> 'due_on', '') is null then v_due := null;
    else
      begin v_due := (p_data ->> 'due_on')::date; exception when others then perform amine.err('INVALID_INPUT', 'due_on'); end;
      if v_due < v_today - 365 or v_due > v_today + 730 then perform amine.err('INVALID_INPUT', 'due_on'); end if;
    end if;
  else v_due := t.due_on; end if;
  v_prio := coalesce(case when p_data ? 'priority' then p_data ->> 'priority' end, t.priority, 'normal');
  if v_prio not in ('normal', 'high') then perform amine.err('INVALID_INPUT', 'priority'); end if;

  if p_id is null then
    insert into amine.team_tasks (title, notes, assignee_id, due_on, priority, created_by)
    values (v_title, v_notes, v_assignee, v_due, v_prio, p.id) returning * into t;
  else
    update amine.team_tasks set title = v_title, notes = v_notes, assignee_id = v_assignee, due_on = v_due,
      priority = v_prio, updated_at = now() where id = t.id returning * into t;
  end if;
  return amine.team_task_json(t);
end $$;

create or replace function public.team_task_done(p_id uuid, p_done boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p amine.profiles := amine.require_team(); t amine.team_tasks;
begin
  perform amine.hit('task:' || p.id, 300, 3600);
  update amine.team_tasks
     set status = case when coalesce(p_done, true) then 'done' else 'open' end,
         done_at = case when coalesce(p_done, true) then now() end,
         done_by = case when coalesce(p_done, true) then p.id end,
         updated_at = now()
   where id = p_id and status <> 'archived' returning * into t;
  if not found then perform amine.err('NOT_FOUND'); end if;
  return amine.team_task_json(t);
end $$;

create or replace function public.team_task_archive(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p amine.profiles := amine.require_team(); t amine.team_tasks;
begin
  perform amine.hit('task:' || p.id, 300, 3600);
  update amine.team_tasks set status = 'archived', updated_at = now() where id = p_id and status <> 'archived' returning * into t;
  if not found then perform amine.err('NOT_FOUND'); end if;
  return jsonb_build_object('id', t.id, 'status', t.status);
end $$;

revoke all on function amine.is_team(uuid), amine.require_team(), amine.person_name(uuid), amine.team_task_json(amine.team_tasks) from public, anon, authenticated;
revoke all on function public.team_members(), public.team_tasks(text), public.team_task_save(uuid, jsonb), public.team_task_done(uuid, boolean), public.team_task_archive(uuid) from public, anon;
grant execute on function public.team_members(), public.team_tasks(text), public.team_task_save(uuid, jsonb), public.team_task_done(uuid, boolean), public.team_task_archive(uuid) to authenticated;
