-- ============================================================================
-- Portal 4housing · 170b · Master de costos · Migración del costeo de LABO (VER01)
-- ============================================================================
-- Toma la versión de costos que hoy usa el cotizador de LABO
-- (labocomercial_costos_versiones, la más reciente) y la pasa al master SIN
-- cambiar ningún número:
--   · cada ítem de materiales y contratistas → 1 APU con hasta 2 insumos
--     (su mano de obra y su material), precio en USD, fuente 'migracion'
--   · la MOD propia → 1 insumo "Hora de MOD propia" y APUs por horas
--   · opciones de configuración y opcionales → líneas con grupo / opción
--   · logística, montaje por distancia, m² y camiones, márgenes → parametros
-- y deja una versión base 'publicada' con los totales de VER01, para que la
-- próxima versión se compare contra lo que hoy cotiza LABO.
-- Idempotente: si el costeo LABO-CATALOGO ya existe, no hace nada.
-- ============================================================================
do $$
declare
  v_src record; d jsonb; v_costeo bigint; v_fecha date; v_mod_ins bigint;
  it record; v_apu bigint; v_ins bigint; v_key text; v_orden int := 0;
  v_tot jsonb := '{}'; m text;
begin
  if exists (select 1 from public.compras_mc_costeos where codigo = 'LABO-CATALOGO') then
    raise notice 'LABO-CATALOGO ya migrado'; return;
  end if;
  select * into v_src from public.labocomercial_costos_versiones order by created_at desc limit 1;
  d := v_src.data;
  -- fecha de los precios: el mes de la etiqueta (VER01-2026-09 → 30/09/2026)
  v_fecha := coalesce((to_date(substring(v_src.version_label from '(\d{4}-\d{2})') || '-01', 'YYYY-MM-DD')
                        + interval '1 month' - interval '1 day')::date, v_src.created_at::date);

  insert into public.compras_mc_costeos(codigo, nombre, empresa, tipo, variantes, parametros, notas)
  values ('LABO-CATALOGO', 'LABO · Casas de catálogo', 'labo', 'catalogo', array['SE','S','M','L','XL'],
          jsonb_build_object(
            'config', (select jsonb_agg(jsonb_build_object('key', c->'key', 'label', c->'label',
                         'options', (select jsonb_agg(o - 'items') from jsonb_array_elements(c->'options') o)))
                         from jsonb_array_elements(d->'config') c),
            'opcionales', (select jsonb_agg(o - 'items') from jsonb_array_elements(d->'opcionales') o),
            'models', d->'models', 'logistica', d->'logistica', 'montaje_rango', d->'montaje_rango',
            'params', d->'params', 'tc', d->'tc',
            'migrado_de', jsonb_build_object('tabla','labocomercial_costos_versiones','id',v_src.id,'version',v_src.version_label)),
          'Migrado de ' || v_src.version_label || ' sin cambios de valores.')
  returning id into v_costeo;

  -- insumo único de MOD propia (lo va a alimentar RRHH)
  insert into public.compras_mc_insumos(nombre, rubro, unidad, tipo, indice_ajuste, notas, origen)
  values ('Hora de MOD propia', 'Mano de obra directa', 'hs.', 'mano_obra', 'cac_mano_obra',
          'Valor hora de la mano de obra directa propia. Fuente futura: app de RRHH.',
          jsonb_build_object('migrado_de', v_src.version_label))
  returning id into v_mod_ins;
  insert into public.compras_mc_precios(insumo_id, fecha, precio, moneda, fuente, respaldo_ref, observaciones)
  select v_mod_ins, v_fecha, (i->>'valorhora')::numeric, 'USD', 'migracion', v_src.version_label, 'valor hora del costeo'
    from jsonb_array_elements(d->'module'->'mod_items') i limit 1;

  -- todas las líneas: (seccion, grupo, opcion, item)
  for it in
    select 'base' sec, null::text grp, null::text opc, i item from jsonb_array_elements(d->'module'->'mc_items') i
    union all select 'equipamiento', null, null, i from jsonb_array_elements(coalesce(d->'module'->'equip_items','[]')) i
    union all select 'mod', null, null, i from jsonb_array_elements(d->'module'->'mod_items') i
    union all select 'config', c->>'key', o->>'value', i
                from jsonb_array_elements(d->'config') c, jsonb_array_elements(c->'options') o,
                     jsonb_array_elements(coalesce(o->'items','[]')) i
    union all select 'opcional', o->>'key', null, i
                from jsonb_array_elements(d->'opcionales') o, jsonb_array_elements(coalesce(o->'items','[]')) i
  loop
    v_orden := v_orden + 1;
    if it.sec = 'mod' then
      v_key := md5('mod|' || (it.item->>'detalle') || '|' || (it.item->>'horas'));
    else
      v_key := md5('mc|' || (it.item->>'detalle') || '|' || coalesce(it.item->>'unidad','') || '|' ||
                   coalesce(it.item->>'mo','0') || '|' || coalesce(it.item->>'mat','0'));
    end if;
    v_apu := null;
    select id into v_apu from public.compras_mc_apu where origen->>'clave' = v_key;
    if v_apu is null then
      insert into public.compras_mc_apu(nombre, rubro, unidad, alcance, origen)
      values (it.item->>'detalle', coalesce(it.item->>'rubro', case it.sec when 'mod' then 'Mano de obra directa' end),
              coalesce(nullif(it.item->>'unidad',''), 'un.'), 'labo',
              jsonb_build_object('clave', v_key, 'migrado_de', v_src.version_label,
                                 'hoja', it.item->>'sheet', 'fila', it.item->'row'))
      returning id into v_apu;
      if it.sec = 'mod' then
        insert into public.compras_mc_apu_componentes(apu_id, insumo_id, rendimiento, orden)
        values (v_apu, v_mod_ins, (it.item->>'horas')::numeric, 1);
      else
        if coalesce((it.item->>'mo')::numeric, 0) > 0 then
          insert into public.compras_mc_insumos(nombre, rubro, unidad, tipo, indice_ajuste, origen)
          values ((it.item->>'detalle') || ' · mano de obra', it.item->>'rubro', coalesce(nullif(it.item->>'unidad',''),'un.'),
                  'mano_obra', 'cac_mano_obra', jsonb_build_object('migrado_de', v_src.version_label, 'apu', v_apu))
          returning id into v_ins;
          insert into public.compras_mc_precios(insumo_id, fecha, precio, moneda, fuente, respaldo_ref)
          values (v_ins, v_fecha, (it.item->>'mo')::numeric, 'USD', 'migracion', v_src.version_label);
          insert into public.compras_mc_apu_componentes(apu_id, insumo_id, rendimiento, orden) values (v_apu, v_ins, 1, 1);
        end if;
        if coalesce((it.item->>'mat')::numeric, 0) > 0 then
          insert into public.compras_mc_insumos(nombre, rubro, unidad, tipo, indice_ajuste, origen)
          values ((it.item->>'detalle') || ' · material', it.item->>'rubro', coalesce(nullif(it.item->>'unidad',''),'un.'),
                  'material', 'cac_materiales', jsonb_build_object('migrado_de', v_src.version_label, 'apu', v_apu))
          returning id into v_ins;
          insert into public.compras_mc_precios(insumo_id, fecha, precio, moneda, fuente, respaldo_ref)
          values (v_ins, v_fecha, (it.item->>'mat')::numeric, 'USD', 'migracion', v_src.version_label);
          insert into public.compras_mc_apu_componentes(apu_id, insumo_id, rendimiento, orden) values (v_apu, v_ins, 1, 2);
        end if;
      end if;
    end if;
    insert into public.compras_mc_costeo_lineas(costeo_id, apu_id, seccion, grupo_key, opcion_key, cantidades, orden, origen)
    values (v_costeo, v_apu, it.sec, it.grp, it.opc, coalesce(it.item->'qty','{}'), v_orden,
            jsonb_build_object('hoja', it.item->>'sheet', 'fila', it.item->'row'));
  end loop;

  -- totales de VER01 tal cual los calcula hoy el cotizador (costo, sin prorrateo ni margen)
  foreach m in array array['SE','S','M','L','XL'] loop
    v_tot := v_tot || jsonb_build_object(m, jsonb_build_object('base', round((
        (select coalesce(sum((i->'qty'->>m)::numeric * ((i->>'mo')::numeric + (i->>'mat')::numeric)),0)
           from jsonb_array_elements(d->'module'->'mc_items') i)
      + (select coalesce(sum((i->'qty'->>m)::numeric * ((i->>'mo')::numeric + (i->>'mat')::numeric)),0)
           from jsonb_array_elements(coalesce(d->'module'->'equip_items','[]')) i)
      + (select coalesce(sum((i->'qty'->>m)::numeric * (i->>'valorhora')::numeric * (i->>'horas')::numeric),0)
           from jsonb_array_elements(d->'module'->'mod_items') i)
      + (select coalesce(sum((i->'qty'->>m)::numeric * ((i->>'mo')::numeric + (i->>'mat')::numeric)),0)
           from jsonb_array_elements(d->'config') c,
                lateral (select coalesce((select o from jsonb_array_elements(c->'options') o where (o->>'default')::boolean limit 1),
                                         c->'options'->0) o) def,
                jsonb_array_elements(coalesce(def.o->'items','[]')) i)
      )::numeric, 2),
      'opcionales', (select jsonb_object_agg(o->>'key', round(coalesce((select sum((i->'qty'->>m)::numeric * ((i->>'mo')::numeric + (i->>'mat')::numeric))
                                                               from jsonb_array_elements(o->'items') i),0)::numeric, 2))
                       from jsonb_array_elements(d->'opcionales') o)));
  end loop;

  insert into public.compras_mc_versiones(costeo_id, etiqueta, tc, estado, snapshot, totales, requiere_aprobacion,
                                          nota, creada_por, resuelta_en, publicada_en, publicada_ref)
  values (v_costeo, v_src.version_label, coalesce(v_src.tc, (d->>'tc')::numeric, 1500), 'publicada',
          jsonb_build_object('origen', 'migracion', 'data', d), v_tot, false,
          'Versión base: el costeo que hoy usa el cotizador de LABO, migrado sin cambios.',
          'migracion', now(), v_src.created_at, 'labocomercial_costos_versiones:' || v_src.id);
end $$;
