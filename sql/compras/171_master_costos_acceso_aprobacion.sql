-- ============================================================================
-- Portal 4housing · 171 · Master de costos · acceso restringido + aprobación de Comercial
-- ============================================================================
-- Decisiones de Pablo (06/12/2026):
--   · El master es sensible: NO lo ve todo el sector Compras (hoy casi todo el
--     portal tiene sector compras). Se habilita a mano, por persona, desde el
--     panel de permisos (portal/admin.html), con la sección «master_costos»:
--       - ver      → tildado en CUALQUIER sector (Compras, Diseño, LABO, Comercial 4H)
--       - editar   → tildado en Compras (carga precios, APU, costeos, genera versiones)
--       - aprobar  → tildado en LABO o Comercial 4H (Comercial aprueba / valida)
--     Dirección (perfiles.es_direccion) ve, edita y aprueba siempre.
--   · Roles: Diseño diseña y condiciona el costo; Compras mantiene los costos al día;
--     Comercial APRUEBA, y puede observar pidiendo cambio de diseño o buscar más
--     y mejores proveedores. Diseño y Compras pueden comentar, no aprueban.
--   · Precios de internet: siempre SIN IVA. Como las páginas publican con IVA,
--     se exige marcar «IVA incluido» (se descuenta solo) o dejar escrito
--     «sin IVA» en observaciones si la página lo muestra neto.
-- Reemplaza las políticas mc_* de 170. Reversible: volver a correr el bloque 11 de 170.
-- ============================================================================

-- 1) Helpers de acceso ---------------------------------------------------------
create or replace function public.compras_mc_puede_ver()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.es_direccion(), false) or exists (
    select 1 from public.perfiles_sector ps
     where ps.perfil_id = auth.uid()
       and coalesce(ps.permisos -> 'ver', '[]'::jsonb) ? 'master_costos')
$$;

create or replace function public.compras_mc_puede_editar()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.es_direccion(), false) or exists (
    select 1 from public.perfiles_sector ps
     where ps.perfil_id = auth.uid() and ps.sector = 'compras'
       and ps.cargo not in ('lector','lectura')
       and coalesce(ps.permisos -> 'editar', '[]'::jsonb) ? 'master_costos')
$$;

create or replace function public.compras_mc_puede_aprobar()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.es_direccion(), false) or exists (
    select 1 from public.perfiles_sector ps
     where ps.perfil_id = auth.uid() and ps.sector in ('labocomercial','fhcomercial')
       and ps.cargo not in ('lector','lectura')
       and coalesce(ps.permisos -> 'ver', '[]'::jsonb) ? 'master_costos')
$$;

-- lo que la pantalla necesita saber de un saque
create or replace function public.compras_mc_mi_acceso()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('ver', public.compras_mc_puede_ver(),
                            'editar', public.compras_mc_puede_editar(),
                            'aprobar', public.compras_mc_puede_aprobar(),
                            'diseno', exists (select 1 from public.perfiles_sector ps
                                               where ps.perfil_id = auth.uid() and ps.sector = 'diseno'
                                                 and coalesce(ps.permisos -> 'ver', '[]'::jsonb) ? 'master_costos'))
$$;
revoke all on function public.compras_mc_puede_ver(), public.compras_mc_puede_editar(),
                       public.compras_mc_puede_aprobar(), public.compras_mc_mi_acceso() from public, anon;
grant execute on function public.compras_mc_puede_ver(), public.compras_mc_puede_editar(),
                          public.compras_mc_puede_aprobar(), public.compras_mc_mi_acceso() to authenticated;

-- 2) Configuración: aprueba Comercial -----------------------------------------
update public.compras_mc_config set valor = '["comercial"]',
       nota = 'Sector que aprueba una versión que supera el umbral (Comercial). Diseño y Compras comentan.'
 where clave = 'sectores_aprobacion';

-- 3) Pedidos de Comercial en las observaciones --------------------------------
alter table public.compras_mc_aprobaciones add column if not exists pedido text;
alter table public.compras_mc_aprobaciones drop constraint if exists compras_mc_aprobaciones_pedido_check;
alter table public.compras_mc_aprobaciones add constraint compras_mc_aprobaciones_pedido_check
  check (pedido is null or pedido in ('cambio_diseno','buscar_proveedores','revisar_precio','otro'));
