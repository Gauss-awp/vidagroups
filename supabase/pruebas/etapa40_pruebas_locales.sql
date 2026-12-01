-- =====================================================================
-- Pruebas de seguridad de la etapa 40 · SOLO en una base local vacía
-- (NUNCA en Pruebas ni en Producción de Supabase: crea tablas falsas).
-- Uso, desde la carpeta supabase/:
--   createdb vg_pruebas && psql -v ON_ERROR_STOP=1 -d vg_pruebas -f pruebas/etapa40_pruebas_locales.sql
-- Cada línea dice PERMITIDO o BLOQUEADO; lo esperado está al final de cada caso.
-- =====================================================================
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if;
end $$;
create schema auth;
create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true),'')::uuid $$;
create table auth.users (id uuid primary key, email text, email_confirmed_at timestamptz);
create table public.iglesias (id uuid primary key);
create table public.redes (id uuid primary key, iglesia_id uuid);
create table public.profiles (id uuid primary key, email text, nombre text default '', rol text not null default 'guia', estado text not null default 'pendiente', red_id uuid, supervisor_id uuid, iglesia_id uuid, creado_en timestamptz default now());
create table public.groups (id uuid primary key default gen_random_uuid(), nombre text, red_id uuid, guia_id uuid, supervisor_id uuid);
create table public.grupo_supervisores (grupo_id uuid, perfil_id uuid, primary key (grupo_id, perfil_id));
create table public.redes_encargados (red_id uuid, perfil_id uuid);
create table public.preaprobaciones (id uuid primary key default gen_random_uuid(), red_id uuid not null, email text not null, nombre text, rol text not null check (rol in ('guia','guia_supervisor','consolidacion')), supervisor_email text, supervisor2_email text, grupo text, consolidador boolean not null default false, perfil_id uuid, aplicado_en timestamptz, creado_por uuid, creado_en timestamptz not null default now(), unique (red_id, email));
create function public.es_apostol() returns boolean language sql as $$ select exists(select 1 from profiles where id=auth.uid() and rol='apostol' and estado='activo') $$;
create function public.es_pastor() returns boolean language sql as $$ select exists(select 1 from profiles where id=auth.uid() and rol='pastor' and estado='activo') $$;
create function public.es_administrador() returns boolean language sql as $$ select exists(select 1 from profiles where id=auth.uid() and rol='administrador' and estado='activo') $$;
create function public.administra_red(r uuid) returns boolean language sql as $$ select exists(select 1 from redes_encargados where red_id=r and perfil_id=auth.uid()) $$;
create function public.iglesia_de_red(r uuid) returns uuid language sql as $$ select iglesia_id from redes where id=r $$;
create function public.rango_rol(r text) returns int language sql as $$ select case r when 'guia' then 1 when 'consolidacion' then 1 when 'guia_supervisor' then 2 when 'mision_joven' then 2 when 'pastor' then 3 when 'administrador' then 4 when 'apostol' then 5 else 0 end $$;
-- datos ficticios
insert into iglesias values ('00000000-0000-0000-0000-0000000000a1');
insert into redes values ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a1');
insert into profiles(id,email,rol,estado,red_id,iglesia_id) values
 ('00000000-0000-0000-0000-000000000001','apostol@ej.com','apostol','activo',null,'00000000-0000-0000-0000-0000000000a1'),
 ('00000000-0000-0000-0000-000000000002','encargado@ej.com','guia_supervisor','activo','00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a1'),
 ('00000000-0000-0000-0000-000000000003','cuenta2@ej.com','guia','activo','00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a1'),
 ('00000000-0000-0000-0000-000000000004','admin@ej.com','administrador','activo',null,'00000000-0000-0000-0000-0000000000a1');
insert into redes_encargados values ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-000000000002');
insert into groups(nombre,red_id) values ('GV 07','00000000-0000-0000-0000-0000000000b1');
insert into preaprobaciones(red_id,email,rol,grupo) values ('00000000-0000-0000-0000-0000000000b1','guia.real@ej.com','guia','GV 07');
create table public.errores_app (id bigint generated always as identity primary key, perfil_id uuid, iglesia_id uuid, version text, plataforma text, pantalla text, mensaje text not null, detalle text, fatal boolean not null default false, creado_en timestamptz not null default now());
create function public.mi_iglesia() returns uuid language sql as $$ select iglesia_id from profiles where id = auth.uid() $$;

