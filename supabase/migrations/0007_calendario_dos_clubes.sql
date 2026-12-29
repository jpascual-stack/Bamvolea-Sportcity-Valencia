-- Calendario de eventos para dos clubes (Sportcity Valencia y Family Sport
-- Center), con reserva del 50 %, detalle operativo del evento y un rol de
-- solo consulta para recepción, restaurante y resto de áreas.
--
-- Se puede ejecutar más de una vez sin duplicar nada.

-- ---------------------------------------------------------
-- 1. Segundo club
-- ---------------------------------------------------------
-- 14 pistas según la numeración disponible: corrígelo en la tabla `clubs`
-- si no es exacto (se usa para avisar cuando se superan las pistas del club).
insert into clubs (name, num_courts)
select 'Family Sport Center', 14
where not exists (select 1 from clubs where name = 'Family Sport Center');

-- Dirección que sale en el pie del presupuesto.
alter table clubs add column if not exists address text;
update clubs set address = E'C/ Del Polideportivo, 2\n46470 Massanassa, Valencia'
  where name = 'Bamvolea Sportcity Valencia' and address is null;
update clubs set address = E'C/ Barranco, 50\n46469 Beniparrell, Valencia'
  where name = 'Family Sport Center' and address is null;

-- ---------------------------------------------------------
-- 2. Rol "consulta": ve el calendario de sus clubes y nada más
-- ---------------------------------------------------------
-- El valor nuevo de un enum no se puede usar en la misma transacción en la
-- que se crea; por eso las políticas de abajo comparan el rol como texto.
alter type app_role add value if not exists 'consulta';
-- Igual que consulta, pero además ve los presupuestos (sin poder cambiarlos).
alter type app_role add value if not exists 'consulta_presupuestos';

create or replace function is_consulta()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce((select role::text = 'consulta' from profiles where id = auth.uid()), true);
$$;

-- Roles que solo usan la parte de eventos. Una cuenta sin perfil cuenta como
-- limitada: si alguien se registrara por su cuenta, no vería nada.
create or replace function is_limited()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce((select role::text in ('consulta','consulta_presupuestos') from profiles where id = auth.uid()), true);
$$;

create or replace function can_edit_events()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce((select role::text in ('admin','coordinacion','direccion') from profiles where id = auth.uid()), false);
$$;

-- Una política RESTRICTIVE se suma a las existentes: aunque otra dé acceso,
-- el rol consulta no llega a presupuestos, tarifas, alumnos, PIN, etc.
do $$
declare t text;
begin
  foreach t in array array['event_quotes','quote_catalog'] loop
    execute format('drop policy if exists sin_consulta on %I', t);
    execute format('create policy sin_consulta on %I as restrictive for all using (not is_consulta()) with check (not is_consulta())', t);
  end loop;
  foreach t in array array['students','trainers','academia_grupos',
    'classes','class_students','class_types','attendance','planning_weeks','tasks','monthly_stats','email_templates'] loop
    execute format('drop policy if exists sin_consulta on %I', t);
    execute format('create policy sin_consulta on %I as restrictive for all using (not is_limited()) with check (not is_limited())', t);
  end loop;
end $$;

-- Presupuestos: cada persona ve los de sus clubes.
drop policy if exists event_quotes_select_equipo on event_quotes;
create policy event_quotes_select_equipo on event_quotes for select
  using (current_role_name()::text = 'consulta_presupuestos');
drop policy if exists event_quotes_club on event_quotes;
create policy event_quotes_club on event_quotes as restrictive for all
  using (club_id is null or has_club_access(club_id)) with check (club_id is null or has_club_access(club_id));

-- Los perfiles de los demás (nombre, correo, rol) no los ve el rol limitado.
drop policy if exists profiles_limitado on profiles;
create policy profiles_limitado on profiles as restrictive for select using (id = auth.uid() or not is_limited());

-- Las vistas se ejecutan con los permisos de su dueño y se saltaban el RLS.
do $$
begin
  if current_setting('server_version_num')::int >= 150000 then
    execute 'alter view students_view set (security_invoker = true)';
  end if;
end $$;

-- Antes cada usuario podía editar su propio perfil, incluido el rol: con
-- cuentas para todo el personal, cualquiera podría hacerse administrador.
drop policy if exists profiles_update_self on profiles;
drop policy if exists profiles_admin_update on profiles;
create policy profiles_admin_update on profiles for update using (is_admin()) with check (is_admin());

