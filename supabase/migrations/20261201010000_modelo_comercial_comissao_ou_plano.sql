-- PedeJá: modelo comercial por assinatura OU comissão.
-- Plano mensal pago e ativo: 0% de comissão.
-- Sem plano mensal pago: modelo Por Comissão, com 5% sobre produtos entregues.
-- A cobrança recorrente permanece manual; esta migration não integra gateway nem liquida valores.

begin;

-- 1. Plano operacional gratuito para restaurantes que optarem por pagar por pedido.
insert into public.planos_plataforma (
  slug, nome, descricao, ativo, interno, padrao_novos, preco_mensal, moeda,
  trial_dias, limite_unidades, limite_produtos, limite_funcionarios,
  limite_pedidos_mes, recursos, ordem
) values (
  'por-comissao',
  'Por comissão',
  'Sem mensalidade. Comissão de 5% sobre pedidos entregues.',
  true, true, true, 0.00, 'BRL',
  0, 1, 100, 2, 300,
  '{"modelo_cobranca":"comissao","comissao_pedidos_percentual":5,"cardapio_digital":true,"gestao_pedidos":true,"painel_vendas":true,"cupons":false,"destaque_busca":false,"relatorios_avancados":false}'::jsonb,
  0
)
on conflict (slug) do update set
  nome = excluded.nome,
  descricao = excluded.descricao,
  ativo = true,
  interno = true,
  preco_mensal = 0.00,
  moeda = 'BRL',
  trial_dias = 0,
  limite_unidades = excluded.limite_unidades,
  limite_produtos = excluded.limite_produtos,
  limite_funcionarios = excluded.limite_funcionarios,
  limite_pedidos_mes = excluded.limite_pedidos_mes,
  recursos = excluded.recursos,
  ordem = 0,
  updated_at = now();

-- O modelo Por comissão passa a ser o padrão. Planos pagos só são atribuídos
-- quando houver confirmação administrativa do pagamento.
update public.planos_plataforma
set padrao_novos = false, updated_at = now()
where padrao_novos = true;

update public.planos_plataforma
set padrao_novos = true, updated_at = now()
where slug = 'por-comissao';

-- 2. A comissão volta a ser configurável. O modelo pago ativo define 0%;
-- qualquer empresa sem assinatura paga ativa fica em 5%.
alter table public.empresas
  drop constraint if exists empresas_sem_comissao_check;

alter table public.empresas
  alter column taxa_plataforma_percentual set default 5.00;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conname = 'empresas_taxa_plataforma_percentual_check'
      and conrelid = 'public.empresas'::regclass
  ) then
    alter table public.empresas
      add constraint empresas_taxa_plataforma_percentual_check
      check (taxa_plataforma_percentual >= 0 and taxa_plataforma_percentual <= 100);
  end if;
end;
$$;

create or replace function private.empresa_plano_pago_ativo(p_empresa_id text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.empresa_assinaturas a
    join public.planos_plataforma p on p.id = a.plano_id
    where a.empresa_id::text = p_empresa_id
      and p.slug <> 'por-comissao'
      and p.ativo = true
      and p.interno = false
      and coalesce(p.preco_mensal, 0) > 0
      and a.status = 'ativa'
      and (a.periodo_inicio is null or a.periodo_inicio <= now())
      and (a.periodo_fim is null or a.periodo_fim >= now())
  );
$$;

revoke all on function private.empresa_plano_pago_ativo(text)
  from public, anon, authenticated, service_role;

create or replace function private.sincronizar_taxa_plataforma_empresa()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_empresa_id uuid;
begin
  v_empresa_id := new.empresa_id;

  update public.empresas
  set taxa_plataforma_percentual = case
    when private.empresa_plano_pago_ativo(v_empresa_id::text) then 0
    else 5
  end,
  updated_at = now()
  where id = v_empresa_id;

  return new;
end;
$$;

revoke all on function private.sincronizar_taxa_plataforma_empresa()
  from public, anon, authenticated, service_role;

drop trigger if exists sincronizar_taxa_plataforma_empresa on public.empresa_assinaturas;
create trigger sincronizar_taxa_plataforma_empresa
after insert or update of plano_id, status, periodo_inicio, periodo_fim
on public.empresa_assinaturas
for each row execute function private.sincronizar_taxa_plataforma_empresa();

