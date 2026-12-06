-- ============================================================================
-- Portal 4housing · 172 · Master de costos · variación sobre TODO + publicar al cotizador de LABO
-- ============================================================================
-- Decisiones de Pablo (06/12/2026):
--   · Umbral 3%, cuenta para arriba Y para abajo (una baja grande puede ser un error).
--   · Se mide TODO: el costo base de cada variante y cada opcional de cada variante.
--     Un opcional que pasa de 0 a un valor (o de un valor a 0) cuenta como 100%.
--   · Quiere empezar a cotizar ya con el master: una versión APROBADA se publica
--     al cotizador de LABO (labocomercial_costos_versiones, que el cotizador lee
--     siempre por la fila más reciente) con el mismo formato que hoy usa.
-- ============================================================================

-- 1) Variación sobre base + opcionales -------------------------------------------
-- variacion = { "<variante>": % base, ..., "_opcionales": { "<variante>": { "<opcional>": % } } }
create or replace function public.compras_mc_variacion(p_nuevo jsonb, p_base jsonb, out variacion jsonb, out max_pct numeric)
language plpgsql immutable as $$
declare k text; o text; a numeric; b numeric; p numeric; v_opc jsonb := '{}';
begin
  variacion := '{}'; max_pct := 0;
  for k in select jsonb_object_keys(coalesce(p_nuevo,'{}')) loop
    a := (p_nuevo -> k ->> 'base')::numeric; b := (p_base -> k ->> 'base')::numeric;
    if coalesce(b,0) <> 0 then
      p := round((coalesce(a,0) / b - 1) * 100, 2);
      variacion := variacion || jsonb_build_object(k, p); max_pct := greatest(max_pct, abs(p));
    end if;
    for o in select distinct x from (
               select jsonb_object_keys(coalesce(p_nuevo -> k -> 'opcionales','{}')) x
               union select jsonb_object_keys(coalesce(p_base -> k -> 'opcionales','{}'))) s loop
      a := coalesce((p_nuevo -> k -> 'opcionales' ->> o)::numeric, 0);
      b := coalesce((p_base  -> k -> 'opcionales' ->> o)::numeric, 0);
      if a = 0 and b = 0 then continue; end if;
      p := case when b = 0 then 100 else round((a / b - 1) * 100, 2) end;
      v_opc := jsonb_set(v_opc, array[k], coalesce(v_opc -> k, '{}') || jsonb_build_object(o, p), true);
      max_pct := greatest(max_pct, abs(p));
    end loop;
  end loop;
  if v_opc <> '{}' then variacion := variacion || jsonb_build_object('_opcionales', v_opc); end if;
end $$;