-- Dirección y administradores ven también el club nuevo.
update profiles p
set club_ids = array(select distinct unnest(p.club_ids || c.id))
from clubs c
where c.name = 'Family Sport Center' and p.role::text in ('admin','direccion') and not (c.id = any(p.club_ids));

-- ---------------------------------------------------------
-- 3. Eventos: reserva del 50 % y detalle operativo
-- ---------------------------------------------------------
alter table events add column if not exists title text;
alter table events add column if not exists participants int;
alter table events add column if not exists courts_detail text;   -- "Indoor 3 a 16"
alter table events add column if not exists notes text;           -- lo ve todo el equipo
alter table events add column if not exists deposit_status text not null default 'sin_registro';
alter table events add column if not exists deposit_paid_on date;
alter table events add column if not exists updated_at timestamptz not null default now();
alter table events add column if not exists updated_by uuid;

alter table events drop constraint if exists events_deposit_status_check;
alter table events add constraint events_deposit_status_check
  check (deposit_status in ('pendiente','pagado','convenio','no_aplica','sin_registro'));

-- Regla del club: una fecha no se confirma si la reserva está pendiente.
-- 'convenio' = cliente con acuerdo de pistas que paga después del evento.
-- 'no_aplica' = torneos propios, federación, etc.
-- 'sin_registro' = eventos anteriores a esta versión.
alter table events drop constraint if exists events_confirmado_con_reserva;
alter table events add constraint events_confirmado_con_reserva
  check (status <> 'confirmado' or deposit_status <> 'pendiente');

-- El importe vive en el presupuesto, no en el calendario que ve todo el equipo.
update events set extras = extras - 'total' where extras ? 'total';

update events set category = case category
  when 'Alquiler empresa' then 'Empresa'
  when 'Torneo externo' then 'Liga o circuito'
  when 'Actividad puntual' then 'Club'
  else category end
where category in ('Alquiler empresa','Torneo externo','Actividad puntual');

create index if not exists events_club_date_idx on events (club_id, date);

create or replace function events_touch()
returns trigger language plpgsql set search_path = public
as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  new.extras := coalesce(new.extras, '{}'::jsonb) - 'total';
  return new;
end $$;
drop trigger if exists events_touch on events;
create trigger events_touch before insert or update on events for each row execute function events_touch();

-- Cada persona ve los eventos de los clubes que tiene asignados.
drop policy if exists events_select on events;
create policy events_select on events for select using (has_club_access(club_id));
drop policy if exists events_write on events;
create policy events_write on events for all
  using (can_edit_events() and has_club_access(club_id))
  with check (can_edit_events() and has_club_access(club_id));