alter table public.compras_mc_aprobaciones drop constraint if exists compras_mc_aprobaciones_decision_check;
alter table public.compras_mc_aprobaciones add constraint compras_mc_aprobaciones_decision_check
  check (decision in ('aprobada','observada','rechazada','comentario'));

-- 4) Generar versión: solo quien edita el master -------------------------------
create or replace function public.compras_mc_generar_version(p_costeo_id bigint, p_etiqueta text, p_tc numeric, p_nota text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_base record; v_tot jsonb; v_snap jsonb; v_var jsonb := '{}'; v_max numeric := 0;
        v_umbral numeric := public.compras_mc_cfg_num('umbral_aprobacion_pct', 3); k text; a numeric; b numeric;
begin
  if not public.compras_mc_puede_editar() and auth.uid() is not null then
    raise exception 'No tenés permiso para generar versiones del master de costos.';
  end if;
  v_tot := public.compras_mc_costeo_totales(p_costeo_id);
  select coalesce(jsonb_agg(to_jsonb(c) order by c.seccion, c.linea_id, c.variante), '[]') into v_snap
    from public.compras_mc_costeo_calc(p_costeo_id) c;
  v_snap := jsonb_build_object('lineas', v_snap, 'precios',
    (select coalesce(jsonb_agg(to_jsonb(pr)), '[]') from public.compras_mc_precio_ref pr
      where pr.insumo_id in (select c.insumo_id from public.compras_mc_apu_componentes c
                              join public.compras_mc_costeo_lineas l on l.apu_id = c.apu_id
                             where l.costeo_id = p_costeo_id)));
  select * into v_base from public.compras_mc_versiones
   where costeo_id = p_costeo_id and estado in ('aprobada','publicada') order by creada_en desc limit 1;
  if v_base.id is not null then
    for k in select jsonb_object_keys(v_tot) loop
      a := (v_tot -> k ->> 'base')::numeric; b := (v_base.totales -> k ->> 'base')::numeric;
      if coalesce(b,0) <> 0 then
        v_var := v_var || jsonb_build_object(k, round((a / b - 1) * 100, 2));
        v_max := greatest(v_max, abs((a / b - 1) * 100));
      end if;
    end loop;
  end if;
  insert into public.compras_mc_versiones(costeo_id, etiqueta, tc, estado, snapshot, totales, base_version_id,
                                          variacion, max_variacion_pct, requiere_aprobacion, nota, creada_por, resuelta_en)
  values (p_costeo_id, p_etiqueta, p_tc,
          case when v_base.id is not null and v_max <= v_umbral then 'aprobada' else 'en_revision' end,
          v_snap, v_tot, v_base.id, v_var, round(v_max, 2),
          (v_base.id is null or v_max > v_umbral), p_nota,
          (select email from public.perfiles where id = auth.uid()),
          case when v_base.id is not null and v_max <= v_umbral then now() end)
  returning id into v_id;
  return v_id;
end $$;

-- 5) Resolver: aprueba / rechaza Comercial; Diseño y Compras comentan -----------
drop function if exists public.compras_mc_resolver(bigint, text, text);
create or replace function public.compras_mc_resolver(p_version_id bigint, p_decision text,
                                                      p_comentario text default null, p_pedido text default null)
