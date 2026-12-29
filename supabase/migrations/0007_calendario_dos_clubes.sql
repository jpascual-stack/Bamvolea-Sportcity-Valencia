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

create or replace function is_consulta()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce((select role::text = 'consulta' from profiles where id = auth.uid()), false);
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
  foreach t in array array['event_quotes','quote_catalog','students','trainers','academia_grupos',
    'classes','class_students','class_types','attendance','planning_weeks','tasks','monthly_stats','email_templates'] loop
    execute format('drop policy if exists sin_consulta on %I', t);
    execute format('create policy sin_consulta on %I as restrictive for all using (not is_consulta()) with check (not is_consulta())', t);
  end loop;
end $$;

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
-- La cuenta (email + contraseña) se crea en Authentication > Users; aquí se
-- le pone nombre, rol y clubes. Solo para administradores.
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
