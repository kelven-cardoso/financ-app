-- Financ v2 · Migração 20 · fatura conferida com o banco passa a valer o total do banco
-- 1) Conferência completa (nada faltando, nada diferente): o total da fatura vira o total do PDF do banco.
--    Antes o app somava "total informado + lançados depois", e o que a conferência lançava no dia do total
--    informado (ou depois) entrava em dobro.
-- 2) Compra feita a partir do dia em que o banco fechou a fatura vai para a fatura seguinte
--    (o banco pode fechar um dia antes do dia cadastrado no cartão).
-- 3) A fatura mostra o fechamento e o vencimento que vieram do banco, e aparece como fechada.
-- 4) Parcela que já estava no app é reconhecida mesmo com outra data e centavos de diferença
--    (o banco data a parcela no início do período; o app, no dia da compra).
-- Pode rodar de novo sem problema.

-- ============================================================== 4) conferência: reconhece a parcela que já existe
CREATE OR REPLACE FUNCTION financ.fn_conciliacao_fatura(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE imp financ.fatura_importacoes%ROWTYPE; pr record; v_resumido boolean := financ.fn_bool(p, 'resumido', false);
  v_itens jsonb; v_so_app jsonb; v_cont jsonb; v_fat jsonb; v_app numeric; v_banco numeric; v_falta numeric;
BEGIN
  SELECT * INTO imp FROM financ.fatura_importacoes WHERE id = financ.fn_fatura_importacao_alvo(p);
  IF imp.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'codigo', 'sem_importacao', 'erro', 'Ainda não li o PDF dessa fatura. Envie o PDF no app (cartão → Conferir com o banco) ou espere o e-mail de fechamento.');
  END IF;

  IF to_regclass('pg_temp._conc_cand') IS NULL THEN
    CREATE TEMP TABLE _conc_cand (id int PRIMARY KEY, data date, valor numeric, tipo text, competencia date, parcela_num int, usado boolean) ON COMMIT DROP;
  END IF;
  IF to_regclass('pg_temp._conc_it') IS NULL THEN
    CREATE TEMP TABLE _conc_it (id int PRIMARY KEY, data date, valor numeric, dir text, parcela_num int, estado text, match_id int, rejeitados int[]) ON COMMIT DROP;
  END IF;
  TRUNCATE _conc_cand; TRUNCATE _conc_it;

  -- lançamentos do app que podem ser desta fatura (mesmo mês ou data dentro do período), sem os já ligados a outra fatura
  INSERT INTO _conc_cand
  SELECT l.id, l.data, l.valor, l.tipo, l.competencia, l.parcela_num, false
    FROM financ.lancamentos l
   WHERE l.cartao_id = imp.cartao_id AND l.metodo = 'credito' AND l.status = 'confirmado'
     AND (l.competencia = imp.competencia
          OR l.data BETWEEN COALESCE(imp.periodo_ini, imp.competencia - 35) - 5 AND COALESCE(imp.fechamento, imp.vencimento, imp.competencia + 30) + 5)
     AND NOT EXISTS (SELECT 1 FROM financ.fatura_itens o WHERE o.lancamento_id = l.id AND o.importacao_id <> imp.id);

  INSERT INTO _conc_it
  SELECT i.id, i.data, i.valor, CASE WHEN i.tipo = 'estorno' THEN 'entrada' ELSE 'saida' END, i.parcela_num,
         CASE WHEN i.status = 'ignorado' THEN 'ignorado' END, NULL, i.rejeitados
    FROM financ.fatura_itens i WHERE i.importacao_id = imp.id;

  -- 0) ligações já feitas (lançado pela conferência ou confirmado por você)
  UPDATE _conc_it t SET match_id = i.lancamento_id,
         estado = CASE WHEN i.status = 'lancado' THEN 'lancado' ELSE 'conferido' END
    FROM financ.fatura_itens i
   WHERE i.id = t.id AND t.estado IS NULL AND i.lancamento_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM _conc_cand c WHERE c.id = i.lancamento_id);
  UPDATE _conc_cand c SET usado = true WHERE c.id IN (SELECT match_id FROM _conc_it WHERE match_id IS NOT NULL);

  -- 0b) parcela que já está no app: mesma parcela (n/total), valor a até R$ 0,05, nesta fatura.
  --     A data não conta: o banco data a parcela no início do período e o app no dia da compra.
  FOR pr IN
    SELECT t.id AS tid, c.id AS cid
      FROM _conc_it t
      JOIN financ.fatura_itens i ON i.id = t.id
      JOIN _conc_cand c ON c.tipo = t.dir AND abs(c.valor - t.valor) <= 0.05
      JOIN financ.lancamentos l ON l.id = c.id
     WHERE t.estado IS NULL AND NOT c.usado AND NOT (c.id = ANY (t.rejeitados))
       AND i.parcela_total > 1 AND l.parcelamento_id IS NOT NULL
       AND l.parcela_num = i.parcela_num AND l.parcela_total = i.parcela_total
       AND c.competencia = imp.competencia
     ORDER BY (financ.fn_fatura_chave_loja(l.descricao) = financ.fn_fatura_chave_loja(i.descricao_limpa)) DESC,
              abs(c.valor - t.valor), abs(c.data - t.data), t.id, c.id
  LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM _conc_it WHERE id = pr.tid AND estado IS NOT NULL) OR EXISTS (SELECT 1 FROM _conc_cand WHERE id = pr.cid AND usado);
    UPDATE _conc_it SET estado = 'conferido', match_id = pr.cid WHERE id = pr.tid;
    UPDATE _conc_cand SET usado = true WHERE id = pr.cid;
  END LOOP;

  -- 1) mesmo valor (centavo a centavo), data próxima; os melhores pares primeiro
  FOR pr IN
    SELECT t.id AS tid, c.id AS cid
      FROM _conc_it t JOIN _conc_cand c ON c.tipo = t.dir AND abs(c.valor - t.valor) < 0.005
     WHERE t.estado IS NULL AND NOT c.usado AND NOT (c.id = ANY (t.rejeitados))
       AND abs(c.data - t.data) <= CASE WHEN c.competencia = imp.competencia THEN 10 ELSE 3 END
     ORDER BY (c.competencia = imp.competencia) DESC, (c.parcela_num IS NOT DISTINCT FROM t.parcela_num) DESC, abs(c.data - t.data), t.data, t.id, c.id
  LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM _conc_it WHERE id = pr.tid AND estado IS NOT NULL) OR EXISTS (SELECT 1 FROM _conc_cand WHERE id = pr.cid AND usado);
    UPDATE _conc_it SET estado = 'conferido', match_id = pr.cid WHERE id = pr.tid;
    UPDATE _conc_cand SET usado = true WHERE id = pr.cid;
  END LOOP;

  -- 2) valor quase igual (até 5%, mínimo R$ 0,50) e data quase igual: o mesmo gasto digitado arredondado
  FOR pr IN
    SELECT t.id AS tid, c.id AS cid
      FROM _conc_it t JOIN _conc_cand c ON c.tipo = t.dir AND abs(c.valor - t.valor) <= GREATEST(0.50, t.valor * 0.05)
     WHERE t.estado IS NULL AND NOT c.usado AND NOT (c.id = ANY (t.rejeitados)) AND abs(c.data - t.data) <= 2
       AND (c.competencia = imp.competencia OR c.data BETWEEN COALESCE(imp.periodo_ini, c.data) AND COALESCE(imp.fechamento, c.data))
     ORDER BY abs(c.valor - t.valor), abs(c.data - t.data), t.id, c.id
  LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM _conc_it WHERE id = pr.tid AND estado IS NOT NULL) OR EXISTS (SELECT 1 FROM _conc_cand WHERE id = pr.cid AND usado);
    UPDATE _conc_it SET estado = 'diferente', match_id = pr.cid WHERE id = pr.tid;
    UPDATE _conc_cand SET usado = true WHERE id = pr.cid;
  END LOOP;

  UPDATE _conc_it SET estado = 'faltando' WHERE estado IS NULL;

  SELECT jsonb_object_agg(e, n) INTO v_cont FROM (
    SELECT e, count(t.id) AS n FROM unnest(ARRAY['faltando','diferente','conferido','lancado','ignorado']) e
      LEFT JOIN _conc_it t ON t.estado = e GROUP BY e) x;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', i.id, 'data', i.data, 'descricao', i.descricao, 'descricao_limpa', i.descricao_limpa, 'valor', i.valor, 'tipo', i.tipo,
           'parcela', CASE WHEN i.parcela_total > 1 THEN i.parcela_num || '/' || i.parcela_total END,
           'final', i.final, 'categoria', COALESCE(i.categoria, financ.fn_fatura_categoria(i.descricao, i.tipo)),
           'estado', t.estado,
           'lancamento', CASE WHEN t.match_id IS NOT NULL THEN (
               SELECT jsonb_build_object('id', l.id, 'data', l.data, 'descricao', l.descricao, 'valor', l.valor, 'categoria', l.categoria,
                                         'competencia', to_char(l.competencia, 'YYYY-MM'), 'outro_mes', l.competencia <> imp.competencia,
                                         'parcela', CASE WHEN l.parcela_total > 1 THEN l.parcela_num || '/' || l.parcela_total END)
                 FROM financ.lancamentos l WHERE l.id = t.match_id) END)
         ORDER BY CASE t.estado WHEN 'faltando' THEN 0 WHEN 'diferente' THEN 1 ELSE 2 END, i.data, i.ordem), '[]'::jsonb)
    INTO v_itens
    FROM financ.fatura_itens i JOIN _conc_it t ON t.id = i.id
   WHERE NOT v_resumido OR t.estado IN ('faltando', 'diferente');

  -- no app, nesta fatura, sem correspondente no banco
  SELECT COALESCE(jsonb_agg(financ.fn_lancamento_json(c.id) ORDER BY c.data, c.id), '[]'::jsonb) INTO v_so_app
    FROM _conc_cand c WHERE NOT c.usado AND c.competencia = imp.competencia;

  SELECT COALESCE(sum(CASE WHEN tipo = 'estorno' THEN -valor ELSE valor END), 0) INTO v_banco FROM financ.fatura_itens WHERE importacao_id = imp.id;
  SELECT COALESCE(sum(CASE WHEN i.tipo = 'estorno' THEN -i.valor ELSE i.valor END), 0) INTO v_falta
    FROM financ.fatura_itens i JOIN _conc_it t ON t.id = i.id WHERE t.estado = 'faltando';
  SELECT COALESCE(sum(CASE WHEN l.tipo = 'entrada' THEN -l.valor ELSE l.valor END), 0) INTO v_app
    FROM financ.lancamentos l WHERE l.cartao_id = imp.cartao_id AND l.metodo = 'credito' AND l.competencia = imp.competencia AND l.status = 'confirmado';
  v_fat := financ.fn_fatura_info(imp.cartao_id, imp.competencia);

  IF v_resumido THEN
    v_itens := (SELECT COALESCE(jsonb_agg(x), '[]'::jsonb) FROM (SELECT x FROM jsonb_array_elements(v_itens) x LIMIT 15) s);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'importacao', jsonb_build_object(
      'id', imp.id, 'cartao_id', imp.cartao_id, 'cartao', (SELECT nome FROM financ.cartoes WHERE id = imp.cartao_id),
      'competencia', to_char(imp.competencia, 'YYYY-MM'), 'vencimento', imp.vencimento, 'fechamento', imp.fechamento, 'periodo_ini', imp.periodo_ini,
      'total', imp.total, 'saldo_financiado', imp.saldo_financiado, 'origem', imp.origem, 'atualizado_em', imp.atualizado_em, 'checagem', imp.checagem),
    'contagem', v_cont,
    'totais', jsonb_build_object(
      'banco_total', imp.total, 'banco_itens', v_banco, 'faltando', v_falta,
      'app_lancado', v_app, 'app_fatura', v_fat->'valor_fatura',
      'so_no_app', (SELECT COALESCE(sum(CASE WHEN c.tipo = 'entrada' THEN -c.valor ELSE c.valor END), 0) FROM _conc_cand c WHERE NOT c.usado AND c.competencia = imp.competencia),
      'diferenca', round(v_banco - v_app, 2)),
    'fatura_app', v_fat,
    'itens', v_itens,
    'so_no_app', CASE WHEN v_resumido THEN (SELECT COALESCE(jsonb_agg(x), '[]'::jsonb) FROM (SELECT x FROM jsonb_array_elements(v_so_app) x LIMIT 10) s) ELSE v_so_app END
  );