create or replace function private.sincronizar_taxa_plataforma_apos_plano()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.empresas e
  set taxa_plataforma_percentual = case
    when private.empresa_plano_pago_ativo(e.id::text) then 0
    else 5
  end,
  updated_at = now()
  where exists (
    select 1
    from public.empresa_assinaturas a
    where a.empresa_id = e.id
      and a.plano_id = new.id
  );

  return new;
end;
$$;

revoke all on function private.sincronizar_taxa_plataforma_apos_plano()
  from public, anon, authenticated, service_role;

drop trigger if exists sincronizar_taxa_plataforma_apos_plano on public.planos_plataforma;
create trigger sincronizar_taxa_plataforma_apos_plano
after update of ativo, interno, preco_mensal
on public.planos_plataforma
for each row execute function private.sincronizar_taxa_plataforma_apos_plano();

-- As assinaturas existentes sem ID de assinatura de cobrança não possuem
-- comprovação de mensalidade recorrente. Elas passam ao modelo por comissão.
-- O plano e o status anteriores ficam preservados no metadata para auditoria.
update public.empresa_assinaturas a
set plano_id = comissao.id,
    status = 'ativa',
    trial_fim_em = null,
    periodo_inicio = null,
    periodo_fim = null,
    cancelada_em = null,
    metadata = coalesce(a.metadata, '{}'::jsonb)
      || jsonb_build_object(
        'modelo_comercial_migracao_20261201',
        jsonb_build_object(
          'plano_anterior', anterior.slug,
          'status_anterior', a.status,
          'migrado_em', now()
        )
      ),
    updated_at = now()
from public.planos_plataforma anterior,
     public.planos_plataforma comissao
where a.plano_id = anterior.id
  and comissao.slug = 'por-comissao'
  and a.provider_subscription_id is null
  and a.plano_id <> comissao.id;

-- Atualiza a taxa dos restaurantes de acordo com a assinatura que ficou ativa.
update public.empresas e
set taxa_plataforma_percentual = case
  when private.empresa_plano_pago_ativo(e.id::text) then 0
  else 5
end,
updated_at = now();

-- 3. Quem não possui plano mensal pago continua operando no limite do plano
-- Por comissão. O cancelamento/inadimplência de um plano não bloqueia pedidos:
-- a conta retorna ao modelo de 5%, mantendo os limites básicos.
create or replace function private.assinatura_empresa_valida(p_empresa_id text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.empresas e
    where e.id::text = p_empresa_id
  );
$$;

create or replace function private.empresa_limite_valor(p_empresa_id text, p_recurso text)
returns integer
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_limite integer;
begin
  if private.empresa_plano_pago_ativo(p_empresa_id) then
    select case p_recurso
      when 'unidades' then p.limite_unidades
      when 'produtos' then p.limite_produtos
      when 'funcionarios' then p.limite_funcionarios
      when 'pedidos_mes' then p.limite_pedidos_mes
      else 0
    end
    into v_limite
    from public.empresa_assinaturas a
    join public.planos_plataforma p on p.id = a.plano_id
    where a.empresa_id::text = p_empresa_id
    limit 1;
  else
    select case p_recurso
      when 'unidades' then p.limite_unidades
      when 'produtos' then p.limite_produtos
      when 'funcionarios' then p.limite_funcionarios
      when 'pedidos_mes' then p.limite_pedidos_mes
      else 0
    end
    into v_limite
    from public.planos_plataforma p
    where p.slug = 'por-comissao'
      and p.ativo = true
    limit 1;
  end if;

  return v_limite;
end;
$$;

revoke all on function private.assinatura_empresa_valida(text)
  from public, anon, authenticated, service_role;
revoke all on function private.empresa_limite_valor(text, text)
  from public, anon, authenticated, service_role;