-- ---------------------------------------------------------
-- 4. Pantalla "Equipo": dar acceso sin entrar en las tablas
-- ---------------------------------------------------------
-- La cuenta (email + contraseña) la crea la Edge Function gestionar-accesos;
-- aquí se le pone nombre, rol y clubes. Solo para administradores.
create or replace function admin_list_users()
returns table (id uuid, email text, full_name text, role text, club_ids uuid[], last_sign_in_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'Solo un administrador puede ver el equipo.'; end if;
  return query
    select u.id, u.email::text, p.full_name, p.role::text, coalesce(p.club_ids, '{}'::uuid[]), u.last_sign_in_at
    from auth.users u left join profiles p on p.id = u.id
    order by (p.id is not null), u.email;
end $$;

create or replace function admin_set_user(p_id uuid, p_name text, p_role text, p_clubs uuid[])
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'Solo un administrador puede cambiar accesos.'; end if;
  if p_id = auth.uid() and p_role <> 'admin' then
    raise exception 'No puedes quitarte a ti mismo el rol de administrador.';
  end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'Falta el nombre.'; end if;
  insert into profiles (id, full_name, email, role, club_ids)
  select u.id, trim(p_name), u.email, p_role::app_role, coalesce(p_clubs, '{}'::uuid[]) from auth.users u where u.id = p_id
  on conflict (id) do update
    set full_name = excluded.full_name, role = excluded.role, club_ids = excluded.club_ids;
end $$;

create or replace function admin_remove_user(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'Solo un administrador puede cambiar accesos.'; end if;
  if p_id = auth.uid() then raise exception 'No puedes quitarte tu propio acceso.'; end if;
  delete from profiles where id = p_id;
end $$;

revoke all on function admin_list_users() from public;
revoke all on function admin_set_user(uuid, text, text, uuid[]) from public;
revoke all on function admin_remove_user(uuid) from public;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on function admin_list_users() from anon;
    revoke all on function admin_set_user(uuid, text, text, uuid[]) from anon;
    revoke all on function admin_remove_user(uuid) from anon;
  end if;
end $$;
grant execute on function admin_list_users() to authenticated;
grant execute on function admin_set_user(uuid, text, text, uuid[]) to authenticated;
grant execute on function admin_remove_user(uuid) to authenticated;

-- ---------------------------------------------------------
-- 5. Actividad: quién entra y qué cambia. Solo la ve el administrador
-- ---------------------------------------------------------
create table if not exists activity_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid,
  user_name text,
  action text not null,      -- entra, abre, crea, cambia, elimina, contrasena
  entity text not null,      -- sesion, evento, presupuesto, acceso
  entity_id text,
  label text,
  club_id uuid,
  changes jsonb
);
create index if not exists activity_log_at_idx on activity_log (at desc);
create index if not exists activity_log_user_idx on activity_log (user_id, at desc);
alter table activity_log enable row level security;
-- Sin políticas de escritura: nadie puede añadir, corregir ni borrar entradas
-- desde la web. Las escriben los disparadores y funciones de abajo.
drop policy if exists activity_log_admin on activity_log;
create policy activity_log_admin on activity_log for select using (is_admin());

create or replace function log_change()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else to_jsonb(old) end;
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else to_jsonb(new) end;
  r jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  diff jsonb;
begin
  -- Cargas hechas desde el SQL Editor: no las hace nadie del equipo.
  if auth.uid() is null then return null; end if;
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(k, case
        when k in ('lines','services','client_logo','extras','club_ids') then 'null'::jsonb
        else jsonb_build_array(o -> k, n -> k) end)
      into diff
      from jsonb_object_keys(n) k
      where (o -> k) is distinct from (n -> k) and k not in ('updated_at','updated_by','sent_at','services_custom','id');
    if diff is null then return null; end if;
  end if;
  insert into activity_log (user_id, user_name, action, entity, entity_id, label, club_id, changes)
  values (auth.uid(), (select full_name from profiles where id = auth.uid()),
    case tg_op when 'INSERT' then 'crea' when 'UPDATE' then 'cambia' else 'elimina' end,
    case tg_table_name when 'events' then 'evento' when 'event_quotes' then 'presupuesto' else 'acceso' end,
    r ->> 'id', coalesce(nullif(case when tg_table_name = 'events' then r ->> 'title' end, ''), r ->> 'company', r ->> 'full_name'),
    (r ->> 'club_id')::uuid, diff);
  return null;
end $$;

drop trigger if exists log_change on events;
create trigger log_change after insert or update or delete on events for each row execute function log_change();
drop trigger if exists log_change on event_quotes;
create trigger log_change after insert or update or delete on event_quotes for each row execute function log_change();
drop trigger if exists log_change on profiles;
create trigger log_change after insert or update or delete on profiles for each row execute function log_change();

-- La web avisa al entrar y al abrir un presupuesto. Se anota como mucho una
-- vez cada 30 minutos por persona y presupuesto. Se conserva un año.
create or replace function log_visit(p_quote uuid default null)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  me profiles%rowtype;
  q record;
  ent text := case when p_quote is null then 'sesion' else 'presupuesto' end;
begin
  select * into me from profiles where id = auth.uid();
  if not found then return; end if;
  if p_quote is not null then
    if is_consulta() then return; end if;
    select company, club_id into q from event_quotes where id = p_quote and (club_id is null or has_club_access(club_id));
    if not found then return; end if;
  end if;
  if exists (select 1 from activity_log where user_id = me.id and entity = ent and action in ('entra','abre')
      and entity_id is not distinct from p_quote::text and at > now() - interval '30 minutes') then return; end if;
  if p_quote is null then
    insert into activity_log (user_id, user_name, action, entity) values (me.id, me.full_name, 'entra', ent);
    delete from activity_log where at < now() - interval '1 year';
  else
    insert into activity_log (user_id, user_name, action, entity, entity_id, label, club_id)
    values (me.id, me.full_name, 'abre', ent, p_quote::text, q.company, q.club_id);
  end if;
end $$;
revoke all on function log_visit(uuid) from public;
grant execute on function log_visit(uuid) to authenticated;