END $$;


-- ============================================================== 1) fatura conferida = total do banco
-- Chamada depois de cada ação da conferência. Quando não sobra nada faltando nem diferente:
--  - o que foi lançado no app a partir do dia do fechamento do banco (e não está no PDF) vai para a fatura seguinte;
--  - o total da fatura passa a ser o total do banco, contado a partir de agora.
CREATE OR REPLACE FUNCTION financ.fn_fatura_fechar_com_banco(p_imp int, p_mexeu boolean DEFAULT false) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE imp financ.fatura_importacoes%ROWTYPE; conc jsonb; f financ.faturas%ROWTYPE; v_prox date; n int := 0;
BEGIN
  SELECT * INTO imp FROM financ.fatura_importacoes WHERE id = p_imp;
  IF imp.id IS NULL OR imp.total IS NULL THEN RETURN false; END IF;
  conc := financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', p_imp));
  SELECT * INTO f FROM financ.faturas WHERE cartao_id = imp.cartao_id AND competencia = imp.competencia;
  IF NOT COALESCE((conc->>'ok')::boolean, false)
     OR (conc->'contagem'->>'faltando')::int > 0 OR (conc->'contagem'->>'diferente')::int > 0 THEN
    -- ainda falta conferir: se o total informado já era o do banco, o que entrou agora faz parte dele (não soma de novo)
    IF p_mexeu AND f.valor_ajustado IS NOT NULL AND abs(f.valor_ajustado - imp.total) < 0.02 THEN
      UPDATE financ.faturas SET ajustado_em = now() WHERE id = f.id;
    END IF;
    RETURN false;
  END IF;

  IF imp.fechamento IS NOT NULL THEN
    v_prox := (imp.competencia + interval '1 month')::date;
    UPDATE financ.lancamentos l SET competencia = v_prox, atualizado_em = now()
     WHERE l.cartao_id = imp.cartao_id AND l.metodo = 'credito' AND l.competencia = imp.competencia
       AND l.parcelamento_id IS NULL AND l.data >= imp.fechamento
       AND NOT EXISTS (SELECT 1 FROM financ.fatura_itens o WHERE o.lancamento_id = l.id);
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n > 0 THEN
      INSERT INTO financ.faturas (cartao_id, competencia) VALUES (imp.cartao_id, v_prox) ON CONFLICT DO NOTHING;
    END IF;
  END IF;

  INSERT INTO financ.faturas (cartao_id, competencia) VALUES (imp.cartao_id, imp.competencia) ON CONFLICT DO NOTHING;
  UPDATE financ.faturas SET valor_ajustado = imp.total, ajustado_em = now()
   WHERE cartao_id = imp.cartao_id AND competencia = imp.competencia
     AND (p_mexeu OR n > 0 OR valor_ajustado IS DISTINCT FROM imp.total);
  RETURN true;