-- Funciones reales del proyecto (aplicar_preaprobacion_perfil de la etapa 21) + la etapa 40
CREATE OR REPLACE FUNCTION public.aplicar_preaprobacion_perfil(p_perfil uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_perfil public.profiles%rowtype;
  v_pre    public.preaprobaciones%rowtype;
  v_sup    uuid;
  v_gid    uuid;
  v_guia   uuid;
begin
  select * into v_perfil from public.profiles where id = p_perfil;
  if not found then return false; end if;

  select * into v_pre from public.preaprobaciones
   where email = lower(v_perfil.email) and aplicado_en is null
     and public.iglesia_de_red(red_id) = v_perfil.iglesia_id
   order by creado_en desc limit 1;
  if not found then return false; end if;

  -- Operación del sistema: saltea el control de roles
  perform set_config('app.dev_switch', 'on', true);

  -- 1. Aprobado, con su rol y su red
  update public.profiles
     set estado = 'activo', rol = v_pre.rol, red_id = v_pre.red_id,
         nombre = coalesce(nullif(nombre, ''), split_part(coalesce(v_pre.nombre, ''), ' ', 1))
   where id = p_perfil;

  -- 2. Su supervisor, si ya tiene cuenta
  if v_pre.supervisor_email is not null then
    select id into v_sup from public.profiles
     where lower(email) = v_pre.supervisor_email and iglesia_id = v_perfil.iglesia_id and id <> p_perfil;
    if v_sup is not null then
      update public.profiles set supervisor_id = v_sup where id = p_perfil;
    end if;
  end if;

  -- 3. Los que lo esperaban como supervisor
  update public.profiles p
     set supervisor_id = p_perfil
    from public.preaprobaciones x
   where x.red_id = v_pre.red_id and x.supervisor_email = lower(v_perfil.email)
     and x.perfil_id = p.id and p.supervisor_id is null and p.id <> p_perfil;

  -- 4. El grupo que guía (si no existe, se crea). Si otra persona de la planilla
  --    ya es guía de ese grupo, esta queda como segundo guía (co-guía).
  if v_pre.grupo is not null then
    select id, guia_id into v_gid, v_guia from public.groups
     where red_id = v_pre.red_id and lower(trim(nombre)) = lower(v_pre.grupo)
     limit 1;
    if v_gid is null then
      insert into public.groups (nombre, red_id, guia_id) values (v_pre.grupo, v_pre.red_id, p_perfil);
    elsif v_guia = p_perfil then
      null;
    elsif exists (select 1 from public.preaprobaciones x
                   where x.red_id = v_pre.red_id and lower(x.grupo) = lower(v_pre.grupo) and x.perfil_id = v_guia) then
      insert into public.grupo_guias (grupo_id, guia_id) values (v_gid, p_perfil) on conflict do nothing;
    else
      update public.groups set guia_id = p_perfil where id = v_gid;
    end if;
  end if;

  -- 4b. Segundo supervisor de su(s) grupo(s), si ya tiene cuenta
  if v_pre.supervisor2_email is not null then
    insert into public.grupo_supervisores (grupo_id, perfil_id)
    select g.id, s.id
      from public.groups g
      join public.profiles s on lower(s.email) = v_pre.supervisor2_email and s.iglesia_id = v_perfil.iglesia_id
     where g.guia_id = p_perfil and s.id <> coalesce(g.supervisor_id, '00000000-0000-0000-0000-000000000000'::uuid)
    on conflict do nothing;
  end if;

  -- 4c. Los grupos que lo esperaban como segundo supervisor
  insert into public.grupo_supervisores (grupo_id, perfil_id)
  select g.id, p_perfil
    from public.preaprobaciones x
    join public.groups g on g.guia_id = x.perfil_id
   where x.red_id = v_pre.red_id and x.supervisor2_email = lower(v_perfil.email)
     and x.perfil_id is not null and coalesce(g.supervisor_id, '00000000-0000-0000-0000-000000000000'::uuid) <> p_perfil
  on conflict do nothing;

  -- 5. Consolidador/a de la red
  if v_pre.consolidador then
    insert into public.redes_consolidadores (red_id, perfil_id) values (v_pre.red_id, p_perfil)
    on conflict do nothing;
  end if;

  update public.preaprobaciones set perfil_id = p_perfil, aplicado_en = now() where id = v_pre.id;
  perform set_config('app.dev_switch', 'off', true);
  return true;
end;
$function$;
\i etapa40_seguridad_auditoria.sql
create trigger trg_validar before update on public.profiles for each row execute function public.validar_cambios_perfil();
create trigger trg_preaprobar_al_registrarse after insert on public.profiles for each row execute function public.preaprobar_al_registrarse();
create trigger trg_acotar_error before insert on public.errores_app for each row execute function public.acotar_error();

-- Esperado: A1 BLOQUEADO · A2 BLOQUEADO · A3 PERMITIDO · A4 PERMITIDO · A5 BLOQUEADO · A6 PERMITIDO
--           B1 pendiente/false · B2 activo/true · B3 aplicados 0 · C guardados 30
create or replace function pg_temp.probar(nombre text, quien uuid, sql text) returns text language plpgsql as $$
begin
  perform set_config('test.uid', coalesce(quien::text,''), true);
  begin
    execute sql;
    return nombre || ' → PERMITIDO';
  exception when others then
    return nombre || ' → BLOQUEADO (' || left(sqlerrm, 70) || ')';
  end;
end $$;
begin;
select pg_temp.probar('A1 encargado hace Administrador a otra cuenta', '00000000-0000-0000-0000-000000000002', $q$update profiles set rol='administrador' where id='00000000-0000-0000-0000-000000000003'$q$);
rollback; begin;
select pg_temp.probar('A2 Administrador se pone Apóstol a sí mismo', '00000000-0000-0000-0000-000000000004', $q$update profiles set rol='apostol' where id='00000000-0000-0000-0000-000000000004'$q$);
rollback; begin;
select pg_temp.probar('A3 Administrador hace Pastor a otro (uso normal)', '00000000-0000-0000-0000-000000000004', $q$update profiles set rol='pastor' where id='00000000-0000-0000-0000-000000000003'$q$);
rollback; begin;
select pg_temp.probar('A4 encargado hace Guía Supervisor a otro (uso normal)', '00000000-0000-0000-0000-000000000002', $q$update profiles set rol='guia_supervisor' where id='00000000-0000-0000-0000-000000000003'$q$);
rollback; begin;
select pg_temp.probar('A5 encargado hace Pastor a otro', '00000000-0000-0000-0000-000000000002', $q$update profiles set rol='pastor' where id='00000000-0000-0000-0000-000000000003'$q$);
rollback; begin;
select pg_temp.probar('A6 Apóstol hace Administrador a otro (uso normal)', '00000000-0000-0000-0000-000000000001', $q$update profiles set rol='administrador' where id='00000000-0000-0000-0000-000000000003'$q$);
rollback;
-- B: registro con el correo de otra persona, sin confirmar
begin;
select set_config('test.uid','',true);
insert into auth.users values ('00000000-0000-0000-0000-0000000000f1','guia.real@ej.com',null);
insert into profiles(id,email,iglesia_id) values ('00000000-0000-0000-0000-0000000000f1','guia.real@ej.com','00000000-0000-0000-0000-0000000000a1');
select 'B1 se registra SIN confirmar el correo → estado='||estado||', rol='||rol||', guía del GV 07: '||coalesce((select (guia_id is not null)::text from groups where nombre='GV 07'),'?') from profiles where id='00000000-0000-0000-0000-0000000000f1';
update auth.users set email_confirmed_at = now() where id='00000000-0000-0000-0000-0000000000f1';
select 'B2 después confirma el correo con el código → estado='||estado||', rol='||rol||', guía del GV 07: '||(select (guia_id is not null)::text from groups where nombre='GV 07') from profiles where id='00000000-0000-0000-0000-0000000000f1';
rollback;
begin;
select set_config('test.uid','',true);
insert into auth.users values ('00000000-0000-0000-0000-0000000000f2','guia.real@ej.com',null);
insert into profiles(id,email,iglesia_id) values ('00000000-0000-0000-0000-0000000000f2','guia.real@ej.com','00000000-0000-0000-0000-0000000000a1');
update preaprobaciones set aplicado_en = null;
update profiles set estado='pendiente', rol='guia' where id='00000000-0000-0000-0000-0000000000f2';
update groups set guia_id=null;
select set_config('test.uid','00000000-0000-0000-0000-000000000002',true);
select 'B3 encargado toca "Aplicar" con una cuenta SIN confirmar → '||public.aplicar_preaprobaciones('00000000-0000-0000-0000-0000000000b1')::text;
rollback;
do $$ begin for i in 1..35 loop insert into errores_app(mensaje) values ('prueba ' || i); end loop; end $$;
select 'C 35 reportes de error en un minuto → guardados: ' || count(*) from errores_app;