create or replace function public.compras_mc_generar_version(p_costeo_id bigint, p_etiqueta text, p_tc numeric, p_nota text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_base record; v_tot jsonb; v_snap jsonb; v_var jsonb := '{}'; v_max numeric := 0;
        v_umbral numeric := public.compras_mc_cfg_num('umbral_aprobacion_pct', 3);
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
    select x.variacion, x.max_pct into v_var, v_max from public.compras_mc_variacion(v_tot, v_base.totales) x;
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

-- 2) Publicar una versión aprobada al cotizador de LABO ----------------------------
-- Toma como molde la versión que hoy usa el cotizador (para no perder parámetros,
-- exportación, etc.) y reemplaza mo / mat de cada ítem por el costo unitario de la
-- versión. Cada ítem se reconoce por su línea del master: primero por «mc_linea»
-- (lo deja escrito al publicar), si no por su posición + nombre (el molde migrado).
-- Ítems que no encuentra (agregados a mano en LABO) quedan como estaban y se informan.
create or replace function public.compras_mc_publicar_labo(p_version_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v record; k record; tpl record; d jsonb; it record; ln record; u record;
        n_ok int := 0; n_skip int := 0; v_skip text[] := '{}'; v_new_id bigint; v_unit numeric; v_horas numeric;
begin
  if not (public.compras_mc_puede_editar() or public.compras_mc_puede_aprobar()) then
    raise exception 'No tenés permiso para publicar versiones del master de costos.';
  end if;
  select * into v from public.compras_mc_versiones where id = p_version_id;
  if v.id is null then raise exception 'La versión no existe.'; end if;
  if v.estado <> 'aprobada' then raise exception 'Solo se publica una versión aprobada (esta está %).', v.estado; end if;
  select * into k from public.compras_mc_costeos where id = v.costeo_id;
  if k.codigo <> 'LABO-CATALOGO' then raise exception 'Por ahora solo se publica el costeo LABO-CATALOGO al cotizador de LABO.'; end if;
  select * into tpl from public.labocomercial_costos_versiones order by created_at desc limit 1;
  if tpl.id is null then raise exception 'No hay versión de costos de LABO para usar de molde.'; end if;
  d := tpl.data;

  -- ítems del molde, en el mismo orden en que se migraron (170b)
  for it in
    with items as (
      select 1 sr, 0::bigint ci, 0::bigint oi, i.n ii, array['module','mc_items', (i.n-1)::text] path, i.e item, 'base' sec
        from jsonb_array_elements(coalesce(d->'module'->'mc_items','[]')) with ordinality i(e,n)
      union all select 2, 0, 0, i.n, array['module','equip_items',(i.n-1)::text], i.e, 'equipamiento'
        from jsonb_array_elements(coalesce(d->'module'->'equip_items','[]')) with ordinality i(e,n)
      union all select 3, 0, 0, i.n, array['module','mod_items',(i.n-1)::text], i.e, 'mod'
        from jsonb_array_elements(coalesce(d->'module'->'mod_items','[]')) with ordinality i(e,n)
      union all select 4, c.n, o.n, i.n, array['config',(c.n-1)::text,'options',(o.n-1)::text,'items',(i.n-1)::text], i.e, 'config'
        from jsonb_array_elements(coalesce(d->'config','[]')) with ordinality c(e,n),
             jsonb_array_elements(coalesce(c.e->'options','[]')) with ordinality o(e,n),
             jsonb_array_elements(coalesce(o.e->'items','[]')) with ordinality i(e,n)
      union all select 5, o.n, 0, i.n, array['opcionales',(o.n-1)::text,'items',(i.n-1)::text], i.e, 'opcional'
        from jsonb_array_elements(coalesce(d->'opcionales','[]')) with ordinality o(e,n),
             jsonb_array_elements(coalesce(o.e->'items','[]')) with ordinality i(e,n)
    )
    select row_number() over (order by sr, ci, oi, ii) pos, * from items order by sr, ci, oi, ii
  loop
    ln := null;
    if it.item ? 'mc_linea' then
      select l.id, l.seccion, a.nombre into ln from public.compras_mc_costeo_lineas l join public.compras_mc_apu a on a.id = l.apu_id
       where l.id = (it.item->>'mc_linea')::bigint and l.costeo_id = k.id;
    else
      select l.id, l.seccion, a.nombre into ln from public.compras_mc_costeo_lineas l join public.compras_mc_apu a on a.id = l.apu_id
       where l.costeo_id = k.id and l.seccion = it.sec and l.orden = it.pos and a.nombre = it.item->>'detalle';
    end if;
    -- costo unitario de esa línea EN LA VERSIÓN (foto inmutable)
    select (x->>'mo_unit_usd')::numeric mo, (x->>'mat_unit_usd')::numeric mat into u
      from jsonb_array_elements(v.snapshot->'lineas') x where (x->>'linea_id')::bigint = ln.id limit 1;
    if ln.id is null or u.mo is null then
      n_skip := n_skip + 1; v_skip := v_skip || coalesce(it.item->>'detalle','(sin detalle)'); continue;
    end if;
    if it.sec = 'mod' then
      v_horas := nullif((it.item->>'horas')::numeric, 0);
      v_unit := coalesce(u.mo,0) + coalesce(u.mat,0);
      d := jsonb_set(d, it.path, it.item || jsonb_build_object('valorhora', round(v_unit / coalesce(v_horas,1), 4), 'mc_linea', ln.id));
    else
      d := jsonb_set(d, it.path, it.item || jsonb_build_object('mo', round(u.mo, 4), 'mat', round(u.mat, 4), 'mc_linea', ln.id));
    end if;
    n_ok := n_ok + 1;
  end loop;

  d := d || jsonb_build_object('version', v.etiqueta, 'tc', v.tc,
                               'master', jsonb_build_object('version_id', v.id, 'publicado', now()));
  insert into public.labocomercial_costos_versiones(version_label, tc, source, usuario, nota, data)
  values (v.etiqueta, v.tc, 'master', (select email from public.perfiles where id = auth.uid()),
          'Publicada desde el master de costos' || coalesce(' · ' || v.nota, ''), d)
  returning id into v_new_id;
  update public.compras_mc_versiones set estado = 'publicada', publicada_en = now(),
         publicada_ref = 'labocomercial_costos_versiones:' || v_new_id
   where id = v.id;
  return jsonb_build_object('labo_id', v_new_id, 'items_actualizados', n_ok, 'items_sin_linea', n_skip, 'sin_linea', to_jsonb(v_skip));
end $$;
revoke all on function public.compras_mc_publicar_labo(bigint) from public, anon;
grant execute on function public.compras_mc_publicar_labo(bigint) to authenticated;