-- 4. Livro-razão de comissão por pedido. O percentual, a base e o valor ficam
-- congelados no momento da entrega para não recalcular o histórico ao mudar plano.
create table if not exists public.comissoes_pedidos (
  id uuid primary key default gen_random_uuid(),
  pedido_id uuid not null unique references public.pedidos(id) on delete restrict,
  empresa_id uuid not null references public.empresas(id) on delete restrict,
  base_calculo numeric(12,2) not null check (base_calculo >= 0),
  percentual numeric(5,2) not null check (percentual >= 0 and percentual <= 100),
  valor_comissao numeric(12,2) not null check (valor_comissao >= 0),
  status text not null default 'pendente'
    check (status in ('pendente', 'liquidada', 'estornada')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  estornada_em timestamptz
);

create index if not exists comissoes_pedidos_empresa_data_idx
  on public.comissoes_pedidos(empresa_id, created_at desc);
create index if not exists comissoes_pedidos_pendentes_idx
  on public.comissoes_pedidos(empresa_id, created_at)
  where status = 'pendente';

alter table public.comissoes_pedidos enable row level security;
revoke all on table public.comissoes_pedidos from public, anon, authenticated;
grant all on table public.comissoes_pedidos to service_role;

create or replace function private.registrar_comissao_pedido()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_empresa_id uuid;
  v_percentual numeric(5,2) := 0;
  v_tipo_cupom text;
  v_codigo text := upper(trim(coalesce(new.cupom, '')));
  v_desconto_produtos numeric(12,2) := 0;
  v_base numeric(12,2) := 0;
  v_comissao numeric(12,2) := 0;
begin
  if new.status = 'cancelado' then
    update public.comissoes_pedidos
    set status = 'estornada',
        estornada_em = coalesce(estornada_em, now()),
        updated_at = now()
    where pedido_id = new.id
      and status <> 'estornada';
    return new;
  end if;

  if new.status <> 'entregue' then
    return new;
  end if;

  select e.id
  into v_empresa_id
  from public.empresas e
  where e.id::text = new.empresa_id
  limit 1;

  if v_empresa_id is null then
    return new;
  end if;

  -- A data de vencimento pode passar sem um job agendado; por isso a taxa
  -- efetiva é recalculada no momento da entrega, e não depende só da coluna.
  v_percentual := case
    when private.empresa_plano_pago_ativo(v_empresa_id::text) then 0
    else 5
  end;

  update public.empresas
  set taxa_plataforma_percentual = v_percentual,
      updated_at = now()
  where id = v_empresa_id;

  if v_percentual <= 0 then
    return new;
  end if;

  -- Cupons de frete não reduzem a base de produtos. Os demais descontos
  -- conhecidos são abatidos do subtotal. A taxa de entrega nunca entra na base.
  if v_codigo = 'FRETEGRATIS' then
    v_desconto_produtos := 0;
  elsif v_codigo <> '' then
    select lower(c.tipo)
    into v_tipo_cupom
    from public.cupons c
    where upper(c.codigo) = v_codigo
      and (c.empresa_id is null or c.empresa_id::text = v_empresa_id::text)
    order by (c.empresa_id is not null) desc
    limit 1;

    if v_tipo_cupom = 'frete' then
      v_desconto_produtos := 0;
    else
      v_desconto_produtos := least(greatest(coalesce(new.desconto, 0), 0), greatest(coalesce(new.subtotal, 0), 0));
    end if;
  else
    v_desconto_produtos := least(greatest(coalesce(new.desconto, 0), 0), greatest(coalesce(new.subtotal, 0), 0));
  end if;

  v_base := round(greatest(0, coalesce(new.subtotal, 0) - v_desconto_produtos), 2);
  v_comissao := round(v_base * v_percentual / 100, 2);

  if v_comissao <= 0 then
    return new;
  end if;

  insert into public.comissoes_pedidos (
    pedido_id, empresa_id, base_calculo, percentual, valor_comissao,
    status, created_at, updated_at
  ) values (
    new.id, v_empresa_id, v_base, v_percentual, v_comissao,
    'pendente', coalesce(new.updated_at, now()), now()
  )
  on conflict (pedido_id) do update set
    empresa_id = excluded.empresa_id,
    base_calculo = excluded.base_calculo,
    percentual = excluded.percentual,
    valor_comissao = excluded.valor_comissao,
    status = 'pendente',
    estornada_em = null,
    updated_at = now()
  where public.comissoes_pedidos.status = 'estornada';

  return new;
end;
$$;

revoke all on function private.registrar_comissao_pedido()
  from public, anon, authenticated, service_role;

drop trigger if exists registrar_comissao_pedido on public.pedidos;
create trigger registrar_comissao_pedido
after insert or update of status
on public.pedidos
for each row execute function private.registrar_comissao_pedido();

-- 5. O relatório financeiro passa a consultar o livro-razão, e não a taxa atual
-- multiplicada por todo o histórico de pedidos.
create or replace function public.empresa_relatorio_financeiro(p_dias integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_empresa public.empresas%rowtype;
  v_resultado jsonb;
  v_dias integer := greatest(1, least(coalesce(p_dias, 30), 365));
  v_comissao numeric(12,2) := 0;
  v_pendente numeric(12,2) := 0;
begin
  select * into v_empresa
  from public.empresas
  where usuario_id = auth.uid()
  limit 1;
  if not found then raise exception 'Restaurante não encontrado.'; end if;

  select coalesce(sum(c.valor_comissao) filter (where c.status <> 'estornada'), 0),
         coalesce(sum(c.valor_comissao) filter (where c.status = 'pendente'), 0)
  into v_comissao, v_pendente
  from public.comissoes_pedidos c
  join public.pedidos p on p.id = c.pedido_id
  where c.empresa_id = v_empresa.id
    and p.created_at >= now() - make_interval(days => v_dias);

  select jsonb_build_object(
    'bruto', coalesce(sum(p.total) filter (where p.status = 'entregue'), 0),
    'pedidos_entregues', count(*) filter (where p.status = 'entregue'),
    'taxa_plataforma', v_comissao,
    'comissao_pendente', v_pendente,
    'liquido', greatest(0, coalesce(sum(p.total) filter (where p.status = 'entregue'), 0) - v_comissao),
    'online_pendente', coalesce(sum(p.total) filter (where p.pagamento_modalidade = 'online' and p.pagamento_status = 'pendente' and p.status <> 'cancelado'), 0),
    'reembolsos_pendentes', count(*) filter (where p.reembolso_status in ('pendente', 'processando')),
    'cancelamentos_pendentes', count(*) filter (where p.cancelamento_status = 'solicitado')
  )
  into v_resultado
  from public.pedidos p
  where p.empresa_id = v_empresa.id::text
    and p.created_at >= now() - make_interval(days => v_dias);

  return v_resultado || jsonb_build_object(
    'taxa_percentual', case when private.empresa_plano_pago_ativo(v_empresa.id::text) then 0 else 5 end,
    'periodo_dias', v_dias
  );
end;
$$;

revoke all on function public.empresa_relatorio_financeiro(integer)
  from public, anon, authenticated, service_role;
grant execute on function public.empresa_relatorio_financeiro(integer)
  to authenticated;

create or replace function public.empresa_relatorio_financeiro_acesso(
  p_empresa_id text,
  p_dias integer default 30
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_empresa public.empresas%rowtype;
  v_resultado jsonb;
  v_dias integer := greatest(1, least(coalesce(p_dias, 30), 365));
  v_comissao numeric(12,2) := 0;
  v_pendente numeric(12,2) := 0;
begin
  if auth.uid() is null
     or not private.tem_permissao_empresa(p_empresa_id, 'financeiro_leitura') then
    raise exception 'Acesso financeiro não autorizado.';
  end if;

  select * into v_empresa
  from public.empresas e
  where e.id::text = p_empresa_id
  limit 1;
  if not found then raise exception 'Restaurante não encontrado.'; end if;

  select coalesce(sum(c.valor_comissao) filter (where c.status <> 'estornada'), 0),
         coalesce(sum(c.valor_comissao) filter (where c.status = 'pendente'), 0)
  into v_comissao, v_pendente
  from public.comissoes_pedidos c
  join public.pedidos p on p.id = c.pedido_id
  where c.empresa_id = v_empresa.id
    and p.created_at >= now() - make_interval(days => v_dias);

  select jsonb_build_object(
    'bruto', coalesce(sum(p.total) filter (where p.status = 'entregue'), 0),
    'pedidos_entregues', count(*) filter (where p.status = 'entregue'),
    'taxa_plataforma', v_comissao,
    'comissao_pendente', v_pendente,
    'liquido', greatest(0, coalesce(sum(p.total) filter (where p.status = 'entregue'), 0) - v_comissao),
    'online_pendente', coalesce(sum(p.total) filter (where p.pagamento_modalidade = 'online' and p.pagamento_status = 'pendente' and p.status <> 'cancelado'), 0),
    'reembolsos_pendentes', count(*) filter (where p.reembolso_status in ('pendente', 'processando')),
    'cancelamentos_pendentes', count(*) filter (where p.cancelamento_status = 'solicitado')
  )
  into v_resultado
  from public.pedidos p
  where p.empresa_id::text = p_empresa_id
    and p.created_at >= now() - make_interval(days => v_dias);

  return v_resultado || jsonb_build_object(
    'taxa_percentual', case when private.empresa_plano_pago_ativo(v_empresa.id::text) then 0 else 5 end,
    'periodo_dias', v_dias
  );
end;
$$;

revoke all on function public.empresa_relatorio_financeiro_acesso(text, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.empresa_relatorio_financeiro_acesso(text, integer)
  to authenticated;

-- Resumo global das comissões para o painel administrativo.
create or replace function public.admin_comissoes_resumo(p_dias integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_dias integer := greatest(1, least(coalesce(p_dias, 30), 3650));
  v_resultado jsonb;
begin
  if auth.uid() is null or not coalesce(private.is_admin(), false) then
    raise exception 'Acesso administrativo obrigatório.';
  end if;

  select jsonb_build_object(
    'comissao_total', coalesce(sum(c.valor_comissao) filter (where c.status <> 'estornada'), 0),
    'pendente', coalesce(sum(c.valor_comissao) filter (where c.status = 'pendente'), 0),
    'liquidada', coalesce(sum(c.valor_comissao) filter (where c.status = 'liquidada'), 0),
    'estornada', coalesce(sum(c.valor_comissao) filter (where c.status = 'estornada'), 0),
    'pedidos_com_comissao', count(*) filter (where c.status <> 'estornada'),
    'periodo_dias', v_dias
  )
  into v_resultado
  from public.comissoes_pedidos c
  where c.created_at >= now() - make_interval(days => v_dias);

  return v_resultado;
end;
$$;

revoke all on function public.admin_comissoes_resumo(integer)
  from public, anon, authenticated, service_role;
grant execute on function public.admin_comissoes_resumo(integer)
  to authenticated;

-- 6. O restaurante visualiza o modelo efetivo: 5% por pedido ou 0% em plano pago.
create or replace function public.empresa_meu_plano()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_empresa public.empresas%rowtype;
  v_assinatura public.empresa_assinaturas%rowtype;
  v_plano public.planos_plataforma%rowtype;
  v_pago boolean := false;
  v_status text := 'comissao';
begin
  if auth.uid() is null then raise exception 'Autenticação obrigatória.'; end if;

  select e.* into v_empresa
  from public.empresas e
  where e.usuario_id = auth.uid()
  limit 1;
  if not found then raise exception 'Empresa não encontrada para esta conta.'; end if;

  select a.* into v_assinatura
  from public.empresa_assinaturas a
  where a.empresa_id = v_empresa.id
  limit 1;

  v_pago := private.empresa_plano_pago_ativo(v_empresa.id::text);

  if v_pago then
    select p.* into v_plano
    from public.planos_plataforma p
    where p.id = v_assinatura.plano_id;
    v_status := 'ativa';
  else
    select p.* into v_plano
    from public.planos_plataforma p
    where p.slug = 'por-comissao'
      and p.ativo = true
    limit 1;
    v_status := 'comissao';
  end if;

  if not found then raise exception 'Modelo comercial não configurado.'; end if;

  return jsonb_build_object(
    'empresa_id', v_empresa.id,
    'plano', jsonb_build_object(
      'id', v_plano.id, 'slug', v_plano.slug, 'nome', v_plano.nome, 'descricao', v_plano.descricao,
      'preco_mensal', v_plano.preco_mensal, 'moeda', v_plano.moeda, 'interno', v_plano.interno,
      'recursos', v_plano.recursos
    ),
    'assinatura', jsonb_build_object(
      'status', v_status,
      'inicio_em', case when v_pago then v_assinatura.inicio_em else null end,
      'trial_fim_em', case when v_pago then v_assinatura.trial_fim_em else null end,
      'periodo_inicio', case when v_pago then v_assinatura.periodo_inicio else null end,
      'periodo_fim', case when v_pago then v_assinatura.periodo_fim else null end
    ),
    'cobranca', jsonb_build_object(
      'modelo', case when v_pago then 'assinatura' else 'comissao' end,
      'comissao_percentual', case when v_pago then 0 else 5 end,
      'mensalidade', case when v_pago then v_plano.preco_mensal else 0 end
    ),
    'limites', jsonb_build_object(
      'unidades', v_plano.limite_unidades, 'produtos', v_plano.limite_produtos,
      'funcionarios', v_plano.limite_funcionarios, 'pedidos_mes', v_plano.limite_pedidos_mes
    ),
    'uso', jsonb_build_object(
      'unidades', private.empresa_uso_recurso(v_empresa.id::text, 'unidades'),
      'produtos', private.empresa_uso_recurso(v_empresa.id::text, 'produtos'),
      'funcionarios', private.empresa_uso_recurso(v_empresa.id::text, 'funcionarios'),
      'pedidos_mes', private.empresa_uso_recurso(v_empresa.id::text, 'pedidos_mes')
    )
  );
end;
$$;

revoke all on function public.empresa_meu_plano()
  from public, anon, authenticated, service_role;
grant execute on function public.empresa_meu_plano()
  to authenticated;

-- 7. Atribuir um plano mensal com status ativa representa confirmação manual
-- do pagamento pelo administrador. Trial e demais status permanecem em 5%.
create or replace function public.admin_assinatura_definir(
  p_empresa_id text,
  p_plano_id uuid,
  p_status text default 'ativa',
  p_trial_dias integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_empresa uuid;
  v_plano public.planos_plataforma%rowtype;
  v_assinatura public.empresa_assinaturas%rowtype;
  v_trial integer;
begin
  if auth.uid() is null or not coalesce(private.is_admin(), false) then
    raise exception 'Acesso administrativo obrigatório.';
  end if;
  if p_status not in ('trial', 'ativa', 'inadimplente', 'cancelada', 'expirada') then
    raise exception 'Status de assinatura inválido.';
  end if;

  select e.id into v_empresa
  from public.empresas e
  where e.id::text = p_empresa_id
  limit 1;
  if v_empresa is null then raise exception 'Empresa não encontrada.'; end if;

  select p.* into v_plano
  from public.planos_plataforma p
  where p.id = p_plano_id and p.ativo = true
  limit 1;
  if not found then raise exception 'Plano ativo não encontrado.'; end if;

  v_trial := greatest(0, least(365, coalesce(p_trial_dias, v_plano.trial_dias)));
  if p_status = 'trial' and v_trial = 0 then
    raise exception 'Informe uma duração de trial maior que zero.';
  end if;

  insert into public.empresa_assinaturas (
    empresa_id, plano_id, status, inicio_em, trial_fim_em,
    periodo_inicio, periodo_fim, cancelada_em, updated_at
  ) values (
    v_empresa, p_plano_id, p_status, now(),
    case when p_status = 'trial' then now() + make_interval(days => v_trial) else null end,
    case when p_status = 'ativa' and coalesce(v_plano.preco_mensal, 0) > 0 then now() else null end,
    case when p_status = 'ativa' and coalesce(v_plano.preco_mensal, 0) > 0 then now() + interval '1 month' else null end,
    case when p_status = 'cancelada' then now() else null end,
    now()
  )
  on conflict (empresa_id) do update set
    plano_id = excluded.plano_id,
    status = excluded.status,
    inicio_em = now(),
    trial_fim_em = excluded.trial_fim_em,
    periodo_inicio = excluded.periodo_inicio,
    periodo_fim = excluded.periodo_fim,
    cancelada_em = excluded.cancelada_em,
    updated_at = now()
  returning * into v_assinatura;

  return to_jsonb(v_assinatura);
end;
$$;

revoke all on function public.admin_assinatura_definir(text, uuid, text, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.admin_assinatura_definir(text, uuid, text, integer)
  to authenticated;

-- 8. O administrador vê claramente qual modelo está valendo para cada empresa.
create or replace function public.admin_assinaturas_listar()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_resultado jsonb;
begin
  if auth.uid() is null or not coalesce(private.is_admin(), false) then
    raise exception 'Acesso administrativo obrigatório.';
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'empresa_id', e.id,
      'empresa_nome', e.nome,
      'plano_id', p.id,
      'plano_nome', p.nome,
      'plano_slug', p.slug,
      'status', case
        when a.status = 'trial' and a.trial_fim_em <= now() then 'expirada'
        when a.status = 'ativa' and p.preco_mensal > 0 and a.periodo_fim is not null and a.periodo_fim < now() then 'expirada'
        else a.status
      end,
      'modelo_cobranca', case when private.empresa_plano_pago_ativo(e.id::text) then 'assinatura' else 'comissao' end,
      'comissao_percentual', case when private.empresa_plano_pago_ativo(e.id::text) then 0 else 5 end,
      'inicio_em', a.inicio_em,
      'trial_fim_em', a.trial_fim_em,
      'periodo_inicio', a.periodo_inicio,
      'periodo_fim', a.periodo_fim,
      'updated_at', a.updated_at
    ) order by e.nome
  ), '[]'::jsonb)
  into v_resultado
  from public.empresa_assinaturas a
  join public.empresas e on e.id = a.empresa_id
  join public.planos_plataforma p on p.id = a.plano_id;

  return v_resultado;
end;
$$;

revoke all on function public.admin_assinaturas_listar()
  from public, anon, authenticated, service_role;
grant execute on function public.admin_assinaturas_listar()
  to authenticated;

commit;