END $$;

-- aplicar a conferência: igual à Migração 13, fechando com o banco no fim de cada ação
CREATE OR REPLACE FUNCTION financ.fn_aplicar_conciliacao(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_imp int := financ.fn_fatura_importacao_alvo(p); imp financ.fatura_importacoes%ROWTYPE;
  v_acao text := COALESCE(financ.fn_norm(p->>'acao'), ''); v_ids int[]; conc jsonb; x jsonb; i financ.fatura_itens%ROWTYPE;
  v_cat text; r jsonb; v_lanc int; n int := 0; v_total numeric := 0; v_erros jsonb := '[]'::jsonb; v_movidos int := 0;
BEGIN
  IF v_imp IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'codigo', 'sem_importacao', 'erro', 'Ainda não li o PDF dessa fatura.');
  END IF;
  SELECT * INTO imp FROM financ.fatura_importacoes WHERE id = v_imp;
  SELECT COALESCE(array_agg(v::int), '{}') INTO v_ids FROM jsonb_array_elements_text(COALESCE(p->'itens', '[]'::jsonb)) v WHERE v ~ '^\d+$';

  IF v_acao = 'nao_e_o_mesmo' THEN
    conc := financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp));
    FOR x IN SELECT e FROM jsonb_array_elements(conc->'itens') e
              WHERE e->>'estado' IN ('diferente', 'conferido') AND (e->>'id')::int = ANY (v_ids) AND e->'lancamento' IS NOT NULL LOOP
      UPDATE financ.fatura_itens SET rejeitados = array_append(rejeitados, (x->'lancamento'->>'id')::int), lancamento_id = NULL, status = 'pendente'
       WHERE id = (x->>'id')::int;
      n := n + 1;
    END LOOP;
    PERFORM financ.fn_fatura_fechar_com_banco(v_imp, n > 0);
    RETURN financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp, 'resumido', p->'resumido')) || jsonb_build_object('aplicado', n);
  END IF;

  IF v_acao IN ('ignorar', 'restaurar', 'desvincular') THEN
    UPDATE financ.fatura_itens SET
      status = CASE WHEN v_acao = 'ignorar' THEN 'ignorado' ELSE 'pendente' END,
      lancamento_id = CASE WHEN v_acao = 'desvincular' THEN NULL ELSE lancamento_id END
     WHERE importacao_id = v_imp AND id = ANY (v_ids);
    GET DIAGNOSTICS n = ROW_COUNT;
    PERFORM financ.fn_fatura_fechar_com_banco(v_imp, n > 0);
    RETURN financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp, 'resumido', p->'resumido')) || jsonb_build_object('aplicado', n);
  END IF;

  conc := financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp));

  IF v_acao IN ('vincular', 'usar_valor_banco') THEN
    FOR x IN SELECT e FROM jsonb_array_elements(conc->'itens') e WHERE e->>'estado' = 'diferente' AND (e->>'id')::int = ANY (v_ids) LOOP
      IF v_acao = 'usar_valor_banco' THEN
        UPDATE financ.lancamentos SET valor = (x->>'valor')::numeric, atualizado_em = now() WHERE id = (x->'lancamento'->>'id')::int;
      END IF;
      UPDATE financ.fatura_itens SET lancamento_id = (x->'lancamento'->>'id')::int, status = 'pendente' WHERE id = (x->>'id')::int;
      n := n + 1;
    END LOOP;
    PERFORM financ.fn_fatura_fechar_com_banco(v_imp, n > 0);
    RETURN financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp, 'resumido', p->'resumido')) || jsonb_build_object('aplicado', n);
  END IF;

  IF v_acao NOT IN ('lancar', 'lancar_todos') THEN
    RETURN jsonb_build_object('ok', false, 'erro', 'Ação desconhecida: ' || COALESCE(v_acao, '?'));
  END IF;

  FOR x IN SELECT e FROM jsonb_array_elements(conc->'itens') e
            WHERE e->>'estado' = 'faltando' AND (v_acao = 'lancar_todos' OR (e->>'id')::int = ANY (v_ids)) LOOP
    SELECT * INTO i FROM financ.fatura_itens WHERE id = (x->>'id')::int;
    v_cat := COALESCE(NULLIF(p->'categorias'->>(i.id::text), ''), i.categoria, financ.fn_fatura_categoria(i.descricao, i.tipo));
    v_lanc := NULL;
    IF i.tipo <> 'estorno' AND i.parcela_total > 1 AND i.parcela_num BETWEEN 1 AND i.parcela_total THEN
      -- compra parcelada: cria esta parcela e as próximas (as próximas faturas já vêm conferidas)
      r := financ.fn_registrar_parcelamento(jsonb_build_object(
             'descricao', i.descricao_limpa, 'valor_parcela', i.valor, 'n_parcelas', i.parcela_total, 'primeira_parcela', i.parcela_num,
             'data_compra', to_char((i.data - make_interval(months => i.parcela_num - 1))::date, 'YYYY-MM-DD'),
             'cartao', '#' || imp.cartao_id, 'metodo', 'credito', 'categoria', v_cat,
             'mensagem_original', 'Fatura do banco: ' || i.descricao));
      IF (r->>'ok')::boolean THEN
        SELECT id INTO v_lanc FROM financ.lancamentos WHERE parcelamento_id = (r->>'parcelamento_id')::int AND parcela_num = i.parcela_num;
      END IF;
    ELSE
      r := financ.fn_registrar_lancamento(jsonb_build_object(
             'descricao', CASE WHEN i.tipo = 'estorno' THEN 'Estorno ' || i.descricao_limpa ELSE i.descricao_limpa END,
             'valor', i.valor, 'data', to_char(i.data, 'YYYY-MM-DD'), 'tipo', CASE WHEN i.tipo = 'estorno' THEN 'entrada' ELSE 'saida' END,
             'metodo', 'credito', 'cartao', '#' || imp.cartao_id, 'categoria', v_cat,
             'mensagem_original', 'Fatura do banco: ' || i.descricao));
      IF (r->>'ok')::boolean THEN v_lanc := (r->'lancamento'->>'id')::int; END IF;
      IF v_lanc IS NULL AND (r->>'ok')::boolean THEN v_lanc := (r->>'id')::int; END IF;
    END IF;
    IF v_lanc IS NULL THEN
      v_erros := v_erros || jsonb_build_object('item', i.id, 'erro', COALESCE(r->>'erro', 'não lançado'));
      CONTINUE;
    END IF;
    -- o banco diz em qual fatura entrou; o app segue isso
    UPDATE financ.lancamentos SET competencia = imp.competencia WHERE id = v_lanc AND competencia <> imp.competencia;
    INSERT INTO financ.faturas (cartao_id, competencia) VALUES (imp.cartao_id, imp.competencia) ON CONFLICT DO NOTHING;
    UPDATE financ.fatura_itens SET status = 'lancado', lancamento_id = v_lanc, categoria = v_cat WHERE id = i.id;
    n := n + 1; v_total := v_total + CASE WHEN i.tipo = 'estorno' THEN -i.valor ELSE i.valor END;
  END LOOP;

  -- gastos que já estavam no app, mas noutra fatura: o banco diz que são desta
  FOR x IN SELECT e FROM jsonb_array_elements(conc->'itens') e
            WHERE e->>'estado' IN ('conferido', 'lancado') AND (e->'lancamento'->>'outro_mes')::boolean
              AND (v_acao = 'lancar_todos' OR (e->>'id')::int = ANY (v_ids)) LOOP
    UPDATE financ.lancamentos SET competencia = imp.competencia, atualizado_em = now() WHERE id = (x->'lancamento'->>'id')::int;
    UPDATE financ.fatura_itens SET lancamento_id = (x->'lancamento'->>'id')::int WHERE id = (x->>'id')::int AND lancamento_id IS NULL;
    v_movidos := v_movidos + 1;
  END LOOP;
  IF v_movidos > 0 THEN
    INSERT INTO financ.faturas (cartao_id, competencia) VALUES (imp.cartao_id, imp.competencia) ON CONFLICT DO NOTHING;
  END IF;

  -- conferência completa: o total do banco passa a ser o total da fatura (o que entrou agora faz parte dele)
  PERFORM financ.fn_fatura_fechar_com_banco(v_imp, n > 0 OR v_movidos > 0);

  RETURN financ.fn_conciliacao_fatura(jsonb_build_object('importacao_id', v_imp, 'resumido', p->'resumido'))
         || jsonb_build_object('aplicado', n, 'valor_aplicado', v_total, 'movidos', v_movidos, 'erros', v_erros);