returns text language plpgsql security definer set search_path = public as $$
declare v_sector text; v_need jsonb; v_ok int; v_n int; v_estado text;
begin
  if not public.compras_mc_puede_ver() then
    raise exception 'Tu usuario no tiene acceso al master de costos.';
  end if;
  -- Comercial (o Dirección) primero: es quien decide
  v_sector := case when public.compras_mc_puede_aprobar() then 'comercial'
                   when exists (select 1 from public.perfiles_sector ps where ps.perfil_id = auth.uid() and ps.sector = 'diseno'
                                  and coalesce(ps.permisos -> 'ver', '[]'::jsonb) ? 'master_costos') then 'diseno'
                   else 'compras' end;
  if p_decision in ('aprobada','rechazada','observada') and v_sector <> 'comercial' then
    raise exception 'Aprobar, observar o rechazar una versión es de Comercial. Podés dejar un comentario.';
  end if;
  if p_decision not in ('aprobada','rechazada','observada','comentario') then
    raise exception 'Decisión inválida: %', p_decision;
  end if;
  select estado into v_estado from public.compras_mc_versiones where id = p_version_id;
  if v_estado is null then raise exception 'La versión no existe.'; end if;
  if p_decision <> 'comentario' and v_estado <> 'en_revision' then
    raise exception 'La versión ya está %', v_estado;
  end if;
  insert into public.compras_mc_aprobaciones(version_id, sector, decision, comentario, usuario_email, pedido)
  values (p_version_id, v_sector, p_decision, nullif(trim(p_comentario),''),
          (select email from public.perfiles where id = auth.uid()), p_pedido);
  if p_decision = 'comentario' then return v_estado; end if;
  if p_decision = 'rechazada' then
    update public.compras_mc_versiones set estado = 'rechazada', resuelta_en = now() where id = p_version_id;
    return 'rechazada';
  end if;
  select valor into v_need from public.compras_mc_config where clave = 'sectores_aprobacion';
  v_n := jsonb_array_length(v_need);
  select count(distinct a.sector) into v_ok from public.compras_mc_aprobaciones a
   where a.version_id = p_version_id and a.decision = 'aprobada'
     and a.sector in (select jsonb_array_elements_text(v_need))
     and not exists (select 1 from public.compras_mc_aprobaciones b
                      where b.version_id = a.version_id and b.sector = a.sector and b.creado_en > a.creado_en
                        and b.decision in ('observada','rechazada'));
  if v_ok >= v_n then
    update public.compras_mc_versiones set estado = 'aprobada', resuelta_en = now() where id = p_version_id;
    return 'aprobada';
  end if;
  return 'en_revision';
end $$;
revoke all on function public.compras_mc_resolver(bigint, text, text, text) from public, anon;
grant execute on function public.compras_mc_resolver(bigint, text, text, text) to authenticated;

-- 6) Precios de internet siempre sin IVA ----------------------------------------
create or replace function public.compras_mc_precios_internet_iva()
returns trigger language plpgsql as $$
begin
  if new.fuente = 'internet' and not new.iva_incluido
     and coalesce(new.observaciones,'') !~* 'sin\s*iva' then
    raise exception 'Los precios de internet se toman SIN IVA: marcá «IVA incluido» (se descuenta solo) o, si la página ya lo muestra neto, escribí «sin IVA» en observaciones.';
  end if;
  return new;
end $$;
drop trigger if exists compras_mc_precios_internet_iva on public.compras_mc_precios;
create trigger compras_mc_precios_internet_iva before insert on public.compras_mc_precios
  for each row execute function public.compras_mc_precios_internet_iva();

-- 7) RLS: ver / editar según el permiso «master_costos» -------------------------
do $$
declare t text; tbls text[] := array['compras_mc_config','compras_mc_insumos','compras_mc_precios',
  'compras_mc_apu','compras_mc_apu_componentes','compras_mc_costeos','compras_mc_costeo_lineas',
  'compras_mc_versiones','compras_mc_aprobaciones'];
begin
  foreach t in array tbls loop
    execute format('drop policy if exists mc_leer on public.%I', t);
    execute format('create policy mc_leer on public.%I for select to authenticated using (public.compras_mc_puede_ver())', t);
    execute format('drop policy if exists mc_insertar on public.%I', t);
    execute format('drop policy if exists mc_actualizar on public.%I', t);
    execute format('drop policy if exists mc_borrar on public.%I', t);
    if t not in ('compras_mc_aprobaciones') then
      execute format('create policy mc_insertar on public.%I for insert to authenticated with check (public.compras_mc_puede_editar())', t);
      execute format('create policy mc_actualizar on public.%I for update to authenticated using (public.compras_mc_puede_editar()) with check (public.compras_mc_puede_editar())', t);
    end if;
    if t in ('compras_mc_apu_componentes','compras_mc_costeo_lineas') then
      execute format('create policy mc_borrar on public.%I for delete to authenticated using (public.compras_mc_puede_editar())', t);
    end if;
  end loop;
end $$;
