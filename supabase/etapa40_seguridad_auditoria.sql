-- =====================================================================
-- VidaGroups · Etapa 40: arreglos de la auditoría de seguridad
--   1. Un Pastor o Encargado de red ya no puede dar el rol de
--      Administrador (antes podía, y un Administrador puede todo).
--      Y nadie, ni siquiera un Administrador, puede cambiar su propio rol.
--   2. La preaprobación (Equipo de la red) se aplica recién cuando la
--      persona confirma su correo con el código. Antes se aplicaba al
--      registrarse, sin saber si el correo era de verdad suyo.
--      IMPORTANTE: esto protege solo si en Supabase está activo
--      Authentication → Sign In / Providers → Email → "Confirm email".
--   3. Los reportes de error que manda la app (también sin sesión) tienen
--      un tope: más de 30 por minuto se descartan, para que nadie pueda
--      llenar la tabla de basura.
-- Ejecutar UNA vez en Supabase → SQL Editor → Run (en Pruebas y en Producción).
-- Se puede correr dos veces sin problema.
-- =====================================================================

begin;

-- ---------------------------------------------------------------------
-- 1. Control de cambios de perfil (igual a la etapa 18, con 2 cambios)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.validar_cambios_perfil()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_sup_rol text;
  v_sup_red uuid;
begin
  new.id := old.id;
  new.email := old.email;
  new.creado_en := old.creado_en;

  -- Modo dev (solo la cuenta del desarrollador)
  if current_setting('app.dev_switch', true) = 'on' then
    return new;
  end if;

  if new.rol is distinct from old.rol
     or new.supervisor_id is distinct from old.supervisor_id
     or new.red_id is distinct from old.red_id
     or new.estado is distinct from old.estado then

    -- auth.uid() es NULL en el SQL Editor: se permite
    -- El Administrador puede cambiar a otros, pero nunca su propio rol (etapa 40)
    if auth.uid() is not null and not public.es_apostol()
       and (not public.es_administrador() or old.id = auth.uid()) then
      if old.id = auth.uid() then
        -- Una persona pendiente solo puede cambiar la red que eligió
        if not (old.estado = 'pendiente'
                and new.rol = old.rol
                and new.estado = old.estado
                and new.supervisor_id is not distinct from old.supervisor_id) then
          raise exception 'No podés cambiar tu propio rol, estado ni superior';
        end if;
      elsif public.administra_red(old.red_id) or (old.red_id is null and public.es_pastor()) then
        -- Administrador también es de máxima confianza (etapa 40)
        if old.rol in ('apostol', 'pastor', 'mision_joven', 'administrador')
           or new.rol in ('apostol', 'pastor', 'mision_joven', 'administrador') then
          raise exception 'Solo el Apóstol o un Administrador pueden asignar Pastores o Administradores';
        end if;
        if new.red_id is distinct from old.red_id and not public.administra_red(new.red_id) then
          raise exception 'No administrás la red a la que querés mover a esta persona';
        end if;
      else
        raise exception 'No tenés permiso para cambiar roles, redes ni superiores de esta persona';
      end if;
    end if;

    if new.supervisor_id is not null then
      if new.supervisor_id = new.id then
        raise exception 'Una persona no puede ser su propio superior';
      end if;
      select rol, red_id into v_sup_rol, v_sup_red from public.profiles where id = new.supervisor_id;
      if v_sup_rol is null then
        raise exception 'El superior elegido no existe';
      end if;
      if public.rango_rol(v_sup_rol) <= public.rango_rol(new.rol) then
        raise exception 'El superior tiene que tener un rol mayor al de la persona';
      end if;
      if v_sup_rol in ('guia_supervisor', 'mision_joven') and v_sup_red is distinct from new.red_id then
        raise exception 'El Guía Supervisor tiene que ser de la misma red';
      end if;
    end if;
  end if;

  return new;
end;
$function$;

-- ---------------------------------------------------------------------
-- 2a. Al registrarse: solo si el correo ya está confirmado
-- ---------------------------------------------------------------------
create or replace function public.preaprobar_al_registrarse()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from auth.users u where u.id = new.id and u.email_confirmed_at is not null) then
    perform public.aplicar_preaprobacion_perfil(new.id);
  end if;
  return new;
end;
$$;
revoke execute on function public.preaprobar_al_registrarse() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2b. Cuando confirma el correo con el código: ahí se aplica
-- ---------------------------------------------------------------------
create or replace function public.preaprobar_al_confirmar_correo()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.profiles where id = new.id and estado = 'pendiente') then
    begin
      perform public.aplicar_preaprobacion_perfil(new.id);
    exception when others then
      -- Nunca bloquear el ingreso: queda pendiente y lo aprueba un encargado
      raise warning 'No se pudo aplicar la preaprobación de %: %', new.id, sqlerrm;
    end;
  end if;
  return new;
end;
$$;
revoke execute on function public.preaprobar_al_confirmar_correo() from public, anon, authenticated;

drop trigger if exists trg_preaprobar_al_confirmar on auth.users;
create trigger trg_preaprobar_al_confirmar
  after update of email_confirmed_at on auth.users
  for each row
  when (old.email_confirmed_at is null and new.email_confirmed_at is not null)
  execute function public.preaprobar_al_confirmar_correo();

-- ---------------------------------------------------------------------
-- 2c. Botón "Aplicar" del encargado: solo cuentas con el correo confirmado
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.aplicar_preaprobaciones(p_red uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_x record;
  v_aplicados int := 0;
begin
  if not (public.administra_red(p_red) or public.es_administrador()) then
    raise exception 'Solo el encargado o el pastor de la red puede hacer esto';
  end if;

  -- Primero los supervisores, así sus guías los encuentran
  for v_x in
    select p.id
      from public.preaprobaciones x
      join public.profiles p on lower(p.email) = x.email and p.iglesia_id = public.iglesia_de_red(x.red_id)
      -- Solo cuentas que confirmaron su correo (etapa 40)
      join auth.users u on u.id = p.id and u.email_confirmed_at is not null
     where x.red_id = p_red and x.aplicado_en is null
     order by case x.rol when 'guia_supervisor' then 0 when 'consolidacion' then 1 else 2 end
  loop
    if public.aplicar_preaprobacion_perfil(v_x.id) then
      v_aplicados := v_aplicados + 1;
    end if;
  end loop;

  return jsonb_build_object(
    'aplicados', v_aplicados,
    'esperando', (select count(*) from public.preaprobaciones where red_id = p_red and aplicado_en is null)
  );
end;
$function$;

-- ---------------------------------------------------------------------
-- 3. Reportes de error con tope por minuto (igual a la etapa 19 + el tope)
-- ---------------------------------------------------------------------
create or replace function public.acotar_error()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- Tope: más de 30 reportes por minuto se descartan en silencio (etapa 40)
  if (select count(*) from public.errores_app where creado_en > now() - interval '1 minute') >= 30 then
    return null;
  end if;
  new.perfil_id := auth.uid();
  new.iglesia_id := public.mi_iglesia();
  new.mensaje := left(coalesce(new.mensaje, ''), 500);
  new.detalle := left(new.detalle, 2000);
  new.pantalla := left(new.pantalla, 200);
  new.version := left(new.version, 60);
  new.plataforma := left(new.plataforma, 20);
  return new;
end;
$$;

commit;