END $$;

-- ============================================================== 2) compra depois do fechamento do banco vai para a fatura seguinte
CREATE OR REPLACE FUNCTION financ.fn_competencia_credito(p_data date, p_cartao_id integer)
 RETURNS date
 LANGUAGE plpgsql
 STABLE
AS $function$
DECLARE c financ.cartoes%ROWTYPE; fech date; venc date; v_comp date;
BEGIN
  SELECT * INTO c FROM financ.cartoes WHERE id = p_cartao_id;
  IF NOT FOUND THEN RETURN financ.fn_mes(p_data); END IF;
  IF EXTRACT(day FROM p_data) < c.dia_fechamento THEN
    fech := financ.fn_data_no_mes(p_data, c.dia_fechamento);
  ELSE
    fech := financ.fn_data_no_mes((financ.fn_mes(p_data) + interval '1 month')::date, c.dia_fechamento);
  END IF;
  IF c.competencia_por = 'fechamento' THEN
    v_comp := financ.fn_mes(fech);
  ELSE
    IF c.dia_vencimento > c.dia_fechamento THEN
      venc := financ.fn_data_no_mes(fech, c.dia_vencimento);
    ELSE
      venc := financ.fn_data_no_mes((financ.fn_mes(fech) + interval '1 month')::date, c.dia_vencimento);
    END IF;
    v_comp := financ.fn_mes(venc);
  END IF;
  -- o banco já fechou essa fatura (PDF lido) e a compra é do dia do fechamento em diante: entra na próxima
  IF EXISTS (SELECT 1 FROM financ.fatura_importacoes i
              WHERE i.cartao_id = c.id AND i.competencia = v_comp AND i.fechamento IS NOT NULL AND p_data >= i.fechamento) THEN
    v_comp := (v_comp + interval '1 month')::date;
  END IF;
  RETURN v_comp;
