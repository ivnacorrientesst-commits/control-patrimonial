-- BORRADOR: revisar el esquema, RLS existente, historial previo y probar en copia
-- antes de ejecutar en producción. No recupera movimientos anteriores.
-- No altera los registros existentes de bienes ni sus QR.
begin;
create schema if not exists patrimonial_privado;
revoke all on schema patrimonial_privado from public, anon, authenticated;

create table public.auditoria_informes_patrimoniales (
 id bigint generated always as identity primary key,
 tabla text not null,
 registro_id text not null,
 accion text not null check (accion in ('Alta','Baja','Reactivación','Modificación','Traslado','Eliminación')),
 fecha timestamptz not null default clock_timestamp(),
 usuario_id uuid,
 antes jsonb,
 despues jsonb
);
alter table public.auditoria_informes_patrimoniales enable row level security;
revoke all on public.auditoria_informes_patrimoniales from public, anon, authenticated;
grant select on public.auditoria_informes_patrimoniales to authenticated;
create policy informes_auditoria_admin_select on public.auditoria_informes_patrimoniales
 for select to authenticated using (
   exists (select 1 from public.profiles p where p.id = (select auth.uid())
      and p.activo is true and p.rol = 'admin')
 );
create index informes_auditoria_fecha_idx on public.auditoria_informes_patrimoniales(fecha desc);
create index informes_auditoria_bien_idx on public.auditoria_informes_patrimoniales(registro_id,fecha desc);

-- Solo invocable por el trigger; el usuario se obtiene de la sesión, no del cliente.
-- Si una tarea autorizada del servidor no tiene sesión, queda como usuario no registrado.
create function patrimonial_privado.registrar_auditoria_bienes()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
 prev jsonb;
 nextrow jsonb;
 kind text;
 actor uuid := auth.uid();
begin
 if TG_OP <> 'INSERT' then prev := to_jsonb(OLD) - 'updated_at' - 'created_at'; end if;
 if TG_OP <> 'DELETE' then nextrow := to_jsonb(NEW) - 'updated_at' - 'created_at'; end if;
 if TG_OP = 'INSERT' then kind := 'Alta';
 elsif TG_OP = 'DELETE' then kind := 'Eliminación';
 elsif prev is not distinct from nextrow then return NEW;
 elsif OLD.activo is true and NEW.activo is false then kind := 'Baja';
 elsif OLD.activo is false and NEW.activo is true then kind := 'Reactivación';
 elsif OLD.oficina_id is distinct from NEW.oficina_id then kind := 'Traslado';
 else kind := 'Modificación';
 end if;
 insert into public.auditoria_informes_patrimoniales(tabla,registro_id,accion,usuario_id,antes,despues)
 values ('bienes',coalesce(nextrow->>'id',prev->>'id'),kind,actor,prev,nextrow);
 if TG_OP = 'DELETE' then return OLD; end if;
 return NEW;
end;
$$;
revoke all on function patrimonial_privado.registrar_auditoria_bienes() from public, anon, authenticated;
create trigger informes_auditoria_bienes
 after insert or update or delete on public.bienes
 for each row execute function patrimonial_privado.registrar_auditoria_bienes();
commit;

-- Validar antes de publicar:
-- 1. Confirmar que profiles.rol no pueda ser editado por un usuario sin privilegios.
-- 2. Confirmar que la tabla es accesible por Data API solo con la política indicada.
-- 3. Probar alta, edición, traslado, baja y reactivación en ambiente de prueba.
-- 4. Probar lectura admin, rechazo/ausencia de filas para no-admin y anon.
-- 5. Verificar que el historial original no se duplique en los totales.
-- 6. Ejecutar advisors y verificar que el sistema original continúa funcionando.