END $function$;

-- ============================================================== 3) fatura: datas e situação que vieram do banco
CREATE OR REPLACE FUNCTION financ.fn_fatura_info(p_cartao_id integer, p_competencia date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
AS $function$
DECLARE c financ.cartoes%ROWTYPE; d record; f financ.faturas%ROWTYPE;
  v_calc numeric; v_final numeric; v_status text; v_usado numeric; v_hoje date := financ.fn_hoje();
  v_itens int; v_pos numeric := 0; v_bfech date; v_bvenc date; v_btotal numeric;
BEGIN
  SELECT * INTO c FROM financ.cartoes WHERE id = p_cartao_id;
  SELECT * INTO d FROM financ.fn_fatura_datas(p_cartao_id, p_competencia);
  SELECT * INTO f FROM financ.faturas WHERE cartao_id = p_cartao_id AND competencia = financ.fn_mes(p_competencia);
  -- PDF do banco desta fatura (o mais recente): fechamento, vencimento e total de lá
  SELECT i.fechamento, i.vencimento, i.total INTO v_bfech, v_bvenc, v_btotal
    FROM financ.fatura_importacoes i
   WHERE i.cartao_id = p_cartao_id AND i.competencia = financ.fn_mes(p_competencia)
   ORDER BY i.id DESC LIMIT 1;
  SELECT COALESCE(SUM(CASE WHEN tipo = 'saida' THEN valor ELSE -valor END),0), COUNT(*) INTO v_calc, v_itens
    FROM financ.lancamentos WHERE cartao_id = p_cartao_id AND metodo = 'credito' AND competencia = financ.fn_mes(p_competencia);
  IF f.valor_ajustado IS NOT NULL THEN
    v_pos := financ.fn_fatura_pos_ajuste(p_cartao_id, p_competencia, f.ajustado_em);
    v_final := f.valor_ajustado + v_pos;
  ELSE
    v_final := v_calc;
  END IF;
  v_status := CASE WHEN COALESCE(f.paga,false) THEN 'paga'
                   WHEN v_bfech IS NOT NULL AND v_hoje >= v_bfech THEN 'fechada'
                   WHEN v_hoje > d.fechamento THEN 'fechada' ELSE 'aberta' END;
  -- limite usado: todas as faturas não pagas (abertas, fechadas e futuras)
  SELECT COALESCE(SUM(CASE WHEN ff.valor_ajustado IS NULL THEN x.calc
                           ELSE ff.valor_ajustado + financ.fn_fatura_pos_ajuste(p_cartao_id, x.competencia, ff.ajustado_em) END),0) INTO v_usado
  FROM (SELECT competencia FROM financ.lancamentos WHERE cartao_id = p_cartao_id AND metodo = 'credito'
        UNION SELECT competencia FROM financ.faturas WHERE cartao_id = p_cartao_id AND valor_ajustado IS NOT NULL) k
  LEFT JOIN LATERAL (SELECT k.competencia, COALESCE(SUM(CASE WHEN tipo='saida' THEN valor ELSE -valor END),0) AS calc
        FROM financ.lancamentos WHERE cartao_id = p_cartao_id AND metodo = 'credito' AND competencia = k.competencia) x ON true
  LEFT JOIN financ.faturas ff ON ff.cartao_id = p_cartao_id AND ff.competencia = k.competencia
  WHERE NOT COALESCE(ff.paga,false);
  RETURN jsonb_build_object(
    'cartao', c.nome, 'cartao_id', c.id,
    'competencia', to_char(financ.fn_mes(p_competencia), 'YYYY-MM'),
    'fechamento', COALESCE(v_bfech, d.fechamento), 'vencimento', COALESCE(v_bvenc, d.vencimento),
    'status', v_status, 'itens', v_itens,
    'valor_calculado', v_calc, 'valor_ajustado', f.valor_ajustado, 'valor_fatura', v_final,
    'apos_ajuste', CASE WHEN f.valor_ajustado IS NOT NULL THEN v_pos END,
    'ajustado_em', f.ajustado_em,
    'total_banco', v_btotal,
    'conferida_banco', v_btotal IS NOT NULL AND f.valor_ajustado IS NOT NULL AND abs(f.valor_ajustado - v_btotal) < 0.02,
    'paga', COALESCE(f.paga,false), 'data_pagamento', f.data_pagamento,
    'limite', c.limite, 'limite_usado_total', v_usado,
    'limite_disponivel', CASE WHEN c.limite IS NULL THEN NULL ELSE c.limite - v_usado END
  );
END $function$;

-- ============================================================== faturas já conferidas e ainda não pagas: vale o total do banco
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT i.id FROM financ.fatura_importacoes i
            LEFT JOIN financ.faturas f ON f.cartao_id = i.cartao_id AND f.competencia = i.competencia
           WHERE i.total IS NOT NULL AND NOT COALESCE(f.paga, false)
           ORDER BY i.id LOOP
    PERFORM financ.fn_fatura_fechar_com_banco(r.id, false);
  END LOOP;
END $$;
