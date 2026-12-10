-- =============================================================================
-- Tabelapp — instalação completa do banco (todas as migrações, em ordem).
-- Cole TUDO no SQL Editor do Supabase (projeto novo, vazio) e clique em Run.
-- Arquivo gerado por scripts/juntar-migracoes.sh — não edite à mão.
-- =============================================================================

-- >>>>>>>>>> 20260922000100_schema_inicial.sql
-- =============================================================================
-- Tabelapp — schema inicial (briefing do MVP, seção 7)
--
-- Convenções:
--   * Preço é sempre guardado em CENTAVOS (integer) para evitar erro de arredondamento.
--   * Nomes de tabelas/colunas em português, snake_case.
--   * CPF/CNPJ do COMPRADOR nunca é armazenado em lugar nenhum.
--   * Escritas de preço (cotacoes) só acontecem via funções RPC (migração 0200),
--     que aplicam as regras de cota, validade e antifraude. RLS está na 0300.
-- =============================================================================

create schema if not exists extensions;
create extension if not exists unaccent with schema extensions;
create extension if not exists pg_trgm with schema extensions;

-- -----------------------------------------------------------------------------
-- Tipos
-- -----------------------------------------------------------------------------
create type public.tipo_usuario as enum ('cpf', 'cnpj', 'admin');

create type public.fonte_cotacao as enum (
  'pdv_manual',      -- PDV digitou no app
  'pdv_excel',       -- PDV importou planilha
  'usuario_nf',      -- usuário comum lançou a partir de uma Nota Fiscal
  'usuario_encarte'  -- usuário comum fotografou um encarte (aprovado pelo Admin)
);

create type public.status_encarte as enum ('pendente', 'aprovado', 'rejeitado');

-- Toda alteração feita pelo PDV é registrada; só criar_item e aumentar_preco contam na cota.
create type public.tipo_operacao as enum (
  'criar_item', 'aumentar_preco', 'diminuir_preco', 'excluir_item', 'editar_dados'
);

create type public.origem_arte as enum ('propria', 'ia', 'encarte_pdv');
create type public.status_promocao as enum ('aguardando_pagamento', 'ativa', 'pausada', 'esgotada');
create type public.tipo_pagamento as enum ('pacote_operacoes', 'pacote_visualizacoes');
create type public.status_pagamento as enum ('pendente', 'pago', 'cancelado', 'expirado');

-- -----------------------------------------------------------------------------
-- Utilitários
-- -----------------------------------------------------------------------------

-- Texto normalizado para busca: minúsculo, sem acento, espaços colapsados.
-- "Feijão  PRETO" -> "feijao preto"
create function public.normalizar(texto text)
returns text
language sql
immutable
parallel safe
set search_path = ''
as $$
  select btrim(regexp_replace(
    lower(extensions.unaccent('extensions.unaccent'::regdictionary, coalesce(texto, ''))),
    '\s+', ' ', 'g'
  ))
$$;

-- Distância em km entre dois pontos (haversine). Suficiente para uma cidade; sem PostGIS.
create function public.distancia_km(lat1 double precision, lng1 double precision,
                                    lat2 double precision, lng2 double precision)
returns double precision
language sql
immutable
parallel safe
set search_path = ''
as $$
  select case
    when lat1 is null or lng1 is null or lat2 is null or lng2 is null then null
    else 6371.0 * 2 * asin(sqrt(
      power(sin(radians(lat2 - lat1) / 2), 2) +
      cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
    ))
  end
$$;

-- Mês de referência da cota, no fuso de Petrópolis.
create function public.competencia_atual()
returns date
language sql
stable
set search_path = ''
as $$
  select date_trunc('month', (now() at time zone 'America/Sao_Paulo'))::date
$$;

create function public.hoje()
returns date
language sql
stable
set search_path = ''
as $$
  select (now() at time zone 'America/Sao_Paulo')::date
$$;

create function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- usuarios — perfil ligado ao auth.users do Supabase (Google, e-mail, WhatsApp)
-- -----------------------------------------------------------------------------
create table public.usuarios (
  id          uuid primary key references auth.users (id) on delete cascade,
  tipo        public.tipo_usuario not null default 'cpf',
  nome        text check (nome is null or length(nome) <= 120),
  email       text,
  telefone    text,
  -- false até o usuário escolher CPF/CNPJ (ex.: primeiro login pelo Google).
  cadastro_completo boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create trigger usuarios_updated_at before update on public.usuarios
  for each row execute function public.set_updated_at();

-- Cria o perfil automaticamente quando alguém se cadastra no Supabase Auth.
-- O app pode mandar {"nome": "...", "tipo": "cpf"|"cnpj"} em raw_user_meta_data.
create function public.criar_perfil_usuario()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_tipo public.tipo_usuario := 'cpf';
begin
  if new.raw_user_meta_data ->> 'tipo' = 'cnpj' then
    v_tipo := 'cnpj';  -- nunca 'admin' por aqui
  end if;

  insert into public.usuarios (id, tipo, nome, email, telefone, cadastro_completo)
  values (
    new.id,
    v_tipo,
    coalesce(new.raw_user_meta_data ->> 'nome', new.raw_user_meta_data ->> 'full_name',
             new.raw_user_meta_data ->> 'name'),
    new.email,
    new.phone,
    coalesce(new.raw_user_meta_data ->> 'tipo', '') in ('cpf', 'cnpj')
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.criar_perfil_usuario();

-- -----------------------------------------------------------------------------
-- pdvs — o "CNPJ". Um PDV pode ter várias lojas.
-- -----------------------------------------------------------------------------
create table public.pdvs (
  id             uuid primary key default gen_random_uuid(),
  dono_id        uuid not null references public.usuarios (id) on delete cascade,
  cnpj           char(14) not null unique check (cnpj ~ '^[0-9]{14}$'),
  razao_social   text,
  nome_fantasia  text not null check (length(btrim(nome_fantasia)) between 1 and 120),
  site           text,
  -- true  = "modo rede": edita uma vez, replica para todas as lojas.
  -- false = "modo varejo": cada loja tem sua tabela; a cota conta por loja.
  modo_rede      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index pdvs_dono_idx on public.pdvs (dono_id);
create trigger pdvs_updated_at before update on public.pdvs
  for each row execute function public.set_updated_at();

create table public.lojas (
  id          uuid primary key default gen_random_uuid(),
  pdv_id      uuid not null references public.pdvs (id) on delete cascade,
  nome        text,                                  -- ex.: "Loja Centro" (opcional)
  endereco    text not null check (length(btrim(endereco)) > 0),
  bairro      text,
  cidade      text not null default 'Petrópolis',
  uf          char(2) not null default 'RJ',
  cep         text,
  telefone    text,                                  -- contato próprio de cada loja
  latitude    double precision check (latitude between -90 and 90),
  longitude   double precision check (longitude between -180 and 180),
  ativa       boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create index lojas_pdv_idx on public.lojas (pdv_id);
create trigger lojas_updated_at before update on public.lojas
  for each row execute function public.set_updated_at();

-- -----------------------------------------------------------------------------
-- encartes_pendentes — fila do Admin (só encartes de USUÁRIO COMUM)
-- -----------------------------------------------------------------------------
create table public.encartes_pendentes (
  id               uuid primary key default gen_random_uuid(),
  enviado_por      uuid references public.usuarios (id) on delete set null,
  foto_path        text not null,                    -- caminho no bucket "encartes"
  loja_id          uuid references public.lojas (id) on delete set null,
  pdv_nome         text,                             -- quando a loja não é cadastrada
  pdv_endereco     text,
  comentario       text check (comentario is null or length(comentario) <= 500),
  -- Validade das promoções impressa no encarte (o usuário informa; o Admin confirma ao aprovar).
  validade         date,
  status           public.status_encarte not null default 'pendente',
  revisado_por     uuid references public.usuarios (id) on delete set null,
  revisado_em      timestamptz,
  motivo_rejeicao  text,
  created_at       timestamptz not null default now(),
  constraint encarte_pdv_identificado
    check (loja_id is not null or length(btrim(coalesce(pdv_nome, ''))) > 0)
);

create index encartes_status_idx on public.encartes_pendentes (status, created_at);

-- -----------------------------------------------------------------------------
-- cotacoes — tabela central de preços
-- -----------------------------------------------------------------------------
create table public.cotacoes (
  id                  uuid primary key default gen_random_uuid(),
  -- PDV cadastrado -> loja_id. PDV não cadastrado -> nome/endereço em texto livre.
  loja_id             uuid references public.lojas (id) on delete cascade,
  pdv_nome_livre      text,
  pdv_endereco_livre  text,
  produto             text not null check (length(btrim(produto)) between 1 and 200),
  produto_busca       text generated always as (public.normalizar(produto)) stored,
  preco_centavos      integer not null check (preco_centavos > 0 and preco_centavos < 100000000),
  -- Todo preço tem validade: PDV até 30 dias, NF 1 dia, encarte a data impressa nele.
  validade            date not null,
  -- Texto livre do PDV ("cerveja gelada"). A regra de EXIBIÇÃO do campo OBS
  -- (NF / produto de encarte / Preço oficial) é lógica de apresentação, no app.
  obs                 text check (obs is null or length(obs) <= 140),
  fonte               public.fonte_cotacao not null,
  chave_acesso_nf     char(44) check (chave_acesso_nf ~ '^[0-9]{44}$'),
  enviado_por         uuid references public.usuarios (id) on delete set null,
  encarte_id          uuid references public.encartes_pendentes (id) on delete set null,
  lote_id             uuid,  -- agrupa itens enviados juntos (mesma NF, mesma planilha...)
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),

  constraint cotacoes_pdv_identificado
    check (loja_id is not null or length(btrim(coalesce(pdv_nome_livre, ''))) > 0),
  constraint cotacoes_fonte_pdv_tem_loja
    check (fonte not in ('pdv_manual', 'pdv_excel') or loja_id is not null),
  constraint cotacoes_chave_so_em_nf
    check (chave_acesso_nf is null or fonte = 'usuario_nf')
);

create index cotacoes_busca_trgm_idx on public.cotacoes
  using gin (produto_busca extensions.gin_trgm_ops);
create index cotacoes_loja_idx on public.cotacoes (loja_id);
create index cotacoes_recentes_idx on public.cotacoes (created_at desc);
create index cotacoes_chave_nf_idx on public.cotacoes (chave_acesso_nf) where chave_acesso_nf is not null;
-- Um único "preço oficial" por produto em cada loja (base do upsert do PDV).
create unique index cotacoes_preco_oficial_uidx on public.cotacoes (loja_id, produto_busca)
  where fonte in ('pdv_manual', 'pdv_excel');

create trigger cotacoes_updated_at before update on public.cotacoes
  for each row execute function public.set_updated_at();

-- -----------------------------------------------------------------------------
-- operacoes_log — controle da cota de 50 operações grátis/mês POR LOJA
-- (em modo rede, a rede inteira é uma cota só: loja_id = null)
-- -----------------------------------------------------------------------------
create table public.operacoes_log (
  id            bigint generated always as identity primary key,
  pdv_id        uuid not null references public.pdvs (id) on delete cascade,
  loja_id       uuid references public.lojas (id) on delete cascade,  -- null = modo rede
  produto       text not null,
  tipo          public.tipo_operacao not null,
  conta_na_cota boolean generated always as (tipo in ('criar_item', 'aumentar_preco')) stored,
  -- De onde saiu a operação: null = das 50 grátis do mês; senão, do pacote pago.
  pagamento_id  uuid,
  competencia   date not null default public.competencia_atual(),
  created_at    timestamptz not null default now()
);

create index operacoes_cota_idx on public.operacoes_log (pdv_id, loja_id, competencia) where conta_na_cota;
create index operacoes_pacote_idx on public.operacoes_log (pagamento_id) where pagamento_id is not null;

-- -----------------------------------------------------------------------------
-- listas de compra (CPF)
-- -----------------------------------------------------------------------------
create table public.listas_compra (
  id          uuid primary key default gen_random_uuid(),
  usuario_id  uuid not null references public.usuarios (id) on delete cascade,
  nome        text not null default 'Minha lista' check (length(nome) <= 80),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create index listas_usuario_idx on public.listas_compra (usuario_id);
create trigger listas_updated_at before update on public.listas_compra
  for each row execute function public.set_updated_at();

create table public.lista_itens (
  id          uuid primary key default gen_random_uuid(),
  lista_id    uuid not null references public.listas_compra (id) on delete cascade,
  produto     text not null check (length(btrim(produto)) between 1 and 200),
  quantidade  numeric(8, 3) not null default 1 check (quantidade > 0),
  marcado     boolean not null default false,
  created_at  timestamptz not null default now()
);

create index lista_itens_lista_idx on public.lista_itens (lista_id);

-- -----------------------------------------------------------------------------
-- promocoes (banner pago do PDV)
-- -----------------------------------------------------------------------------
create table public.promocoes (
  id                         uuid primary key default gen_random_uuid(),
  pdv_id                     uuid not null references public.pdvs (id) on delete cascade,
  loja_id                    uuid references public.lojas (id) on delete set null, -- centro do raio
  titulo                     text not null check (length(btrim(titulo)) between 1 and 80),
  descricao                  text check (descricao is null or length(descricao) <= 500),
  arte_path                  text,                  -- caminho no bucket "promocoes"
  origem_arte                public.origem_arte not null,
  raio_km                    numeric(5, 1) check (raio_km is null or (raio_km > 0 and raio_km <= 100)),
  palavras_chave             text[] not null default '{}',
  visualizacoes_contratadas  integer not null default 0 check (visualizacoes_contratadas >= 0),
  visualizacoes_exibidas     integer not null default 0 check (visualizacoes_exibidas >= 0),
  status                     public.status_promocao not null default 'aguardando_pagamento',
  created_at                 timestamptz not null default now(),
  updated_at                 timestamptz not null default now(),
  constraint promocao_exibidas_ate_contratadas
    check (visualizacoes_exibidas <= visualizacoes_contratadas)
);

create index promocoes_pdv_idx on public.promocoes (pdv_id);
create index promocoes_ativas_idx on public.promocoes (status) where status = 'ativa';
create trigger promocoes_updated_at before update on public.promocoes
  for each row execute function public.set_updated_at();

-- -----------------------------------------------------------------------------
-- pagamentos (Pix via Mercado Pago)
-- -----------------------------------------------------------------------------
create table public.pagamentos (
  id                     uuid primary key default gen_random_uuid(),
  usuario_id             uuid not null references public.usuarios (id) on delete cascade,
  pdv_id                 uuid not null references public.pdvs (id) on delete cascade,
  tipo                   public.tipo_pagamento not null,
  promocao_id            uuid references public.promocoes (id) on delete set null,
  -- Pacote de operações é de uma loja (modo varejo) ou da rede toda (null, modo rede).
  loja_id                uuid references public.lojas (id) on delete cascade,
  quantidade             integer not null check (quantidade > 0),   -- operações ou visualizações
  valor_centavos         integer not null check (valor_centavos > 0),
  valido_ate             timestamptz,                                 -- pacote de operações: pago_em + 30 dias
  status                 public.status_pagamento not null default 'pendente',
  provedor               text not null default 'mercado_pago',
  provedor_pagamento_id  text unique,
  pix_copia_e_cola       text,
  pago_em                timestamptz,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),

  constraint pagamento_promocao_obrigatoria
    check (tipo <> 'pacote_visualizacoes' or promocao_id is not null),
  constraint pagamento_loja_so_em_operacoes
    check (tipo = 'pacote_operacoes' or loja_id is null),
  -- Tabela de preços do briefing: +50 operações = R$10; 100/250/500 visualizações = R$10/25/50.
  constraint pagamento_pacote_valido check (
    (tipo = 'pacote_operacoes' and quantidade = 50 and valor_centavos = 1000)
    or (tipo = 'pacote_visualizacoes' and (quantidade, valor_centavos) in ((100, 1000), (250, 2500), (500, 5000)))
  )
);

create index pagamentos_pdv_idx on public.pagamentos (pdv_id, tipo, status);

alter table public.operacoes_log
  add constraint operacoes_pagamento_fk foreign key (pagamento_id)
  references public.pagamentos (id) on delete set null;
create trigger pagamentos_updated_at before update on public.pagamentos
  for each row execute function public.set_updated_at();

-- >>>>>>>>>> 20260922000200_funcoes.sql
-- =============================================================================
-- Tabelapp — regras de negócio no banco (funções RPC chamadas pelo app)
--
-- Erros de negócio são levantados com mensagens estáveis, em snake_case
-- (ex.: 'cota_excedida'), que o app traduz para texto amigável.
-- =============================================================================

-- Constantes do produto -------------------------------------------------------
create function public.cota_gratis_mensal() returns integer
language sql immutable as $$ select 50 $$;

create function public.operacoes_por_pacote() returns integer
language sql immutable as $$ select 50 $$;

create function public.validade_maxima_dias() returns integer
language sql immutable as $$ select 30 $$;

-- Pacote de +50 operações vale 30 dias a partir do pagamento.
create function public.validade_pacote_dias() returns integer
language sql immutable as $$ select 30 $$;

-- Preço vindo de Nota Fiscal vale 1 dia (data do envio + 1).
create function public.validade_nf_dias() returns integer
language sql immutable as $$ select 1 $$;

-- Helpers de permissão ---------------------------------------------------------
create function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.usuarios where id = auth.uid() and tipo = 'admin'
  )
$$;

create function public.eh_dono_pdv(p_pdv_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.pdvs where id = p_pdv_id and dono_id = auth.uid()
  )
$$;

-- =============================================================================
-- Cota de operações
--
-- Cada LOJA tem 50 operações grátis por mês (modo varejo). Em modo rede, a
-- rede inteira funciona como uma loja só: uma cota de 50, e cada alteração
-- replicada conta uma vez. Essa "carteira" é identificada por (pdv, loja_id),
-- com loja_id = null no modo rede.
--
-- Pacotes pagos (+50 por R$10) valem 30 dias a partir do pagamento e são da
-- mesma carteira (loja ou rede). O consumo usa primeiro as grátis do mês,
-- depois o pacote que vence antes.
-- =============================================================================

-- Resolve a carteira: modo rede -> null; varejo -> a loja (precisa ser do PDV e ativa).
create function public._carteira_cota(p_pdv public.pdvs, p_loja_id uuid)
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_pdv.modo_rede then
    return null;
  end if;
  if p_loja_id is null or not exists (
    select 1 from public.lojas where id = p_loja_id and pdv_id = p_pdv.id and ativa
  ) then
    raise exception 'loja_invalida';
  end if;
  return p_loja_id;
end;
$$;

-- Operações grátis já usadas no mês pela carteira.
create function public._gratis_usadas(p_pdv_id uuid, p_carteira uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.operacoes_log o
  where o.pdv_id = p_pdv_id and o.loja_id is not distinct from p_carteira
    and o.conta_na_cota and o.pagamento_id is null
    and o.competencia = public.competencia_atual()
$$;

-- Pacotes pagos ainda válidos da carteira, com o saldo de cada um.
create function public._pacotes_ativos(p_pdv_id uuid, p_carteira uuid)
returns table (pagamento_id uuid, valido_ate timestamptz, saldo integer)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.valido_ate,
         p.quantidade - (select count(*)::integer from public.operacoes_log o where o.pagamento_id = p.id)
  from public.pagamentos p
  where p.pdv_id = p_pdv_id and p.loja_id is not distinct from p_carteira
    and p.tipo = 'pacote_operacoes' and p.status = 'pago' and p.valido_ate > now()
    and p.quantidade > (select count(*) from public.operacoes_log o where o.pagamento_id = p.id)
  order by p.valido_ate, p.id
$$;

-- p_loja_id é ignorado em modo rede e obrigatório em modo varejo.
create function public.cota_status(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  loja_id           uuid,
  gratis            integer,
  gratis_usadas     integer,
  saldo_pacotes     integer,
  pacote_vence_em   timestamptz,
  restantes         integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_usadas    integer;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not (v_pdv.dono_id = auth.uid() or public.is_admin()) then
    raise exception 'sem_permissao';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);
  v_usadas := public._gratis_usadas(p_pdv_id, v_carteira);

  return query
  select v_carteira,
         public.cota_gratis_mensal(),
         v_usadas,
         coalesce(sum(a.saldo), 0)::integer,
         min(a.valido_ate),
         greatest(public.cota_gratis_mensal() - v_usadas, 0) + coalesce(sum(a.saldo), 0)::integer
  from public._pacotes_ativos(p_pdv_id, v_carteira) a;
end;
$$;

-- =============================================================================
-- PDV: salvar/importar preços
--
-- Mesma rotina para edição manual (1 item) e importação de planilha (N itens).
-- O produto (normalizado) é a chave dentro da loja: se já existe, atualiza.
--
-- Contagem de operações (regra do briefing):
--   * produto novo            -> criar_item      (conta 1)
--   * preço maior que o atual -> aumentar_preco  (conta 1)
--   * preço menor             -> diminuir_preco  (grátis)
--   * mesmo preço (só OBS/validade mudou) -> editar_dados (grátis)
--   * excluir                 -> excluir_item    (grátis, ver pdv_excluir_item)
-- Modo rede: o item é replicado para todas as lojas ativas e conta UMA vez.
-- Modo varejo: aplica só na loja informada e usa a cota daquela loja.
--
-- p_simular = true não grava nada: devolve o resumo e se cabe na cota — usado
-- pelo app para mostrar a tela de pagamento ANTES de concluir a importação.
-- =============================================================================
create function public.pdv_salvar_precos(
  p_pdv_id   uuid,
  p_loja_id  uuid,
  p_itens    jsonb,
  p_fonte    public.fonte_cotacao default 'pdv_manual',
  p_simular  boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv          public.pdvs%rowtype;
  v_lojas        uuid[];
  v_hoje         date := public.hoje();
  v_restantes    integer;
  v_resumo       record;
  v_faltam       integer;
  v_lote         uuid := gen_random_uuid();
  v_invalidos    jsonb;
  v_carteira     uuid;
  v_gratis       integer;
  v_pacote       uuid;
  v_op           record;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'fonte_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 2000 then
    raise exception 'itens_demais';
  end if;

  -- Trava o PDV: evita duas importações simultâneas furarem a cota.
  select * into v_pdv from public.pdvs where id = p_pdv_id for update;
  if not found or v_pdv.dono_id <> auth.uid() then
    raise exception 'sem_permissao';
  end if;

  if v_pdv.modo_rede then
    select array_agg(id order by created_at) into v_lojas
    from public.lojas where pdv_id = p_pdv_id and ativa;
  else
    select array_agg(id) into v_lojas
    from public.lojas where id = p_loja_id and pdv_id = p_pdv_id and ativa;
  end if;
  if v_lojas is null then
    raise exception 'loja_invalida';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);

  -- Itens de entrada, já normalizados.
  -- Tabelas temporárias de trabalho (somem no fim da transação).
  if to_regclass('pg_temp._itens') is null then
    create temp table _itens (
      ord bigint, produto text, norm text, preco integer, validade date, obs text
    ) on commit drop;
    create temp table _classif (norm text, tipo public.tipo_operacao) on commit drop;
  else
    truncate _itens, _classif;
  end if;

  insert into _itens
  select e.ord,
         btrim(e.item ->> 'produto'),
         public.normalizar(e.item ->> 'produto'),
         (e.item ->> 'preco_centavos')::integer,
         coalesce((e.item ->> 'validade')::date, v_hoje + public.validade_maxima_dias()),
         nullif(btrim(e.item ->> 'obs'), '')
  from jsonb_array_elements(p_itens) with ordinality as e(item, ord);

  -- Validação: devolve TODAS as linhas com problema de uma vez (útil p/ planilha).
  select jsonb_agg(jsonb_build_object('linha', ord, 'erro', erro) order by ord) into v_invalidos
  from (
    select ord,
      case
        when produto is null or norm = '' then 'produto_vazio'
        when length(produto) > 200 then 'produto_longo'
        when preco is null or preco <= 0 then 'preco_invalido'
        when preco >= 100000000 then 'preco_invalido'
        when validade < v_hoje then 'validade_passada'
        when validade > v_hoje + public.validade_maxima_dias() then 'validade_maior_que_30_dias'
        when length(obs) > 140 then 'obs_longa'
        when count(*) over (partition by norm) > 1 then 'produto_duplicado'
      end as erro
    from _itens
  ) v
  where erro is not null;

  if v_invalidos is not null then
    raise exception 'itens_invalidos' using detail = v_invalidos::text;
  end if;

  -- Classifica cada item contra o preço atual (maior preço entre as lojas-alvo).
  insert into _classif
  select i.norm,
         case
           when atual.preco is null then 'criar_item'
           when i.preco > atual.preco then 'aumentar_preco'
           when i.preco < atual.preco then 'diminuir_preco'
           else 'editar_dados'
         end::public.tipo_operacao
  from _itens i
  left join lateral (
    select max(c.preco_centavos) as preco
    from public.cotacoes c
    where c.loja_id = any (v_lojas)
      and c.produto_busca = i.norm
      and c.fonte in ('pdv_manual', 'pdv_excel')
  ) atual on true;

  select count(*) filter (where tipo = 'criar_item')                      as criados,
         count(*) filter (where tipo = 'aumentar_preco')                  as aumentados,
         count(*) filter (where tipo = 'diminuir_preco')                  as diminuidos,
         count(*) filter (where tipo = 'editar_dados')                    as inalterados,
         count(*) filter (where tipo in ('criar_item', 'aumentar_preco')) as operacoes
  into v_resumo
  from _classif;

  select c.restantes into v_restantes from public.cota_status(p_pdv_id, p_loja_id) c;
  v_faltam := greatest(v_resumo.operacoes - v_restantes, 0);

  if p_simular or v_faltam > 0 then
    if not p_simular then
      raise exception 'cota_excedida'
        using detail = jsonb_build_object(
          'operacoes', v_resumo.operacoes,
          'restantes', v_restantes,
          'pacotes_necessarios', ceil(v_faltam::numeric / public.operacoes_por_pacote())
        )::text;
    end if;
    return jsonb_build_object(
      'simulacao', true,
      'criados', v_resumo.criados,
      'aumentados', v_resumo.aumentados,
      'diminuidos', v_resumo.diminuidos,
      'inalterados', v_resumo.inalterados,
      'operacoes', v_resumo.operacoes,
      'restantes', v_restantes,
      'cabe_na_cota', v_faltam = 0,
      'pacotes_necessarios', ceil(v_faltam::numeric / public.operacoes_por_pacote())
    );
  end if;

  -- Grava: um registro por (item x loja-alvo).
  insert into public.cotacoes as c
    (loja_id, produto, preco_centavos, validade, obs, fonte, enviado_por, lote_id)
  select l.loja_id, i.produto, i.preco, i.validade, i.obs, p_fonte, auth.uid(), v_lote
  from _itens i
  cross join unnest(v_lojas) as l(loja_id)
  on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
  do update set
    produto        = excluded.produto,
    preco_centavos = excluded.preco_centavos,
    validade       = excluded.validade,
    obs            = excluded.obs,
    fonte          = excluded.fonte,
    enviado_por    = excluded.enviado_por,
    lote_id        = excluded.lote_id;

  -- Registra as operações, tirando primeiro das grátis do mês e depois do pacote
  -- que vence antes. O saldo já foi conferido acima, então sempre há de onde tirar.
  v_gratis := greatest(public.cota_gratis_mensal() - public._gratis_usadas(p_pdv_id, v_carteira), 0);
  for v_op in
    select i.produto, c.tipo, c.tipo in ('criar_item', 'aumentar_preco') as conta
    from _itens i join _classif c using (norm)
    order by i.ord
  loop
    v_pacote := null;
    if v_op.conta then
      if v_gratis > 0 then
        v_gratis := v_gratis - 1;
      else
        select a.pagamento_id into v_pacote from public._pacotes_ativos(p_pdv_id, v_carteira) a limit 1;
      end if;
    end if;
    insert into public.operacoes_log (pdv_id, loja_id, produto, tipo, pagamento_id)
    values (p_pdv_id, v_carteira, v_op.produto, v_op.tipo, v_pacote);
  end loop;

  return jsonb_build_object(
    'simulacao', false,
    'lote_id', v_lote,
    'criados', v_resumo.criados,
    'aumentados', v_resumo.aumentados,
    'diminuidos', v_resumo.diminuidos,
    'inalterados', v_resumo.inalterados,
    'operacoes', v_resumo.operacoes,
    'restantes', v_restantes - v_resumo.operacoes
  );
end;
$$;

-- Excluir é sempre grátis. Em modo rede, remove o produto de todas as lojas.
create function public.pdv_excluir_item(p_cotacao_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot   public.cotacoes%rowtype;
  v_pdv   public.pdvs%rowtype;
  v_n     integer;
begin
  select c.* into v_cot from public.cotacoes c where c.id = p_cotacao_id;
  if not found or v_cot.fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'item_nao_encontrado';
  end if;

  select p.* into v_pdv
  from public.pdvs p join public.lojas l on l.pdv_id = p.id
  where l.id = v_cot.loja_id;
  if v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;

  delete from public.cotacoes c
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.produto_busca = v_cot.produto_busca
    and (
      (v_pdv.modo_rede and c.loja_id in (select id from public.lojas where pdv_id = v_pdv.id))
      or (not v_pdv.modo_rede and c.loja_id = v_cot.loja_id)
    );
  get diagnostics v_n = row_count;

  insert into public.operacoes_log (pdv_id, loja_id, produto, tipo)
  values (v_pdv.id, case when v_pdv.modo_rede then null else v_cot.loja_id end,
          v_cot.produto, 'excluir_item');

  return v_n;
end;
$$;

-- =============================================================================
-- Busca de preços (tela principal do CPF)
--
-- Sem termo: últimos preços lançados (a tela nunca fica vazia).
-- Com termo: todas as palavras precisam aparecer no nome do produto,
-- sem diferenciar acento/maiúscula ("feijao preto" acha "Feijão Preto 1kg").
-- Ordenação e destaque do mais barato são feitos no app.
-- =============================================================================
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, c.pdv_nome_livre),
         l.nome,
         coalesce(
           concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           c.pdv_endereco_livre
         ),
         l.telefone,
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at
  from public.cotacoes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  cross join termo
  cross join palavras
  where (l.id is null or l.ativa)
    and c.validade >= public.hoje()
    and (
      termo.t is null
      or not exists (
        select 1 from unnest(palavras.ps) w
        where strpos(c.produto_busca, w) = 0
      )
    )
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

-- =============================================================================
-- Usuário comum: Nota Fiscal (manual no V1)
-- Uma NF -> vários produtos, enviados de uma vez após a tela de confirmação.
-- Preço de NF vale 1 dia (data do envio + 1).
-- CPF do comprador NUNCA é pedido nem armazenado.
-- =============================================================================
create function public.enviar_nota_fiscal(
  p_chave_acesso  text,
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_itens         jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chave  text := nullif(regexp_replace(coalesce(p_chave_acesso, ''), '\D', '', 'g'), '');
  v_lote   uuid := gen_random_uuid();
  v_n      integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if v_chave is not null and length(v_chave) <> 44 then
    raise exception 'chave_acesso_invalida';
  end if;
  if v_chave is not null and exists (select 1 from public.cotacoes where chave_acesso_nf = v_chave) then
    raise exception 'nf_ja_enviada';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 500 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) = 0
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade,
     fonte, chave_acesso_nf, enviado_por, lote_id)
  select p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         public.hoje() + public.validade_nf_dias(),
         'usuario_nf',
         v_chave,
         auth.uid(),
         v_lote
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  return jsonb_build_object('lote_id', v_lote, 'itens', v_n);
end;
$$;

-- =============================================================================
-- Admin: fila de encartes de usuários
-- =============================================================================
create function public.aprovar_encarte(
  p_encarte_id  uuid,
  p_itens       jsonb,          -- [{produto, preco_centavos, validade?}] montado pelo Admin
  p_validade    date default null  -- validade impressa no encarte (vale para itens sem validade própria)
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_enc  public.encartes_pendentes%rowtype;
  v_n    integer;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;

  select * into v_enc from public.encartes_pendentes where id = p_encarte_id for update;
  if not found then
    raise exception 'encarte_nao_encontrado';
  end if;
  if v_enc.status <> 'pendente' then
    raise exception 'encarte_ja_revisado';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  -- Cada preço usa a validade informada no encarte: a do item, a informada pelo
  -- Admin na aprovação ou a que o usuário digitou ao enviar, nessa ordem.
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where coalesce((e ->> 'validade')::date, p_validade, v_enc.validade) is null
  ) then
    raise exception 'validade_obrigatoria';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where coalesce((e ->> 'validade')::date, p_validade, v_enc.validade) < public.hoje()
  ) then
    raise exception 'validade_passada';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade,
     fonte, enviado_por, encarte_id, lote_id)
  select v_enc.loja_id,
         case when v_enc.loja_id is null then v_enc.pdv_nome end,
         case when v_enc.loja_id is null then v_enc.pdv_endereco end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         coalesce((e ->> 'validade')::date, p_validade, v_enc.validade),
         'usuario_encarte',
         v_enc.enviado_por,
         v_enc.id,
         v_enc.id
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  update public.encartes_pendentes
     set status = 'aprovado', revisado_por = auth.uid(), revisado_em = now()
   where id = p_encarte_id;

  return v_n;
end;
$$;

create function public.rejeitar_encarte(p_encarte_id uuid, p_motivo text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;

  update public.encartes_pendentes
     set status = 'rejeitado', revisado_por = auth.uid(), revisado_em = now(),
         motivo_rejeicao = nullif(btrim(p_motivo), '')
   where id = p_encarte_id and status = 'pendente';

  if not found then
    raise exception 'encarte_nao_encontrado';
  end if;
end;
$$;

-- =============================================================================
-- Promoções: banners exibidos na busca
-- Segmentação do MVP: raio (a partir da loja) e/ou palavra-chave do termo buscado.
-- =============================================================================
create function public.promocoes_para_busca(
  p_termo  text default null,
  p_lat    double precision default null,
  p_lng    double precision default null,
  p_limite integer default 3
)
returns table (
  id          uuid,
  pdv_id      uuid,
  pdv_nome    text,
  titulo      text,
  descricao   text,
  arte_path   text,
  distancia_km double precision
)
language sql
stable
security invoker
set search_path = ''
as $$
  select pr.id, pr.pdv_id, p.nome_fantasia, pr.titulo, pr.descricao, pr.arte_path,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude)
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  left join public.lojas l on l.id = pr.loja_id
  where pr.status = 'ativa'
    and pr.visualizacoes_exibidas < pr.visualizacoes_contratadas
    and (
      pr.raio_km is null
      or public.distancia_km(p_lat, p_lng, l.latitude, l.longitude) <= pr.raio_km
    )
    and (
      cardinality(pr.palavras_chave) = 0
      or exists (
        select 1 from unnest(pr.palavras_chave) k
        where strpos(public.normalizar(p_termo), public.normalizar(k)) > 0
      )
    )
  order by random()
  limit least(greatest(coalesce(p_limite, 3), 1), 10)
$$;

create function public.registrar_visualizacao_promocao(p_promocao_id uuid)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.promocoes
     set visualizacoes_exibidas = visualizacoes_exibidas + 1,
         status = case when visualizacoes_exibidas + 1 >= visualizacoes_contratadas
                       then 'esgotada'::public.status_promocao else status end
   where id = p_promocao_id
     and status = 'ativa'
     and visualizacoes_exibidas < visualizacoes_contratadas
$$;

-- =============================================================================
-- Pagamentos: confirmação chamada pelo webhook do Mercado Pago (Edge Function,
-- com service_role). Nunca exposta ao app.
-- =============================================================================
create function public.confirmar_pagamento(p_pagamento_id uuid, p_provedor_pagamento_id text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pag public.pagamentos%rowtype;
begin
  update public.pagamentos
     set status = 'pago', pago_em = now(),
         valido_ate = case when tipo = 'pacote_operacoes'
                           then now() + make_interval(days => public.validade_pacote_dias()) end,
         provedor_pagamento_id = coalesce(p_provedor_pagamento_id, provedor_pagamento_id)
   where id = p_pagamento_id and status = 'pendente'
  returning * into v_pag;

  if not found then
    return;  -- idempotente: webhook pode chegar mais de uma vez
  end if;

  if v_pag.tipo = 'pacote_visualizacoes' then
    update public.promocoes
       set visualizacoes_contratadas = visualizacoes_contratadas + v_pag.quantidade,
           status = case when status in ('aguardando_pagamento', 'esgotada')
                         then 'ativa'::public.status_promocao else status end
     where id = v_pag.promocao_id;
  end if;
  -- pacote_operacoes: nada a fazer, cota_status() já soma os pacotes válidos.
end;
$$;

-- >>>>>>>>>> 20260922000300_seguranca_rls.sql
-- =============================================================================
-- Tabelapp — permissões (Row Level Security)
--
-- Princípios:
--   * Nada é acessível sem login (role "anon" não lê nem escreve nada).
--   * Preços (cotacoes) são públicos para quem está logado, mas só são
--     gravados pelas funções RPC (que aplicam cota, validade, antifraude).
--   * Cada um só vê o que é seu (listas, pagamentos, encartes enviados).
--   * O Admin vê a fila de encartes e pode moderar preços.
-- =============================================================================

alter table public.usuarios            enable row level security;
alter table public.pdvs                enable row level security;
alter table public.lojas               enable row level security;
alter table public.encartes_pendentes  enable row level security;
alter table public.cotacoes            enable row level security;
alter table public.operacoes_log       enable row level security;
alter table public.listas_compra       enable row level security;
alter table public.lista_itens         enable row level security;
alter table public.promocoes           enable row level security;
alter table public.pagamentos          enable row level security;

-- Sem acesso anônimo a nada.
revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;

-- usuarios --------------------------------------------------------------------
create policy usuarios_select on public.usuarios for select to authenticated
  using (id = auth.uid() or public.is_admin());

-- Pode trocar entre cpf/cnpj e editar nome/telefone; nunca se promover a admin.
create policy usuarios_update on public.usuarios for update to authenticated
  using (id = auth.uid())
  with check (id = auth.uid() and (tipo <> 'admin' or public.is_admin()));

revoke insert, delete on public.usuarios from authenticated;  -- criado pelo trigger do Auth
revoke update on public.usuarios from authenticated;
grant update (tipo, nome, telefone, cadastro_completo) on public.usuarios to authenticated;

-- pdvs (dados públicos da empresa) --------------------------------------------
create policy pdvs_select on public.pdvs for select to authenticated using (true);
create policy pdvs_insert on public.pdvs for insert to authenticated
  with check (dono_id = auth.uid());
create policy pdvs_update on public.pdvs for update to authenticated
  using (dono_id = auth.uid()) with check (dono_id = auth.uid());
create policy pdvs_delete on public.pdvs for delete to authenticated
  using (dono_id = auth.uid());

-- lojas -----------------------------------------------------------------------
create policy lojas_select on public.lojas for select to authenticated using (true);
create policy lojas_insert on public.lojas for insert to authenticated
  with check (public.eh_dono_pdv(pdv_id));
create policy lojas_update on public.lojas for update to authenticated
  using (public.eh_dono_pdv(pdv_id)) with check (public.eh_dono_pdv(pdv_id));
create policy lojas_delete on public.lojas for delete to authenticated
  using (public.eh_dono_pdv(pdv_id));

-- cotacoes --------------------------------------------------------------------
create policy cotacoes_select on public.cotacoes for select to authenticated using (true);
-- Moderação: o Admin pode remover qualquer preço.
create policy cotacoes_delete_admin on public.cotacoes for delete to authenticated
  using (public.is_admin());
revoke insert, update on public.cotacoes from authenticated;

-- operacoes_log ---------------------------------------------------------------
create policy operacoes_select on public.operacoes_log for select to authenticated
  using (public.eh_dono_pdv(pdv_id) or public.is_admin());
revoke insert, update, delete on public.operacoes_log from authenticated;

-- encartes_pendentes ----------------------------------------------------------
create policy encartes_select on public.encartes_pendentes for select to authenticated
  using (enviado_por = auth.uid() or public.is_admin());
create policy encartes_insert on public.encartes_pendentes for insert to authenticated
  with check (
    enviado_por = auth.uid()
    and status = 'pendente'
    and revisado_por is null and revisado_em is null and motivo_rejeicao is null
  );
revoke update, delete on public.encartes_pendentes from authenticated;  -- via aprovar/rejeitar

-- listas de compra ------------------------------------------------------------
create policy listas_dono on public.listas_compra for all to authenticated
  using (usuario_id = auth.uid()) with check (usuario_id = auth.uid());

create policy lista_itens_dono on public.lista_itens for all to authenticated
  using (exists (select 1 from public.listas_compra l
                 where l.id = lista_id and l.usuario_id = auth.uid()))
  with check (exists (select 1 from public.listas_compra l
                      where l.id = lista_id and l.usuario_id = auth.uid()));

-- promocoes -------------------------------------------------------------------
create policy promocoes_select on public.promocoes for select to authenticated
  using (status = 'ativa' or public.eh_dono_pdv(pdv_id) or public.is_admin());
create policy promocoes_insert on public.promocoes for insert to authenticated
  with check (
    public.eh_dono_pdv(pdv_id)
    and status = 'aguardando_pagamento'
    and visualizacoes_contratadas = 0
    and visualizacoes_exibidas = 0
  );
create policy promocoes_update on public.promocoes for update to authenticated
  using (public.eh_dono_pdv(pdv_id)) with check (public.eh_dono_pdv(pdv_id));
create policy promocoes_delete on public.promocoes for delete to authenticated
  using (public.eh_dono_pdv(pdv_id));

-- Contadores e status só mudam por pagamento/visualização (funções).
revoke update on public.promocoes from authenticated;
grant update (loja_id, titulo, descricao, arte_path, origem_arte, raio_km, palavras_chave)
  on public.promocoes to authenticated;

-- pagamentos (gravados só pela Edge Function do Mercado Pago, com service_role)
create policy pagamentos_select on public.pagamentos for select to authenticated
  using (usuario_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.pagamentos from authenticated;

-- =============================================================================
-- Funções: por padrão o Postgres deixa qualquer um executar. Fechamos tudo e
-- liberamos só o que o app chama.
-- =============================================================================
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on all functions in schema public to service_role;

grant execute on function
  public.normalizar(text),
  public.distancia_km(double precision, double precision, double precision, double precision),
  public.competencia_atual(),
  public.hoje(),
  public.cota_gratis_mensal(),
  public.operacoes_por_pacote(),
  public.validade_maxima_dias(),
  public.validade_pacote_dias(),
  public.validade_nf_dias(),
  public.is_admin(),
  public.eh_dono_pdv(uuid),
  public.cota_status(uuid, uuid),
  public.pdv_salvar_precos(uuid, uuid, jsonb, public.fonte_cotacao, boolean),
  public.pdv_excluir_item(uuid),
  public.buscar_cotacoes(text, double precision, double precision, integer),
  public.enviar_nota_fiscal(text, uuid, text, text, jsonb),
  public.aprovar_encarte(uuid, jsonb, date),
  public.rejeitar_encarte(uuid, text),
  public.promocoes_para_busca(text, double precision, double precision, integer),
  public.registrar_visualizacao_promocao(uuid)
to authenticated;

-- confirmar_pagamento fica só com service_role (webhook do Mercado Pago).

-- >>>>>>>>>> 20260922000400_storage.sql
-- =============================================================================
-- Tabelapp — arquivos (Supabase Storage)
--
--   encartes/<usuario_id>/<arquivo>  foto do encarte enviada por usuário comum.
--                                    Privado: só quem enviou e o Admin veem.
--   promocoes/<pdv_id>/<arquivo>     arte do banner (própria, IA ou encarte do PDV).
--                                    Público para leitura; só o dono do PDV grava.
--
-- Protegido por "if exists" para o schema rodar também num Postgres puro
-- (testes locais em scripts/testar-banco.sh), onde não há schema storage.
-- =============================================================================
do $$
begin
  if not exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    raise notice 'schema storage ausente — pulando buckets (ambiente de teste local)';
    return;
  end if;

  insert into storage.buckets (id, name, public)
  values ('encartes', 'encartes', false), ('promocoes', 'promocoes', true)
  on conflict (id) do nothing;

  execute $p$
    create policy encartes_upload on storage.objects for insert to authenticated
      with check (bucket_id = 'encartes' and (storage.foldername(name))[1] = auth.uid()::text)
  $p$;
  execute $p$
    create policy encartes_leitura on storage.objects for select to authenticated
      using (bucket_id = 'encartes'
             and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()))
  $p$;

  execute $p$
    create policy promocoes_escrita on storage.objects for all to authenticated
      using (bucket_id = 'promocoes'
             and public.eh_dono_pdv(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                         then ((storage.foldername(name))[1])::uuid end))
      with check (bucket_id = 'promocoes'
             and public.eh_dono_pdv(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                         then ((storage.foldername(name))[1])::uuid end))
  $p$;
end;
$$;

-- >>>>>>>>>> 20260923000500_nf_qrcode.sql
-- =============================================================================
-- Envio de NF pelo QR Code
--
-- A chave de acesso traz o CNPJ do emitente (posições 7 a 20). Com ele o app
-- descobre se a nota é de um PDV cadastrado e liga os preços à loja certa
-- (aparece em negrito/clicável na busca, com endereço e telefone da loja).
-- =============================================================================

-- Lojas ativas do PDV com esse CNPJ (0, 1 ou várias — rede com várias lojas).
create function public.lojas_do_cnpj(p_cnpj text)
returns table (
  loja_id    uuid,
  pdv_nome   text,
  loja_nome  text,
  endereco   text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, p.nome_fantasia, l.nome,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
  from public.pdvs p
  join public.lojas l on l.pdv_id = p.id and l.ativa
  where p.cnpj = regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g')
  order by l.nome nulls first, l.endereco
$$;

grant execute on function public.lojas_do_cnpj(text) to authenticated;

-- Antifraude simples: se a nota tem chave E foi ligada a uma loja cadastrada,
-- o CNPJ da chave precisa ser o do PDV dessa loja.
create function public._nf_confere_loja()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.fonte = 'usuario_nf' and new.chave_acesso_nf is not null and new.loja_id is not null
     and not exists (
       select 1 from public.lojas l join public.pdvs p on p.id = l.pdv_id
       where l.id = new.loja_id and p.cnpj = substring(new.chave_acesso_nf from 7 for 14)
     ) then
    raise exception 'loja_nao_confere';
  end if;
  return new;
end;
$$;

create trigger cotacoes_nf_confere_loja
  before insert on public.cotacoes
  for each row execute function public._nf_confere_loja();

-- >>>>>>>>>> 20260923000600_nf_data_validade.sql
-- =============================================================================
-- NF: data da compra e validade de 7 dias (decisão do fundador)
--
-- O preço de uma NF é o preço praticado NAQUELE dia (vale até a meia-noite
-- da data da nota). Na busca aparece "Preço praticado dia dd/mm/aaaa" e o
-- preço continua visível por 7 dias a partir da data da nota.
-- =============================================================================

alter table public.cotacoes add column data_nf date;

update public.cotacoes set data_nf = created_at::date
 where fonte = 'usuario_nf' and data_nf is null;

alter table public.cotacoes
  add constraint cotacoes_data_nf_so_em_nf check (
    (fonte = 'usuario_nf' and data_nf is not null) or (fonte <> 'usuario_nf' and data_nf is null)
  );

create or replace function public.validade_nf_dias() returns integer
language sql immutable as $$ select 7 $$;

-- Retorno ganha a coluna data_nf: precisa recriar.
drop function public.buscar_cotacoes(text, double precision, double precision, integer);

create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, c.pdv_nome_livre),
         l.nome,
         coalesce(
           concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           c.pdv_endereco_livre
         ),
         l.telefone,
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf
  from public.cotacoes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  cross join termo
  cross join palavras
  where (l.id is null or l.ativa)
    and c.validade >= public.hoje()
    and (
      termo.t is null
      or not exists (
        select 1 from unnest(palavras.ps) w
        where strpos(c.produto_busca, w) = 0
      )
    )
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;


grant execute on function public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated;

-- Novo parâmetro p_data_nf: precisa recriar.
drop function public.enviar_nota_fiscal(text, uuid, text, text, jsonb);

-- Uma NF -> vários produtos, enviados de uma vez após a tela de confirmação.
-- CPF do comprador NUNCA é pedido nem armazenado.
create function public.enviar_nota_fiscal(
  p_chave_acesso  text,
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_itens         jsonb,
  p_data_nf       date default null   -- data da compra (emissão da NF); padrão: hoje
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chave  text := nullif(regexp_replace(coalesce(p_chave_acesso, ''), '\D', '', 'g'), '');
  v_lote   uuid := gen_random_uuid();
  v_n      integer;
  v_data   date := coalesce(p_data_nf, public.hoje());
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if v_chave is not null and length(v_chave) <> 44 then
    raise exception 'chave_acesso_invalida';
  end if;
  if v_data > public.hoje() then
    raise exception 'data_nf_futura';
  end if;
  -- Nota mais velha que a validade já nasceria fora da busca.
  if v_data < public.hoje() - public.validade_nf_dias() then
    raise exception 'nf_antiga';
  end if;
  -- A chave traz ano/mês de emissão (AAMM, posições 3 a 6).
  if v_chave is not null and substring(v_chave from 3 for 4) <> to_char(v_data, 'YYMM') then
    raise exception 'data_nao_confere';
  end if;
  if v_chave is not null and exists (select 1 from public.cotacoes where chave_acesso_nf = v_chave) then
    raise exception 'nf_ja_enviada';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 500 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) = 0
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade, data_nf,
     fonte, chave_acesso_nf, enviado_por, lote_id)
  select p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         v_data + public.validade_nf_dias(),
         v_data,
         'usuario_nf',
         v_chave,
         auth.uid(),
         v_lote
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  return jsonb_build_object('lote_id', v_lote, 'itens', v_n);
end;
$$;


revoke execute on function public.enviar_nota_fiscal(text, uuid, text, text, jsonb, date) from public, anon;
grant execute on function public.enviar_nota_fiscal(text, uuid, text, text, jsonb, date) to authenticated;

-- >>>>>>>>>> 20260923000700_enviar_encarte.sql
-- =============================================================================
-- Envio de encarte pelo usuário comum (briefing, seções 4 e 6)
--
-- O usuário fotografa o encarte (até 5 fotos, ex.: frente e verso), diz de qual
-- estabelecimento é e, se o encarte mostrar, até quando valem as ofertas.
-- Vai para a fila do Admin (encartes_pendentes); não vira preço até ser aprovado.
-- =============================================================================

alter table public.encartes_pendentes
  add column fotos text[] not null default '{}';

update public.encartes_pendentes set fotos = array[foto_path] where cardinality(fotos) = 0;

-- Quem grava só foto_path (versão anterior) continua funcionando: vira a única foto.
create function public._encarte_fotos_padrao()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if cardinality(new.fotos) = 0 then
    new.fotos := array[new.foto_path];
  end if;
  return new;
end;
$$;

create trigger encartes_fotos_padrao
  before insert on public.encartes_pendentes
  for each row execute function public._encarte_fotos_padrao();

alter table public.encartes_pendentes
  add constraint encartes_fotos_qtd check (cardinality(fotos) between 1 and 5);

create function public.limite_encartes_por_dia() returns integer
language sql immutable as $$ select 10 $$;

create function public.enviar_encarte(
  p_fotos         text[],
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_validade      date default null,   -- "válido até", se o encarte mostrar
  p_comentario    text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fotos is null or cardinality(p_fotos) = 0 then
    raise exception 'foto_obrigatoria';
  end if;
  if cardinality(p_fotos) > 5 then
    raise exception 'fotos_demais';
  end if;
  -- As fotos precisam estar na pasta do próprio usuário no bucket "encartes".
  if exists (select 1 from unnest(p_fotos) f where f not like auth.uid()::text || '/%') then
    raise exception 'foto_invalida';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_validade is not null and p_validade < public.hoje() then
    raise exception 'validade_passada';
  end if;
  if (select count(*) from public.encartes_pendentes
      where enviado_por = auth.uid() and created_at > now() - interval '1 day')
     >= public.limite_encartes_por_dia() then
    raise exception 'limite_encartes';
  end if;

  insert into public.encartes_pendentes
    (enviado_por, foto_path, fotos, loja_id, pdv_nome, pdv_endereco, validade, comentario)
  values
    (auth.uid(), p_fotos[1], p_fotos, p_loja_id,
     case when p_loja_id is null then btrim(p_pdv_nome) end,
     case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
     p_validade, nullif(btrim(p_comentario), ''))
  returning id into v_id;

  return v_id;
end;
$$;

-- Estabelecimentos cadastrados, para o usuário escolher de qual é o encarte.
create function public.buscar_lojas(p_termo text, p_limite integer default 10)
returns table (
  loja_id    uuid,
  pdv_nome   text,
  loja_nome  text,
  endereco   text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, p.nome_fantasia, l.nome,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
  from public.lojas l
  join public.pdvs p on p.id = l.pdv_id
  where l.ativa
    and length(public.normalizar(p_termo)) >= 2
    and strpos(public.normalizar(p.nome_fantasia || ' ' || coalesce(l.nome, '') || ' ' || coalesce(l.bairro, '')),
               public.normalizar(p_termo)) > 0
  order by p.nome_fantasia, l.nome nulls first
  limit least(greatest(coalesce(p_limite, 10), 1), 30)
$$;

-- "Meus encartes": o que o usuário enviou e em que pé está.
create function public.meus_encartes(p_limite integer default 20)
returns table (
  id               uuid,
  pdv_nome         text,
  status           public.status_encarte,
  validade         date,
  motivo_rejeicao  text,
  created_at       timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  select e.id,
         coalesce(concat_ws(' — ', p.nome_fantasia, l.nome), e.pdv_nome),
         e.status, e.validade, e.motivo_rejeicao, e.created_at
  from public.encartes_pendentes e
  left join public.lojas l on l.id = e.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  where e.enviado_por = auth.uid()
  order by e.created_at desc
  limit least(greatest(coalesce(p_limite, 20), 1), 100)
$$;

revoke execute on function public.meus_encartes(integer) from public, anon;
grant execute on function public.meus_encartes(integer) to authenticated, service_role;

revoke execute on function public.enviar_encarte(text[], uuid, text, text, date, text) from public, anon;
revoke execute on function public.buscar_lojas(text, integer) from public, anon;
revoke execute on function public.limite_encartes_por_dia() from public, anon;
grant execute on function public.enviar_encarte(text[], uuid, text, text, date, text) to authenticated, service_role;
grant execute on function public.buscar_lojas(text, integer) to authenticated, service_role;
grant execute on function public.limite_encartes_por_dia() to authenticated, service_role;

-- Fotos de encarte: até 5 MB, só imagem.
do $$
begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    update storage.buckets
       set file_size_limit = 5242880,
           allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp']
     where id = 'encartes';
  end if;
end;
$$;

-- >>>>>>>>>> 20260923000800_publicar_encarte.sql
-- =============================================================================
-- Encarte publicado direto pelo usuário (decisão do fundador — sem fila do Admin)
--
-- O app lê as fotos do encarte no próprio celular (OCR), mostra ao usuário os
-- produtos e preços encontrados e, com a confirmação dele, os preços vão direto
-- para a busca (fonte usuario_encarte), valendo até a data impressa no encarte.
-- As fotos continuam guardadas no bucket privado "encartes" para auditoria, e o
-- encarte fica registrado em encartes_pendentes já com status 'aprovado'.
-- =============================================================================

create function public.publicar_encarte(
  p_fotos         text[],
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_validade      date,    -- "válido até" impresso no encarte (obrigatório)
  p_itens         jsonb    -- [{produto, preco_centavos}] lidos das fotos e confirmados pelo usuário
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id  uuid;
  v_n   integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fotos is null or cardinality(p_fotos) = 0 then
    raise exception 'foto_obrigatoria';
  end if;
  if cardinality(p_fotos) > 5 then
    raise exception 'fotos_demais';
  end if;
  -- As fotos precisam estar na pasta do próprio usuário no bucket "encartes".
  if exists (select 1 from unnest(p_fotos) f where f not like auth.uid()::text || '/%') then
    raise exception 'foto_invalida';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_validade is null then
    raise exception 'validade_obrigatoria';
  end if;
  if p_validade < public.hoje() then
    raise exception 'validade_passada';
  end if;
  if p_validade > public.hoje() + public.validade_maxima_dias() then
    raise exception 'validade_longa';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 200 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) not between 2 and 200
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;
  if (select count(*) from public.encartes_pendentes
      where enviado_por = auth.uid() and created_at > now() - interval '1 day')
     >= public.limite_encartes_por_dia() then
    raise exception 'limite_encartes';
  end if;

  insert into public.encartes_pendentes
    (enviado_por, foto_path, fotos, loja_id, pdv_nome, pdv_endereco, validade, status, revisado_em)
  values
    (auth.uid(), p_fotos[1], p_fotos, p_loja_id,
     case when p_loja_id is null then btrim(p_pdv_nome) end,
     case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
     p_validade, 'aprovado', now())
  returning id into v_id;

  -- O mesmo produto lido duas vezes (ex.: em duas fotos) entra uma vez só.
  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade,
     fonte, enviado_por, encarte_id, lote_id)
  select distinct on (public.normalizar(btrim(e ->> 'produto')))
         p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         p_validade,
         'usuario_encarte',
         auth.uid(),
         v_id,
         v_id
  from jsonb_array_elements(p_itens) with ordinality as t(e, ordem)
  order by public.normalizar(btrim(e ->> 'produto')), ordem;
  get diagnostics v_n = row_count;

  return v_n;
end;
$$;

revoke execute on function public.publicar_encarte(text[], uuid, text, text, date, jsonb) from public, anon;
grant execute on function public.publicar_encarte(text[], uuid, text, text, date, jsonb) to authenticated, service_role;

-- A fila do Admin para encartes de usuário deixa de existir no app.
drop function public.enviar_encarte(text[], uuid, text, text, date, text);

-- "Meus encartes" agora diz quantos preços cada encarte publicou.
drop function public.meus_encartes(integer);

create function public.meus_encartes(p_limite integer default 20)
returns table (
  id               uuid,
  pdv_nome         text,
  status           public.status_encarte,
  validade         date,
  motivo_rejeicao  text,
  created_at       timestamptz,
  itens            integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  select e.id,
         coalesce(concat_ws(' — ', p.nome_fantasia, l.nome), e.pdv_nome),
         e.status, e.validade, e.motivo_rejeicao, e.created_at,
         (select count(*)::integer from public.cotacoes c where c.encarte_id = e.id)
  from public.encartes_pendentes e
  left join public.lojas l on l.id = e.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  where e.enviado_por = auth.uid()
  order by e.created_at desc
  limit least(greatest(coalesce(p_limite, 20), 1), 100)
$$;

revoke execute on function public.meus_encartes(integer) from public, anon;
grant execute on function public.meus_encartes(integer) to authenticated, service_role;

-- >>>>>>>>>> 20260924000900_encarte_suspenso.sql
-- =============================================================================
-- Envio de encarte por usuário: SUSPENSO (decisão do fundador)
--
-- A leitura automática das fotos deixava o envio vulnerável (preço errado ou
-- inventado indo direto para a busca). A aba saiu do app e a função deixa de
-- ser chamável pelo app/API. A função e os dados continuam no banco para
-- quando o envio de encarte voltar.
-- =============================================================================

revoke execute on function public.publicar_encarte(text[], uuid, text, text, date, jsonb) from authenticated;

-- >>>>>>>>>> 20260924001000_pdv_verificacao.sql
-- =============================================================================
-- Cadastro do PDV com comprovação pelo alvará (decisão do fundador)
--
-- Para evitar que alguém cadastre uma empresa que não é dele:
--   1. O CNPJ precisa ser válido; o app consulta a Receita (situação, nome,
--      endereço) e guarda o resultado em dados_receita, para o Admin conferir.
--   2. O dono envia a foto do ALVARÁ (bucket privado "alvaras"). O app lê a foto
--      e diz se achou o CNPJ nela (cnpj_conferido_no_alvara) — ajuda o Admin,
--      mas não aprova sozinho: o que roda no celular pode ser adulterado.
--   3. O PDV nasce 'pendente'. Só o Admin aprova ou rejeita (com motivo).
--   4. Enquanto não estiver aprovado, o PDV não publica preço nem promoção e
--      suas lojas não aparecem para ligar notas fiscais.
-- =============================================================================

create type public.status_verificacao as enum ('pendente', 'aprovado', 'rejeitado');

alter table public.pdvs
  add column status                    public.status_verificacao not null default 'pendente',
  add column alvara_path               text,
  add column cnpj_conferido_no_alvara  boolean not null default false,
  add column dados_receita             jsonb,
  add column motivo_rejeicao           text check (motivo_rejeicao is null or length(motivo_rejeicao) <= 300),
  add column verificado_em             timestamptz,
  add column verificado_por            uuid references public.usuarios (id) on delete set null;

-- PDVs que já existiam (piloto/demonstração) continuam valendo.
update public.pdvs set status = 'aprovado', verificado_em = now();

create index pdvs_pendentes_idx on public.pdvs (created_at) where status = 'pendente';

-- PDV só nasce pela função cadastrar_pdv. O dono edita só os dados de exibição;
-- CNPJ, status e dados de verificação ninguém muda pelo app.
drop policy pdvs_insert on public.pdvs;
revoke insert, update on public.pdvs from authenticated;
grant update (nome_fantasia, site, modo_rede) on public.pdvs to authenticated;
-- Alvará, dados da Receita e motivo de rejeição não são públicos (o dono vê por meus_pdvs()).
revoke select on public.pdvs from authenticated;
grant select (id, dono_id, cnpj, razao_social, nome_fantasia, site, modo_rede, status, created_at, updated_at)
  on public.pdvs to authenticated;

-- -----------------------------------------------------------------------------
-- Dígitos verificadores do CNPJ (mesma regra do app: core/Cnpj.kt)
-- -----------------------------------------------------------------------------
create function public._cnpj_valido(p_cnpj text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_pesos1 constant int[] := array[5,4,3,2,9,8,7,6,5,4,3,2];
  v_pesos2 constant int[] := array[6,5,4,3,2,9,8,7,6,5,4,3,2];
  v_soma int;
  v_dv1 int;
  v_dv2 int;
begin
  if p_cnpj is null or p_cnpj !~ '^[0-9]{14}$' or p_cnpj ~ '^(.)\1{13}$' then
    return false;
  end if;
  v_soma := 0;
  for i in 1..12 loop v_soma := v_soma + substr(p_cnpj, i, 1)::int * v_pesos1[i]; end loop;
  v_dv1 := case when v_soma % 11 < 2 then 0 else 11 - v_soma % 11 end;
  v_soma := 0;
  for i in 1..13 loop v_soma := v_soma + substr(p_cnpj, i, 1)::int * v_pesos2[i]; end loop;
  v_dv2 := case when v_soma % 11 < 2 then 0 else 11 - v_soma % 11 end;
  return substr(p_cnpj, 13, 1)::int = v_dv1 and substr(p_cnpj, 14, 1)::int = v_dv2;
end;
$$;

-- -----------------------------------------------------------------------------
-- Cadastro (conta CNPJ)
-- -----------------------------------------------------------------------------
create function public.cadastrar_pdv(
  p_cnpj                 text,
  p_nome_fantasia        text,
  p_razao_social         text,
  p_endereco             text,
  p_bairro               text,
  p_cidade               text,
  p_uf                   text,
  p_cep                  text,
  p_telefone             text,
  p_alvara_path          text,
  p_cnpj_no_alvara       boolean default false,
  p_dados_receita        jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj       text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
  v_existente  public.pdvs%rowtype;
  v_id         uuid;
  v_tem_foto   boolean;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if coalesce((select tipo from public.usuarios where id = auth.uid()), 'cpf') <> 'cnpj' then
    raise exception 'conta_nao_cnpj';
  end if;
  if not public._cnpj_valido(v_cnpj) then
    raise exception 'cnpj_invalido';
  end if;
  if length(btrim(coalesce(p_nome_fantasia, ''))) = 0 then
    raise exception 'nome_obrigatorio';
  end if;
  if length(btrim(coalesce(p_endereco, ''))) = 0 then
    raise exception 'endereco_obrigatorio';
  end if;
  if p_alvara_path is null or p_alvara_path not like auth.uid()::text || '/%' then
    raise exception 'alvara_obrigatorio';
  end if;
  -- No Supabase, a foto precisa ter sido enviada de fato.
  -- (SQL dinâmico: nos testes locais não existe o schema storage.)
  if to_regclass('storage.objects') is not null then
    execute 'select exists (select 1 from storage.objects where bucket_id = $1 and name = $2)'
      into v_tem_foto using 'alvaras', p_alvara_path;
    if not v_tem_foto then
      raise exception 'alvara_obrigatorio';
    end if;
  end if;

  select * into v_existente from public.pdvs where cnpj = v_cnpj for update;
  if found then
    if v_existente.status = 'aprovado' then
      raise exception 'cnpj_ja_cadastrado';
    elsif v_existente.status = 'pendente' and v_existente.dono_id <> auth.uid() then
      raise exception 'cnpj_em_analise';
    end if;
    -- Pedido rejeitado (de qualquer pessoa) ou o próprio pedido pendente: começa de novo.
    delete from public.pdvs where id = v_existente.id;
  end if;

  insert into public.pdvs
    (dono_id, cnpj, razao_social, nome_fantasia, modo_rede, status,
     alvara_path, cnpj_conferido_no_alvara, dados_receita)
  values
    (auth.uid(), v_cnpj, nullif(btrim(p_razao_social), ''), btrim(p_nome_fantasia), true, 'pendente',
     p_alvara_path, coalesce(p_cnpj_no_alvara, false), p_dados_receita)
  returning id into v_id;

  insert into public.lojas (pdv_id, endereco, bairro, cidade, uf, cep, telefone)
  values (v_id, btrim(p_endereco), nullif(btrim(p_bairro), ''),
          coalesce(nullif(btrim(p_cidade), ''), 'Petrópolis'),
          coalesce(left(nullif(upper(btrim(p_uf)), ''), 2), 'RJ'),
          nullif(btrim(p_cep), ''), nullif(btrim(p_telefone), ''));

  return v_id;
end;
$$;

-- Os PDVs do usuário logado, com a situação do cadastro.
create function public.meus_pdvs()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  status                    public.status_verificacao,
  motivo_rejeicao           text,
  cnpj_conferido_no_alvara  boolean,
  created_at                timestamptz,
  verificado_em             timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia, p.status, p.motivo_rejeicao,
         p.cnpj_conferido_no_alvara, p.created_at, p.verificado_em
  from public.pdvs p
  where p.dono_id = auth.uid()
  order by p.created_at
$$;

-- -----------------------------------------------------------------------------
-- Admin: fila de cadastros
-- -----------------------------------------------------------------------------
create function public.pdvs_pendentes()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  endereco                  text,
  telefone                  text,
  alvara_path               text,
  cnpj_conferido_no_alvara  boolean,
  dados_receita             jsonb,
  dono_nome                 text,
  dono_email                text,
  created_at                timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia,
           (select concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
           (select l.telefone from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
           p.alvara_path, p.cnpj_conferido_no_alvara, p.dados_receita, u.nome, u.email, p.created_at
    from public.pdvs p
    left join public.usuarios u on u.id = p.dono_id
    where p.status = 'pendente'
    order by p.created_at;
end;
$$;

create function public.aprovar_pdv(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pdvs
     set status = 'aprovado', motivo_rejeicao = null, verificado_em = now(), verificado_por = auth.uid()
   where id = p_pdv_id and status = 'pendente';
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
end;
$$;

-- Rejeita um pedido pendente, ou suspende um PDV já aprovado (fraude descoberta
-- depois): nesse caso os preços oficiais dele saem da busca.
create function public.rejeitar_pdv(p_pdv_id uuid, p_motivo text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if length(btrim(coalesce(p_motivo, ''))) = 0 then
    raise exception 'motivo_obrigatorio';
  end if;
  update public.pdvs
     set status = 'rejeitado', motivo_rejeicao = left(btrim(p_motivo), 300),
         verificado_em = now(), verificado_por = auth.uid()
   where id = p_pdv_id and status <> 'rejeitado';
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  delete from public.cotacoes c
   using public.lojas l
   where c.loja_id = l.id and l.pdv_id = p_pdv_id and c.fonte in ('pdv_manual', 'pdv_excel');
end;
$$;

-- -----------------------------------------------------------------------------
-- PDV não aprovado não publica preço nem promoção
-- -----------------------------------------------------------------------------
create function public._pdv_precisa_estar_aprovado()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status public.status_verificacao;
begin
  if tg_table_name = 'cotacoes' then
    if new.fonte not in ('pdv_manual', 'pdv_excel') then
      return new;
    end if;
    select p.status into v_status
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = new.loja_id;
  else
    select p.status into v_status from public.pdvs p where p.id = new.pdv_id;
  end if;
  if v_status is distinct from 'aprovado' then
    raise exception 'pdv_nao_verificado';
  end if;
  return new;
end;
$$;

create trigger cotacoes_pdv_aprovado
  before insert or update on public.cotacoes
  for each row execute function public._pdv_precisa_estar_aprovado();

create trigger promocoes_pdv_aprovado
  before insert on public.promocoes
  for each row execute function public._pdv_precisa_estar_aprovado();

-- Lojas de PDV não aprovado não aparecem para ligar notas fiscais.
create or replace function public.lojas_do_cnpj(p_cnpj text)
returns table (
  loja_id    uuid,
  pdv_nome   text,
  loja_nome  text,
  endereco   text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, p.nome_fantasia, l.nome,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
  from public.pdvs p
  join public.lojas l on l.pdv_id = p.id and l.ativa
  where p.cnpj = regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g')
    and p.status = 'aprovado'
  order by l.nome nulls first, l.endereco
$$;

create or replace function public.buscar_lojas(p_termo text, p_limite integer default 10)
returns table (
  loja_id    uuid,
  pdv_nome   text,
  loja_nome  text,
  endereco   text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, p.nome_fantasia, l.nome,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
  from public.lojas l
  join public.pdvs p on p.id = l.pdv_id
  where l.ativa
    and p.status = 'aprovado'
    and length(public.normalizar(p_termo)) >= 2
    and strpos(public.normalizar(p.nome_fantasia || ' ' || coalesce(l.nome, '') || ' ' || coalesce(l.bairro, '')),
               public.normalizar(p_termo)) > 0
  order by p.nome_fantasia, l.nome nulls first
  limit least(greatest(coalesce(p_limite, 10), 1), 30)
$$;

revoke execute on function public._cnpj_valido(text) from public, anon, authenticated;
revoke execute on function public._pdv_precisa_estar_aprovado() from public, anon, authenticated;
revoke execute on function public.cadastrar_pdv(text, text, text, text, text, text, text, text, text, text, boolean, jsonb)
  from public, anon;
revoke execute on function public.meus_pdvs() from public, anon;
revoke execute on function public.pdvs_pendentes() from public, anon;
revoke execute on function public.aprovar_pdv(uuid) from public, anon;
revoke execute on function public.rejeitar_pdv(uuid, text) from public, anon;
grant execute on function public.cadastrar_pdv(text, text, text, text, text, text, text, text, text, text, boolean, jsonb)
  to authenticated, service_role;
grant execute on function public.meus_pdvs() to authenticated, service_role;
grant execute on function public.pdvs_pendentes() to authenticated, service_role;
grant execute on function public.aprovar_pdv(uuid) to authenticated, service_role;
grant execute on function public.rejeitar_pdv(uuid, text) to authenticated, service_role;
grant execute on function public._cnpj_valido(text) to service_role;

-- -----------------------------------------------------------------------------
-- Fotos de alvará: alvaras/<id-do-usuário>/<arquivo>. Privado: o dono e o Admin.
-- -----------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    raise notice 'schema storage ausente — pulando bucket de alvarás (ambiente de teste local)';
    return;
  end if;

  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('alvaras', 'alvaras', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
  on conflict (id) do nothing;

  execute $p$
    create policy alvaras_upload on storage.objects for insert to authenticated
      with check (bucket_id = 'alvaras' and (storage.foldername(name))[1] = auth.uid()::text)
  $p$;
  execute $p$
    create policy alvaras_leitura on storage.objects for select to authenticated
      using (bucket_id = 'alvaras'
             and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()))
  $p$;
end;
$$;

-- >>>>>>>>>> 20260924001100_painel_pdv.sql
-- =============================================================================
-- Painel do PDV no app: lojas, tabela de preços e se o PDV está em modo rede.
-- As escritas continuam por pdv_salvar_precos / pdv_excluir_item (cota).
-- =============================================================================

drop function public.meus_pdvs();

create function public.meus_pdvs()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  status                    public.status_verificacao,
  motivo_rejeicao           text,
  cnpj_conferido_no_alvara  boolean,
  created_at                timestamptz,
  verificado_em             timestamptz,
  modo_rede                 boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia, p.status, p.motivo_rejeicao,
         p.cnpj_conferido_no_alvara, p.created_at, p.verificado_em, p.modo_rede
  from public.pdvs p
  where p.dono_id = auth.uid()
  order by p.created_at
$$;

-- Lojas do PDV (só o dono).
create function public.minhas_lojas(p_pdv_id uuid)
returns table (
  id        uuid,
  nome      text,
  endereco  text,
  telefone  text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, l.nome, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf), l.telefone
    from public.lojas l
    where l.pdv_id = p_pdv_id and l.ativa
    order by l.created_at;
end;
$$;

-- Tabela de preços oficial do PDV. Modo rede: um item por produto (é o mesmo em
-- todas as lojas). Modo varejo: os itens da loja informada.
create function public.meus_precos(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  id              uuid,
  loja_id         uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  updated_at      timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rede boolean;
begin
  select p.modo_rede into v_rede from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  return query
    select distinct on (c.produto_busca)
           c.id, c.loja_id, c.produto, c.preco_centavos, c.validade, c.obs, c.updated_at
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    where l.pdv_id = p_pdv_id
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and (v_rede or p_loja_id is null or c.loja_id = p_loja_id)
    order by c.produto_busca, c.preco_centavos desc;
end;
$$;

revoke execute on function public.meus_pdvs() from public, anon;
revoke execute on function public.minhas_lojas(uuid) from public, anon;
revoke execute on function public.meus_precos(uuid, uuid) from public, anon;
grant execute on function public.meus_pdvs() to authenticated, service_role;
grant execute on function public.minhas_lojas(uuid) to authenticated, service_role;
grant execute on function public.meus_precos(uuid, uuid) to authenticated, service_role;

-- >>>>>>>>>> 20261008001200_historico_e_nomes.sql
-- =============================================================================
-- 1. Histórico permanente de preços (decisão do fundador: "vital para a
--    longevidade do projeto")
--
-- A busca mostra só preços dentro da validade (NF: 7 dias). Mas NENHUM preço
-- se perde: toda criação, alteração ou exclusão em `cotacoes` vira uma linha
-- em `historico_precos`, com a foto do momento (produto, preço, loja/CNPJ,
-- nome e endereço do ponto de venda). Base para o histórico de preços futuro.
-- =============================================================================

create table public.historico_precos (
  id              bigint generated always as identity primary key,
  registrado_em   timestamptz not null default now(),
  operacao        text not null check (operacao in ('criado', 'alterado', 'excluido')),
  cotacao_id      uuid not null,           -- sem FK: a linha fica mesmo se a cotação sumir
  loja_id         uuid,
  pdv_id          uuid,
  cnpj            char(14),
  pdv_nome        text,
  pdv_endereco    text,
  produto         text not null,
  produto_busca   text not null,
  preco_centavos  integer not null,
  validade        date,
  data_nf         date,
  obs             text,
  fonte           public.fonte_cotacao not null,
  chave_acesso_nf char(44),
  enviado_por     uuid,
  lote_id         uuid
);

create index historico_precos_produto_idx on public.historico_precos (produto_busca, registrado_em);
create index historico_precos_cnpj_idx on public.historico_precos (cnpj, registrado_em);
create index historico_precos_cotacao_idx on public.historico_precos (cotacao_id);

alter table public.historico_precos enable row level security;
-- Por enquanto só o Admin consulta; ninguém altera nem apaga pelo app.
create policy historico_admin on public.historico_precos for select to authenticated using (public.is_admin());
revoke insert, update, delete, truncate on public.historico_precos from authenticated, anon;

create function public._registrar_historico()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c     public.cotacoes%rowtype;
  v_op    text;
  v_pdv   uuid;
  v_cnpj  char(14);
  v_nome  text;
  v_end   text;
begin
  if tg_op = 'DELETE' then
    v_c := old;
    v_op := 'excluido';
  else
    v_c := new;
    v_op := case when tg_op = 'INSERT' then 'criado' else 'alterado' end;
    -- Atualização que não muda nada relevante não vira histórico.
    if tg_op = 'UPDATE'
       and old.preco_centavos = new.preco_centavos
       and old.produto = new.produto
       and old.validade is not distinct from new.validade
       and old.obs is not distinct from new.obs then
      return null;
    end if;
  end if;

  if v_c.loja_id is not null then
    select p.id, p.cnpj, p.nome_fantasia, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
      into v_pdv, v_cnpj, v_nome, v_end
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = v_c.loja_id;
  end if;
  v_cnpj := coalesce(v_cnpj, substring(v_c.chave_acesso_nf from 7 for 14));
  v_nome := coalesce(v_nome, v_c.pdv_nome_livre);
  v_end  := coalesce(v_end, v_c.pdv_endereco_livre);

  insert into public.historico_precos
    (operacao, cotacao_id, loja_id, pdv_id, cnpj, pdv_nome, pdv_endereco, produto, produto_busca,
     preco_centavos, validade, data_nf, obs, fonte, chave_acesso_nf, enviado_por, lote_id)
  values
    (v_op, v_c.id, v_c.loja_id, v_pdv, v_cnpj, v_nome, v_end, v_c.produto, v_c.produto_busca,
     v_c.preco_centavos, v_c.validade, v_c.data_nf, v_c.obs, v_c.fonte, v_c.chave_acesso_nf,
     v_c.enviado_por, v_c.lote_id);
  return null;
end;
$$;

create trigger cotacoes_historico
  after insert or update or delete on public.cotacoes
  for each row execute function public._registrar_historico();

-- O que já existe entra no histórico com a data em que foi lançado.
insert into public.historico_precos
  (registrado_em, operacao, cotacao_id, loja_id, pdv_id, cnpj, pdv_nome, pdv_endereco, produto,
   produto_busca, preco_centavos, validade, data_nf, obs, fonte, chave_acesso_nf, enviado_por, lote_id)
select c.created_at, 'criado', c.id, c.loja_id, p.id,
       coalesce(p.cnpj, substring(c.chave_acesso_nf from 7 for 14)),
       coalesce(p.nome_fantasia, c.pdv_nome_livre),
       coalesce(concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf), c.pdv_endereco_livre),
       c.produto, c.produto_busca, c.preco_centavos, c.validade, c.data_nf, c.obs, c.fonte,
       c.chave_acesso_nf, c.enviado_por, c.lote_id
from public.cotacoes c
left join public.lojas l on l.id = c.loja_id
left join public.pdvs p on p.id = l.pdv_id;

-- =============================================================================
-- 2. Nome do ponto de venda nas notas fiscais
--
-- A NF traz a razão social (muitas vezes bem diferente do nome conhecido).
-- O app procura o nome fantasia na Receita; se não houver, o usuário pode
-- SUGERIR o nome. Para não ser mal usado (concorrente, fraude), a sugestão só
-- vale depois de confirmada: 2 pessoas diferentes sugerindo o mesmo nome, ou
-- o Admin aprovando. Só sugere quem enviou uma NF daquele CNPJ.
-- =============================================================================

create table public.nomes_pdv (
  cnpj        char(14) primary key check (cnpj ~ '^[0-9]{14}$'),
  nome        text not null check (length(btrim(nome)) between 2 and 120),
  origem      text not null check (origem in ('usuarios', 'admin')),
  updated_at  timestamptz not null default now()
);

create table public.sugestoes_nome_pdv (
  id          uuid primary key default gen_random_uuid(),
  cnpj        char(14) not null check (cnpj ~ '^[0-9]{14}$'),
  nome        text not null check (length(btrim(nome)) between 2 and 120),
  nome_busca  text generated always as (public.normalizar(nome)) stored,
  usuario_id  uuid not null references public.usuarios (id) on delete cascade,
  status      text not null default 'pendente' check (status in ('pendente', 'aprovado', 'rejeitado')),
  created_at  timestamptz not null default now(),
  unique (cnpj, usuario_id)
);

alter table public.nomes_pdv enable row level security;
alter table public.sugestoes_nome_pdv enable row level security;
create policy nomes_pdv_leitura on public.nomes_pdv for select to authenticated using (true);
create policy sugestoes_proprias on public.sugestoes_nome_pdv for select to authenticated
  using (usuario_id = auth.uid() or public.is_admin());
revoke insert, update, delete, truncate on public.nomes_pdv, public.sugestoes_nome_pdv from authenticated, anon;

create function public.sugerir_nome_pdv(p_cnpj text, p_nome text)
returns text   -- 'confirmado' | 'aguardando'
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj  text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
  v_nome  text := btrim(regexp_replace(coalesce(p_nome, ''), '\s+', ' ', 'g'));
  v_iguais integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if length(v_cnpj) <> 14 then
    raise exception 'cnpj_invalido';
  end if;
  if length(v_nome) not between 2 and 120 then
    raise exception 'nome_obrigatorio';
  end if;
  -- Só quem comprou lá (enviou uma NF daquele CNPJ) pode sugerir o nome.
  if not exists (
    select 1 from public.cotacoes c
    where c.enviado_por = auth.uid() and substring(c.chave_acesso_nf from 7 for 14) = v_cnpj
  ) then
    raise exception 'sem_permissao';
  end if;
  -- Nome já confirmado não muda por sugestão.
  if exists (select 1 from public.nomes_pdv where cnpj = v_cnpj) then
    return 'confirmado';
  end if;

  insert into public.sugestoes_nome_pdv (cnpj, nome, usuario_id)
  values (v_cnpj, v_nome, auth.uid())
  on conflict (cnpj, usuario_id) do update set nome = excluded.nome, status = 'pendente', created_at = now();

  select count(distinct usuario_id) into v_iguais
    from public.sugestoes_nome_pdv
   where cnpj = v_cnpj and nome_busca = public.normalizar(v_nome) and status = 'pendente';

  if v_iguais >= 2 then
    insert into public.nomes_pdv (cnpj, nome, origem) values (v_cnpj, v_nome, 'usuarios');
    update public.sugestoes_nome_pdv set status = case when nome_busca = public.normalizar(v_nome)
                                                      then 'aprovado' else 'rejeitado' end
     where cnpj = v_cnpj and status = 'pendente';
    return 'confirmado';
  end if;
  return 'aguardando';
end;
$$;

-- Admin: sugestões esperando confirmação.
create function public.nomes_sugeridos_pendentes()
returns table (
  cnpj          text,
  nome          text,
  sugestoes     integer,
  razao_social  text,
  endereco      text,
  ultima        timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select s.cnpj::text, min(s.nome), count(*)::integer,
           (select c.pdv_nome_livre from public.cotacoes c
             where substring(c.chave_acesso_nf from 7 for 14) = s.cnpj
             order by c.created_at desc limit 1),
           (select c.pdv_endereco_livre from public.cotacoes c
             where substring(c.chave_acesso_nf from 7 for 14) = s.cnpj
             order by c.created_at desc limit 1),
           max(s.created_at)
    from public.sugestoes_nome_pdv s
    where s.status = 'pendente'
      and not exists (select 1 from public.nomes_pdv n where n.cnpj = s.cnpj)
    group by s.cnpj, s.nome_busca
    order by max(s.created_at) desc;
end;
$$;

-- Admin aprova (grava o nome) ou rejeita uma sugestão.
create function public.decidir_nome_pdv(p_cnpj text, p_nome text, p_aprovar boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if p_aprovar then
    if length(btrim(coalesce(p_nome, ''))) not between 2 and 120 then
      raise exception 'nome_obrigatorio';
    end if;
    insert into public.nomes_pdv (cnpj, nome, origem) values (v_cnpj, btrim(p_nome), 'admin')
    on conflict (cnpj) do update set nome = excluded.nome, origem = 'admin', updated_at = now();
    update public.sugestoes_nome_pdv
       set status = case when nome_busca = public.normalizar(p_nome) then 'aprovado' else 'rejeitado' end
     where cnpj = v_cnpj and status = 'pendente';
  else
    update public.sugestoes_nome_pdv set status = 'rejeitado'
     where cnpj = v_cnpj and nome_busca = public.normalizar(p_nome) and status = 'pendente';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- Busca: preço de NF sem loja cadastrada mostra o nome confirmado do CNPJ.
-- -----------------------------------------------------------------------------
create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         coalesce(
           concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           c.pdv_endereco_livre
         ),
         l.telefone,
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf
  from public.cotacoes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  cross join palavras
  where (l.id is null or l.ativa)
    and c.validade >= public.hoje()
    and (
      termo.t is null
      or not exists (
        select 1 from unnest(palavras.ps) w
        where strpos(c.produto_busca, w) = 0
      )
    )
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

revoke execute on function public._registrar_historico() from public, anon, authenticated;
revoke execute on function public.sugerir_nome_pdv(text, text) from public, anon;
revoke execute on function public.nomes_sugeridos_pendentes() from public, anon;
revoke execute on function public.decidir_nome_pdv(text, text, boolean) from public, anon;
grant execute on function public.sugerir_nome_pdv(text, text) to authenticated, service_role;
grant execute on function public.nomes_sugeridos_pendentes() to authenticated, service_role;
grant execute on function public.decidir_nome_pdv(text, text, boolean) to authenticated, service_role;

-- >>>>>>>>>> 20261009001300_lista_compras.sql
-- =============================================================================
-- Lista de compras (briefing, seção 3)
--
-- O usuário monta a lista no tempo dele (cada item é salvo na hora) e, quando
-- quiser, pede a pesquisa: o app busca o preço de cada item e monta os dois
-- relatórios (tudo num lugar só / item a item). As tabelas listas_compra e
-- lista_itens já existem, protegidas por RLS (cada um vê só as suas). Estas
-- funções são só atalhos para o app; rodam com as permissões de quem chama.
-- =============================================================================

create function public.limite_listas() returns integer language sql immutable as $$ select 50 $$;
create function public.limite_itens_lista() returns integer language sql immutable as $$ select 300 $$;

-- Listas do usuário, da mais recente para a mais antiga, com a quantidade de itens.
create function public.minhas_listas()
returns table (id uuid, nome text, itens integer, updated_at timestamptz)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, l.nome, (select count(*)::integer from public.lista_itens i where i.lista_id = l.id), l.updated_at
  from public.listas_compra l
  where l.usuario_id = auth.uid()
  order by l.updated_at desc
$$;

create function public.criar_lista(p_nome text)
returns uuid
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if (select count(*) from public.listas_compra where usuario_id = auth.uid()) >= public.limite_listas() then
    raise exception 'listas_demais';
  end if;
  insert into public.listas_compra (usuario_id, nome)
  values (auth.uid(), coalesce(nullif(left(btrim(p_nome), 80), ''), 'Minha lista'))
  returning id into v_id;
  return v_id;
end;
$$;

create function public.renomear_lista(p_lista_id uuid, p_nome text)
returns void
language sql
security invoker
set search_path = ''
as $$
  update public.listas_compra
     set nome = coalesce(nullif(left(btrim(p_nome), 80), ''), nome)
   where id = p_lista_id
$$;

create function public.excluir_lista(p_lista_id uuid)
returns void
language sql
security invoker
set search_path = ''
as $$
  delete from public.listas_compra where id = p_lista_id
$$;

create function public.itens_da_lista(p_lista_id uuid)
returns table (id uuid, produto text, quantidade numeric)
language sql
stable
security invoker
set search_path = ''
as $$
  select i.id, i.produto, i.quantidade
  from public.lista_itens i
  where i.lista_id = p_lista_id
  order by i.created_at
$$;

-- Adiciona o produto; se já estiver na lista (mesmo nome), soma a quantidade.
create function public.adicionar_item_lista(p_lista_id uuid, p_produto text, p_quantidade numeric default 1)
returns uuid
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_produto text := left(btrim(regexp_replace(coalesce(p_produto, ''), '\s+', ' ', 'g')), 200);
  v_qtd     numeric := coalesce(p_quantidade, 1);
  v_id      uuid;
begin
  if not exists (select 1 from public.listas_compra where id = p_lista_id) then
    raise exception 'lista_nao_encontrada';  -- inexistente ou de outra pessoa (RLS)
  end if;
  if length(v_produto) = 0 then
    raise exception 'produto_vazio';
  end if;
  if v_qtd <= 0 or v_qtd > 9999 then
    raise exception 'quantidade_invalida';
  end if;

  select i.id into v_id from public.lista_itens i
   where i.lista_id = p_lista_id and public.normalizar(i.produto) = public.normalizar(v_produto);
  if v_id is not null then
    update public.lista_itens set quantidade = quantidade + v_qtd where id = v_id;
  else
    if (select count(*) from public.lista_itens where lista_id = p_lista_id) >= public.limite_itens_lista() then
      raise exception 'itens_demais';
    end if;
    insert into public.lista_itens (lista_id, produto, quantidade)
    values (p_lista_id, v_produto, v_qtd)
    returning id into v_id;
  end if;
  update public.listas_compra set updated_at = now() where id = p_lista_id;
  return v_id;
end;
$$;

create function public.alterar_quantidade_item(p_item_id uuid, p_quantidade numeric)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if p_quantidade is null or p_quantidade <= 0 or p_quantidade > 9999 then
    raise exception 'quantidade_invalida';
  end if;
  update public.lista_itens set quantidade = p_quantidade where id = p_item_id;
end;
$$;

create function public.remover_item_lista(p_item_id uuid)
returns void
language sql
security invoker
set search_path = ''
as $$
  delete from public.lista_itens where id = p_item_id
$$;

-- -----------------------------------------------------------------------------
-- Busca inteligente para montar a lista: produtos com preço válido que casam
-- com o que foi digitado (todas as palavras, sem acento), com o menor preço e
-- em quantos lugares aparecem. Mais encontrados primeiro.
-- -----------------------------------------------------------------------------
create function public.sugerir_produtos(p_termo text, p_limite integer default 8)
returns table (produto text, menor_preco_centavos integer, lugares integer)
language sql
stable
security invoker
set search_path = ''
as $$
  with palavras as (
    select array_remove(string_to_array(public.normalizar(p_termo), ' '), '') as ps
  )
  select min(c.produto),
         min(c.preco_centavos),
         count(distinct coalesce(c.loja_id::text, public.normalizar(c.pdv_nome_livre)))::integer
  from public.cotacoes c
  cross join palavras
  where c.validade >= public.hoje()
    and length(public.normalizar(p_termo)) >= 2
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  group by c.produto_busca
  order by 3 desc, 1
  limit least(greatest(coalesce(p_limite, 8), 1), 20)
$$;

revoke execute on function public.limite_listas(), public.limite_itens_lista(), public.minhas_listas(),
  public.criar_lista(text), public.renomear_lista(uuid, text), public.excluir_lista(uuid),
  public.itens_da_lista(uuid), public.adicionar_item_lista(uuid, text, numeric),
  public.alterar_quantidade_item(uuid, numeric), public.remover_item_lista(uuid),
  public.sugerir_produtos(text, integer)
  from public, anon;
grant execute on function public.limite_listas(), public.limite_itens_lista(), public.minhas_listas(),
  public.criar_lista(text), public.renomear_lista(uuid, text), public.excluir_lista(uuid),
  public.itens_da_lista(uuid), public.adicionar_item_lista(uuid, text, numeric),
  public.alterar_quantidade_item(uuid, numeric), public.remover_item_lista(uuid),
  public.sugerir_produtos(text, integer)
  to authenticated, service_role;

-- >>>>>>>>>> 20261009001400_reforcos_seguranca.sql
-- =============================================================================
-- Reforços de segurança (revisão de outubro/2026)
-- =============================================================================

-- 1. Banner pago: cada pessoa conta no máximo 1 visualização por banner por dia.
--    Antes, qualquer usuário podia chamar registrar_visualizacao_promocao em
--    sequência e "queimar" as visualizações compradas por um concorrente.
create table public.promocao_visualizacoes (
  promocao_id  uuid not null references public.promocoes (id) on delete cascade,
  usuario_id   uuid not null references public.usuarios (id) on delete cascade,
  dia          date not null default public.hoje(),
  primary key (promocao_id, usuario_id, dia)
);
alter table public.promocao_visualizacoes enable row level security;
revoke all on public.promocao_visualizacoes from authenticated, anon;

create or replace function public.registrar_visualizacao_promocao(p_promocao_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    return;
  end if;
  insert into public.promocao_visualizacoes (promocao_id, usuario_id)
  select p_promocao_id, auth.uid()
  where exists (select 1 from public.promocoes where id = p_promocao_id and status = 'ativa')
  on conflict do nothing;
  if not found then
    return;  -- já contada hoje para esta pessoa (ou banner fora do ar)
  end if;
  update public.promocoes
     set visualizacoes_exibidas = visualizacoes_exibidas + 1,
         status = case when visualizacoes_exibidas + 1 >= visualizacoes_contratadas
                       then 'esgotada'::public.status_promocao else status end
   where id = p_promocao_id
     and status = 'ativa'
     and visualizacoes_exibidas < visualizacoes_contratadas;
end;
$$;

-- 2. LGPD: quem exclui a conta deixa de ser identificável no histórico de preços
--    (o preço continua na história, sem dizer quem enviou).
create function public._anonimizar_historico_usuario()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.historico_precos set enviado_por = null where enviado_por = old.id;
  return old;
end;
$$;

create trigger usuarios_anonimizar_historico
  before delete on public.usuarios
  for each row execute function public._anonimizar_historico_usuario();

revoke execute on function public._anonimizar_historico_usuario() from public, anon, authenticated;

-- 3. Nota fiscal: chave obrigatória e válida, só do RJ, e limite diário por pessoa.
--    O app sempre tem a chave (QR Code ou digitada); o servidor agora confere o
--    dígito verificador em vez de aceitar quaisquer 44 números.
create function public._chave_nfe_valida(p_chave text)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_soma integer := 0;
  v_peso integer := 2;
  v_dv   integer;
begin
  if p_chave is null or p_chave !~ '^[0-9]{44}$' then
    return false;
  end if;
  for i in reverse 43..1 loop
    v_soma := v_soma + substr(p_chave, i, 1)::integer * v_peso;
    v_peso := case when v_peso = 9 then 2 else v_peso + 1 end;
  end loop;
  v_dv := 11 - (v_soma % 11);
  if v_dv >= 10 then
    v_dv := 0;
  end if;
  return v_dv = substr(p_chave, 44, 1)::integer;
end;
$$;

create function public.limite_notas_por_dia() returns integer language sql immutable as $$ select 30 $$;

create or replace function public.enviar_nota_fiscal(
  p_chave_acesso  text,
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_itens         jsonb,
  p_data_nf       date default null   -- data da compra (emissão da NF); padrão: hoje
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chave  text := nullif(regexp_replace(coalesce(p_chave_acesso, ''), '\D', '', 'g'), '');
  v_lote   uuid := gen_random_uuid();
  v_n      integer;
  v_data   date := coalesce(p_data_nf, public.hoje());
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  -- A chave é obrigatória e precisa ser de verdade: 44 números com dígito verificador
  -- certo, modelo NFC-e (65) ou NF-e (55), emitida no RJ (piloto).
  if v_chave is null then
    raise exception 'chave_obrigatoria';
  end if;
  if not public._chave_nfe_valida(v_chave) or substring(v_chave from 21 for 2) not in ('65', '55') then
    raise exception 'chave_acesso_invalida';
  end if;
  if substring(v_chave from 1 for 2) <> '33' then
    raise exception 'nf_fora_do_rj';
  end if;
  -- Limite de notas por pessoa por dia (evita enxurrada de preços por um app adulterado).
  if (select count(distinct lote_id) from public.cotacoes
      where enviado_por = auth.uid() and fonte = 'usuario_nf' and created_at > now() - interval '1 day')
     >= public.limite_notas_por_dia() then
    raise exception 'limite_notas';
  end if;
  if v_data > public.hoje() then
    raise exception 'data_nf_futura';
  end if;
  -- Nota mais velha que a validade já nasceria fora da busca.
  if v_data < public.hoje() - public.validade_nf_dias() then
    raise exception 'nf_antiga';
  end if;
  -- A chave traz ano/mês de emissão (AAMM, posições 3 a 6).
  if v_chave is not null and substring(v_chave from 3 for 4) <> to_char(v_data, 'YYMM') then
    raise exception 'data_nao_confere';
  end if;
  if v_chave is not null and exists (select 1 from public.cotacoes where chave_acesso_nf = v_chave) then
    raise exception 'nf_ja_enviada';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 500 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) = 0
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade, data_nf,
     fonte, chave_acesso_nf, enviado_por, lote_id)
  select p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         v_data + public.validade_nf_dias(),
         v_data,
         'usuario_nf',
         v_chave,
         auth.uid(),
         v_lote
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  return jsonb_build_object('lote_id', v_lote, 'itens', v_n);
end;
$$;



revoke execute on function public._chave_nfe_valida(text) from public, anon, authenticated;
revoke execute on function public.limite_notas_por_dia() from public, anon;
grant execute on function public.limite_notas_por_dia() to authenticated, service_role;

-- 4. Quem enviou cada preço não fica visível para os outros usuários.
revoke select on public.cotacoes from authenticated;
grant select (id, loja_id, pdv_nome_livre, pdv_endereco_livre, produto, produto_busca, preco_centavos,
              validade, obs, fonte, chave_acesso_nf, encarte_id, lote_id, created_at, updated_at, data_nf)
  on public.cotacoes to authenticated;

-- >>>>>>>>>> 20261009001500_endereco_nf.sql
-- =============================================================================
-- Correção: endereço do ponto de venda nos preços de nota fiscal
--
-- Para preços de NF de estabelecimento NÃO cadastrado, a busca montava o
-- endereço a partir da loja (inexistente) com concat_ws, que devolve '' (texto
-- vazio, não nulo) — e o '' vencia o endereço lido da nota no coalesce. Resultado:
-- o card mostrava só a razão social, sem endereço.
-- =============================================================================

create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         -- (concat_ws com tudo nulo devolve '' e escondia o endereço da nota.)
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         l.telefone,
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf
  from public.cotacoes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  cross join palavras
  where (l.id is null or l.ativa)
    and c.validade >= public.hoje()
    and (
      termo.t is null
      or not exists (
        select 1 from unnest(palavras.ps) w
        where strpos(c.produto_busca, w) = 0
      )
    )
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

-- O mesmo '' foi gravado no histórico na carga inicial: corrige com o endereço da nota.
update public.historico_precos h
   set pdv_endereco = c.pdv_endereco_livre
  from public.cotacoes c
 where h.cotacao_id = c.id and coalesce(h.pdv_endereco, '') = '' and c.pdv_endereco_livre is not null;
update public.historico_precos set pdv_endereco = null where pdv_endereco = '';

-- Notas antigas sem endereço: usa o endereço de outra nota do mesmo CNPJ, se houver.
update public.cotacoes c
   set pdv_endereco_livre = (
     select c2.pdv_endereco_livre from public.cotacoes c2
      where c2.chave_acesso_nf is not null and c2.pdv_endereco_livre is not null
        and substring(c2.chave_acesso_nf from 7 for 14) = substring(c.chave_acesso_nf from 7 for 14)
      order by c2.created_at desc limit 1)
 where c.loja_id is null and c.chave_acesso_nf is not null and c.pdv_endereco_livre is null;

-- >>>>>>>>>> 20261010001600_pdv_promocoes.sql
-- =============================================================================
-- Área do PDV: edição do cadastro, WhatsApp da loja, promoções pagas e pagamentos
-- confirmados pelo Admin (até a integração automática do Pix).
-- =============================================================================

-- WhatsApp da loja: o contato do card de preço abre direto o WhatsApp.
alter table public.lojas add column whatsapp text check (whatsapp is null or length(whatsapp) <= 20);

-- Banner com link (site, Instagram, cardápio...).
alter table public.promocoes add column link text
  check (link is null or (link ~* '^https?://' and length(link) <= 300));
grant update (link) on public.promocoes to authenticated;

create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         -- (concat_ws com tudo nulo devolve '' e escondia o endereço da nota.)
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         -- Contato do card: o WhatsApp da loja, se informado; senão o telefone.
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf
  from public.cotacoes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  cross join palavras
  where (l.id is null or l.ativa)
    and c.validade >= public.hoje()
    and (
      termo.t is null
      or not exists (
        select 1 from unnest(palavras.ps) w
        where strpos(c.produto_busca, w) = 0
      )
    )
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

-- -----------------------------------------------------------------------------
-- Banner: devolve também o link.
-- -----------------------------------------------------------------------------
drop function public.promocoes_para_busca(text, double precision, double precision, integer);
create function public.promocoes_para_busca(
  p_termo  text default null,
  p_lat    double precision default null,
  p_lng    double precision default null,
  p_limite integer default 3
)
returns table (
  id          uuid,
  pdv_id      uuid,
  pdv_nome    text,
  titulo      text,
  descricao   text,
  arte_path   text,
  distancia_km double precision,
  link        text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select pr.id, pr.pdv_id, p.nome_fantasia, pr.titulo, pr.descricao, pr.arte_path,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude), pr.link
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  left join public.lojas l on l.id = pr.loja_id
  where pr.status = 'ativa'
    and pr.visualizacoes_exibidas < pr.visualizacoes_contratadas
    and (
      pr.raio_km is null
      or public.distancia_km(p_lat, p_lng, l.latitude, l.longitude) <= pr.raio_km
    )
    and (
      cardinality(pr.palavras_chave) = 0
      or exists (
        select 1 from unnest(pr.palavras_chave) k
        where strpos(public.normalizar(p_termo), public.normalizar(k)) > 0
      )
    )
  order by random()
  limit least(greatest(coalesce(p_limite, 3), 1), 10)
$$;
grant execute on function public.promocoes_para_busca(text, double precision, double precision, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- Edição do cadastro (o dono; RLS garante que é dele)
-- -----------------------------------------------------------------------------
drop function public.minhas_lojas(uuid);
create function public.minhas_lojas(p_pdv_id uuid)
returns table (
  id           uuid,
  nome         text,
  endereco     text,   -- completo, para exibir
  logradouro   text,
  bairro       text,
  cidade       text,
  uf           text,
  telefone     text,
  whatsapp     text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, l.nome, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           l.endereco, l.bairro, l.cidade, l.uf::text, l.telefone, l.whatsapp
    from public.lojas l
    where l.pdv_id = p_pdv_id and l.ativa
    order by l.created_at;
end;
$$;

drop function public.meus_pdvs();
create function public.meus_pdvs()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  status                    public.status_verificacao,
  motivo_rejeicao           text,
  cnpj_conferido_no_alvara  boolean,
  created_at                timestamptz,
  verificado_em             timestamptz,
  modo_rede                 boolean,
  site                      text
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia, p.status, p.motivo_rejeicao,
         p.cnpj_conferido_no_alvara, p.created_at, p.verificado_em, p.modo_rede, p.site
  from public.pdvs p
  where p.dono_id = auth.uid()
  order by p.created_at
$$;
revoke execute on function public.meus_pdvs() from public, anon;
grant execute on function public.meus_pdvs() to authenticated, service_role;

create function public.atualizar_pdv(p_pdv_id uuid, p_nome_fantasia text, p_site text)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if length(btrim(coalesce(p_nome_fantasia, ''))) = 0 then
    raise exception 'nome_obrigatorio';
  end if;
  update public.pdvs
     set nome_fantasia = left(btrim(p_nome_fantasia), 120),
         site = nullif(btrim(p_site), '')
   where id = p_pdv_id;
  if not found then
    raise exception 'sem_permissao';
  end if;
end;
$$;

create function public.atualizar_loja(
  p_loja_id   uuid,
  p_nome      text,
  p_endereco  text,
  p_bairro    text,
  p_cidade    text,
  p_telefone  text,
  p_whatsapp  text
)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if length(btrim(coalesce(p_endereco, ''))) = 0 then
    raise exception 'endereco_obrigatorio';
  end if;
  update public.lojas
     set nome = nullif(btrim(p_nome), ''),
         endereco = left(btrim(p_endereco), 200),
         bairro = nullif(btrim(p_bairro), ''),
         cidade = coalesce(nullif(btrim(p_cidade), ''), cidade),
         telefone = nullif(left(btrim(p_telefone), 20), ''),
         whatsapp = nullif(left(regexp_replace(coalesce(p_whatsapp, ''), '[^0-9+]', '', 'g'), 20), '')
   where id = p_loja_id;
  if not found then
    raise exception 'sem_permissao';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- Promoções pagas e pacotes de operações
--
-- O PDV cria a promoção (fica "aguardando pagamento") e o pedido de pagamento.
-- Enquanto o Pix automático (Mercado Pago) não está ligado, o pagamento é
-- combinado pelo WhatsApp e o Admin confirma no app — o que ativa o banner ou
-- libera as +50 operações (mesma função usada pelo webhook do Pix depois).
-- -----------------------------------------------------------------------------
create function public.criar_promocao(
  p_pdv_id          uuid,
  p_titulo          text,
  p_descricao       text,
  p_link            text,
  p_arte_path       text,
  p_palavras_chave  text[],
  p_visualizacoes   integer
)
returns uuid   -- id do pagamento pendente
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_promo  uuid;
  v_pag    uuid;
  v_valor  integer;
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  v_valor := case p_visualizacoes when 100 then 1000 when 250 then 2500 when 500 then 5000 end;
  if v_valor is null then
    raise exception 'pacote_invalido';
  end if;
  if length(btrim(coalesce(p_titulo, ''))) = 0 then
    raise exception 'titulo_obrigatorio';
  end if;
  if p_arte_path is not null and p_arte_path not like p_pdv_id::text || '/%' then
    raise exception 'arte_invalida';
  end if;
  if (select count(*) from public.promocoes where pdv_id = p_pdv_id and status = 'aguardando_pagamento') >= 5 then
    raise exception 'promocoes_pendentes_demais';
  end if;

  insert into public.promocoes (pdv_id, loja_id, titulo, descricao, link, arte_path, origem_arte, palavras_chave)
  values (p_pdv_id,
          (select l.id from public.lojas l where l.pdv_id = p_pdv_id and l.ativa order by l.created_at limit 1),
          left(btrim(p_titulo), 80), nullif(left(btrim(p_descricao), 500), ''),
          nullif(btrim(p_link), ''), p_arte_path, 'propria',
          coalesce((select array_agg(distinct left(btrim(k), 40)) from unnest(p_palavras_chave) k
                    where length(btrim(k)) > 0), '{}'))
  returning id into v_promo;

  insert into public.pagamentos (usuario_id, pdv_id, tipo, promocao_id, quantidade, valor_centavos, provedor)
  values (auth.uid(), p_pdv_id, 'pacote_visualizacoes', v_promo, p_visualizacoes, v_valor, 'manual')
  returning id into v_pag;
  return v_pag;
end;
$$;

create function public.comprar_pacote_operacoes(p_pdv_id uuid, p_loja_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv  public.pdvs%rowtype;
  v_pag  uuid;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or v_pdv.dono_id <> auth.uid() then
    raise exception 'sem_permissao';
  end if;
  if v_pdv.status <> 'aprovado' then
    raise exception 'pdv_nao_verificado';
  end if;
  insert into public.pagamentos (usuario_id, pdv_id, tipo, loja_id, quantidade, valor_centavos, provedor)
  values (auth.uid(), p_pdv_id, 'pacote_operacoes',
          case when v_pdv.modo_rede then null else p_loja_id end, 50, 1000, 'manual')
  returning id into v_pag;
  return v_pag;
end;
$$;

-- Promoções do PDV, com o pagamento pendente (se houver).
create function public.minhas_promocoes(p_pdv_id uuid)
returns table (
  id                         uuid,
  titulo                     text,
  descricao                  text,
  link                       text,
  arte_path                  text,
  palavras_chave             text[],
  status                     public.status_promocao,
  visualizacoes_contratadas  integer,
  visualizacoes_exibidas     integer,
  pagamento_pendente_id      uuid,
  valor_pendente_centavos    integer,
  visualizacoes_pendentes    integer,
  created_at                 timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select pr.id, pr.titulo, pr.descricao, pr.link, pr.arte_path, pr.palavras_chave, pr.status,
           pr.visualizacoes_contratadas, pr.visualizacoes_exibidas,
           pg.id, pg.valor_centavos, pg.quantidade, pr.created_at
    from public.promocoes pr
    left join lateral (
      select g.id, g.valor_centavos, g.quantidade from public.pagamentos g
      where g.promocao_id = pr.id and g.status = 'pendente'
      order by g.created_at desc limit 1
    ) pg on true
    where pr.pdv_id = p_pdv_id
    order by pr.created_at desc;
end;
$$;

-- Admin: pagamentos esperando confirmação.
create function public.pagamentos_pendentes()
returns table (
  id              uuid,
  tipo            public.tipo_pagamento,
  pdv_nome        text,
  descricao       text,
  quantidade      integer,
  valor_centavos  integer,
  dono_nome       text,
  dono_email      text,
  created_at      timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select g.id, g.tipo, p.nome_fantasia,
           case when g.tipo = 'pacote_visualizacoes' then 'Banner: ' || pr.titulo else '+50 operações' end,
           g.quantidade, g.valor_centavos, u.nome, u.email, g.created_at
    from public.pagamentos g
    join public.pdvs p on p.id = g.pdv_id
    left join public.promocoes pr on pr.id = g.promocao_id
    left join public.usuarios u on u.id = g.usuario_id
    where g.status = 'pendente'
    order by g.created_at;
end;
$$;

create function public.admin_confirmar_pagamento(p_pagamento_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  perform public.confirmar_pagamento(p_pagamento_id, 'manual-' || p_pagamento_id::text);
end;
$$;

create function public.admin_cancelar_pagamento(p_pagamento_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pagamentos set status = 'cancelado' where id = p_pagamento_id and status = 'pendente';
end;
$$;

-- Encerrar promoção pelo dono. Pedidos de pagamento em aberto são cancelados.
-- Se já houve pagamento, a promoção fica no histórico (pausada) — o registro
-- financeiro não pode perder a referência; senão, é apagada de vez.
create function public.encerrar_promocao(p_promocao_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv uuid;
begin
  select pdv_id into v_pdv from public.promocoes where id = p_promocao_id;
  if v_pdv is null or not public.eh_dono_pdv(v_pdv) then
    raise exception 'sem_permissao';
  end if;
  if exists (select 1 from public.pagamentos where promocao_id = p_promocao_id and status = 'pago') then
    update public.pagamentos set status = 'cancelado' where promocao_id = p_promocao_id and status = 'pendente';
    update public.promocoes set status = 'pausada' where id = p_promocao_id;
    return 'pausada';
  end if;
  delete from public.pagamentos where promocao_id = p_promocao_id;
  delete from public.promocoes where id = p_promocao_id;
  return 'excluida';
end;
$$;

revoke execute on function
  public.minhas_lojas(uuid), public.atualizar_pdv(uuid, text, text),
  public.atualizar_loja(uuid, text, text, text, text, text, text),
  public.criar_promocao(uuid, text, text, text, text, text[], integer),
  public.comprar_pacote_operacoes(uuid, uuid), public.minhas_promocoes(uuid),
  public.pagamentos_pendentes(), public.admin_confirmar_pagamento(uuid), public.admin_cancelar_pagamento(uuid),
  public.encerrar_promocao(uuid)
  from public, anon;
grant execute on function
  public.minhas_lojas(uuid), public.atualizar_pdv(uuid, text, text),
  public.atualizar_loja(uuid, text, text, text, text, text, text),
  public.criar_promocao(uuid, text, text, text, text, text[], integer),
  public.comprar_pacote_operacoes(uuid, uuid), public.minhas_promocoes(uuid),
  public.pagamentos_pendentes(), public.admin_confirmar_pagamento(uuid), public.admin_cancelar_pagamento(uuid),
  public.encerrar_promocao(uuid)
  to authenticated, service_role;

-- >>>>>>>>>> 20261010001700_lancamentos_repetidos.sql
-- =============================================================================
-- Lançamentos repetidos (decisão do fundador)
--
-- 1. No banco, o mesmo produto no mesmo local, no mesmo dia e pelo mesmo preço
--    é UM lançamento só: os repetidos são apagados e não entram mais. Dias ou
--    preços diferentes continuam todos guardados (é a história do preço).
-- 2. Na busca, para cada produto em cada local aparece só o lançamento mais
--    recente.
--
-- "Local": a loja cadastrada; sem loja, o CNPJ da nota fiscal; sem nota, o
-- nome + endereço digitados. "Dia": a data da compra na NF; nos outros, o dia
-- do lançamento (horário de Brasília). O preço oficial do PDV já é um item só
-- por loja (atualizado no lugar) e não entra nesta limpeza.
-- =============================================================================

create function public.local_cotacao(
  p_loja_id uuid, p_chave char(44), p_nome text, p_endereco text
)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_loja_id is not null then 'loja:' || p_loja_id::text
    when p_chave is not null then 'cnpj:' || substring(p_chave from 7 for 14)
    else 'livre:' || coalesce(public.normalizar(p_nome), '') || '|' || coalesce(public.normalizar(p_endereco), '')
  end
$$;

create function public.dia_cotacao(p_data_nf date, p_criado timestamptz)
returns date
language sql
immutable
set search_path = ''
as $$
  select coalesce(p_data_nf, (p_criado at time zone 'America/Sao_Paulo')::date)
$$;

create index cotacoes_local_produto_idx on public.cotacoes
  (public.local_cotacao(loja_id, chave_acesso_nf, pdv_nome_livre, pdv_endereco_livre), produto_busca);

-- ---------------------------------------------------------------------------
-- Limpeza do que já existe: fica o primeiro lançamento de cada grupo igual.
-- Os repetidos saem também do histórico (são cópias idênticas — contariam em
-- dobro numa média de preços). O apagar não gera linha "excluido".
-- ---------------------------------------------------------------------------
create temporary table _repetidos as
select id from (
  select c.id,
         row_number() over (
           partition by public.local_cotacao(c.loja_id, c.chave_acesso_nf, c.pdv_nome_livre, c.pdv_endereco_livre),
                        c.produto_busca, c.preco_centavos, public.dia_cotacao(c.data_nf, c.created_at)
           order by c.created_at, c.id
         ) as n
  from public.cotacoes c
  where c.fonte not in ('pdv_manual', 'pdv_excel')
) x
where x.n > 1;

alter table public.cotacoes disable trigger cotacoes_historico;
delete from public.cotacoes where id in (select id from _repetidos);
alter table public.cotacoes enable trigger cotacoes_historico;
delete from public.historico_precos where cotacao_id in (select id from _repetidos);
drop table _repetidos;

-- ---------------------------------------------------------------------------
-- Daqui para a frente: o lançamento igual a um que já existe é ignorado
-- (não dá erro — a nota é aceita, só o item repetido não entra de novo).
-- ---------------------------------------------------------------------------
create function public._ignorar_lancamento_repetido()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.fonte in ('pdv_manual', 'pdv_excel') then
    return new;
  end if;
  if exists (
    select 1 from public.cotacoes c
     where public.local_cotacao(c.loja_id, c.chave_acesso_nf, c.pdv_nome_livre, c.pdv_endereco_livre)
           = public.local_cotacao(new.loja_id, new.chave_acesso_nf, new.pdv_nome_livre, new.pdv_endereco_livre)
       and c.produto_busca = public.normalizar(new.produto)
       and c.preco_centavos = new.preco_centavos
       and c.fonte not in ('pdv_manual', 'pdv_excel')
       and public.dia_cotacao(c.data_nf, c.created_at) = public.dia_cotacao(new.data_nf, coalesce(new.created_at, now()))
  ) then
    return null;
  end if;
  return new;
end;
$$;

revoke execute on function public._ignorar_lancamento_repetido() from public, anon, authenticated;

create trigger cotacoes_ignorar_repetido
  before insert on public.cotacoes
  for each row execute function public._ignorar_lancamento_repetido();

-- ---------------------------------------------------------------------------
-- Busca: só o lançamento mais recente de cada produto em cada local.
-- Mais recente = maior dia (data da compra na NF; nos outros, a última
-- alteração); no empate, o preço oficial do PDV, depois o último enviado.
-- ---------------------------------------------------------------------------
create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    cross join termo
    cross join palavras
    where (l.id is null or l.ativa)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

-- >>>>>>>>>> 20261012001800_limite_catalogo.sql
-- =============================================================================
-- Limite por TAMANHO DO CATÁLOGO (substitui a cota de 50 operações/mês)
--
-- Decisão do fundador: comerciantes com muitos itens estouravam a cota só para
-- cadastrar o catálogo, e MEIs/prestadores nunca chegariam perto dela.
--
--  * Limite = itens ATIVOS (não excluídos e dentro da validade). Varejo: por
--    loja. Rede: catálogo único da rede (não multiplica pelo nº de lojas).
--  * Só CRIAR item novo é conferido. Subir/baixar preço, renovar validade,
--    mudar OBS/unidade e excluir nunca contam e nunca são bloqueados.
--  * Faixas em `planos` e prazos em `configuracao_app`: ajustáveis por SQL,
--    sem publicar app novo.
--  * Parceiro fundador (piloto Petrópolis): `fundador_ate` = cadastro + 90 dias;
--    até lá vale o plano "mercado". Depois, nada sai do ar: só não cria itens
--    novos acima do limite do plano.
--  * Cobrança: nenhuma por enquanto. "Quero ser avisado" grava em `interesse_planos`.
--    `pagamentos` fica intacta (pacotes de banner continuam iguais).
--  * Serviços (MEIs): `unidade` e `a_partir_de` nas cotações.
--  * `operacoes_log` continua só para medição (view `uso_pdv_mensal`).
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Configuração: planos e parâmetros do app (somente leitura para o app)
-- -----------------------------------------------------------------------------
create table if not exists public.planos (
  codigo                     text primary key,
  nome                       text not null,
  limite_itens               integer not null check (limite_itens > 0),
  -- Preço de referência exibido em "Ver planos" (null = a definir). Não há cobrança ainda.
  preco_referencia_centavos  integer check (preco_referencia_centavos is null or preco_referencia_centavos >= 0),
  ordem                      integer not null default 0,
  ativo                      boolean not null default true
);
insert into public.planos (codigo, nome, limite_itens, preco_referencia_centavos, ordem) values
  ('gratis',  'Grátis',  30,   0,    1),
  ('loja',    'Loja',    300,  null, 2),
  ('mercado', 'Mercado', 3000, null, 3)
on conflict (codigo) do nothing;

create table if not exists public.configuracao_app (
  chave      text primary key,
  valor      jsonb not null,
  descricao  text
);
insert into public.configuracao_app (chave, valor, descricao) values
  ('fundador_ativo', 'true', 'Piloto: PDV novo ganha o período de parceiro fundador.'),
  ('fundador_dias', '90', 'Duração do período de parceiro fundador, em dias a partir do cadastro.'),
  ('fundador_plano', '"mercado"', 'Plano cujo limite vale durante o período de parceiro fundador.'),
  ('fundador_aviso_dias', '7', 'Quantos dias antes do fim o app avisa o PDV.'),
  ('plano_inicial', '"gratis"', 'Plano de todo PDV novo.')
on conflict (chave) do nothing;

alter table public.planos enable row level security;
alter table public.configuracao_app enable row level security;
drop policy if exists planos_select on public.planos;
create policy planos_select on public.planos for select to authenticated using (true);
drop policy if exists configuracao_select on public.configuracao_app;
create policy configuracao_select on public.configuracao_app for select to authenticated using (true);
revoke insert, update, delete, truncate on public.planos, public.configuracao_app from authenticated, anon;
revoke select on public.planos, public.configuracao_app from anon;
grant select on public.planos, public.configuracao_app to authenticated;

-- Lê um parâmetro de configuracao_app (com valor padrão).
create or replace function public.config_app(p_chave text, p_padrao jsonb)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select valor from public.configuracao_app where chave = p_chave), p_padrao)
$$;

-- -----------------------------------------------------------------------------
-- 2. PDV: plano e período de parceiro fundador
-- -----------------------------------------------------------------------------
alter table public.pdvs add column if not exists plano text not null default 'gratis';
alter table public.pdvs add column if not exists fundador_ate date;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'pdvs_plano_fk') then
    alter table public.pdvs add constraint pdvs_plano_fk foreign key (plano) references public.planos (codigo);
  end if;
end $$;
-- O dono vê, mas não altera (plano e fundador_ate não entram no grant de update).
grant select (plano, fundador_ate) on public.pdvs to authenticated;

-- PDVs que já existem: 90 dias a partir desta migração (uma vez só).
do $$ begin
  if not exists (select 1 from public.configuracao_app where chave = 'fundador_migracao_feita') then
    update public.pdvs
       set fundador_ate = public.hoje() + (public.config_app('fundador_dias', '90'))::text::integer
     where fundador_ate is null;
    insert into public.configuracao_app (chave, valor, descricao)
    values ('fundador_migracao_feita', to_jsonb(public.hoje()), 'PDVs existentes receberam o período de fundador.');
  end if;
end $$;

-- PDV novo: plano inicial e, durante o piloto, o período de fundador.
create or replace function public._pdv_plano_inicial()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.plano := coalesce(nullif(new.plano, ''), public.config_app('plano_inicial', '"gratis"') #>> '{}');
  if new.fundador_ate is null and (public.config_app('fundador_ativo', 'true'))::text::boolean then
    new.fundador_ate := (coalesce(new.created_at, now()) at time zone 'America/Sao_Paulo')::date
                        + (public.config_app('fundador_dias', '90'))::text::integer;
  end if;
  return new;
end;
$$;
drop trigger if exists pdvs_plano_inicial on public.pdvs;
create trigger pdvs_plano_inicial before insert on public.pdvs
  for each row execute function public._pdv_plano_inicial();

-- -----------------------------------------------------------------------------
-- 3. Interesse nos planos pagos ("Quero ser avisado")
-- -----------------------------------------------------------------------------
create table if not exists public.interesse_planos (
  id          bigint generated always as identity primary key,
  pdv_id      uuid not null references public.pdvs (id) on delete cascade,
  plano       text not null references public.planos (codigo),
  usuario_id  uuid not null default auth.uid() references public.usuarios (id) on delete cascade,
  created_at  timestamptz not null default now()
);
create unique index if not exists interesse_planos_uidx on public.interesse_planos (pdv_id, plano);
alter table public.interesse_planos enable row level security;
drop policy if exists interesse_insert on public.interesse_planos;
create policy interesse_insert on public.interesse_planos for insert to authenticated
  with check (public.eh_dono_pdv(pdv_id) and usuario_id = auth.uid());
drop policy if exists interesse_select on public.interesse_planos;
create policy interesse_select on public.interesse_planos for select to authenticated
  using (public.eh_dono_pdv(pdv_id) or public.is_admin());
revoke update, delete, truncate on public.interesse_planos from authenticated, anon;
revoke all on public.interesse_planos from anon;
grant select, insert on public.interesse_planos to authenticated;

-- Registra (uma vez por plano) o interesse do PDV. Respeita a RLS (security invoker).
create or replace function public.registrar_interesse_plano(p_pdv_id uuid, p_plano text)
returns void
language sql
security invoker
set search_path = ''
as $$
  insert into public.interesse_planos (pdv_id, plano) values (p_pdv_id, p_plano)
  on conflict (pdv_id, plano) do nothing
$$;

-- -----------------------------------------------------------------------------
-- 4. Serviços e unidades nas cotações
-- -----------------------------------------------------------------------------
do $$ begin
  if not exists (select 1 from pg_type where typname = 'unidade_medida' and typnamespace = 'public'::regnamespace) then
    create type public.unidade_medida as enum
      ('unidade', 'kg', 'litro', 'metro', 'm2', 'hora', 'visita', 'diaria', 'servico');
  end if;
end $$;
alter table public.cotacoes add column if not exists unidade public.unidade_medida not null default 'unidade';
alter table public.cotacoes add column if not exists a_partir_de boolean not null default false;
grant select (unidade, a_partir_de) on public.cotacoes to authenticated;

alter table public.historico_precos add column if not exists unidade public.unidade_medida;
alter table public.historico_precos add column if not exists a_partir_de boolean;

-- O histórico guarda também a unidade e o "a partir de".
create or replace function public._registrar_historico()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c     public.cotacoes%rowtype;
  v_op    text;
  v_pdv   uuid;
  v_cnpj  char(14);
  v_nome  text;
  v_end   text;
begin
  if tg_op = 'DELETE' then
    v_c := old;
    v_op := 'excluido';
  else
    v_c := new;
    v_op := case when tg_op = 'INSERT' then 'criado' else 'alterado' end;
    -- Atualização que não muda nada relevante não vira histórico.
    if tg_op = 'UPDATE'
       and old.preco_centavos = new.preco_centavos
       and old.produto = new.produto
       and old.validade is not distinct from new.validade
       and old.obs is not distinct from new.obs
       and old.unidade is not distinct from new.unidade
       and old.a_partir_de is not distinct from new.a_partir_de then
      return null;
    end if;
  end if;

  if v_c.loja_id is not null then
    select p.id, p.cnpj, p.nome_fantasia, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
      into v_pdv, v_cnpj, v_nome, v_end
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = v_c.loja_id;
  end if;
  v_cnpj := coalesce(v_cnpj, substring(v_c.chave_acesso_nf from 7 for 14));
  v_nome := coalesce(v_nome, v_c.pdv_nome_livre);
  v_end  := coalesce(v_end, v_c.pdv_endereco_livre);

  insert into public.historico_precos
    (operacao, cotacao_id, loja_id, pdv_id, cnpj, pdv_nome, pdv_endereco, produto, produto_busca,
     preco_centavos, validade, data_nf, obs, fonte, chave_acesso_nf, enviado_por, lote_id, unidade, a_partir_de)
  values
    (v_op, v_c.id, v_c.loja_id, v_pdv, v_cnpj, v_nome, v_end, v_c.produto, v_c.produto_busca,
     v_c.preco_centavos, v_c.validade, v_c.data_nf, v_c.obs, v_c.fonte, v_c.chave_acesso_nf,
     v_c.enviado_por, v_c.lote_id, v_c.unidade, v_c.a_partir_de);
  return null;
end;
$$;

-- -----------------------------------------------------------------------------
-- 5. Limite do catálogo
-- -----------------------------------------------------------------------------

-- Plano que vale hoje: o de fundador (enquanto durar) ou o contratado.
create or replace function public._plano_efetivo(p_pdv public.pdvs)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when p_pdv.fundador_ate is not null and p_pdv.fundador_ate >= public.hoje()
      then public.config_app('fundador_plano', '"mercado"') #>> '{}'
    else p_pdv.plano
  end
$$;

-- Itens ativos da carteira: modo rede = catálogo único da rede; varejo = a loja.
create or replace function public._itens_ativos(p_pdv public.pdvs, p_carteira uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(distinct c.produto_busca)::integer
  from public.cotacoes c
  join public.lojas l on l.id = c.loja_id
  where l.pdv_id = p_pdv.id
    and c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and (p_carteira is null or c.loja_id = p_carteira)
$$;

-- Situação do catálogo para o painel do PDV (só o dono ou o Admin).
-- p_loja_id é ignorado em modo rede e obrigatório em modo varejo.
drop function if exists public.status_catalogo(uuid, uuid);
create function public.status_catalogo(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  plano                text,
  plano_nome           text,
  limite_plano         integer,
  plano_efetivo        text,
  plano_efetivo_nome   text,
  limite               integer,
  itens_ativos         integer,
  disponiveis          integer,
  fundador_ate         date,
  aviso_fundador_dias  integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_ativos    integer;
  v_efetivo   text;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not (v_pdv.dono_id = auth.uid() or public.is_admin()) then
    raise exception 'sem_permissao';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  v_efetivo := public._plano_efetivo(v_pdv);
  return query
    select v_pdv.plano, pc.nome, pc.limite_itens, v_efetivo, pe.nome, pe.limite_itens, v_ativos,
           greatest(pe.limite_itens - v_ativos, 0), v_pdv.fundador_ate,
           (public.config_app('fundador_aviso_dias', '7'))::text::integer
    from public.planos pc, public.planos pe
    where pc.codigo = v_pdv.plano and pe.codigo = v_efetivo;
end;
$$;

-- -----------------------------------------------------------------------------
-- 6. Salvar/importar preços do PDV — sem cota de operações; só CRIAR é limitado
--
-- Mesma rotina para edição manual (1 item) e planilha (N itens). O produto
-- normalizado é a chave dentro da loja: se já existe (mesmo vencido), atualiza.
--   * Atualizações nunca são bloqueadas e nunca ficam de fora.
--   * Itens novos entram, na ordem da planilha, até o espaço disponível.
--     Edição manual (1 item) acima do limite: erro 'limite_catalogo'.
--     Planilha: grava as atualizações e os novos que cabem, numa transação só,
--     e devolve a lista dos que ficaram de fora (o app mostra o resumo).
--   * p_simular = true: só o resumo, nada é gravado.
-- Modo rede: o item vai para todas as lojas ativas e conta uma vez.
-- Assinatura e chaves antigas da resposta mantidas (versões antigas do app).
-- -----------------------------------------------------------------------------
create or replace function public.pdv_salvar_precos(
  p_pdv_id   uuid,
  p_loja_id  uuid,
  p_itens    jsonb,
  p_fonte    public.fonte_cotacao default 'pdv_manual',
  p_simular  boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv          public.pdvs%rowtype;
  v_lojas        uuid[];
  v_hoje         date := public.hoje();
  v_lote         uuid := gen_random_uuid();
  v_invalidos    jsonb;
  v_carteira     uuid;
  v_efetivo      text;
  v_plano_nome   text;
  v_limite       integer;
  v_ativos       integer;
  v_disponiveis  integer;
  v_resumo       record;
  v_fora         jsonb;
  v_n_fora       integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'fonte_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 5000 then
    raise exception 'itens_demais';
  end if;

  -- Trava o PDV: duas importações ao mesmo tempo não furam o limite.
  select * into v_pdv from public.pdvs where id = p_pdv_id for update;
  if not found or v_pdv.dono_id <> auth.uid() then
    raise exception 'sem_permissao';
  end if;

  if v_pdv.modo_rede then
    select array_agg(id order by created_at) into v_lojas
    from public.lojas where pdv_id = p_pdv_id and ativa;
  else
    select array_agg(id) into v_lojas
    from public.lojas where id = p_loja_id and pdv_id = p_pdv_id and ativa;
  end if;
  if v_lojas is null then
    raise exception 'loja_invalida';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);

  if to_regclass('pg_temp._itens') is not null then
    drop table pg_temp._itens;
  end if;
  create temp table _itens (
    ord bigint, produto text, norm text, preco integer, validade date, obs text,
    unidade text, a_partir_de boolean, tipo public.tipo_operacao, entra boolean default true
  ) on commit drop;

  insert into _itens (ord, produto, norm, preco, validade, obs, unidade, a_partir_de)
  select e.ord,
         btrim(e.item ->> 'produto'),
         public.normalizar(e.item ->> 'produto'),
         (e.item ->> 'preco_centavos')::integer,
         coalesce((e.item ->> 'validade')::date, v_hoje + public.validade_maxima_dias()),
         nullif(btrim(e.item ->> 'obs'), ''),
         coalesce(nullif(btrim(e.item ->> 'unidade'), ''), 'unidade'),
         coalesce((e.item ->> 'a_partir_de')::boolean, false)
  from jsonb_array_elements(p_itens) with ordinality as e(item, ord);

  -- Validação: devolve TODAS as linhas com problema de uma vez (útil p/ planilha).
  select jsonb_agg(jsonb_build_object('linha', ord, 'erro', erro) order by ord) into v_invalidos
  from (
    select ord,
      case
        when produto is null or norm = '' then 'produto_vazio'
        when length(produto) > 200 then 'produto_longo'
        when preco is null or preco <= 0 then 'preco_invalido'
        when preco >= 100000000 then 'preco_invalido'
        when validade < v_hoje then 'validade_passada'
        when validade > v_hoje + public.validade_maxima_dias() then 'validade_maior_que_30_dias'
        when length(obs) > 140 then 'obs_longa'
        when unidade not in (select unnest(enum_range(null::public.unidade_medida))::text) then 'unidade_invalida'
        when count(*) over (partition by norm) > 1 then 'produto_duplicado'
      end as erro
    from _itens
  ) v
  where erro is not null;
  if v_invalidos is not null then
    raise exception 'itens_invalidos' using detail = v_invalidos::text;
  end if;

  -- Classifica contra o que já existe nas lojas-alvo (o maior preço entre elas).
  update _itens i
     set tipo = case
           when atual.existe is null then 'criar_item'
           when i.preco > atual.preco then 'aumentar_preco'
           when i.preco < atual.preco then 'diminuir_preco'
           else 'editar_dados'
         end::public.tipo_operacao
  from (
    select i2.ord, max(c.preco_centavos) as preco, bool_or(true) as existe
    from _itens i2
    left join public.cotacoes c
      on c.loja_id = any (v_lojas) and c.produto_busca = i2.norm and c.fonte in ('pdv_manual', 'pdv_excel')
    where c.id is not null
    group by i2.ord
  ) atual
  where atual.ord = i.ord;
  update _itens set tipo = 'criar_item' where tipo is null;

  -- Limite: só os itens NOVOS disputam o espaço disponível, na ordem da planilha.
  v_efetivo := public._plano_efetivo(v_pdv);
  select limite_itens, nome into v_limite, v_plano_nome from public.planos where codigo = v_efetivo;
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  v_disponiveis := greatest(coalesce(v_limite, 0) - v_ativos, 0);

  update _itens i set entra = false
  from (
    select ord, row_number() over (order by ord) as n from _itens where tipo = 'criar_item'
  ) novos
  where novos.ord = i.ord and novos.n > v_disponiveis;

  select coalesce(jsonb_agg(jsonb_build_object('linha', ord, 'produto', produto) order by ord), '[]'::jsonb),
         count(*)
    into v_fora, v_n_fora
  from _itens where not entra;

  if v_n_fora > 0 and p_fonte = 'pdv_manual' and not p_simular then
    raise exception 'limite_catalogo'
      using detail = jsonb_build_object('limite', v_limite, 'plano', v_plano_nome, 'itens_ativos', v_ativos)::text;
  end if;

  select count(*) filter (where tipo = 'criar_item' and entra)  as criados,
         count(*) filter (where tipo = 'aumentar_preco')        as aumentados,
         count(*) filter (where tipo = 'diminuir_preco')        as diminuidos,
         count(*) filter (where tipo = 'editar_dados')          as inalterados
  into v_resumo
  from _itens;

  if not p_simular then
    insert into public.cotacoes as c
      (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id)
    select l.loja_id, i.produto, i.preco, i.validade, i.obs, i.unidade::public.unidade_medida, i.a_partir_de,
           p_fonte, auth.uid(), v_lote
    from _itens i
    cross join unnest(v_lojas) as l(loja_id)
    where i.entra
    on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
    do update set
      produto        = excluded.produto,
      preco_centavos = excluded.preco_centavos,
      validade       = excluded.validade,
      obs            = excluded.obs,
      unidade        = excluded.unidade,
      a_partir_de    = excluded.a_partir_de,
      fonte          = excluded.fonte,
      enviado_por    = excluded.enviado_por,
      lote_id        = excluded.lote_id;

    -- Só medição (não bloqueia nada): uma linha por item gravado.
    insert into public.operacoes_log (pdv_id, loja_id, produto, tipo)
    select p_pdv_id, v_carteira, i.produto, i.tipo from _itens i where i.entra order by i.ord;
  end if;

  return jsonb_build_object(
    'simulacao', p_simular,
    'lote_id', case when p_simular then null else v_lote end,
    'criados', v_resumo.criados,
    'aumentados', v_resumo.aumentados,
    'diminuidos', v_resumo.diminuidos,
    'inalterados', v_resumo.inalterados,
    'fora_do_limite', v_n_fora,
    'itens_fora', v_fora,
    'limite', v_limite,
    'plano', v_efetivo,
    'plano_nome', v_plano_nome,
    'itens_ativos', v_ativos + v_resumo.criados,
    'disponiveis', greatest(v_disponiveis - v_resumo.criados, 0),
    -- Chaves da cota antiga (apps antigos): nada é cobrado.
    'operacoes', v_resumo.criados,
    'restantes', greatest(v_disponiveis - v_resumo.criados, 0),
    'cabe_na_cota', v_n_fora = 0,
    'pacotes_necessarios', 0
  );
end;
$$;

-- Excluir: sempre permitido (libera espaço). Só troca o comentário: a função continua igual.
comment on function public.pdv_excluir_item(uuid) is
  'Exclui o item (todas as lojas em modo rede). Nunca bloqueado; libera espaço no limite do catálogo.';

-- -----------------------------------------------------------------------------
-- 7. Cota antiga desativada
-- -----------------------------------------------------------------------------
-- cota_status fica para versões antigas do app, agora mostrando o limite do
-- catálogo (gratis = limite, gratis_usadas = itens ativos, restantes = espaço livre).
create or replace function public.cota_status(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  loja_id           uuid,
  gratis            integer,
  gratis_usadas     integer,
  saldo_pacotes     integer,
  pacote_vence_em   timestamptz,
  restantes         integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not (v_pdv.dono_id = auth.uid() or public.is_admin()) then
    raise exception 'sem_permissao';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);
  return query
    select v_carteira, s.limite, s.itens_ativos, 0, null::timestamptz, s.disponiveis
    from public.status_catalogo(p_pdv_id, p_loja_id) s;
end;
$$;
comment on function public.cota_status(uuid, uuid) is
  'OBSOLETA: só para apps antigos. Use status_catalogo().';

-- Pacote de +50 operações não existe mais (a tabela pagamentos continua intacta).
drop function if exists public.comprar_pacote_operacoes(uuid, uuid);
drop function if exists public._gratis_usadas(uuid, uuid);
drop function if exists public._pacotes_ativos(uuid, uuid);
drop function if exists public.cota_gratis_mensal();
drop function if exists public.operacoes_por_pacote();

-- -----------------------------------------------------------------------------
-- 8. Busca e painel com unidade / "a partir de"
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_cotacoes(text, double precision, double precision, integer);
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    cross join termo
    cross join palavras
    where (l.id is null or l.ativa)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;
revoke execute on function public.buscar_cotacoes(text, double precision, double precision, integer) from public, anon;
grant execute on function public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated, service_role;

drop function if exists public.meus_precos(uuid, uuid);
create function public.meus_precos(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  id              uuid,
  loja_id         uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  updated_at      timestamptz,
  unidade         public.unidade_medida,
  a_partir_de     boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rede boolean;
begin
  select p.modo_rede into v_rede from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  return query
    select distinct on (c.produto_busca)
           c.id, c.loja_id, c.produto, c.preco_centavos, c.validade, c.obs, c.updated_at, c.unidade, c.a_partir_de
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    where l.pdv_id = p_pdv_id
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and (v_rede or p_loja_id is null or c.loja_id = p_loja_id)
    order by c.produto_busca, c.preco_centavos desc;
end;
$$;

-- -----------------------------------------------------------------------------
-- 9. Medição de uso por PDV e mês (para ajustar as faixas com dados reais)
-- -----------------------------------------------------------------------------
create or replace view public.uso_pdv_mensal with (security_invoker = true) as
select o.pdv_id,
       p.nome_fantasia,
       o.competencia                                          as mes,
       count(*) filter (where o.tipo = 'criar_item')         as criacoes,
       count(*) filter (where o.tipo = 'aumentar_preco')     as aumentos,
       count(*) filter (where o.tipo = 'diminuir_preco')     as reducoes,
       count(*) filter (where o.tipo = 'editar_dados')       as edicoes,
       count(*) filter (where o.tipo = 'excluir_item')       as exclusoes,
       -- Itens ativos HOJE (o tamanho atual do catálogo, todas as lojas).
       (select count(distinct c.produto_busca)
          from public.cotacoes c join public.lojas l on l.id = c.loja_id
         where l.pdv_id = o.pdv_id and c.fonte in ('pdv_manual', 'pdv_excel')
           and c.validade >= public.hoje())                  as itens_ativos
from public.operacoes_log o
join public.pdvs p on p.id = o.pdv_id
group by o.pdv_id, p.nome_fantasia, o.competencia;
revoke all on public.uso_pdv_mensal from anon;
grant select on public.uso_pdv_mensal to authenticated;

-- -----------------------------------------------------------------------------
-- Permissões das funções
-- -----------------------------------------------------------------------------
revoke execute on function
  public.config_app(text, jsonb), public._plano_efetivo(public.pdvs), public._itens_ativos(public.pdvs, uuid),
  public._pdv_plano_inicial()
  from public, anon, authenticated;
revoke execute on function
  public.status_catalogo(uuid, uuid), public.registrar_interesse_plano(uuid, text),
  public.meus_precos(uuid, uuid)
  from public, anon;
grant execute on function
  public.status_catalogo(uuid, uuid), public.registrar_interesse_plano(uuid, text),
  public.meus_precos(uuid, uuid)
  to authenticated, service_role;

-- >>>>>>>>>> 20261013001900_preco_confiavel.sql
-- =============================================================================
-- Preço confiável: avisos, selo prudente, combos e denúncia leve
--
-- Caso real: NF do Burger King com "Pão, carne e queijo" a R$ 4,00 — o valor
-- rateado de um combo de R$ 31 — apareceu como "mais barato". Preço de NF pode
-- refletir combo, promoção casada, rateio, fidelidade ou preço de balcão.
--
--  * cotacoes.parte_de_combo: marcado no envio da NF; nunca recebe o selo.
--  * denuncias_preco: "Esse preço não confere" (1 por pessoa por cotação).
--    Com N denúncias (configuracao_app.denuncias_limite) o card mostra
--    "Confira na loja" e perde o selo. Nada é apagado automaticamente.
--  * Parâmetros do selo "Menor preço lançado" (preço atípico e preferência por
--    PDV cadastrado) em configuracao_app — o app aplica a regra.
--  * Visão denuncias_mais_frequentes para o Admin.
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Parâmetros (ajustáveis por SQL, sem publicar app)
-- -----------------------------------------------------------------------------
insert into public.configuracao_app (chave, valor, descricao) values
  ('preco_atipico_fracao', '0.4',
   'Preço abaixo desta fração da mediana dos demais resultados da busca é atípico (sem selo, "Confira na loja").'),
  ('preco_atipico_min_resultados', '3', 'Mínimo de resultados na busca para aplicar o detector de preço atípico.'),
  ('selo_tolerancia_pdv', '0.05', 'Selo prefere PDV cadastrado quando o preço dele é até esta fração acima do menor.'),
  ('denuncias_limite', '3', 'Denúncias "Esse preço não confere" para o card mostrar "Confira na loja" e perder o selo.')
on conflict (chave) do nothing;

-- -----------------------------------------------------------------------------
-- 2. Item de combo (marcado no envio da NF)
-- -----------------------------------------------------------------------------
alter table public.cotacoes add column if not exists parte_de_combo boolean not null default false;
grant select (parte_de_combo) on public.cotacoes to authenticated;
alter table public.historico_precos add column if not exists parte_de_combo boolean;

-- O histórico guarda também se o item era de combo.
create or replace function public._registrar_historico()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c     public.cotacoes%rowtype;
  v_op    text;
  v_pdv   uuid;
  v_cnpj  char(14);
  v_nome  text;
  v_end   text;
begin
  if tg_op = 'DELETE' then
    v_c := old;
    v_op := 'excluido';
  else
    v_c := new;
    v_op := case when tg_op = 'INSERT' then 'criado' else 'alterado' end;
    -- Atualização que não muda nada relevante não vira histórico.
    if tg_op = 'UPDATE'
       and old.preco_centavos = new.preco_centavos
       and old.produto = new.produto
       and old.validade is not distinct from new.validade
       and old.obs is not distinct from new.obs
       and old.unidade is not distinct from new.unidade
       and old.a_partir_de is not distinct from new.a_partir_de
       and old.parte_de_combo is not distinct from new.parte_de_combo then
      return null;
    end if;
  end if;

  if v_c.loja_id is not null then
    select p.id, p.cnpj, p.nome_fantasia, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
      into v_pdv, v_cnpj, v_nome, v_end
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = v_c.loja_id;
  end if;
  v_cnpj := coalesce(v_cnpj, substring(v_c.chave_acesso_nf from 7 for 14));
  v_nome := coalesce(v_nome, v_c.pdv_nome_livre);
  v_end  := coalesce(v_end, v_c.pdv_endereco_livre);

  insert into public.historico_precos
    (operacao, cotacao_id, loja_id, pdv_id, cnpj, pdv_nome, pdv_endereco, produto, produto_busca,
     preco_centavos, validade, data_nf, obs, fonte, chave_acesso_nf, enviado_por, lote_id, unidade, a_partir_de, parte_de_combo)
  values
    (v_op, v_c.id, v_c.loja_id, v_pdv, v_cnpj, v_nome, v_end, v_c.produto, v_c.produto_busca,
     v_c.preco_centavos, v_c.validade, v_c.data_nf, v_c.obs, v_c.fonte, v_c.chave_acesso_nf,
     v_c.enviado_por, v_c.lote_id, v_c.unidade, v_c.a_partir_de, v_c.parte_de_combo);
  return null;
end;
$$;

create or replace function public.enviar_nota_fiscal(
  p_chave_acesso  text,
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_itens         jsonb,
  p_data_nf       date default null   -- data da compra (emissão da NF); padrão: hoje
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chave  text := nullif(regexp_replace(coalesce(p_chave_acesso, ''), '\D', '', 'g'), '');
  v_lote   uuid := gen_random_uuid();
  v_n      integer;
  v_data   date := coalesce(p_data_nf, public.hoje());
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  -- A chave é obrigatória e precisa ser de verdade: 44 números com dígito verificador
  -- certo, modelo NFC-e (65) ou NF-e (55), emitida no RJ (piloto).
  if v_chave is null then
    raise exception 'chave_obrigatoria';
  end if;
  if not public._chave_nfe_valida(v_chave) or substring(v_chave from 21 for 2) not in ('65', '55') then
    raise exception 'chave_acesso_invalida';
  end if;
  if substring(v_chave from 1 for 2) <> '33' then
    raise exception 'nf_fora_do_rj';
  end if;
  -- Limite de notas por pessoa por dia (evita enxurrada de preços por um app adulterado).
  if (select count(distinct lote_id) from public.cotacoes
      where enviado_por = auth.uid() and fonte = 'usuario_nf' and created_at > now() - interval '1 day')
     >= public.limite_notas_por_dia() then
    raise exception 'limite_notas';
  end if;
  if v_data > public.hoje() then
    raise exception 'data_nf_futura';
  end if;
  -- Nota mais velha que a validade já nasceria fora da busca.
  if v_data < public.hoje() - public.validade_nf_dias() then
    raise exception 'nf_antiga';
  end if;
  -- A chave traz ano/mês de emissão (AAMM, posições 3 a 6).
  if v_chave is not null and substring(v_chave from 3 for 4) <> to_char(v_data, 'YYMM') then
    raise exception 'data_nao_confere';
  end if;
  if v_chave is not null and exists (select 1 from public.cotacoes where chave_acesso_nf = v_chave) then
    raise exception 'nf_ja_enviada';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 500 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) = 0
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade, data_nf,
     fonte, chave_acesso_nf, enviado_por, lote_id, parte_de_combo)
  select p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         v_data + public.validade_nf_dias(),
         v_data,
         'usuario_nf',
         v_chave,
         auth.uid(),
         v_lote,
         -- Marcado por quem enviou: item vendido dentro de um combo (valor pode ser rateado).
         coalesce((e ->> 'parte_de_combo')::boolean, false)
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  return jsonb_build_object('lote_id', v_lote, 'itens', v_n);
end;
$$;

-- -----------------------------------------------------------------------------
-- 3. Denúncia leve: "Esse preço não confere"
-- -----------------------------------------------------------------------------
create table if not exists public.denuncias_preco (
  id          bigint generated always as identity primary key,
  cotacao_id  uuid not null references public.cotacoes (id) on delete cascade,
  usuario_id  uuid not null default auth.uid() references public.usuarios (id) on delete cascade,
  motivo      text check (motivo is null or motivo in ('combo_ou_promocao', 'preco_mudou', 'produto_errado', 'outro')),
  created_at  timestamptz not null default now()
);
-- Cada pessoa denuncia a mesma cotação uma vez só.
create unique index if not exists denuncias_preco_uidx on public.denuncias_preco (cotacao_id, usuario_id);
create index if not exists denuncias_preco_cotacao_idx on public.denuncias_preco (cotacao_id);

alter table public.denuncias_preco enable row level security;
drop policy if exists denuncias_insert on public.denuncias_preco;
create policy denuncias_insert on public.denuncias_preco for insert to authenticated
  with check (usuario_id = auth.uid());
-- Ninguém lê as denúncias dos outros; o Admin lê todas.
drop policy if exists denuncias_select on public.denuncias_preco;
create policy denuncias_select on public.denuncias_preco for select to authenticated
  using (usuario_id = auth.uid() or public.is_admin());
revoke all on public.denuncias_preco from anon;
revoke update, delete, truncate on public.denuncias_preco from authenticated;
grant select, insert on public.denuncias_preco to authenticated;

-- Registra a denúncia; repetir não duplica (devolve false).
create or replace function public.denunciar_preco(p_cotacao_id uuid, p_motivo text default null)
returns boolean
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_n integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  insert into public.denuncias_preco (cotacao_id, motivo)
  values (p_cotacao_id, nullif(btrim(p_motivo), ''))
  on conflict (cotacao_id, usuario_id) do nothing;
  get diagnostics v_n = row_count;
  return v_n > 0;
end;
$$;

-- Total de denúncias de uma cotação (a busca mostra só o número, nunca quem denunciou).
create or replace function public._total_denuncias(p_cotacao_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.denuncias_preco where cotacao_id = p_cotacao_id
$$;

-- Admin: as cotações mais denunciadas (RLS: só o Admin enxerga as denúncias dos outros).
create or replace view public.denuncias_mais_frequentes with (security_invoker = true) as
select d.cotacao_id,
       c.produto,
       c.preco_centavos,
       c.fonte,
       c.parte_de_combo,
       coalesce(p.nome_fantasia, c.pdv_nome_livre)           as pdv_nome,
       count(*)                                               as denuncias,
       count(*) filter (where d.motivo = 'combo_ou_promocao') as combo_ou_promocao,
       count(*) filter (where d.motivo = 'preco_mudou')       as preco_mudou,
       count(*) filter (where d.motivo = 'produto_errado')    as produto_errado,
       count(*) filter (where d.motivo = 'outro' or d.motivo is null) as outros,
       max(d.created_at)                                      as ultima_denuncia
from public.denuncias_preco d
join public.cotacoes c on c.id = d.cotacao_id
left join public.lojas l on l.id = c.loja_id
left join public.pdvs p on p.id = l.pdv_id
group by d.cotacao_id, c.produto, c.preco_centavos, c.fonte, c.parte_de_combo, p.nome_fantasia, c.pdv_nome_livre
order by denuncias desc, ultima_denuncia desc;
revoke all on public.denuncias_mais_frequentes from anon;
grant select on public.denuncias_mais_frequentes to authenticated;

-- -----------------------------------------------------------------------------
-- 4. Busca: devolve parte_de_combo e o total de denúncias
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_cotacoes(text, double precision, double precision, integer);
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    cross join termo
    cross join palavras
    where (l.id is null or l.ativa)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id)
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;
revoke execute on function public.buscar_cotacoes(text, double precision, double precision, integer) from public, anon;
grant execute on function public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated, service_role;

-- A busca (security invoker) usa _total_denuncias: só devolve o número, nunca quem denunciou.
revoke execute on function public._total_denuncias(uuid) from public, anon;
grant execute on function public._total_denuncias(uuid) to authenticated, service_role;
revoke execute on function public.denunciar_preco(uuid, text) from public, anon;
grant execute on function public.denunciar_preco(uuid, text) to authenticated, service_role;

-- >>>>>>>>>> 20261013002000_conta_e_termos.sql
-- =============================================================================
-- Minha conta (exigência da Play Store) e aceite dos termos
--
--  * excluir_minha_conta(): apaga a conta pelo app. Em cascata saem perfil,
--    listas, denúncias, interesses e — para conta de estabelecimento — o PDV,
--    as lojas e a tabela de preços. O histórico de preços fica, sem
--    identificar quem enviou (gatilho LGPD da migração 1400).
--  * atualizar_meu_nome(): editar o nome.
--  * registrar_aceite_termos(): versão dos Termos/Política aceita e quando.
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter table public.usuarios add column if not exists termos_versao text;
alter table public.usuarios add column if not exists termos_aceitos_em timestamptz;

create or replace function public.atualizar_meu_nome(p_nome text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if length(btrim(coalesce(p_nome, ''))) not between 2 and 80 then
    raise exception 'nome_invalido';
  end if;
  update public.usuarios set nome = btrim(p_nome) where id = auth.uid();
end;
$$;

create or replace function public.registrar_aceite_termos(p_versao text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  update public.usuarios
     set termos_versao = left(btrim(p_versao), 20), termos_aceitos_em = now()
   where id = auth.uid();
end;
$$;

-- Ao excluir a conta de um PDV, o banco limpa cotacoes.enviado_por (on delete
-- set null) no meio da cascata, quando o PDV já está saindo: essa limpeza não
-- publica nada e não pode ser barrada pela regra "PDV precisa estar aprovado".
create or replace function public._pdv_precisa_estar_aprovado()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status public.status_verificacao;
begin
  if tg_table_name = 'cotacoes' then
    if new.fonte not in ('pdv_manual', 'pdv_excel') then
      return new;
    end if;
    -- Atualização que só mexe em quem enviou (ex.: conta excluída) não publica preço.
    if tg_op = 'UPDATE'
       and (new.loja_id, new.produto, new.preco_centavos, new.validade, new.obs, new.fonte,
            new.unidade, new.a_partir_de)
           is not distinct from
           (old.loja_id, old.produto, old.preco_centavos, old.validade, old.obs, old.fonte,
            old.unidade, old.a_partir_de) then
      return new;
    end if;
    select p.status into v_status
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = new.loja_id;
  else
    select p.status into v_status from public.pdvs p where p.id = new.pdv_id;
  end if;
  if v_status is distinct from 'aprovado' then
    raise exception 'pdv_nao_verificado';
  end if;
  return new;
end;
$$;

-- Excluir a própria conta. Sem volta: o app pede confirmação antes.
create or replace function public.excluir_minha_conta()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := auth.uid();
begin
  if v_id is null then
    raise exception 'nao_autenticado';
  end if;
  delete from auth.users where id = v_id;
end;
$$;

revoke execute on function
  public.atualizar_meu_nome(text), public.registrar_aceite_termos(text), public.excluir_minha_conta()
  from public, anon;
grant execute on function
  public.atualizar_meu_nome(text), public.registrar_aceite_termos(text), public.excluir_minha_conta()
  to authenticated, service_role;

-- >>>>>>>>>> 20261013002100_moderacao.sql
-- =============================================================================
-- Moderação do Admin no app
--
--  * Preços denunciados: o Admin remove o preço (sai da busca; fica no histórico)
--    ou mantém (limpa as denúncias).
--  * Qualquer preço pode ser removido pelo Admin direto da busca.
--  * Suspender um PDV já aprovado (com motivo): preços oficiais e banners saem
--    da busca, mas nada é apagado; o dono vê o motivo; o Admin pode reativar.
--  * Toda ação fica registrada em `moderacoes` (só o Admin lê).
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter type public.status_verificacao add value if not exists 'suspenso';

alter table public.pdvs add column if not exists motivo_suspensao text;
alter table public.pdvs add column if not exists suspenso_em timestamptz;

create table if not exists public.moderacoes (
  id          bigint generated always as identity primary key,
  admin_id    uuid references public.usuarios (id) on delete set null default auth.uid(),
  acao        text not null check (acao in ('remover_preco', 'manter_preco', 'suspender_pdv', 'reativar_pdv')),
  cotacao_id  uuid,     -- sem FK: o registro fica mesmo depois que o preço sai
  pdv_id      uuid,
  descricao   text,     -- o que foi moderado (produto e preço, ou nome do PDV)
  motivo      text,
  created_at  timestamptz not null default now()
);
alter table public.moderacoes enable row level security;
drop policy if exists moderacoes_admin on public.moderacoes;
create policy moderacoes_admin on public.moderacoes for select to authenticated using (public.is_admin());
revoke all on public.moderacoes from anon;
revoke insert, update, delete, truncate on public.moderacoes from authenticated;
grant select on public.moderacoes to authenticated;

-- -----------------------------------------------------------------------------
-- Preços
-- -----------------------------------------------------------------------------

-- Remove o preço da busca (qualquer fonte). O histórico guarda a exclusão.
create or replace function public.admin_remover_cotacao(p_cotacao_id uuid, p_motivo text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c public.cotacoes%rowtype;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  select * into v_c from public.cotacoes where id = p_cotacao_id;
  if not found then
    raise exception 'item_nao_encontrado';
  end if;
  delete from public.cotacoes where id = p_cotacao_id;
  insert into public.moderacoes (acao, cotacao_id, descricao, motivo)
  values ('remover_preco', p_cotacao_id,
          v_c.produto || ' — ' || to_char(v_c.preco_centavos / 100.0, 'FM999G999G990D00'),
          nullif(btrim(p_motivo), ''));
end;
$$;

-- O preço estava certo: limpa as denúncias (o card volta ao normal).
create or replace function public.admin_manter_cotacao(p_cotacao_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_produto text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  select produto into v_produto from public.cotacoes where id = p_cotacao_id;
  if v_produto is null then
    raise exception 'item_nao_encontrado';
  end if;
  delete from public.denuncias_preco where cotacao_id = p_cotacao_id;
  insert into public.moderacoes (acao, cotacao_id, descricao) values ('manter_preco', p_cotacao_id, v_produto);
end;
$$;

-- -----------------------------------------------------------------------------
-- Estabelecimentos
-- -----------------------------------------------------------------------------

-- PDVs aprovados e suspensos, com busca por nome ou CNPJ (só o Admin).
drop function if exists public.admin_pdvs(text);
create function public.admin_pdvs(p_busca text default null)
returns table (
  id                uuid,
  nome_fantasia     text,
  cnpj              text,
  status            public.status_verificacao,
  motivo_suspensao  text,
  cidade            text,
  dono_nome         text,
  dono_email        text,
  itens_publicados  integer,
  verificado_em     timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_busca text := nullif(public.normalizar(p_busca), '');
  v_digitos text := nullif(regexp_replace(coalesce(p_busca, ''), '\D', '', 'g'), '');
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.nome_fantasia, p.cnpj::text, p.status, p.motivo_suspensao,
           (select l.cidade from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
           u.nome, u.email,
           (select count(distinct c.produto_busca)::integer from public.cotacoes c
              join public.lojas l on l.id = c.loja_id
             where l.pdv_id = p.id and c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()),
           p.verificado_em
    from public.pdvs p
    left join public.usuarios u on u.id = p.dono_id
    where p.status::text in ('aprovado', 'suspenso')
      and (v_busca is null
           or strpos(public.normalizar(p.nome_fantasia), v_busca) > 0
           or (v_digitos is not null and strpos(p.cnpj::text, v_digitos) > 0))
    order by p.status::text = 'suspenso' desc, p.nome_fantasia
    limit 200;
end;
$$;

-- Suspende um PDV aprovado: some da busca (preços oficiais e banners), nada é apagado.
create or replace function public.admin_suspender_pdv(p_pdv_id uuid, p_motivo text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_nome text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if length(btrim(coalesce(p_motivo, ''))) = 0 then
    raise exception 'motivo_obrigatorio';
  end if;
  update public.pdvs
     set status = 'suspenso', motivo_suspensao = left(btrim(p_motivo), 300), suspenso_em = now()
   where id = p_pdv_id and status = 'aprovado'
  returning nome_fantasia into v_nome;
  if v_nome is null then
    raise exception 'pdv_nao_encontrado';
  end if;
  insert into public.moderacoes (acao, pdv_id, descricao, motivo) values ('suspender_pdv', p_pdv_id, v_nome, btrim(p_motivo));
end;
$$;

-- Reativa um PDV suspenso: volta à busca com a tabela que já tinha.
create or replace function public.admin_reativar_pdv(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_nome text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pdvs
     set status = 'aprovado', motivo_suspensao = null, suspenso_em = null
   where id = p_pdv_id and status = 'suspenso'
  returning nome_fantasia into v_nome;
  if v_nome is null then
    raise exception 'pdv_nao_encontrado';
  end if;
  insert into public.moderacoes (acao, pdv_id, descricao) values ('reativar_pdv', p_pdv_id, v_nome);
end;
$$;

-- O dono vê o motivo da suspensão em "Meu negócio".
drop function if exists public.meus_pdvs();
create function public.meus_pdvs()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  status                    public.status_verificacao,
  motivo_rejeicao           text,
  cnpj_conferido_no_alvara  boolean,
  created_at                timestamptz,
  verificado_em             timestamptz,
  modo_rede                 boolean,
  site                      text,
  motivo_suspensao          text
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia, p.status, p.motivo_rejeicao,
         p.cnpj_conferido_no_alvara, p.created_at, p.verificado_em, p.modo_rede, p.site, p.motivo_suspensao
  from public.pdvs p
  where p.dono_id = auth.uid()
  order by p.created_at
$$;

-- -----------------------------------------------------------------------------
-- Busca e banners: PDV suspenso some (sem apagar nada)
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_cotacoes(text, double precision, double precision, integer);
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs pv on pv.id = l.pdv_id
    cross join termo
    cross join palavras
    -- Loja cadastrada: só aparece se ativa e com o PDV aprovado (suspenso some da busca).
    where (l.id is null or (l.ativa and pv.status = 'aprovado'))
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id)
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

create or replace function public.promocoes_para_busca(
  p_termo  text default null,
  p_lat    double precision default null,
  p_lng    double precision default null,
  p_limite integer default 3
)
returns table (
  id          uuid,
  pdv_id      uuid,
  pdv_nome    text,
  titulo      text,
  descricao   text,
  arte_path   text,
  distancia_km double precision,
  link        text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select pr.id, pr.pdv_id, p.nome_fantasia, pr.titulo, pr.descricao, pr.arte_path,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude), pr.link
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  left join public.lojas l on l.id = pr.loja_id
  where pr.status = 'ativa'
    and p.status = 'aprovado'  -- PDV suspenso: banner sai do ar
    and pr.visualizacoes_exibidas < pr.visualizacoes_contratadas
    and (
      pr.raio_km is null
      or public.distancia_km(p_lat, p_lng, l.latitude, l.longitude) <= pr.raio_km
    )
    and (
      cardinality(pr.palavras_chave) = 0
      or exists (
        select 1 from unnest(pr.palavras_chave) k
        where strpos(public.normalizar(p_termo), public.normalizar(k)) > 0
      )
    )
  order by random()
  limit least(greatest(coalesce(p_limite, 3), 1), 10)
$$;

revoke execute on function
  public.admin_remover_cotacao(uuid, text), public.admin_manter_cotacao(uuid), public.admin_pdvs(text),
  public.admin_suspender_pdv(uuid, text), public.admin_reativar_pdv(uuid), public.meus_pdvs(),
  public.buscar_cotacoes(text, double precision, double precision, integer)
  from public, anon;
grant execute on function
  public.admin_remover_cotacao(uuid, text), public.admin_manter_cotacao(uuid), public.admin_pdvs(text),
  public.admin_suspender_pdv(uuid, text), public.admin_reativar_pdv(uuid), public.meus_pdvs(),
  public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated, service_role;

-- >>>>>>>>>> 20261013002200_coordenadas_lojas.sql
-- =============================================================================
-- Coordenadas das lojas cadastradas (item 4 do checklist do MVP)
--
-- O app localiza o endereço da loja no aparelho (Geocoder do Android) e grava a
-- coordenada aqui: no cadastro, ao editar o endereço e ao abrir o painel (para
-- as lojas antigas). Se o endereço não for achado, o dono pode usar "Estou na
-- loja" (localização do celular). O Admin tem um botão para localizar de uma
-- vez as lojas que ainda estão sem coordenada.
--
-- Mudou o endereço sem mandar coordenada nova? A coordenada antiga é apagada
-- (pino errado é pior que pino nenhum) e o app localiza de novo.
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter table public.lojas add column if not exists coordenadas_origem text
  check (coordenadas_origem in ('endereco', 'aparelho'));
alter table public.lojas add column if not exists coordenadas_em timestamptz;

-- ---------------------------------------------------------------------------
-- Endereço mudou -> coordenada antiga sai
-- ---------------------------------------------------------------------------
create or replace function public._lojas_limpar_coordenadas()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if (new.endereco, new.bairro, new.cidade, new.uf)
       is distinct from (old.endereco, old.bairro, old.cidade, old.uf)
     and (new.latitude, new.longitude) is not distinct from (old.latitude, old.longitude) then
    new.latitude := null;
    new.longitude := null;
    new.coordenadas_origem := null;
    new.coordenadas_em := null;
  end if;
  return new;
end;
$$;

drop trigger if exists lojas_limpar_coordenadas on public.lojas;
create trigger lojas_limpar_coordenadas
  before update on public.lojas
  for each row execute function public._lojas_limpar_coordenadas();

-- ---------------------------------------------------------------------------
-- Gravar a coordenada (dono do PDV ou Admin)
-- ---------------------------------------------------------------------------
create or replace function public.definir_coordenadas_loja(
  p_loja_id  uuid,
  p_lat      double precision,
  p_lng      double precision,
  p_origem   text default 'endereco'
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv uuid;
begin
  select pdv_id into v_pdv from public.lojas where id = p_loja_id;
  if not found then
    raise exception 'loja_nao_encontrada';
  end if;
  if not (public.is_admin() or (v_pdv is not null and public.eh_dono_pdv(v_pdv))) then
    raise exception 'sem_permissao';
  end if;
  -- Só aceita ponto dentro do Brasil (evita 0,0 e coordenadas trocadas).
  if p_lat is null or p_lng is null or p_lat not between -34 and 6 or p_lng not between -74 and -28 then
    raise exception 'coordenada_invalida';
  end if;
  update public.lojas
     set latitude = p_lat,
         longitude = p_lng,
         coordenadas_origem = case when p_origem = 'aparelho' then 'aparelho' else 'endereco' end,
         coordenadas_em = now()
   where id = p_loja_id;
end;
$$;
revoke execute on function public.definir_coordenadas_loja(uuid, double precision, double precision, text) from public, anon;
grant execute on function public.definir_coordenadas_loja(uuid, double precision, double precision, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Lojas sem coordenada (para o Admin localizar de uma vez)
-- ---------------------------------------------------------------------------
create or replace function public.admin_lojas_sem_coordenadas()
returns table (id uuid, nome text, endereco text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, coalesce(l.nome, p.nome_fantasia),
           concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
    from public.lojas l
    left join public.pdvs p on p.id = l.pdv_id
    where l.ativa and (l.latitude is null or l.longitude is null)
    order by l.created_at
    limit 500;
end;
$$;
revoke execute on function public.admin_lojas_sem_coordenadas() from public, anon;
grant execute on function public.admin_lojas_sem_coordenadas() to authenticated;

-- ---------------------------------------------------------------------------
-- O painel do dono passa a saber se a loja já está no mapa
-- ---------------------------------------------------------------------------
drop function if exists public.minhas_lojas(uuid);
create function public.minhas_lojas(p_pdv_id uuid)
returns table (
  id                  uuid,
  nome                text,
  endereco            text,   -- completo, para exibir
  logradouro          text,
  bairro              text,
  cidade              text,
  uf                  text,
  telefone            text,
  whatsapp            text,
  latitude            double precision,
  longitude           double precision,
  coordenadas_origem  text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, l.nome, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           l.endereco, l.bairro, l.cidade, l.uf::text, l.telefone, l.whatsapp,
           l.latitude, l.longitude, l.coordenadas_origem
    from public.lojas l
    where l.pdv_id = p_pdv_id and l.ativa
    order by l.created_at;
end;
$$;
revoke execute on function public.minhas_lojas(uuid) from public, anon;
grant execute on function public.minhas_lojas(uuid) to authenticated;

-- >>>>>>>>>> 20261014002300_anunciante.sql
-- =============================================================================
-- Empresa anunciante (sem ponto de venda)
--
-- Produtores, marcas e prestadores que não vendem direto ao público podem ter
-- conta de CNPJ e anunciar no banner da busca, sem cadastrar loja nem tabela
-- de preços. Passam pela mesma aprovação do Admin (CNPJ na Receita + contato);
-- a foto de um documento da empresa é opcional.
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter table public.pdvs add column if not exists tipo text not null default 'loja';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'pdvs_tipo_check') then
    alter table public.pdvs add constraint pdvs_tipo_check check (tipo in ('loja', 'anunciante'));
  end if;
end $$;
-- Contato e cidade do anunciante (a loja guarda os dela em `lojas`).
alter table public.pdvs add column if not exists telefone text;
alter table public.pdvs add column if not exists cidade text;
alter table public.pdvs add column if not exists uf char(2);
grant select (tipo) on public.pdvs to authenticated;

-- ---------------------------------------------------------------------------
-- Cadastro do anunciante
-- ---------------------------------------------------------------------------
create or replace function public.cadastrar_anunciante(
  p_cnpj            text,
  p_nome_fantasia   text,
  p_razao_social    text,
  p_telefone        text,
  p_cidade          text,
  p_uf              text,
  p_site            text default null,
  p_documento_path  text default null,
  p_dados_receita   jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj       text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
  v_existente  public.pdvs%rowtype;
  v_id         uuid;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if coalesce((select tipo from public.usuarios where id = auth.uid()), 'cpf') <> 'cnpj' then
    raise exception 'conta_nao_cnpj';
  end if;
  if not public._cnpj_valido(v_cnpj) then
    raise exception 'cnpj_invalido';
  end if;
  if length(btrim(coalesce(p_nome_fantasia, ''))) = 0 then
    raise exception 'nome_obrigatorio';
  end if;
  if length(regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g')) < 10 then
    raise exception 'telefone_obrigatorio';
  end if;
  if length(btrim(coalesce(p_cidade, ''))) = 0 then
    raise exception 'cidade_obrigatoria';
  end if;
  if p_documento_path is not null and p_documento_path not like auth.uid()::text || '/%' then
    raise exception 'alvara_obrigatorio';
  end if;

  select * into v_existente from public.pdvs where cnpj = v_cnpj for update;
  if found then
    if v_existente.status in ('aprovado', 'suspenso') then
      raise exception 'cnpj_ja_cadastrado';
    elsif v_existente.status = 'pendente' and v_existente.dono_id <> auth.uid() then
      raise exception 'cnpj_em_analise';
    end if;
    delete from public.pdvs where id = v_existente.id;
  end if;

  insert into public.pdvs
    (dono_id, cnpj, razao_social, nome_fantasia, modo_rede, status, tipo, telefone, cidade, uf, site,
     alvara_path, cnpj_conferido_no_alvara, dados_receita)
  values
    (auth.uid(), v_cnpj, nullif(btrim(p_razao_social), ''), left(btrim(p_nome_fantasia), 120), true, 'pendente',
     'anunciante', left(btrim(p_telefone), 20), left(btrim(p_cidade), 80),
     nullif(left(upper(btrim(coalesce(p_uf, ''))), 2), ''), nullif(btrim(p_site), ''),
     p_documento_path, false, p_dados_receita)
  returning id into v_id;
  return v_id;
end;
$$;
revoke execute on function public.cadastrar_anunciante(text, text, text, text, text, text, text, text, jsonb) from public, anon;
grant execute on function public.cadastrar_anunciante(text, text, text, text, text, text, text, text, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- Funções que passam a devolver o tipo
-- ---------------------------------------------------------------------------
drop function if exists public.meus_pdvs();
create function public.meus_pdvs()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  status                    public.status_verificacao,
  motivo_rejeicao           text,
  cnpj_conferido_no_alvara  boolean,
  created_at                timestamptz,
  verificado_em             timestamptz,
  modo_rede                 boolean,
  site                      text,
  motivo_suspensao          text,
  tipo                      text
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia, p.status, p.motivo_rejeicao,
         p.cnpj_conferido_no_alvara, p.created_at, p.verificado_em, p.modo_rede, p.site, p.motivo_suspensao, p.tipo
  from public.pdvs p
  where p.dono_id = auth.uid()
  order by p.created_at
$$;
revoke execute on function public.meus_pdvs() from public, anon;
grant execute on function public.meus_pdvs() to authenticated, service_role;

drop function if exists public.pdvs_pendentes();
create function public.pdvs_pendentes()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  endereco                  text,
  telefone                  text,
  alvara_path               text,
  cnpj_conferido_no_alvara  boolean,
  dados_receita             jsonb,
  dono_nome                 text,
  dono_email                text,
  created_at                timestamptz,
  tipo                      text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia,
           coalesce(
             (select concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
                from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
             nullif(concat_ws(' - ', p.cidade, p.uf), '')),
           coalesce((select l.telefone from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
                    p.telefone),
           p.alvara_path, p.cnpj_conferido_no_alvara, p.dados_receita, u.nome, u.email, p.created_at, p.tipo
    from public.pdvs p
    left join public.usuarios u on u.id = p.dono_id
    where p.status = 'pendente'
    order by p.created_at;
end;
$$;
revoke execute on function public.pdvs_pendentes() from public, anon;
grant execute on function public.pdvs_pendentes() to authenticated;

drop function if exists public.admin_pdvs(text);
create function public.admin_pdvs(p_busca text default null)
returns table (
  id                uuid,
  nome_fantasia     text,
  cnpj              text,
  status            public.status_verificacao,
  motivo_suspensao  text,
  cidade            text,
  dono_nome         text,
  dono_email        text,
  itens_publicados  integer,
  verificado_em     timestamptz,
  tipo              text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_busca text := nullif(public.normalizar(p_busca), '');
  v_digitos text := nullif(regexp_replace(coalesce(p_busca, ''), '\D', '', 'g'), '');
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.nome_fantasia, p.cnpj::text, p.status, p.motivo_suspensao,
           coalesce((select l.cidade from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1), p.cidade),
           u.nome, u.email,
           (select count(distinct c.produto_busca)::integer from public.cotacoes c
              join public.lojas l on l.id = c.loja_id
             where l.pdv_id = p.id and c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()),
           p.verificado_em, p.tipo
    from public.pdvs p
    left join public.usuarios u on u.id = p.dono_id
    where p.status::text in ('aprovado', 'suspenso')
      and (v_busca is null
           or strpos(public.normalizar(p.nome_fantasia), v_busca) > 0
           or (v_digitos is not null and strpos(p.cnpj::text, v_digitos) > 0))
    order by p.status::text = 'suspenso' desc, p.nome_fantasia
    limit 200;
end;
$$;
revoke execute on function public.admin_pdvs(text) from public, anon;
grant execute on function public.admin_pdvs(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Correção: um CNPJ suspenso pelo Admin não pode ser "recadastrado" (o
-- recadastro apagaria o cadastro suspenso). Mesmo corpo de antes, só esta regra.
-- ---------------------------------------------------------------------------
create or replace function public.cadastrar_pdv(
  p_cnpj                 text,
  p_nome_fantasia        text,
  p_razao_social         text,
  p_endereco             text,
  p_bairro               text,
  p_cidade               text,
  p_uf                   text,
  p_cep                  text,
  p_telefone             text,
  p_alvara_path          text,
  p_cnpj_no_alvara       boolean default false,
  p_dados_receita        jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj       text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
  v_existente  public.pdvs%rowtype;
  v_id         uuid;
  v_tem_foto   boolean;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if coalesce((select tipo from public.usuarios where id = auth.uid()), 'cpf') <> 'cnpj' then
    raise exception 'conta_nao_cnpj';
  end if;
  if not public._cnpj_valido(v_cnpj) then
    raise exception 'cnpj_invalido';
  end if;
  if length(btrim(coalesce(p_nome_fantasia, ''))) = 0 then
    raise exception 'nome_obrigatorio';
  end if;
  if length(btrim(coalesce(p_endereco, ''))) = 0 then
    raise exception 'endereco_obrigatorio';
  end if;
  if p_alvara_path is null or p_alvara_path not like auth.uid()::text || '/%' then
    raise exception 'alvara_obrigatorio';
  end if;
  -- No Supabase, a foto precisa ter sido enviada de fato.
  -- (SQL dinâmico: nos testes locais não existe o schema storage.)
  if to_regclass('storage.objects') is not null then
    execute 'select exists (select 1 from storage.objects where bucket_id = $1 and name = $2)'
      into v_tem_foto using 'alvaras', p_alvara_path;
    if not v_tem_foto then
      raise exception 'alvara_obrigatorio';
    end if;
  end if;

  select * into v_existente from public.pdvs where cnpj = v_cnpj for update;
  if found then
    if v_existente.status in ('aprovado', 'suspenso') then
      raise exception 'cnpj_ja_cadastrado';
    elsif v_existente.status = 'pendente' and v_existente.dono_id <> auth.uid() then
      raise exception 'cnpj_em_analise';
    end if;
    -- Pedido rejeitado (de qualquer pessoa) ou o próprio pedido pendente: começa de novo.
    delete from public.pdvs where id = v_existente.id;
  end if;

  insert into public.pdvs
    (dono_id, cnpj, razao_social, nome_fantasia, modo_rede, status,
     alvara_path, cnpj_conferido_no_alvara, dados_receita)
  values
    (auth.uid(), v_cnpj, nullif(btrim(p_razao_social), ''), btrim(p_nome_fantasia), true, 'pendente',
     p_alvara_path, coalesce(p_cnpj_no_alvara, false), p_dados_receita)
  returning id into v_id;

  insert into public.lojas (pdv_id, endereco, bairro, cidade, uf, cep, telefone)
  values (v_id, btrim(p_endereco), nullif(btrim(p_bairro), ''),
          coalesce(nullif(btrim(p_cidade), ''), 'Petrópolis'),
          coalesce(left(nullif(upper(btrim(p_uf)), ''), 2), 'RJ'),
          nullif(btrim(p_cep), ''), nullif(btrim(p_telefone), ''));

  return v_id;
end;
$$;

-- >>>>>>>>>> 20261014002400_anunciante_comprovante.sql
-- =============================================================================
-- Anunciante: mesmo tratamento do estabelecimento (decisão do fundador)
--
-- O comprovante do CNPJ (alvará, cartão CNPJ ou contrato social) passa a ser
-- obrigatório, e o cadastro pede o endereço da empresa. Esse endereço é só
-- para a análise do Admin: NÃO é ponto de venda (não vira loja, não aparece
-- na busca nem no mapa).
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter table public.pdvs add column if not exists endereco text;
alter table public.pdvs add column if not exists bairro text;
alter table public.pdvs add column if not exists cep text;

drop function if exists public.cadastrar_anunciante(text, text, text, text, text, text, text, text, jsonb);
drop function if exists public.cadastrar_anunciante(text, text, text, text, text, text, text, text, text, text, text, boolean, jsonb);
create function public.cadastrar_anunciante(
  p_cnpj            text,
  p_nome_fantasia   text,
  p_razao_social    text,
  p_endereco        text,
  p_bairro          text,
  p_cidade          text,
  p_uf              text,
  p_cep             text,
  p_telefone        text,
  p_site            text,
  p_documento_path  text,
  p_cnpj_no_documento boolean default false,
  p_dados_receita   jsonb default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cnpj       text := regexp_replace(coalesce(p_cnpj, ''), '\D', '', 'g');
  v_existente  public.pdvs%rowtype;
  v_id         uuid;
  v_tem_foto   boolean;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if coalesce((select tipo from public.usuarios where id = auth.uid()), 'cpf') <> 'cnpj' then
    raise exception 'conta_nao_cnpj';
  end if;
  if not public._cnpj_valido(v_cnpj) then
    raise exception 'cnpj_invalido';
  end if;
  if length(btrim(coalesce(p_nome_fantasia, ''))) = 0 then
    raise exception 'nome_obrigatorio';
  end if;
  if length(btrim(coalesce(p_endereco, ''))) = 0 then
    raise exception 'endereco_obrigatorio';
  end if;
  if length(btrim(coalesce(p_cidade, ''))) = 0 then
    raise exception 'cidade_obrigatoria';
  end if;
  if length(regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g')) < 10 then
    raise exception 'telefone_obrigatorio';
  end if;
  -- Comprovante do CNPJ: obrigatório, na pasta do próprio usuário.
  if p_documento_path is null or p_documento_path not like auth.uid()::text || '/%' then
    raise exception 'alvara_obrigatorio';
  end if;
  if to_regclass('storage.objects') is not null then
    execute 'select exists (select 1 from storage.objects where bucket_id = $1 and name = $2)'
      into v_tem_foto using 'alvaras', p_documento_path;
    if not v_tem_foto then
      raise exception 'alvara_obrigatorio';
    end if;
  end if;

  select * into v_existente from public.pdvs where cnpj = v_cnpj for update;
  if found then
    if v_existente.status in ('aprovado', 'suspenso') then
      raise exception 'cnpj_ja_cadastrado';
    elsif v_existente.status = 'pendente' and v_existente.dono_id <> auth.uid() then
      raise exception 'cnpj_em_analise';
    end if;
    delete from public.pdvs where id = v_existente.id;
  end if;

  insert into public.pdvs
    (dono_id, cnpj, razao_social, nome_fantasia, modo_rede, status, tipo,
     endereco, bairro, cidade, uf, cep, telefone, site,
     alvara_path, cnpj_conferido_no_alvara, dados_receita)
  values
    (auth.uid(), v_cnpj, nullif(btrim(p_razao_social), ''), left(btrim(p_nome_fantasia), 120), true, 'pendente',
     'anunciante',
     left(btrim(p_endereco), 200), nullif(btrim(p_bairro), ''), left(btrim(p_cidade), 80),
     nullif(left(upper(btrim(coalesce(p_uf, ''))), 2), ''), nullif(btrim(p_cep), ''),
     left(btrim(p_telefone), 20), nullif(btrim(p_site), ''),
     p_documento_path, coalesce(p_cnpj_no_documento, false), p_dados_receita)
  returning id into v_id;
  return v_id;
end;
$$;
revoke execute on function public.cadastrar_anunciante(text, text, text, text, text, text, text, text, text, text, text, boolean, jsonb)
  from public, anon;
grant execute on function public.cadastrar_anunciante(text, text, text, text, text, text, text, text, text, text, text, boolean, jsonb)
  to authenticated;

-- O Admin vê o endereço completo do anunciante (marcado como "não é ponto de venda" no app).
create or replace function public.pdvs_pendentes()
returns table (
  id                        uuid,
  cnpj                      text,
  razao_social              text,
  nome_fantasia             text,
  endereco                  text,
  telefone                  text,
  alvara_path               text,
  cnpj_conferido_no_alvara  boolean,
  dados_receita             jsonb,
  dono_nome                 text,
  dono_email                text,
  created_at                timestamptz,
  tipo                      text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.cnpj::text, p.razao_social, p.nome_fantasia,
           coalesce(
             (select concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
                from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
             nullif(concat_ws(', ', p.endereco, p.bairro, nullif(concat_ws(' - ', p.cidade, p.uf), '')), '')),
           coalesce((select l.telefone from public.lojas l where l.pdv_id = p.id order by l.created_at limit 1),
                    p.telefone),
           p.alvara_path, p.cnpj_conferido_no_alvara, p.dados_receita, u.nome, u.email, p.created_at, p.tipo
    from public.pdvs p
    left join public.usuarios u on u.id = p.dono_id
    where p.status = 'pendente'
    order by p.created_at;
end;
$$;

-- >>>>>>>>>> 20261015002500_promocao_editar_excluir.sql
-- =============================================================================
-- Promoções: editar e excluir (também as já pagas)
--
-- Antes, "excluir" uma promoção paga só a pausava: ela continuava na lista do
-- dono e não havia como tirá-la de lá, nem como corrigir o texto ou a arte.
--
-- Agora:
--   * editar_promocao: o dono muda título, texto, link, arte e palavras-chave a
--     qualquer momento (as visualizações compradas não mudam).
--   * encerrar_promocao: sem pagamento confirmado, apaga tudo (como antes); com
--     pagamento, o banner sai do ar e some da lista do dono, mas a linha e o
--     pagamento ficam guardados (histórico financeiro). Visualizações que
--     faltavam não são devolvidas (o app avisa antes).
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

alter table public.promocoes add column if not exists excluida_em timestamptz;

create or replace function public.encerrar_promocao(p_promocao_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv uuid;
begin
  select pdv_id into v_pdv from public.promocoes where id = p_promocao_id and excluida_em is null;
  if v_pdv is null or not public.eh_dono_pdv(v_pdv) then
    raise exception 'sem_permissao';
  end if;
  if exists (select 1 from public.pagamentos where promocao_id = p_promocao_id and status = 'pago') then
    update public.pagamentos set status = 'cancelado' where promocao_id = p_promocao_id and status = 'pendente';
    update public.promocoes set status = 'pausada', excluida_em = now() where id = p_promocao_id;
    return 'encerrada';
  end if;
  delete from public.pagamentos where promocao_id = p_promocao_id;
  delete from public.promocoes where id = p_promocao_id;
  return 'excluida';
end;
$$;

create or replace function public.editar_promocao(
  p_promocao_id     uuid,
  p_titulo          text,
  p_descricao       text,
  p_link            text,
  p_palavras_chave  text[],
  p_trocar_arte     boolean default false,
  p_arte_path       text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv uuid;
begin
  select pdv_id into v_pdv from public.promocoes where id = p_promocao_id and excluida_em is null;
  if v_pdv is null or not public.eh_dono_pdv(v_pdv) then
    raise exception 'sem_permissao';
  end if;
  if length(btrim(coalesce(p_titulo, ''))) = 0 then
    raise exception 'titulo_obrigatorio';
  end if;
  if coalesce(p_trocar_arte, false) and p_arte_path is not null and p_arte_path not like v_pdv::text || '/%' then
    raise exception 'arte_invalida';
  end if;
  update public.promocoes
     set titulo = left(btrim(p_titulo), 80),
         descricao = nullif(left(btrim(p_descricao), 500), ''),
         link = nullif(btrim(p_link), ''),
         palavras_chave = coalesce((select array_agg(distinct left(btrim(k), 40)) from unnest(p_palavras_chave) k
                                    where length(btrim(k)) > 0), '{}'),
         arte_path = case when coalesce(p_trocar_arte, false) then p_arte_path else arte_path end
   where id = p_promocao_id;
end;
$$;
revoke execute on function public.editar_promocao(uuid, text, text, text, text[], boolean, text) from public, anon;
grant execute on function public.editar_promocao(uuid, text, text, text, text[], boolean, text) to authenticated;

-- A lista do dono não mostra as excluídas (elas continuam no banco, com o pagamento).
create or replace function public.minhas_promocoes(p_pdv_id uuid)
returns table (
  id                         uuid,
  titulo                     text,
  descricao                  text,
  link                       text,
  arte_path                  text,
  palavras_chave             text[],
  status                     public.status_promocao,
  visualizacoes_contratadas  integer,
  visualizacoes_exibidas     integer,
  pagamento_pendente_id      uuid,
  valor_pendente_centavos    integer,
  visualizacoes_pendentes    integer,
  created_at                 timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select pr.id, pr.titulo, pr.descricao, pr.link, pr.arte_path, pr.palavras_chave, pr.status,
           pr.visualizacoes_contratadas, pr.visualizacoes_exibidas,
           pg.id, pg.valor_centavos, pg.quantidade, pr.created_at
    from public.promocoes pr
    left join lateral (
      select g.id, g.valor_centavos, g.quantidade from public.pagamentos g
      where g.promocao_id = pr.id and g.status = 'pendente'
      order by g.created_at desc limit 1
    ) pg on true
    where pr.pdv_id = p_pdv_id and pr.excluida_em is null
    order by pr.created_at desc;
end;
$$;

-- >>>>>>>>>> 20261015002600_novos_planos.sql
-- =============================================================================
-- Novos planos: teste grátis de 30 dias, grátis com 5 itens e 3 planos pagos
-- (substitui o "parceiro fundador" de 90 dias e o grátis de 30 itens)
--
--  * planos: gratis 5 / essencial 30 (R$ 9,99) / loja 300 (R$ 19,99) /
--    mercado 3000 (R$ 29,99) por mês. Preço em centavos na coluna
--    `preco_referencia_centavos` (nome mantido: o app já lê essa coluna).
--  * Teste grátis: `teste_ate` (era `fundador_ate`) = cadastro + dias_teste_gratis.
--    Um teste por CNPJ: a tabela `testes_gratis` guarda o prazo por CNPJ, então
--    excluir e recadastrar o mesmo CNPJ não reinicia o teste.
--  * Plano pago: `plano` + `plano_ate`, ativado pelo Admin (sem cobrança no app).
--  * Limite efetivo = o maior entre o plano pago (até plano_ate), o "mercado"
--    (até teste_ate) e o grátis. Depois do fim, `dias_tolerancia` dias com o
--    limite anterior.
--  * Itens acima do limite efetivo ficam PAUSADOS (nunca apagados). A pausa é
--    CALCULADA na leitura (função _cotacoes_ocultas): ficam no ar os itens não
--    pausados atualizados mais recentemente, até o limite. Sem job agendado:
--    renovar ou assinar devolve os itens na hora, e nada fica "preso" se um
--    job falhar. O PDV também pode pausar/reativar itens (coluna `pausado`).
--  * O limite só é conferido ao CRIAR ou REATIVAR item, no banco.
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Planos e parâmetros (aplicados uma vez; depois, editáveis por SQL)
-- -----------------------------------------------------------------------------
do $$ begin
  if not exists (select 1 from public.configuracao_app where chave = 'planos_2026_10_aplicados') then
    insert into public.planos (codigo, nome, limite_itens, preco_referencia_centavos, ordem, ativo) values
      ('gratis',    'Grátis',    5,    0,    1, true),
      ('essencial', 'Essencial', 30,   999,  2, true),
      ('loja',      'Loja',      300,  1999, 3, true),
      ('mercado',   'Mercado',   3000, 2999, 4, true)
    on conflict (codigo) do update
      set nome = excluded.nome, limite_itens = excluded.limite_itens,
          preco_referencia_centavos = excluded.preco_referencia_centavos, ordem = excluded.ordem, ativo = true;
    insert into public.configuracao_app (chave, valor, descricao)
    values ('planos_2026_10_aplicados', to_jsonb(public.hoje()), 'Planos de out/2026 aplicados (não reaplicar).');
  end if;
end $$;

insert into public.configuracao_app (chave, valor, descricao) values
  ('dias_teste_gratis', '30', 'Teste grátis do PDV (dias a partir do cadastro), com o limite do plano_teste.'),
  ('plano_teste', '"mercado"', 'Plano cujo limite vale durante o teste grátis.'),
  ('dias_tolerancia', '7', 'Dias depois do fim do teste ou do plano em que o limite anterior continua valendo (pode ser 0).'),
  ('aviso_plano_dias', '7', 'A partir de quantos dias antes do fim do teste/plano o app avisa.'),
  ('whatsapp_contato', '"5524988029067"', 'WhatsApp do Tabelapp ("Anuncie aqui" e "Assinar pelo WhatsApp").')
on conflict (chave) do nothing;
-- Regra antiga do parceiro fundador.
delete from public.configuracao_app
 where chave in ('fundador_ativo', 'fundador_dias', 'fundador_plano', 'fundador_aviso_dias');

-- -----------------------------------------------------------------------------
-- 2. PDV: teste_ate (era fundador_ate) e plano_ate
-- -----------------------------------------------------------------------------
do $$ begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'pdvs' and column_name = 'fundador_ate')
     and not exists (select 1 from information_schema.columns
                     where table_schema = 'public' and table_name = 'pdvs' and column_name = 'teste_ate') then
    alter table public.pdvs rename column fundador_ate to teste_ate;
  end if;
end $$;
alter table public.pdvs add column if not exists teste_ate date;
alter table public.pdvs add column if not exists plano_ate date;
-- O dono vê, mas não altera (fora do grant de update).
grant select (plano, teste_ate, plano_ate) on public.pdvs to authenticated;

-- Um teste por CNPJ (sobrevive à exclusão e ao recadastro do PDV).
create table if not exists public.testes_gratis (
  cnpj        char(14) primary key,
  teste_ate   date not null,
  created_at  timestamptz not null default now()
);
alter table public.testes_gratis enable row level security;
revoke all on public.testes_gratis from anon, authenticated;

-- PDVs que já existem: teste de 30 dias a partir desta migração (uma vez só).
do $$
declare v_ate date;
begin
  if not exists (select 1 from public.configuracao_app where chave = 'teste_gratis_migracao_feita') then
    v_ate := public.hoje() + (public.config_app('dias_teste_gratis', '30'))::text::integer;
    update public.pdvs set teste_ate = v_ate;
    insert into public.testes_gratis (cnpj, teste_ate)
    select cnpj, v_ate from public.pdvs
    on conflict (cnpj) do update set teste_ate = excluded.teste_ate;
    insert into public.configuracao_app (chave, valor, descricao)
    values ('teste_gratis_migracao_feita', to_jsonb(public.hoje()), 'PDVs existentes receberam o teste grátis.');
  end if;
end $$;

-- PDV novo: plano inicial e o teste grátis (o mesmo prazo se o CNPJ já teve teste).
create or replace function public._pdv_plano_inicial()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare v_ate date;
begin
  new.plano := coalesce(nullif(new.plano, ''), public.config_app('plano_inicial', '"gratis"') #>> '{}');
  select teste_ate into v_ate from public.testes_gratis where cnpj = new.cnpj;
  if v_ate is null then
    v_ate := coalesce(new.teste_ate,
                      (coalesce(new.created_at, now()) at time zone 'America/Sao_Paulo')::date
                      + (public.config_app('dias_teste_gratis', '30'))::text::integer);
    insert into public.testes_gratis (cnpj, teste_ate) values (new.cnpj, v_ate);
  end if;
  new.teste_ate := v_ate;
  return new;
end;
$$;
drop trigger if exists pdvs_plano_inicial on public.pdvs;
create trigger pdvs_plano_inicial before insert on public.pdvs
  for each row execute function public._pdv_plano_inicial();

-- -----------------------------------------------------------------------------
-- 3. Pausa de itens pelo PDV
-- -----------------------------------------------------------------------------
alter table public.cotacoes add column if not exists pausado boolean not null default false;

-- -----------------------------------------------------------------------------
-- 4. Limite efetivo
-- -----------------------------------------------------------------------------
-- O maior entre: plano pago (até plano_ate), o plano do teste (até teste_ate) e o
-- grátis. Até dias_tolerancia depois do fim, o limite anterior continua valendo
-- (em_tolerancia = true). No empate, vale o que ainda não está na tolerância.
create or replace function public._limite_efetivo(p_pdv public.pdvs)
returns table (
  limite         integer,
  plano          text,
  plano_nome     text,
  origem         text,      -- 'pago' | 'teste' | 'gratis'
  em_tolerancia  boolean,
  fim            date,      -- fim do plano pago ou do teste que vale agora
  tolerancia_ate date
)
language sql
stable
security definer
set search_path = ''
as $$
  with cfg as (
    select public.hoje() as hoje,
           greatest((public.config_app('dias_tolerancia', '7'))::text::integer, 0) as tol,
           public.config_app('plano_teste', '"mercado"') #>> '{}' as plano_teste
  ),
  cand as (
    select 'gratis'::text as codigo, 'gratis'::text as origem, null::date as fim, 3 as prio from cfg
    union all
    select p_pdv.plano, 'pago', p_pdv.plano_ate, 1 from cfg
     where p_pdv.plano <> 'gratis' and p_pdv.plano_ate is not null and p_pdv.plano_ate + cfg.tol >= cfg.hoje
    union all
    select cfg.plano_teste, 'teste', p_pdv.teste_ate, 2 from cfg
     where p_pdv.teste_ate is not null and p_pdv.teste_ate + cfg.tol >= cfg.hoje
  )
  select pl.limite_itens, c.codigo, pl.nome, c.origem,
         coalesce(c.fim < cfg.hoje, false), c.fim,
         case when c.fim is not null then c.fim + cfg.tol end
  from cand c
  join public.planos pl on pl.codigo = c.codigo
  cross join cfg
  order by pl.limite_itens desc, coalesce(c.fim < cfg.hoje, false), c.prio
  limit 1
$$;
revoke execute on function public._limite_efetivo(public.pdvs) from public, anon, authenticated;

-- Compatibilidade: o "plano efetivo" passa a ser o do limite efetivo.
create or replace function public._plano_efetivo(p_pdv public.pdvs)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select plano from public._limite_efetivo(p_pdv)
$$;

-- Itens que contam no limite: dentro da validade e NÃO pausados pelo PDV.
create or replace function public._itens_ativos(p_pdv public.pdvs, p_carteira uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(distinct c.produto_busca)::integer
  from public.cotacoes c
  join public.lojas l on l.id = c.loja_id
  where l.pdv_id = p_pdv.id
    and c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and not c.pausado
    and (p_carteira is null or c.loja_id = p_carteira)
$$;

-- Cotações oficiais que NÃO aparecem para o público: pausadas pelo PDV ('pdv') ou
-- acima do limite efetivo ('limite'). Por carteira (rede = o PDV; varejo = a loja),
-- ficam no ar os produtos não pausados atualizados mais recentemente, até o limite.
create or replace function public._cotacoes_ocultas(p_pdv_id uuid default null)
returns table (id uuid, motivo text)
language sql
stable
security definer
set search_path = ''
as $$
  with lim as (
    select p.id as pdv_id, p.modo_rede, e.limite
    from public.pdvs p
    cross join lateral public._limite_efetivo(p) e
    where p_pdv_id is null or p.id = p_pdv_id
  ),
  itens as (
    select c.id, c.produto_busca, c.updated_at, c.pausado, lim.limite,
           case when lim.modo_rede then lim.pdv_id else c.loja_id end as carteira
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    join lim on lim.pdv_id = l.pdv_id
    where c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()
  ),
  produtos as (
    select carteira, produto_busca, bool_or(pausado) as pausado, max(updated_at) as atual, min(limite) as limite
    from itens
    group by carteira, produto_busca
  ),
  ordem as (
    select carteira, produto_busca, pausado, limite,
           row_number() over (partition by carteira, pausado order by atual desc, produto_busca) as n
    from produtos
  )
  select i.id, case when o.pausado then 'pdv' else 'limite' end
  from itens i
  join ordem o on o.carteira = i.carteira and o.produto_busca = i.produto_busca
  where o.pausado or o.n > o.limite
$$;
revoke execute on function public._cotacoes_ocultas(uuid) from public, anon;
-- A busca (security invoker) precisa chamar; só devolve ids, sem dados do PDV.
grant execute on function public._cotacoes_ocultas(uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 5. Situação do catálogo para o painel do PDV (só o dono ou o Admin)
-- -----------------------------------------------------------------------------
drop function if exists public.status_catalogo(uuid, uuid);
create function public.status_catalogo(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  plano               text,     -- plano contratado (gratis, essencial, loja, mercado)
  plano_nome          text,
  limite_plano        integer,
  plano_ate           date,
  teste_ate           date,
  plano_efetivo       text,     -- o que vale hoje
  plano_efetivo_nome  text,
  limite              integer,
  origem              text,     -- 'pago' | 'teste' | 'gratis'
  em_tolerancia       boolean,
  fim                 date,
  tolerancia_ate      date,
  itens_ativos        integer,  -- não pausados pelo PDV e na validade (contam no limite)
  disponiveis         integer,
  itens_publicados    integer,  -- os que aparecem na busca
  pausados_limite     integer,  -- acima do limite (pausados automaticamente)
  pausados_pdv        integer,  -- pausados pelo próprio PDV
  limite_gratis       integer,
  dias_tolerancia     integer,
  aviso_dias          integer,
  whatsapp_contato    text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_ativos    integer;
  v_pausados  integer;
  v_lim       record;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not (v_pdv.dono_id = auth.uid() or public.is_admin()) then
    raise exception 'sem_permissao';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  select count(distinct c.produto_busca)::integer into v_pausados
  from public.cotacoes c join public.lojas l on l.id = c.loja_id
  where l.pdv_id = v_pdv.id and c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()
    and c.pausado and (v_carteira is null or c.loja_id = v_carteira);
  select * into v_lim from public._limite_efetivo(v_pdv);
  return query
    select v_pdv.plano, pc.nome, pc.limite_itens, v_pdv.plano_ate, v_pdv.teste_ate,
           v_lim.plano, v_lim.plano_nome, v_lim.limite, v_lim.origem, v_lim.em_tolerancia,
           v_lim.fim, v_lim.tolerancia_ate,
           v_ativos, greatest(v_lim.limite - v_ativos, 0), least(v_ativos, v_lim.limite),
           greatest(v_ativos - v_lim.limite, 0), v_pausados,
           (select g.limite_itens from public.planos g where g.codigo = 'gratis'),
           greatest((public.config_app('dias_tolerancia', '7'))::text::integer, 0),
           (public.config_app('aviso_plano_dias', '7'))::text::integer,
           public.config_app('whatsapp_contato', '"5524988029067"') #>> '{}'
    from public.planos pc
    where pc.codigo = v_pdv.plano;
end;
$$;
revoke execute on function public.status_catalogo(uuid, uuid) from public, anon;
grant execute on function public.status_catalogo(uuid, uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 6. Salvar/importar preços: mesmo comportamento, agora com o limite efetivo.
--    Item pausado pelo PDV continua pausado quando o preço é atualizado.
-- -----------------------------------------------------------------------------
create or replace function public.pdv_salvar_precos(
  p_pdv_id   uuid,
  p_loja_id  uuid,
  p_itens    jsonb,
  p_fonte    public.fonte_cotacao default 'pdv_manual',
  p_simular  boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv          public.pdvs%rowtype;
  v_lojas        uuid[];
  v_hoje         date := public.hoje();
  v_lote         uuid := gen_random_uuid();
  v_invalidos    jsonb;
  v_carteira     uuid;
  v_lim          record;
  v_efetivo      text;
  v_plano_nome   text;
  v_limite       integer;
  v_ativos       integer;
  v_disponiveis  integer;
  v_resumo       record;
  v_fora         jsonb;
  v_n_fora       integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'fonte_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 5000 then
    raise exception 'itens_demais';
  end if;

  -- Trava o PDV: duas importações ao mesmo tempo não furam o limite.
  select * into v_pdv from public.pdvs where id = p_pdv_id for update;
  if not found or v_pdv.dono_id <> auth.uid() then
    raise exception 'sem_permissao';
  end if;

  if v_pdv.modo_rede then
    select array_agg(id order by created_at) into v_lojas
    from public.lojas where pdv_id = p_pdv_id and ativa;
  else
    select array_agg(id) into v_lojas
    from public.lojas where id = p_loja_id and pdv_id = p_pdv_id and ativa;
  end if;
  if v_lojas is null then
    raise exception 'loja_invalida';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);

  if to_regclass('pg_temp._itens') is not null then
    drop table pg_temp._itens;
  end if;
  create temp table _itens (
    ord bigint, produto text, norm text, preco integer, validade date, obs text,
    unidade text, a_partir_de boolean, tipo public.tipo_operacao, entra boolean default true
  ) on commit drop;

  insert into _itens (ord, produto, norm, preco, validade, obs, unidade, a_partir_de)
  select e.ord,
         btrim(e.item ->> 'produto'),
         public.normalizar(e.item ->> 'produto'),
         (e.item ->> 'preco_centavos')::integer,
         coalesce((e.item ->> 'validade')::date, v_hoje + public.validade_maxima_dias()),
         nullif(btrim(e.item ->> 'obs'), ''),
         coalesce(nullif(btrim(e.item ->> 'unidade'), ''), 'unidade'),
         coalesce((e.item ->> 'a_partir_de')::boolean, false)
  from jsonb_array_elements(p_itens) with ordinality as e(item, ord);

  -- Validação: devolve TODAS as linhas com problema de uma vez (útil p/ planilha).
  select jsonb_agg(jsonb_build_object('linha', ord, 'erro', erro) order by ord) into v_invalidos
  from (
    select ord,
      case
        when produto is null or norm = '' then 'produto_vazio'
        when length(produto) > 200 then 'produto_longo'
        when preco is null or preco <= 0 then 'preco_invalido'
        when preco >= 100000000 then 'preco_invalido'
        when validade < v_hoje then 'validade_passada'
        when validade > v_hoje + public.validade_maxima_dias() then 'validade_maior_que_30_dias'
        when length(obs) > 140 then 'obs_longa'
        when unidade not in (select unnest(enum_range(null::public.unidade_medida))::text) then 'unidade_invalida'
        when count(*) over (partition by norm) > 1 then 'produto_duplicado'
      end as erro
    from _itens
  ) v
  where erro is not null;
  if v_invalidos is not null then
    raise exception 'itens_invalidos' using detail = v_invalidos::text;
  end if;

  -- Classifica contra o que já existe nas lojas-alvo (o maior preço entre elas).
  update _itens i
     set tipo = case
           when atual.existe is null then 'criar_item'
           when i.preco > atual.preco then 'aumentar_preco'
           when i.preco < atual.preco then 'diminuir_preco'
           else 'editar_dados'
         end::public.tipo_operacao
  from (
    select i2.ord, max(c.preco_centavos) as preco, bool_or(true) as existe
    from _itens i2
    left join public.cotacoes c
      on c.loja_id = any (v_lojas) and c.produto_busca = i2.norm and c.fonte in ('pdv_manual', 'pdv_excel')
    where c.id is not null
    group by i2.ord
  ) atual
  where atual.ord = i.ord;
  update _itens set tipo = 'criar_item' where tipo is null;

  -- Limite efetivo (plano pago, teste grátis ou grátis, com a tolerância): só os itens
  -- NOVOS disputam o espaço disponível, na ordem da planilha. Itens pausados não contam.
  select * into v_lim from public._limite_efetivo(v_pdv);
  v_efetivo := v_lim.plano;
  v_limite := v_lim.limite;
  v_plano_nome := v_lim.plano_nome;
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  v_disponiveis := greatest(coalesce(v_limite, 0) - v_ativos, 0);

  update _itens i set entra = false
  from (
    select ord, row_number() over (order by ord) as n from _itens where tipo = 'criar_item'
  ) novos
  where novos.ord = i.ord and novos.n > v_disponiveis;

  select coalesce(jsonb_agg(jsonb_build_object('linha', ord, 'produto', produto) order by ord), '[]'::jsonb),
         count(*)
    into v_fora, v_n_fora
  from _itens where not entra;

  if v_n_fora > 0 and p_fonte = 'pdv_manual' and not p_simular then
    raise exception 'limite_catalogo'
      using detail = jsonb_build_object('limite', v_limite, 'plano', v_plano_nome, 'itens_ativos', v_ativos)::text;
  end if;

  select count(*) filter (where tipo = 'criar_item' and entra)  as criados,
         count(*) filter (where tipo = 'aumentar_preco')        as aumentados,
         count(*) filter (where tipo = 'diminuir_preco')        as diminuidos,
         count(*) filter (where tipo = 'editar_dados')          as inalterados
  into v_resumo
  from _itens;

  if not p_simular then
    insert into public.cotacoes as c
      (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id)
    select l.loja_id, i.produto, i.preco, i.validade, i.obs, i.unidade::public.unidade_medida, i.a_partir_de,
           p_fonte, auth.uid(), v_lote
    from _itens i
    cross join unnest(v_lojas) as l(loja_id)
    where i.entra
    on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
    do update set
      produto        = excluded.produto,
      preco_centavos = excluded.preco_centavos,
      validade       = excluded.validade,
      obs            = excluded.obs,
      unidade        = excluded.unidade,
      a_partir_de    = excluded.a_partir_de,
      fonte          = excluded.fonte,
      enviado_por    = excluded.enviado_por,
      lote_id        = excluded.lote_id;

    -- Só medição (não bloqueia nada): uma linha por item gravado.
    insert into public.operacoes_log (pdv_id, loja_id, produto, tipo)
    select p_pdv_id, v_carteira, i.produto, i.tipo from _itens i where i.entra order by i.ord;
  end if;

  return jsonb_build_object(
    'simulacao', p_simular,
    'lote_id', case when p_simular then null else v_lote end,
    'criados', v_resumo.criados,
    'aumentados', v_resumo.aumentados,
    'diminuidos', v_resumo.diminuidos,
    'inalterados', v_resumo.inalterados,
    'fora_do_limite', v_n_fora,
    'itens_fora', v_fora,
    'limite', v_limite,
    'plano', v_efetivo,
    'plano_nome', v_plano_nome,
    'itens_ativos', v_ativos + v_resumo.criados,
    'disponiveis', greatest(v_disponiveis - v_resumo.criados, 0),
    -- Chaves da cota antiga (apps antigos): nada é cobrado.
    'operacoes', v_resumo.criados,
    'restantes', greatest(v_disponiveis - v_resumo.criados, 0),
    'cabe_na_cota', v_n_fora = 0,
    'pacotes_necessarios', 0
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- 7. Pausar / reativar item (grátis). Reativar só até o limite efetivo.
-- -----------------------------------------------------------------------------
create or replace function public.pdv_pausar_item(p_cotacao_id uuid, p_pausar boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot       public.cotacoes%rowtype;
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_lim       record;
begin
  select c.* into v_cot from public.cotacoes c where c.id = p_cotacao_id;
  if not found or v_cot.fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'item_nao_encontrado';
  end if;
  select p.* into v_pdv
  from public.pdvs p join public.lojas l on l.pdv_id = p.id
  where l.id = v_cot.loja_id
  for update of p;
  if v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;
  v_carteira := case when v_pdv.modo_rede then null else v_cot.loja_id end;

  if not coalesce(p_pausar, true) and v_cot.pausado and v_cot.validade >= public.hoje() then
    select * into v_lim from public._limite_efetivo(v_pdv);
    if public._itens_ativos(v_pdv, v_carteira) >= v_lim.limite then
      raise exception 'limite_catalogo'
        using detail = jsonb_build_object('limite', v_lim.limite, 'plano', v_lim.plano_nome)::text;
    end if;
  end if;

  update public.cotacoes c
     set pausado = coalesce(p_pausar, true)
   where c.fonte in ('pdv_manual', 'pdv_excel')
     and c.produto_busca = v_cot.produto_busca
     and c.pausado is distinct from coalesce(p_pausar, true)
     and (
       (v_pdv.modo_rede and c.loja_id in (select id from public.lojas where pdv_id = v_pdv.id))
       or (not v_pdv.modo_rede and c.loja_id = v_cot.loja_id)
     );
end;
$$;
revoke execute on function public.pdv_pausar_item(uuid, boolean) from public, anon;
grant execute on function public.pdv_pausar_item(uuid, boolean) to authenticated;

-- Tabela do PDV com a situação de cada item: ativo, pausado (pelo PDV),
-- pausado_limite (acima do limite do plano) ou vencido.
drop function if exists public.meus_precos(uuid, uuid);
create function public.meus_precos(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  id              uuid,
  loja_id         uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  updated_at      timestamptz,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  estado          text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rede boolean;
begin
  select p.modo_rede into v_rede from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  return query
    with ocultas as materialized (select o.id, o.motivo from public._cotacoes_ocultas(p_pdv_id) o)
    select distinct on (c.produto_busca)
           c.id, c.loja_id, c.produto, c.preco_centavos, c.validade, c.obs, c.updated_at, c.unidade, c.a_partir_de,
           case
             when c.validade < public.hoje() then 'vencido'
             when c.pausado then 'pausado'
             when o.motivo = 'limite' then 'pausado_limite'
             else 'ativo'
           end
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    left join ocultas o on o.id = c.id
    where l.pdv_id = p_pdv_id
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and (v_rede or p_loja_id is null or c.loja_id = p_loja_id)
    order by c.produto_busca, c.preco_centavos desc;
end;
$$;
revoke execute on function public.meus_precos(uuid, uuid) from public, anon;
grant execute on function public.meus_precos(uuid, uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 8. Busca e sugestões: itens pausados (pelo PDV ou pelo limite) não aparecem
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_cotacoes(text, double precision, double precision, integer);
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  -- Preço oficial pausado (pelo PDV ou acima do limite do plano) não aparece.
  ocultas as materialized (
    select o.id from public._cotacoes_ocultas() o
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs pv on pv.id = l.pdv_id
    cross join termo
    cross join palavras
    -- Loja cadastrada: só aparece se ativa e com o PDV aprovado (suspenso some da busca).
    where (l.id is null or (l.ativa and pv.status = 'aprovado'))
      and c.id not in (select o.id from ocultas o)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id)
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

create or replace function public.sugerir_produtos(p_termo text, p_limite integer default 8)
returns table (produto text, menor_preco_centavos integer, lugares integer)
language sql
stable
security invoker
set search_path = ''
as $$
  with palavras as (
    select array_remove(string_to_array(public.normalizar(p_termo), ' '), '') as ps
  )
  select min(c.produto),
         min(c.preco_centavos),
         count(distinct coalesce(c.loja_id::text, public.normalizar(c.pdv_nome_livre)))::integer
  from public.cotacoes c
  cross join palavras
  where c.validade >= public.hoje()
    and c.id not in (select o.id from public._cotacoes_ocultas() o)
    and length(public.normalizar(p_termo)) >= 2
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  group by c.produto_busca
  order by 3 desc, 1
  limit least(greatest(coalesce(p_limite, 8), 1), 20)
$$;
revoke execute on function public.buscar_cotacoes(text, double precision, double precision, integer) from public, anon;
grant execute on function public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 9. Assinatura manual pelo Admin (sem cobrança no app) e registro
-- -----------------------------------------------------------------------------
create table if not exists public.assinaturas_log (
  id                 bigint generated always as identity primary key,
  pdv_id             uuid references public.pdvs (id) on delete set null,
  cnpj               char(14) not null,
  acao               text not null check (acao in ('ativar', 'renovar', 'trocar', 'cancelar')),
  plano_anterior     text,
  plano              text not null,
  validade_anterior  date,
  validade_nova      date,
  admin_id           uuid references public.usuarios (id) on delete set null default auth.uid(),
  observacao         text check (observacao is null or length(observacao) <= 500),
  created_at         timestamptz not null default now()
);
alter table public.assinaturas_log enable row level security;
drop policy if exists assinaturas_log_admin_select on public.assinaturas_log;
create policy assinaturas_log_admin_select on public.assinaturas_log for select to authenticated
  using (public.is_admin());
drop policy if exists assinaturas_log_admin_insert on public.assinaturas_log;
create policy assinaturas_log_admin_insert on public.assinaturas_log for insert to authenticated
  with check (public.is_admin());
revoke all on public.assinaturas_log from anon;
revoke update, delete, truncate on public.assinaturas_log from authenticated;
grant select, insert on public.assinaturas_log to authenticated;

-- Lista para a tela "Planos dos PDVs" (estabelecimentos com loja, aprovados ou suspensos).
create or replace function public.admin_planos_pdvs(p_busca text default null)
returns table (
  id               uuid,
  nome_fantasia    text,
  cnpj             text,
  plano            text,
  plano_nome       text,
  plano_ate        date,
  teste_ate        date,
  limite           integer,
  origem           text,
  em_tolerancia    boolean,
  itens_ativos     integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_busca text := nullif(public.normalizar(p_busca), '');
  v_digitos text := nullif(regexp_replace(coalesce(p_busca, ''), '\D', '', 'g'), '');
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.nome_fantasia, p.cnpj::text, p.plano, pl.nome, p.plano_ate, p.teste_ate,
           e.limite, e.origem, e.em_tolerancia, public._itens_ativos(p, null)
    from public.pdvs p
    join public.planos pl on pl.codigo = p.plano
    cross join lateral public._limite_efetivo(p) e
    where p.status::text in ('aprovado', 'suspenso') and p.tipo = 'loja'
      and (v_busca is null
           or strpos(public.normalizar(p.nome_fantasia), v_busca) > 0
           or (v_digitos is not null and strpos(p.cnpj::text, v_digitos) > 0))
    order by p.nome_fantasia
    limit 200;
end;
$$;

-- Ativa, renova ou troca o plano pago (sem cálculo proporcional).
create or replace function public.admin_definir_plano(
  p_pdv_id      uuid,
  p_plano       text,
  p_validade    date,
  p_observacao  text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv   public.pdvs%rowtype;
  v_acao  text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if p_plano = 'gratis' or not exists (select 1 from public.planos where codigo = p_plano and ativo) then
    raise exception 'plano_invalido';
  end if;
  if p_validade is null or p_validade < public.hoje() then
    raise exception 'validade_invalida';
  end if;
  select * into v_pdv from public.pdvs where id = p_pdv_id for update;
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  v_acao := case
    when v_pdv.plano = 'gratis' or v_pdv.plano_ate is null then 'ativar'
    when v_pdv.plano = p_plano then 'renovar'
    else 'trocar'
  end;
  update public.pdvs set plano = p_plano, plano_ate = p_validade where id = p_pdv_id;
  insert into public.assinaturas_log
    (pdv_id, cnpj, acao, plano_anterior, plano, validade_anterior, validade_nova, observacao)
  values (p_pdv_id, v_pdv.cnpj, v_acao, v_pdv.plano, p_plano, v_pdv.plano_ate, p_validade,
          nullif(left(btrim(p_observacao), 500), ''));
end;
$$;

-- Cancela o plano pago: volta ao grátis na hora (o teste grátis, se ainda valer, continua).
create or replace function public.admin_cancelar_plano(p_pdv_id uuid, p_observacao text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv public.pdvs%rowtype;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  select * into v_pdv from public.pdvs where id = p_pdv_id for update;
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  update public.pdvs set plano = 'gratis', plano_ate = null where id = p_pdv_id;
  insert into public.assinaturas_log
    (pdv_id, cnpj, acao, plano_anterior, plano, validade_anterior, validade_nova, observacao)
  values (p_pdv_id, v_pdv.cnpj, 'cancelar', v_pdv.plano, 'gratis', v_pdv.plano_ate, null,
          nullif(left(btrim(p_observacao), 500), ''));
end;
$$;

revoke execute on function
  public.admin_planos_pdvs(text), public.admin_definir_plano(uuid, text, date, text),
  public.admin_cancelar_plano(uuid, text)
  from public, anon;
grant execute on function
  public.admin_planos_pdvs(text), public.admin_definir_plano(uuid, text, date, text),
  public.admin_cancelar_plano(uuid, text)
  to authenticated;

-- >>>>>>>>>> 20261016002700_admin_criar_banner.sql
-- =============================================================================
-- Banner criado pelo Admin
--
-- Decisão do fundador (16/10/2026, Google Play): o app não vende nada. Banners
-- são combinados fora do app (site, WhatsApp, visita) e o Admin cadastra o
-- banner já no ar, com as visualizações combinadas. O dono do PDV/anunciante
-- depois ajusta texto, link, imagem e palavras-chave em "Meu negócio"
-- (editar_promocao), como já fazia.
--
-- Não cria registro em `pagamentos`: o valor e a cobrança ficam fora do app.
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

create or replace function public.admin_criar_banner(
  p_pdv_id          uuid,
  p_titulo          text,
  p_descricao       text,
  p_link            text,
  p_palavras_chave  text[],
  p_visualizacoes   integer
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_promo uuid;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if not exists (select 1 from public.pdvs where id = p_pdv_id) then
    raise exception 'pdv_nao_encontrado';
  end if;
  if length(btrim(coalesce(p_titulo, ''))) = 0 then
    raise exception 'titulo_obrigatorio';
  end if;
  if p_visualizacoes is null or p_visualizacoes < 1 or p_visualizacoes > 100000 then
    raise exception 'pacote_invalido';
  end if;

  insert into public.promocoes (pdv_id, loja_id, titulo, descricao, link, origem_arte, palavras_chave,
                                visualizacoes_contratadas, status)
  values (p_pdv_id,
          (select l.id from public.lojas l where l.pdv_id = p_pdv_id and l.ativa order by l.created_at limit 1),
          left(btrim(p_titulo), 80), nullif(left(btrim(p_descricao), 500), ''),
          nullif(btrim(p_link), ''), 'propria',
          coalesce((select array_agg(distinct left(btrim(k), 40)) from unnest(p_palavras_chave) k
                    where length(btrim(k)) > 0), '{}'),
          p_visualizacoes, 'ativa')
  returning id into v_promo;
  return v_promo;
end;
$$;

revoke execute on function public.admin_criar_banner(uuid, text, text, text, text[], integer) from public, anon;
grant execute on function public.admin_criar_banner(uuid, text, text, text, text[], integer) to authenticated;

-- >>>>>>>>>> 20261021002800_denunciar_banner.sql
-- =============================================================================
-- Denunciar banner + limite das artes de banner (auditoria Google Play, 21/10/2026)
--
--  * denuncias_promocao: "Denunciar este banner" (1 por pessoa por banner), com
--    motivo opcional. Ninguém lê as denúncias dos outros; o Admin lê todas.
--  * admin_banners_denunciados(): fila do Admin, os mais denunciados primeiro.
--  * admin_pausar_banner(): tira o banner do ar (status 'pausada'); o dono vê
--    em "Meu negócio". admin_manter_banner(): limpa as denúncias.
--  * Bucket "promocoes" (artes): até 5 MB, só imagem (igual aos outros buckets).
--
-- Idempotente: pode ser executada de novo sem erro e sem apagar dados.
-- =============================================================================

create table if not exists public.denuncias_promocao (
  id           bigint generated always as identity primary key,
  promocao_id  uuid not null references public.promocoes (id) on delete cascade,
  usuario_id   uuid not null default auth.uid() references public.usuarios (id) on delete cascade,
  motivo       text check (motivo is null or motivo in ('enganoso', 'ofensivo', 'golpe', 'outro')),
  created_at   timestamptz not null default now()
);
create unique index if not exists denuncias_promocao_uidx on public.denuncias_promocao (promocao_id, usuario_id);
create index if not exists denuncias_promocao_promo_idx on public.denuncias_promocao (promocao_id);

alter table public.denuncias_promocao enable row level security;
drop policy if exists denuncias_promocao_insert on public.denuncias_promocao;
create policy denuncias_promocao_insert on public.denuncias_promocao for insert to authenticated
  with check (usuario_id = auth.uid());
drop policy if exists denuncias_promocao_select on public.denuncias_promocao;
create policy denuncias_promocao_select on public.denuncias_promocao for select to authenticated
  using (usuario_id = auth.uid() or public.is_admin());
revoke all on public.denuncias_promocao from anon;
revoke update, delete, truncate on public.denuncias_promocao from authenticated;
grant select, insert on public.denuncias_promocao to authenticated;

-- Novas ações no registro de moderação.
alter table public.moderacoes drop constraint if exists moderacoes_acao_check;
alter table public.moderacoes add constraint moderacoes_acao_check
  check (acao in ('remover_preco', 'manter_preco', 'suspender_pdv', 'reativar_pdv', 'pausar_banner', 'manter_banner'));
alter table public.moderacoes add column if not exists promocao_id uuid;  -- sem FK: o registro fica

-- Registra a denúncia; repetir não duplica (devolve false).
create or replace function public.denunciar_banner(p_promocao_id uuid, p_motivo text default null)
returns boolean
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_n integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  insert into public.denuncias_promocao (promocao_id, motivo)
  values (p_promocao_id, nullif(btrim(p_motivo), ''))
  on conflict (promocao_id, usuario_id) do nothing;
  get diagnostics v_n = row_count;
  return v_n > 0;
end;
$$;

-- Admin: banners denunciados, os mais denunciados primeiro.
create or replace function public.admin_banners_denunciados()
returns table (
  promocao_id   uuid,
  pdv_nome      text,
  titulo        text,
  descricao     text,
  link          text,
  status        public.status_promocao,
  denuncias     integer,
  enganoso      integer,
  ofensivo      integer,
  golpe         integer,
  outros        integer,
  ultima        timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select pr.id, p.nome_fantasia, pr.titulo, pr.descricao, pr.link, pr.status,
           count(*)::integer,
           count(*) filter (where d.motivo = 'enganoso')::integer,
           count(*) filter (where d.motivo = 'ofensivo')::integer,
           count(*) filter (where d.motivo = 'golpe')::integer,
           count(*) filter (where d.motivo is null or d.motivo = 'outro')::integer,
           max(d.created_at)
    from public.denuncias_promocao d
    join public.promocoes pr on pr.id = d.promocao_id
    join public.pdvs p on p.id = pr.pdv_id
    group by pr.id, p.nome_fantasia
    order by count(*) desc, max(d.created_at) desc;
end;
$$;

-- Admin: tira o banner do ar (as denúncias saem da fila).
create or replace function public.admin_pausar_banner(p_promocao_id uuid, p_motivo text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_titulo text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.promocoes set status = 'pausada' where id = p_promocao_id returning titulo into v_titulo;
  if v_titulo is null then
    raise exception 'item_nao_encontrado';
  end if;
  delete from public.denuncias_promocao where promocao_id = p_promocao_id;
  insert into public.moderacoes (acao, promocao_id, descricao, motivo)
  values ('pausar_banner', p_promocao_id, v_titulo, nullif(btrim(p_motivo), ''));
end;
$$;

-- Admin: o banner está certo; limpa as denúncias.
create or replace function public.admin_manter_banner(p_promocao_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_titulo text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  select titulo into v_titulo from public.promocoes where id = p_promocao_id;
  if v_titulo is null then
    raise exception 'item_nao_encontrado';
  end if;
  delete from public.denuncias_promocao where promocao_id = p_promocao_id;
  insert into public.moderacoes (acao, promocao_id, descricao) values ('manter_banner', p_promocao_id, v_titulo);
end;
$$;

revoke execute on function public.denunciar_banner(uuid, text), public.admin_banners_denunciados(),
  public.admin_pausar_banner(uuid, text), public.admin_manter_banner(uuid) from public, anon;
grant execute on function public.denunciar_banner(uuid, text), public.admin_banners_denunciados(),
  public.admin_pausar_banner(uuid, text), public.admin_manter_banner(uuid) to authenticated;

-- Artes de banner: até 5 MB, só imagem.
do $$
begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    update storage.buckets
       set file_size_limit = 5242880,
           allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp']
     where id = 'promocoes';
  end if;
end;
$$;

-- >>>>>>>>>> 20261028002900_pagina_loja.sql
-- =============================================================================
-- Página da loja + leitura de cadastros só do que é público (28/10/2026)
--
--  * pagina_loja(loja): cabeçalho da página pública da loja (nome, loja,
--    endereço, WhatsApp/telefone, site, ponto no mapa). Só loja ativa de
--    estabelecimento aprovado (não suspenso) do tipo "loja".
--  * precos_da_loja(loja, termo): a tabela OFICIAL da loja (o que o próprio
--    estabelecimento publicou), só itens ativos e válidos: não pausados pelo
--    dono, não pausados pelo limite do plano, não vencidos. Busca dentro da loja.
--  * banners_da_loja(pdv): banners ativos do estabelecimento (mesmas regras da busca).
--  * Privacidade: cada usuário só lê cadastros aprovados (mais o próprio; o
--    Admin lê todos). A razão social (no MEI costuma ser o nome do dono) deixa
--    de ser legível direto pela API; o dono e o Admin continuam vendo pelas
--    funções meus_pdvs/admin_*. Lojas de anunciante (endereço só para análise)
--    também deixam de ser legíveis por terceiros.
--
-- Nada é gravado ao abrir a página. Idempotente.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Leitura de cadastros: só o público
-- -----------------------------------------------------------------------------
drop policy if exists pdvs_select on public.pdvs;
create policy pdvs_select on public.pdvs for select to authenticated
  using (status = 'aprovado' or public.eh_dono_pdv(id) or public.is_admin());

drop policy if exists lojas_select on public.lojas;
create policy lojas_select on public.lojas for select to authenticated
  using (
    public.eh_dono_pdv(pdv_id)
    or public.is_admin()
    or exists (select 1 from public.pdvs p where p.id = pdv_id and p.status = 'aprovado' and p.tipo = 'loja')
  );

revoke select (razao_social, dono_id) on public.pdvs from authenticated;

-- A busca: preço ligado a loja que o usuário não pode ver (cadastro suspenso,
-- pendente ou de anunciante) não aparece.
create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  -- Preço oficial pausado (pelo PDV ou acima do limite do plano) não aparece.
  ocultas as materialized (
    select o.id from public._cotacoes_ocultas() o
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs pv on pv.id = l.pdv_id
    cross join termo
    cross join palavras
    -- Loja cadastrada: só aparece se ativa e com o PDV aprovado (suspenso some da busca).
    -- c.loja_id (e não l.id): com a regra de leitura nova, loja de cadastro não aprovado
    -- nem aparece no join; o preço ligado a ela também não pode aparecer.
    where (c.loja_id is null or (l.ativa and pv.status = 'aprovado'))
      and c.id not in (select o.id from ocultas o)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc,
             -- Desempate: notas da mesma loja no mesmo dia, a de número maior (a mais recente).
             v.chave_acesso_nf desc nulls last
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id)
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;


-- -----------------------------------------------------------------------------
-- 2. Página da loja
-- -----------------------------------------------------------------------------
create or replace function public.pagina_loja(p_loja_id uuid)
returns table (
  loja_id    uuid,
  pdv_id     uuid,
  pdv_nome   text,
  loja_nome  text,
  endereco   text,
  telefone   text,
  site       text,
  latitude   double precision,
  longitude  double precision
)
language sql
stable
security invoker
set search_path = ''
as $$
  select l.id, p.id, p.nome_fantasia, l.nome,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site, l.latitude, l.longitude
  from public.lojas l
  join public.pdvs p on p.id = l.pdv_id
  where l.id = p_loja_id
    and l.ativa
    and p.status = 'aprovado'
    and p.tipo = 'loja'
$$;

create or replace function public.precos_da_loja(p_loja_id uuid, p_termo text default null)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  atualizado_em   timestamptz
)
language sql
stable
security invoker
set search_path = ''
as $$
  with loja as (
    select l.id, l.pdv_id
    from public.lojas l
    join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and l.ativa and p.status = 'aprovado' and p.tipo = 'loja'
  ),
  palavras as (
    select array_remove(string_to_array(coalesce(public.normalizar(p_termo), ''), ' '), '') as ps
  )
  select c.id, c.produto, c.preco_centavos, c.validade, c.obs, c.unidade, c.a_partir_de, c.updated_at
  from public.cotacoes c
  join loja on loja.id = c.loja_id
  cross join palavras
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and c.id not in (select o.id from public._cotacoes_ocultas(loja.pdv_id) o)
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  order by c.produto_busca
  limit 3000
$$;

create or replace function public.banners_da_loja(p_pdv_id uuid)
returns table (
  id         uuid,
  pdv_id     uuid,
  pdv_nome   text,
  titulo     text,
  descricao  text,
  arte_path  text,
  link       text
)
language sql
stable
security invoker
set search_path = ''
as $$
  select pr.id, pr.pdv_id, p.nome_fantasia, pr.titulo, pr.descricao, pr.arte_path, pr.link
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  where pr.pdv_id = p_pdv_id
    and pr.status = 'ativa'
    and p.status = 'aprovado'
    and pr.visualizacoes_exibidas < pr.visualizacoes_contratadas
  order by pr.created_at desc
  limit 6
$$;

revoke execute on function public.pagina_loja(uuid), public.precos_da_loja(uuid, text),
  public.banners_da_loja(uuid) from public, anon;
grant execute on function public.pagina_loja(uuid), public.precos_da_loja(uuid, text),
  public.banners_da_loja(uuid) to authenticated;

-- >>>>>>>>>> 20261029003000_preco_no_app.sql
-- =============================================================================
-- Preço "no app" (clube de vantagens) em preços de encarte e oficiais (29/10/2026)
--
-- Decisão do dono: num encarte, o produto pode ter 2 preços — o do app/clube da loja
-- (o menor) e o normal. `preco_centavos` continua sendo O preço de pesquisa
-- (ordenação, menor preço, filtros, histórico) e passa a guardar o do app quando
-- existir; o normal vai para `preco_normal_centavos` (não mais na OBS).
-- Preço de Nota Fiscal (usuario_nf) não muda: nunca tem preço no app.
--
-- Compatível com o app 1.0.1: colunas novas anuláveis/com padrão, nada removido; o
-- app ignora colunas que não conhece nas respostas.
-- Idempotente.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Colunas e regra
-- -----------------------------------------------------------------------------
alter table public.cotacoes add column if not exists preco_normal_centavos integer;
alter table public.cotacoes add column if not exists preco_app boolean not null default false;

alter table public.cotacoes drop constraint if exists cotacoes_preco_app_check;
alter table public.cotacoes add constraint cotacoes_preco_app_check check (
  (preco_normal_centavos is null or preco_normal_centavos > 0)
  and (preco_app = false or preco_normal_centavos is null or preco_normal_centavos > preco_centavos)
  -- Nota Fiscal não tem preço no app.
  and (fonte <> 'usuario_nf' or (preco_app = false and preco_normal_centavos is null))
);

grant select (preco_normal_centavos, preco_app) on public.cotacoes to authenticated;

-- Histórico guarda também os dois preços.
alter table public.historico_precos add column if not exists preco_normal_centavos integer;
alter table public.historico_precos add column if not exists preco_app boolean;

create or replace function public._registrar_historico()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_c     public.cotacoes%rowtype;
  v_op    text;
  v_pdv   uuid;
  v_cnpj  char(14);
  v_nome  text;
  v_end   text;
begin
  if tg_op = 'DELETE' then
    v_c := old;
    v_op := 'excluido';
  else
    v_c := new;
    v_op := case when tg_op = 'INSERT' then 'criado' else 'alterado' end;
    -- Atualização que não muda nada relevante não vira histórico.
    if tg_op = 'UPDATE'
       and old.preco_centavos = new.preco_centavos
       and old.produto = new.produto
       and old.validade is not distinct from new.validade
       and old.obs is not distinct from new.obs
       and old.unidade is not distinct from new.unidade
       and old.a_partir_de is not distinct from new.a_partir_de
       and old.parte_de_combo is not distinct from new.parte_de_combo
       and old.preco_normal_centavos is not distinct from new.preco_normal_centavos
       and old.preco_app is not distinct from new.preco_app then
      return null;
    end if;
  end if;

  if v_c.loja_id is not null then
    select p.id, p.cnpj, p.nome_fantasia, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
      into v_pdv, v_cnpj, v_nome, v_end
      from public.lojas l join public.pdvs p on p.id = l.pdv_id
     where l.id = v_c.loja_id;
  end if;
  v_cnpj := coalesce(v_cnpj, substring(v_c.chave_acesso_nf from 7 for 14));
  v_nome := coalesce(v_nome, v_c.pdv_nome_livre);
  v_end  := coalesce(v_end, v_c.pdv_endereco_livre);

  insert into public.historico_precos
    (operacao, cotacao_id, loja_id, pdv_id, cnpj, pdv_nome, pdv_endereco, produto, produto_busca,
     preco_centavos, validade, data_nf, obs, fonte, chave_acesso_nf, enviado_por, lote_id, unidade, a_partir_de,
     parte_de_combo, preco_normal_centavos, preco_app)
  values
    (v_op, v_c.id, v_c.loja_id, v_pdv, v_cnpj, v_nome, v_end, v_c.produto, v_c.produto_busca,
     v_c.preco_centavos, v_c.validade, v_c.data_nf, v_c.obs, v_c.fonte, v_c.chave_acesso_nf,
     v_c.enviado_por, v_c.lote_id, v_c.unidade, v_c.a_partir_de, v_c.parte_de_combo,
     v_c.preco_normal_centavos, v_c.preco_app);
  return null;
end;
$$;

-- -----------------------------------------------------------------------------
-- 2. Busca e Página da loja devolvem os dois preços (a ordem continua por preco_centavos)
-- -----------------------------------------------------------------------------
drop function if exists public.buscar_cotacoes(text, double precision, double precision, integer);
create function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer,
  preco_normal_centavos integer,
  preco_app       boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  -- Preço oficial pausado (pelo PDV ou acima do limite do plano) não aparece.
  ocultas as materialized (
    select o.id from public._cotacoes_ocultas() o
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo, c.preco_normal_centavos, c.preco_app
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs pv on pv.id = l.pdv_id
    cross join termo
    cross join palavras
    -- Loja cadastrada: só aparece se ativa e com o PDV aprovado (suspenso some da busca).
    -- c.loja_id (e não l.id): com a regra de leitura nova, loja de cadastro não aprovado
    -- nem aparece no join; o preço ligado a ela também não pode aparecer.
    where (c.loja_id is null or (l.ativa and pv.status = 'aprovado'))
      and c.id not in (select o.id from ocultas o)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo,
           v.preco_normal_centavos, v.preco_app
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc,
             -- Desempate: notas da mesma loja no mesmo dia, a de número maior (a mais recente).
             v.chave_acesso_nf desc nulls last
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id),
         -- Preço no app/clube da loja: só em encarte e preço oficial; NF nunca tem.
         case when c.preco_app and c.fonte <> 'usuario_nf' then c.preco_normal_centavos end,
         c.preco_app and c.fonte <> 'usuario_nf' and c.preco_normal_centavos is not null
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;
revoke execute on function public.buscar_cotacoes(text, double precision, double precision, integer) from public, anon;
grant execute on function public.buscar_cotacoes(text, double precision, double precision, integer)
  to authenticated, service_role;

drop function if exists public.precos_da_loja(uuid, text);
create function public.precos_da_loja(p_loja_id uuid, p_termo text default null)
returns table (
  id                     uuid,
  produto                text,
  preco_centavos         integer,
  validade               date,
  obs                    text,
  unidade                public.unidade_medida,
  a_partir_de            boolean,
  atualizado_em          timestamptz,
  preco_normal_centavos  integer,
  preco_app              boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  with loja as (
    select l.id, l.pdv_id
    from public.lojas l
    join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and l.ativa and p.status = 'aprovado' and p.tipo = 'loja'
  ),
  palavras as (
    select array_remove(string_to_array(coalesce(public.normalizar(p_termo), ''), ' '), '') as ps
  )
  select c.id, c.produto, c.preco_centavos, c.validade, c.obs, c.unidade, c.a_partir_de, c.updated_at,
         case when c.preco_app then c.preco_normal_centavos end,
         c.preco_app and c.preco_normal_centavos is not null
  from public.cotacoes c
  join loja on loja.id = c.loja_id
  cross join palavras
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and c.id not in (select o.id from public._cotacoes_ocultas(loja.pdv_id) o)
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  order by c.produto_busca
  limit 3000
$$;
revoke execute on function public.precos_da_loja(uuid, text) from public, anon;
grant execute on function public.precos_da_loja(uuid, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 3. Envio de encarte: cada item pode trazer o preço no app
--    Item: {produto, preco_centavos, preco_app?, preco_normal_centavos?}
--    preco_app = true  -> preco_centavos é o do app e preco_normal_centavos (obrigatório) o normal,
--                         maior que o do app.
--    preco_app ausente/false -> preço único (preco_normal_centavos é ignorado).
--    O envio pelo usuário continua SUSPENSO (sem permissão para o app; migração 0900).
-- -----------------------------------------------------------------------------
-- Item com preço no app: o normal é obrigatório e maior que o do app.
create or replace function public._precos_app_validos(p_itens jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select not exists (
    select 1 from jsonb_array_elements(p_itens) e
    where coalesce((e ->> 'preco_app')::boolean, false)
      and coalesce((e ->> 'preco_normal_centavos')::integer, 0) <= coalesce((e ->> 'preco_centavos')::integer, 0)
  )
$$;
revoke execute on function public._precos_app_validos(jsonb) from public, anon, authenticated;

-- Itens do envio pelo usuário: nome, preço e a regra do preço no app.
create or replace function public._itens_encarte_validos(p_itens jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select public._precos_app_validos(p_itens) and not exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) not between 2 and 200
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  )
$$;
revoke execute on function public._itens_encarte_validos(jsonb) from public, anon, authenticated;

create or replace function public.publicar_encarte(
  p_fotos         text[],
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_validade      date,
  p_itens         jsonb
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id  uuid;
  v_n   integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fotos is null or cardinality(p_fotos) = 0 then
    raise exception 'foto_obrigatoria';
  end if;
  if cardinality(p_fotos) > 5 then
    raise exception 'fotos_demais';
  end if;
  if exists (select 1 from unnest(p_fotos) f where f not like auth.uid()::text || '/%') then
    raise exception 'foto_invalida';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_validade is null then
    raise exception 'validade_obrigatoria';
  end if;
  if p_validade < public.hoje() then
    raise exception 'validade_passada';
  end if;
  if p_validade > public.hoje() + public.validade_maxima_dias() then
    raise exception 'validade_longa';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 200 then
    raise exception 'itens_demais';
  end if;
  if not public._itens_encarte_validos(p_itens) then
    raise exception 'itens_invalidos';
  end if;
  if (select count(*) from public.encartes_pendentes
      where enviado_por = auth.uid() and created_at > now() - interval '1 day')
     >= public.limite_encartes_por_dia() then
    raise exception 'limite_encartes';
  end if;

  insert into public.encartes_pendentes
    (enviado_por, foto_path, fotos, loja_id, pdv_nome, pdv_endereco, validade, status, revisado_em)
  values
    (auth.uid(), p_fotos[1], p_fotos, p_loja_id,
     case when p_loja_id is null then btrim(p_pdv_nome) end,
     case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
     p_validade, 'aprovado', now())
  returning id into v_id;

  -- O mesmo produto lido duas vezes (ex.: em duas fotos) entra uma vez só.
  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade,
     fonte, enviado_por, encarte_id, lote_id, preco_app, preco_normal_centavos)
  select distinct on (public.normalizar(btrim(e ->> 'produto')))
         p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         p_validade,
         'usuario_encarte',
         auth.uid(),
         v_id,
         v_id,
         coalesce((e ->> 'preco_app')::boolean, false),
         case when coalesce((e ->> 'preco_app')::boolean, false) then (e ->> 'preco_normal_centavos')::integer end
  from jsonb_array_elements(p_itens) with ordinality as t(e, ordem)
  order by public.normalizar(btrim(e ->> 'produto')), ordem;
  get diagnostics v_n = row_count;

  return v_n;
end;
$$;
-- Continua suspenso para o app (decisão do fundador, migração 20260924000900).
revoke execute on function public.publicar_encarte(text[], uuid, text, text, date, jsonb) from public, anon, authenticated;
grant execute on function public.publicar_encarte(text[], uuid, text, text, date, jsonb) to service_role;

-- Aprovação de encarte pelo Admin (fila antiga): mesmo formato de item.
create or replace function public.aprovar_encarte(
  p_encarte_id  uuid,
  p_itens       jsonb,
  p_validade    date default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_enc  public.encartes_pendentes%rowtype;
  v_n    integer;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;

  select * into v_enc from public.encartes_pendentes where id = p_encarte_id for update;
  if not found then
    raise exception 'encarte_nao_encontrado';
  end if;
  if v_enc.status <> 'pendente' then
    raise exception 'encarte_ja_revisado';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if not public._precos_app_validos(p_itens) then
    raise exception 'itens_invalidos';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where coalesce((e ->> 'validade')::date, p_validade, v_enc.validade) is null
  ) then
    raise exception 'validade_obrigatoria';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where coalesce((e ->> 'validade')::date, p_validade, v_enc.validade) < public.hoje()
  ) then
    raise exception 'validade_passada';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade,
     fonte, enviado_por, encarte_id, lote_id, preco_app, preco_normal_centavos)
  select v_enc.loja_id,
         case when v_enc.loja_id is null then v_enc.pdv_nome end,
         case when v_enc.loja_id is null then v_enc.pdv_endereco end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         coalesce((e ->> 'validade')::date, p_validade, v_enc.validade),
         'usuario_encarte',
         v_enc.enviado_por,
         v_enc.id,
         v_enc.id,
         coalesce((e ->> 'preco_app')::boolean, false),
         case when coalesce((e ->> 'preco_app')::boolean, false) then (e ->> 'preco_normal_centavos')::integer end
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  update public.encartes_pendentes
     set status = 'aprovado', revisado_por = auth.uid(), revisado_em = now()
   where id = p_encarte_id;

  return v_n;
end;
$$;

-- >>>>>>>>>> 20261030003100_minhas_notas_estados_nfce.sql
-- =============================================================================
-- Versão 1.0.2: "Minhas notas" e estados da NFC-e por configuração (30/10/2026)
--
--  * minhas_notas(): as notas fiscais que a PRÓPRIA pessoa enviou (data da nota,
--    estabelecimento, itens, preços, validade e se ainda estão na busca). Só
--    leitura, só do usuário logado (filtra por enviado_por = auth.uid()). Devolve
--    apenas o que já é público no preço: nunca CPF/CNPJ do comprador (o banco
--    nunca guardou) nem a chave de acesso.
--  * Estados aceitos para NFC-e: configuracao_app.nfce_ufs_aceitas (lista de
--    códigos de UF). Começa só com o RJ (33): SP (35) e MG (31) entram quando o
--    leitor do app estiver pronto com o HTML real de cada Sefaz.
--
-- Não cria coluna nem grava dado novo. Compatível com o app 1.0.1. Idempotente.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Estados aceitos
-- -----------------------------------------------------------------------------
insert into public.configuracao_app (chave, valor, descricao) values
  ('nfce_ufs_aceitas', '["33"]', 'Códigos de UF cuja nota fiscal o app aceita (33 = RJ). Só incluir com o leitor do estado pronto no app.')
on conflict (chave) do nothing;

create or replace function public.nfce_uf_aceita(p_codigo text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select v.valor ? p_codigo from public.configuracao_app v where v.chave = 'nfce_ufs_aceitas'),
    p_codigo = '33'
  )
$$;
revoke execute on function public.nfce_uf_aceita(text) from public, anon;
grant execute on function public.nfce_uf_aceita(text) to authenticated;

create or replace function public.enviar_nota_fiscal(
  p_chave_acesso  text,
  p_loja_id       uuid,
  p_pdv_nome      text,
  p_pdv_endereco  text,
  p_itens         jsonb,
  p_data_nf       date default null   -- data da compra (emissão da NF); padrão: hoje
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chave  text := nullif(regexp_replace(coalesce(p_chave_acesso, ''), '\D', '', 'g'), '');
  v_lote   uuid := gen_random_uuid();
  v_n      integer;
  v_data   date := coalesce(p_data_nf, public.hoje());
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  -- A chave é obrigatória e precisa ser de verdade: 44 números com dígito verificador
  -- certo, modelo NFC-e (65) ou NF-e (55), de um estado aceito (nfce_ufs_aceitas).
  if v_chave is null then
    raise exception 'chave_obrigatoria';
  end if;
  if not public._chave_nfe_valida(v_chave) or substring(v_chave from 21 for 2) not in ('65', '55') then
    raise exception 'chave_acesso_invalida';
  end if;
  -- Estados aceitos ficam em configuracao_app.nfce_ufs_aceitas (hoje só RJ = 33).
  -- O código do erro continua o mesmo (o app 1.0.1 já conhece a mensagem).
  if not public.nfce_uf_aceita(substring(v_chave from 1 for 2)) then
    raise exception 'nf_fora_do_rj';
  end if;
  -- Limite de notas por pessoa por dia (evita enxurrada de preços por um app adulterado).
  if (select count(distinct lote_id) from public.cotacoes
      where enviado_por = auth.uid() and fonte = 'usuario_nf' and created_at > now() - interval '1 day')
     >= public.limite_notas_por_dia() then
    raise exception 'limite_notas';
  end if;
  if v_data > public.hoje() then
    raise exception 'data_nf_futura';
  end if;
  -- Nota mais velha que a validade já nasceria fora da busca.
  if v_data < public.hoje() - public.validade_nf_dias() then
    raise exception 'nf_antiga';
  end if;
  -- A chave traz ano/mês de emissão (AAMM, posições 3 a 6).
  if v_chave is not null and substring(v_chave from 3 for 4) <> to_char(v_data, 'YYMM') then
    raise exception 'data_nao_confere';
  end if;
  if v_chave is not null and exists (select 1 from public.cotacoes where chave_acesso_nf = v_chave) then
    raise exception 'nf_ja_enviada';
  end if;
  if p_loja_id is null and length(btrim(coalesce(p_pdv_nome, ''))) = 0 then
    raise exception 'pdv_obrigatorio';
  end if;
  if p_loja_id is not null and not exists (select 1 from public.lojas where id = p_loja_id and ativa) then
    raise exception 'loja_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 500 then
    raise exception 'itens_demais';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_itens) e
    where length(btrim(coalesce(e ->> 'produto', ''))) = 0
       or coalesce((e ->> 'preco_centavos')::integer, 0) <= 0
  ) then
    raise exception 'itens_invalidos';
  end if;

  insert into public.cotacoes
    (loja_id, pdv_nome_livre, pdv_endereco_livre, produto, preco_centavos, validade, data_nf,
     fonte, chave_acesso_nf, enviado_por, lote_id, parte_de_combo)
  select p_loja_id,
         case when p_loja_id is null then btrim(p_pdv_nome) end,
         case when p_loja_id is null then nullif(btrim(p_pdv_endereco), '') end,
         btrim(e ->> 'produto'),
         (e ->> 'preco_centavos')::integer,
         v_data + public.validade_nf_dias(),
         v_data,
         'usuario_nf',
         v_chave,
         auth.uid(),
         v_lote,
         -- Marcado por quem enviou: item vendido dentro de um combo (valor pode ser rateado).
         coalesce((e ->> 'parte_de_combo')::boolean, false)
  from jsonb_array_elements(p_itens) e;
  get diagnostics v_n = row_count;

  return jsonb_build_object('lote_id', v_lote, 'itens', v_n);
end;
$$;

-- -----------------------------------------------------------------------------
-- 2. Minhas notas (só consulta)
-- -----------------------------------------------------------------------------
create or replace function public.minhas_notas(p_limite integer default 50)
returns table (
  nota_id         uuid,     -- o envio (lote); nada a ver com a chave da nota
  data_nf         date,
  enviada_em      timestamptz,
  pdv_nome        text,
  endereco        text,
  produto         text,
  preco_centavos  integer,
  unidade         public.unidade_medida,
  parte_de_combo  boolean,
  validade        date,
  na_busca        boolean   -- ainda aparece na busca (dentro dos 7 dias da nota)
)
language sql
stable
security definer
set search_path = ''
as $$
  with minhas as (
    select c.*
    from public.cotacoes c
    where c.enviado_por = auth.uid()
      and c.fonte = 'usuario_nf'
      and auth.uid() is not null
  ),
  notas as (
    select m.lote_id, min(m.created_at) as enviada_em
    from minhas m
    group by m.lote_id
    order by min(m.created_at) desc
    limit least(greatest(coalesce(p_limite, 50), 1), 200)
  )
  select m.lote_id,
         m.data_nf,
         n.enviada_em,
         coalesce(p.nome_fantasia, np.nome, m.pdv_nome_livre),
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(m.pdv_endereco_livre), '')
         end,
         m.produto,
         m.preco_centavos,
         m.unidade,
         m.parte_de_combo,
         m.validade,
         m.validade >= public.hoje()
  from minhas m
  join notas n on n.lote_id = m.lote_id
  left join public.lojas l on l.id = m.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv np on m.loja_id is null and np.cnpj = substring(m.chave_acesso_nf from 7 for 14)
  order by n.enviada_em desc, m.produto
$$;
revoke execute on function public.minhas_notas(integer) from public, anon;
grant execute on function public.minhas_notas(integer) to authenticated;

-- >>>>>>>>>> 20261103003200_selo_app_e_historico.sql
-- =============================================================================
-- Versão 1.0.3: selo "no app" sem preço normal e histórico para o gráfico (03/11/2026)
--
--  * Selo "no app": vale sempre que preco_app = true (fora Nota Fiscal). O preço
--    normal passa a ser opcional: quando existe e é maior, o app mostra riscado.
--    A regra da tabela (cotacoes_preco_app_check) já aceitava preco_app sem normal.
--    buscar_cotacoes e precos_da_loja mudam só o valor de preco_app (mesmas colunas):
--    o app 1.0.2 continua igual (sem o normal, ele mostra o preço comum).
--  * historico_preco_produto(cotacao): série GERAL do produto, em todas as lojas
--    em que ele apareceu (mesmo produto_busca e mesma unidade), últimos 90 dias.
--    Um ponto por dia: em cada local vale o último lançamento do dia, e o ponto é a
--    MÉDIA desses preços entre os locais. No máximo 30 pontos, em ordem de data.
--    Fica de fora: item de combo, exclusão e loja cadastrada inativa/não aprovada.
--    Devolve só (data, preco_centavos, preco_app): nunca quem enviou nem a loja.
--
-- Nada é removido. Idempotente.
-- =============================================================================

create or replace function public.buscar_cotacoes(
  p_termo   text default null,
  p_lat     double precision default null,
  p_lng     double precision default null,
  p_limite  integer default 100
)
returns table (
  id              uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  fonte           public.fonte_cotacao,
  loja_id         uuid,
  pdv_id          uuid,
  pdv_nome        text,
  loja_nome       text,
  endereco        text,
  telefone        text,
  site            text,
  latitude        double precision,
  longitude       double precision,
  distancia_km    double precision,
  created_at      timestamptz,
  data_nf         date,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  parte_de_combo  boolean,
  denuncias       integer,
  preco_normal_centavos integer,
  preco_app       boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  with termo as (
    select nullif(public.normalizar(p_termo), '') as t
  ),
  palavras as (
    select array_remove(string_to_array(t, ' '), '') as ps from termo
  ),
  -- Preço oficial pausado (pelo PDV ou acima do limite do plano) não aparece.
  ocultas as materialized (
    select o.id from public._cotacoes_ocultas() o
  ),
  validas as (
    -- Colunas listadas uma a uma: quem busca não pode ler `enviado_por`.
    select c.id, c.loja_id, c.pdv_nome_livre, c.pdv_endereco_livre, c.produto, c.produto_busca,
           c.preco_centavos, c.validade, c.obs, c.fonte, c.chave_acesso_nf, c.created_at, c.updated_at, c.data_nf,
           c.unidade, c.a_partir_de, c.parte_de_combo, c.preco_normal_centavos, c.preco_app
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs pv on pv.id = l.pdv_id
    cross join termo
    cross join palavras
    -- Loja cadastrada: só aparece se ativa e com o PDV aprovado (suspenso some da busca).
    -- c.loja_id (e não l.id): com a regra de leitura nova, loja de cadastro não aprovado
    -- nem aparece no join; o preço ligado a ela também não pode aparecer.
    where (c.loja_id is null or (l.ativa and pv.status = 'aprovado'))
      and c.id not in (select o.id from ocultas o)
      and c.validade >= public.hoje()
      and (
        termo.t is null
        or not exists (
          select 1 from unnest(palavras.ps) w
          where strpos(c.produto_busca, w) = 0
        )
      )
  ),
  recentes as (
    select distinct on (public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
                        v.produto_busca)
           v.id, v.loja_id, v.pdv_endereco_livre, v.pdv_nome_livre, v.produto, v.preco_centavos, v.validade,
           v.obs, v.fonte, v.chave_acesso_nf, v.created_at, v.data_nf, v.unidade, v.a_partir_de, v.parte_de_combo,
           v.preco_normal_centavos, v.preco_app
    from validas v
    order by public.local_cotacao(v.loja_id, v.chave_acesso_nf, v.pdv_nome_livre, v.pdv_endereco_livre),
             v.produto_busca,
             public.dia_cotacao(v.data_nf, v.updated_at) desc,
             (v.fonte in ('pdv_manual', 'pdv_excel')) desc,
             v.created_at desc,
             -- Desempate: notas da mesma loja no mesmo dia, a de número maior (a mais recente).
             v.chave_acesso_nf desc nulls last
  )
  select c.id,
         c.produto,
         c.preco_centavos,
         c.validade,
         c.obs,
         c.fonte,
         c.loja_id,
         p.id,
         coalesce(p.nome_fantasia, n.nome, c.pdv_nome_livre),
         l.nome,
         -- Loja cadastrada: endereço do cadastro. Senão: o endereço lido da nota.
         case when l.id is not null
              then concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf)
              else nullif(btrim(c.pdv_endereco_livre), '')
         end,
         coalesce(nullif(btrim(l.whatsapp), ''), l.telefone),
         p.site,
         l.latitude,
         l.longitude,
         public.distancia_km(p_lat, p_lng, l.latitude, l.longitude),
         c.created_at,
         c.data_nf,
         c.unidade,
         c.a_partir_de,
         c.parte_de_combo,
         public._total_denuncias(c.id),
         -- Preço no app/clube da loja: só em encarte e preço oficial; NF nunca tem. O normal é opcional (1.0.3).
         case when c.preco_app and c.fonte <> 'usuario_nf' then c.preco_normal_centavos end,
         c.preco_app and c.fonte <> 'usuario_nf'
  from recentes c
  left join public.lojas l on l.id = c.loja_id
  left join public.pdvs p on p.id = l.pdv_id
  left join public.nomes_pdv n on c.loja_id is null and n.cnpj = substring(c.chave_acesso_nf from 7 for 14)
  cross join termo
  order by
    case when termo.t is null then c.created_at end desc,
    c.preco_centavos asc
  limit least(greatest(coalesce(p_limite, 100), 1), 500)
$$;

create or replace function public.precos_da_loja(p_loja_id uuid, p_termo text default null)
returns table (
  id                     uuid,
  produto                text,
  preco_centavos         integer,
  validade               date,
  obs                    text,
  unidade                public.unidade_medida,
  a_partir_de            boolean,
  atualizado_em          timestamptz,
  preco_normal_centavos  integer,
  preco_app              boolean
)
language sql
stable
security invoker
set search_path = ''
as $$
  with loja as (
    select l.id, l.pdv_id
    from public.lojas l
    join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and l.ativa and p.status = 'aprovado' and p.tipo = 'loja'
  ),
  palavras as (
    select array_remove(string_to_array(coalesce(public.normalizar(p_termo), ''), ' '), '') as ps
  )
  select c.id, c.produto, c.preco_centavos, c.validade, c.obs, c.unidade, c.a_partir_de, c.updated_at,
         case when c.preco_app then c.preco_normal_centavos end,
         c.preco_app
  from public.cotacoes c
  join loja on loja.id = c.loja_id
  cross join palavras
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and c.id not in (select o.id from public._cotacoes_ocultas(loja.pdv_id) o)
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  order by c.produto_busca
  limit 3000
$$;

-- -----------------------------------------------------------------------------
-- Histórico do preço (gráfico da página do produto)
-- -----------------------------------------------------------------------------
-- Local de uma linha do histórico, na mesma ideia de local_cotacao():
-- loja cadastrada > CNPJ da nota > nome + endereço livres.
create or replace function public._local_historico(p_loja_id uuid, p_cnpj text, p_nome text, p_endereco text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_loja_id is not null then 'loja:' || p_loja_id::text
    when p_cnpj is not null then 'cnpj:' || p_cnpj
    else 'livre:' || coalesce(public.normalizar(p_nome), '') || '|' || coalesce(public.normalizar(p_endereco), '')
  end
$$;
revoke execute on function public._local_historico(uuid, text, text, text) from public, anon, authenticated;

drop function if exists public.historico_preco_produto(uuid);
create function public.historico_preco_produto(p_cotacao_id uuid)
returns table (
  data            date,
  preco_centavos  integer,
  preco_app       boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  with alvo as (
    -- O preço aberto na página: só se ele mesmo pode aparecer na busca (loja ativa e aprovada).
    select c.produto_busca, c.unidade
    from public.cotacoes c
    left join public.lojas l on l.id = c.loja_id
    left join public.pdvs p on p.id = l.pdv_id
    where c.id = p_cotacao_id
      and auth.uid() is not null
      and (c.loja_id is null or (l.ativa and p.status = 'aprovado'))
  ),
  pontos as (
    -- O mesmo produto (e a mesma unidade) em qualquer loja.
    select coalesce(h.data_nf, (h.registrado_em at time zone 'America/Sao_Paulo')::date) as dia,
           public._local_historico(h.loja_id, h.cnpj, h.pdv_nome, h.pdv_endereco) as local,
           h.preco_centavos, coalesce(h.preco_app, false) as preco_app, h.registrado_em, h.id
    from public.historico_precos h
    join alvo a on a.produto_busca = h.produto_busca
               and a.unidade = coalesce(h.unidade, 'unidade'::public.unidade_medida)
    where h.operacao in ('criado', 'alterado')
      and not coalesce(h.parte_de_combo, false)
      and (h.loja_id is null or exists (
            select 1 from public.lojas l join public.pdvs p on p.id = l.pdv_id
            where l.id = h.loja_id and l.ativa and p.status = 'aprovado'))
  ),
  por_local_dia as (
    -- Em cada local, o último lançamento do dia (quem corrige o preço 5 vezes conta 1).
    select distinct on (dia, local) dia, local, preco_centavos, preco_app
    from pontos
    where dia >= public.hoje() - 90 and dia <= public.hoje()
    order by dia, local, registrado_em desc, id desc
  ),
  por_dia as (
    -- Vários locais no mesmo dia: a média (arredondada para o centavo).
    select dia, round(avg(preco_centavos))::integer as preco_centavos, bool_or(preco_app) as preco_app
    from por_local_dia
    group by dia
  ),
  ultimos as (
    select * from por_dia order by dia desc limit 30
  )
  select dia, preco_centavos, preco_app from ultimos order by dia
$$;
revoke execute on function public.historico_preco_produto(uuid) from public, anon;
grant execute on function public.historico_preco_produto(uuid) to authenticated;

-- >>>>>>>>>> 20261103003300_rede_de_lojas.sql
-- =============================================================================
-- Rede de lojas (03/11/2026, versão 1.0.3)
--
-- Regra comercial:
--  * Cada CNPJ é UMA loja, com um único endereço (cadastro, alvará e aprovação
--    próprios). Uma empresa com várias lojas cadastra cada CNPJ separadamente,
--    na mesma conta.
--  * "Modo rede": os CNPJs da mesma conta (mesmo dono) em modo rede dividem UMA
--    tabela de preços. Lançar, alterar, pausar ou excluir vale para todas as
--    lojas da rede. Fora do modo rede, cada CNPJ tem a sua tabela.
--  * Plano por loja: cada CNPJ (loja) tem o próprio plano, também na rede.
--    Uma rede com 5 lojas paga 5 planos. A tabela é uma só, mas cada loja
--    aparece na busca só até o limite do próprio plano (ficam no ar os itens
--    atualizados mais recentemente; o resto fica pausado pelo limite naquela
--    loja, nunca apagado). Criar ou reativar item confere o limite do CNPJ
--    que está sendo usado no painel.
--  * Entrar na rede (aprovação de um CNPJ novo, reativação ou ligar o modo
--    rede): a loja recebe a tabela da rede (no mesmo produto, vale o preço da
--    rede) e os produtos que só ela tinha vão para as outras lojas da rede.
--    Sair da rede: a loja fica com uma cópia e passa a ter tabela própria.
--  * Sem regra de raiz de CNPJ: quem responde pelas empresas é o dono da conta.
--
-- Não havia empresa cadastrada; nada é removido. Idempotente.
-- =============================================================================

-- 1. Uma loja por CNPJ ---------------------------------------------------------
-- (falha se já existir CNPJ com mais de uma loja: nesse caso, separar antes)
create unique index if not exists lojas_uma_por_pdv_uidx on public.lojas (pdv_id);
-- A loja nasce no cadastro do CNPJ; o dono não cria nem apaga loja pelo app.
drop policy if exists lojas_insert on public.lojas;
drop policy if exists lojas_delete on public.lojas;
-- Modo rede só pela função (que sincroniza a tabela).
revoke update (modo_rede) on public.pdvs from authenticated;

-- 2. Quem está na rede ------------------------------------------------------------
-- Lojas que dividem a tabela com este CNPJ: as dele e, em modo rede, as dos outros
-- CNPJs aprovados da mesma conta também em modo rede. Só lojas ativas.
create or replace function public._lojas_rede(p_pdv public.pdvs)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(l.id order by p.created_at, l.created_at), '{}'::uuid[])
  from public.pdvs p
  join public.lojas l on l.pdv_id = p.id
  where l.ativa
    and (p.id = p_pdv.id or (p_pdv.modo_rede and p.modo_rede and p.dono_id = p_pdv.dono_id and p.tipo = 'loja' and p.status = 'aprovado'))
$$;
revoke execute on function public._lojas_rede(public.pdvs) from public, anon, authenticated;

-- 3. Entrar na rede: junta as tabelas ---------------------------------------------
create or replace function public._sincronizar_rede(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv     public.pdvs%rowtype;
  v_minhas  uuid[];
  v_outras  uuid[];
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not v_pdv.modo_rede or v_pdv.status <> 'aprovado' or v_pdv.tipo <> 'loja' then
    return;
  end if;
  select coalesce(array_agg(id), '{}'::uuid[]) into v_minhas from public.lojas where pdv_id = p_pdv_id and ativa;
  v_outras := array(select unnest(public._lojas_rede(v_pdv)) except select unnest(v_minhas));
  if cardinality(v_minhas) = 0 or cardinality(v_outras) = 0 then
    return;
  end if;

  -- O que só esta loja tinha vai para as outras lojas da rede.
  insert into public.cotacoes as c (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id, pausado, preco_normal_centavos, preco_app)
  select o.loja_id, r.produto, r.preco_centavos, r.validade, r.obs, r.unidade, r.a_partir_de, r.fonte, r.enviado_por, r.lote_id, r.pausado, r.preco_normal_centavos, r.preco_app
  from (
    select distinct on (x.produto_busca) x.*
    from public.cotacoes x
    where x.loja_id = any (v_minhas) and x.fonte in ('pdv_manual', 'pdv_excel') and x.validade >= public.hoje()
      and not exists (select 1 from public.cotacoes y
                      where y.loja_id = any (v_outras) and y.produto_busca = x.produto_busca
                        and y.fonte in ('pdv_manual', 'pdv_excel'))
    order by x.produto_busca, x.updated_at desc
  ) r
  cross join unnest(v_outras) as o(loja_id)
  on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel') do nothing;

  -- A tabela da rede vem para esta loja (no mesmo produto, vale o preço da rede).
  insert into public.cotacoes as c (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id, pausado, preco_normal_centavos, preco_app)
  select m.loja_id, r.produto, r.preco_centavos, r.validade, r.obs, r.unidade, r.a_partir_de, r.fonte, r.enviado_por, r.lote_id, r.pausado, r.preco_normal_centavos, r.preco_app
  from (
    select distinct on (x.produto_busca) x.*
    from public.cotacoes x
    where x.loja_id = any (v_outras) and x.fonte in ('pdv_manual', 'pdv_excel') and x.validade >= public.hoje()
    order by x.produto_busca, x.updated_at desc
  ) r
  cross join unnest(v_minhas) as m(loja_id)
  on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
  do update set
    produto = excluded.produto, preco_centavos = excluded.preco_centavos, validade = excluded.validade,
    obs = excluded.obs, unidade = excluded.unidade, a_partir_de = excluded.a_partir_de, fonte = excluded.fonte,
    enviado_por = excluded.enviado_por, lote_id = excluded.lote_id, pausado = excluded.pausado,
    preco_normal_centavos = excluded.preco_normal_centavos, preco_app = excluded.preco_app;
end;
$$;
revoke execute on function public._sincronizar_rede(uuid) from public, anon, authenticated;

-- Liga/desliga o modo rede de um CNPJ (só o dono).
create or replace function public.pdv_definir_modo_rede(p_pdv_id uuid, p_rede boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  -- Trava os CNPJs da conta (mesma ordem do pdv_salvar_precos).
  perform 1 from public.pdvs where dono_id = auth.uid() order by id for update;
  update public.pdvs set modo_rede = coalesce(p_rede, true)
   where id = p_pdv_id and dono_id = auth.uid() and tipo = 'loja';
  if not found then
    raise exception 'sem_permissao';
  end if;
  if coalesce(p_rede, true) then
    perform public._sincronizar_rede(p_pdv_id);
  end if;
end;
$$;
revoke execute on function public.pdv_definir_modo_rede(uuid, boolean) from public, anon;
grant execute on function public.pdv_definir_modo_rede(uuid, boolean) to authenticated;

-- 4. Tabela, limite e pausas passam a olhar a rede -----------------------------------
create or replace function public._itens_ativos(p_pdv public.pdvs, p_carteira uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(distinct c.produto_busca)::integer
  from public.cotacoes c
  where c.loja_id = any (public._lojas_rede(p_pdv))
    and c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and not c.pausado
    and (p_carteira is null or c.loja_id = p_carteira)
$$;

-- Itens fora do ar: pausados pelo PDV ou acima do limite do plano DA LOJA (cada CNPJ
-- é uma loja e tem o próprio plano, também na rede). Com uma loja por CNPJ, a carteira
-- é sempre a loja.
create or replace function public._cotacoes_ocultas(p_pdv_id uuid default null)
returns table (id uuid, motivo text)
language sql
stable
security definer
set search_path = ''
as $$
  with lim as (
    select p.id as pdv_id, e.limite
    from public.pdvs p
    cross join lateral public._limite_efetivo(p) e
    where p_pdv_id is null or p.id = p_pdv_id
  ),
  itens as (
    select c.id, c.produto_busca, c.updated_at, c.pausado, lim.limite, c.loja_id as carteira
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    join lim on lim.pdv_id = l.pdv_id
    where c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()
  ),
  produtos as (
    select carteira, produto_busca, bool_or(pausado) as pausado, max(updated_at) as atual, min(limite) as limite
    from itens
    group by carteira, produto_busca
  ),
  ordem as (
    select carteira, produto_busca, pausado, limite,
           row_number() over (partition by carteira, pausado order by atual desc, produto_busca) as n
    from produtos
  )
  select i.id, case when o.pausado then 'pdv' else 'limite' end
  from itens i
  join ordem o on o.carteira = i.carteira and o.produto_busca = i.produto_busca
  where o.pausado or o.n > o.limite
$$;

create or replace function public.status_catalogo(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  plano               text,     -- plano contratado (gratis, essencial, loja, mercado)
  plano_nome          text,
  limite_plano        integer,
  plano_ate           date,
  teste_ate           date,
  plano_efetivo       text,     -- o que vale hoje
  plano_efetivo_nome  text,
  limite              integer,
  origem              text,     -- 'pago' | 'teste' | 'gratis'
  em_tolerancia       boolean,
  fim                 date,
  tolerancia_ate      date,
  itens_ativos        integer,  -- não pausados pelo PDV e na validade (contam no limite)
  disponiveis         integer,
  itens_publicados    integer,  -- os que aparecem na busca
  pausados_limite     integer,  -- acima do limite (pausados automaticamente)
  pausados_pdv        integer,  -- pausados pelo próprio PDV
  limite_gratis       integer,
  dias_tolerancia     integer,
  aviso_dias          integer,
  whatsapp_contato    text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_ativos    integer;
  v_pausados  integer;
  v_lim       record;
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not (v_pdv.dono_id = auth.uid() or public.is_admin()) then
    raise exception 'sem_permissao';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  select count(distinct c.produto_busca)::integer into v_pausados
  from public.cotacoes c
  where c.loja_id = any (public._lojas_rede(v_pdv)) and c.fonte in ('pdv_manual', 'pdv_excel') and c.validade >= public.hoje()
    and c.pausado and (v_carteira is null or c.loja_id = v_carteira);
  select * into v_lim from public._limite_efetivo(v_pdv);
  return query
    select v_pdv.plano, pc.nome, pc.limite_itens, v_pdv.plano_ate, v_pdv.teste_ate,
           v_lim.plano, v_lim.plano_nome, v_lim.limite, v_lim.origem, v_lim.em_tolerancia,
           v_lim.fim, v_lim.tolerancia_ate,
           v_ativos, greatest(v_lim.limite - v_ativos, 0), least(v_ativos, v_lim.limite),
           greatest(v_ativos - v_lim.limite, 0), v_pausados,
           (select g.limite_itens from public.planos g where g.codigo = 'gratis'),
           greatest((public.config_app('dias_tolerancia', '7'))::text::integer, 0),
           (public.config_app('aviso_plano_dias', '7'))::text::integer,
           public.config_app('whatsapp_contato', '"5524988029067"') #>> '{}'
    from public.planos pc
    where pc.codigo = v_pdv.plano;
end;
$$;

create or replace function public.pdv_salvar_precos(
  p_pdv_id   uuid,
  p_loja_id  uuid,
  p_itens    jsonb,
  p_fonte    public.fonte_cotacao default 'pdv_manual',
  p_simular  boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv          public.pdvs%rowtype;
  v_lojas        uuid[];
  v_hoje         date := public.hoje();
  v_lote         uuid := gen_random_uuid();
  v_invalidos    jsonb;
  v_carteira     uuid;
  v_lim          record;
  v_efetivo      text;
  v_plano_nome   text;
  v_limite       integer;
  v_ativos       integer;
  v_disponiveis  integer;
  v_resumo       record;
  v_fora         jsonb;
  v_n_fora       integer;
begin
  if auth.uid() is null then
    raise exception 'nao_autenticado';
  end if;
  if p_fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'fonte_invalida';
  end if;
  if p_itens is null or jsonb_typeof(p_itens) <> 'array' or jsonb_array_length(p_itens) = 0 then
    raise exception 'itens_vazios';
  end if;
  if jsonb_array_length(p_itens) > 5000 then
    raise exception 'itens_demais';
  end if;

  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or v_pdv.dono_id <> auth.uid() then
    raise exception 'sem_permissao';
  end if;
  -- Trava todos os CNPJs da conta (a rede): duas importações ao mesmo tempo não furam o limite.
  perform 1 from public.pdvs where dono_id = v_pdv.dono_id order by id for update;
  select * into v_pdv from public.pdvs where id = p_pdv_id;

  if v_pdv.modo_rede then
    -- Modo rede: todas as lojas dos CNPJs da conta que estão na rede.
    v_lojas := public._lojas_rede(v_pdv);
  else
    select array_agg(id) into v_lojas
    from public.lojas where id = p_loja_id and pdv_id = p_pdv_id and ativa;
  end if;
  if coalesce(cardinality(v_lojas), 0) = 0 then
    raise exception 'loja_invalida';
  end if;
  v_carteira := public._carteira_cota(v_pdv, p_loja_id);

  if to_regclass('pg_temp._itens') is not null then
    drop table pg_temp._itens;
  end if;
  create temp table _itens (
    ord bigint, produto text, norm text, preco integer, validade date, obs text,
    unidade text, a_partir_de boolean, tipo public.tipo_operacao, entra boolean default true
  ) on commit drop;

  insert into _itens (ord, produto, norm, preco, validade, obs, unidade, a_partir_de)
  select e.ord,
         btrim(e.item ->> 'produto'),
         public.normalizar(e.item ->> 'produto'),
         (e.item ->> 'preco_centavos')::integer,
         coalesce((e.item ->> 'validade')::date, v_hoje + public.validade_maxima_dias()),
         nullif(btrim(e.item ->> 'obs'), ''),
         coalesce(nullif(btrim(e.item ->> 'unidade'), ''), 'unidade'),
         coalesce((e.item ->> 'a_partir_de')::boolean, false)
  from jsonb_array_elements(p_itens) with ordinality as e(item, ord);

  -- Validação: devolve TODAS as linhas com problema de uma vez (útil p/ planilha).
  select jsonb_agg(jsonb_build_object('linha', ord, 'erro', erro) order by ord) into v_invalidos
  from (
    select ord,
      case
        when produto is null or norm = '' then 'produto_vazio'
        when length(produto) > 200 then 'produto_longo'
        when preco is null or preco <= 0 then 'preco_invalido'
        when preco >= 100000000 then 'preco_invalido'
        when validade < v_hoje then 'validade_passada'
        when validade > v_hoje + public.validade_maxima_dias() then 'validade_maior_que_30_dias'
        when length(obs) > 140 then 'obs_longa'
        when unidade not in (select unnest(enum_range(null::public.unidade_medida))::text) then 'unidade_invalida'
        when count(*) over (partition by norm) > 1 then 'produto_duplicado'
      end as erro
    from _itens
  ) v
  where erro is not null;
  if v_invalidos is not null then
    raise exception 'itens_invalidos' using detail = v_invalidos::text;
  end if;

  -- Classifica contra o que já existe nas lojas-alvo (o maior preço entre elas).
  update _itens i
     set tipo = case
           when atual.existe is null then 'criar_item'
           when i.preco > atual.preco then 'aumentar_preco'
           when i.preco < atual.preco then 'diminuir_preco'
           else 'editar_dados'
         end::public.tipo_operacao
  from (
    select i2.ord, max(c.preco_centavos) as preco, bool_or(true) as existe
    from _itens i2
    left join public.cotacoes c
      on c.loja_id = any (v_lojas) and c.produto_busca = i2.norm and c.fonte in ('pdv_manual', 'pdv_excel')
    where c.id is not null
    group by i2.ord
  ) atual
  where atual.ord = i.ord;
  update _itens set tipo = 'criar_item' where tipo is null;

  -- Limite efetivo (plano pago, teste grátis ou grátis, com a tolerância): só os itens
  -- NOVOS disputam o espaço disponível, na ordem da planilha. Itens pausados não contam.
  select * into v_lim from public._limite_efetivo(v_pdv);
  v_efetivo := v_lim.plano;
  v_limite := v_lim.limite;
  v_plano_nome := v_lim.plano_nome;
  v_ativos := public._itens_ativos(v_pdv, v_carteira);
  v_disponiveis := greatest(coalesce(v_limite, 0) - v_ativos, 0);

  update _itens i set entra = false
  from (
    select ord, row_number() over (order by ord) as n from _itens where tipo = 'criar_item'
  ) novos
  where novos.ord = i.ord and novos.n > v_disponiveis;

  select coalesce(jsonb_agg(jsonb_build_object('linha', ord, 'produto', produto) order by ord), '[]'::jsonb),
         count(*)
    into v_fora, v_n_fora
  from _itens where not entra;

  if v_n_fora > 0 and p_fonte = 'pdv_manual' and not p_simular then
    raise exception 'limite_catalogo'
      using detail = jsonb_build_object('limite', v_limite, 'plano', v_plano_nome, 'itens_ativos', v_ativos)::text;
  end if;

  select count(*) filter (where tipo = 'criar_item' and entra)  as criados,
         count(*) filter (where tipo = 'aumentar_preco')        as aumentados,
         count(*) filter (where tipo = 'diminuir_preco')        as diminuidos,
         count(*) filter (where tipo = 'editar_dados')          as inalterados
  into v_resumo
  from _itens;

  if not p_simular then
    insert into public.cotacoes as c
      (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id)
    select l.loja_id, i.produto, i.preco, i.validade, i.obs, i.unidade::public.unidade_medida, i.a_partir_de,
           p_fonte, auth.uid(), v_lote
    from _itens i
    cross join unnest(v_lojas) as l(loja_id)
    where i.entra
    on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
    do update set
      produto        = excluded.produto,
      preco_centavos = excluded.preco_centavos,
      validade       = excluded.validade,
      obs            = excluded.obs,
      unidade        = excluded.unidade,
      a_partir_de    = excluded.a_partir_de,
      fonte          = excluded.fonte,
      enviado_por    = excluded.enviado_por,
      lote_id        = excluded.lote_id;

    -- Só medição (não bloqueia nada): uma linha por item gravado.
    insert into public.operacoes_log (pdv_id, loja_id, produto, tipo)
    select p_pdv_id, v_carteira, i.produto, i.tipo from _itens i where i.entra order by i.ord;
  end if;

  return jsonb_build_object(
    'simulacao', p_simular,
    'lote_id', case when p_simular then null else v_lote end,
    'criados', v_resumo.criados,
    'aumentados', v_resumo.aumentados,
    'diminuidos', v_resumo.diminuidos,
    'inalterados', v_resumo.inalterados,
    'fora_do_limite', v_n_fora,
    'itens_fora', v_fora,
    'limite', v_limite,
    'plano', v_efetivo,
    'plano_nome', v_plano_nome,
    'itens_ativos', v_ativos + v_resumo.criados,
    'disponiveis', greatest(v_disponiveis - v_resumo.criados, 0),
    -- Chaves da cota antiga (apps antigos): nada é cobrado.
    'operacoes', v_resumo.criados,
    'restantes', greatest(v_disponiveis - v_resumo.criados, 0),
    'cabe_na_cota', v_n_fora = 0,
    'pacotes_necessarios', 0
  );
end;
$$;

create or replace function public.pdv_excluir_item(p_cotacao_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot   public.cotacoes%rowtype;
  v_pdv   public.pdvs%rowtype;
  v_n     integer;
begin
  select c.* into v_cot from public.cotacoes c where c.id = p_cotacao_id;
  if not found or v_cot.fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'item_nao_encontrado';
  end if;

  select p.* into v_pdv
  from public.pdvs p join public.lojas l on l.pdv_id = p.id
  where l.id = v_cot.loja_id;
  if v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;

  delete from public.cotacoes c
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.produto_busca = v_cot.produto_busca
    and (
      (v_pdv.modo_rede and c.loja_id = any (public._lojas_rede(v_pdv)))
      or (not v_pdv.modo_rede and c.loja_id = v_cot.loja_id)
    );
  get diagnostics v_n = row_count;

  insert into public.operacoes_log (pdv_id, loja_id, produto, tipo)
  values (v_pdv.id, case when v_pdv.modo_rede then null else v_cot.loja_id end,
          v_cot.produto, 'excluir_item');

  return v_n;
end;
$$;

create or replace function public.pdv_pausar_item(p_cotacao_id uuid, p_pausar boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot       public.cotacoes%rowtype;
  v_pdv       public.pdvs%rowtype;
  v_carteira  uuid;
  v_lim       record;
begin
  select c.* into v_cot from public.cotacoes c where c.id = p_cotacao_id;
  if not found or v_cot.fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'item_nao_encontrado';
  end if;
  select p.* into v_pdv
  from public.pdvs p join public.lojas l on l.pdv_id = p.id
  where l.id = v_cot.loja_id
  for update of p;
  if v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;
  v_carteira := case when v_pdv.modo_rede then null else v_cot.loja_id end;

  if not coalesce(p_pausar, true) and v_cot.pausado and v_cot.validade >= public.hoje() then
    select * into v_lim from public._limite_efetivo(v_pdv);
    if public._itens_ativos(v_pdv, v_carteira) >= v_lim.limite then
      raise exception 'limite_catalogo'
        using detail = jsonb_build_object('limite', v_lim.limite, 'plano', v_lim.plano_nome)::text;
    end if;
  end if;

  update public.cotacoes c
     set pausado = coalesce(p_pausar, true)
   where c.fonte in ('pdv_manual', 'pdv_excel')
     and c.produto_busca = v_cot.produto_busca
     and c.pausado is distinct from coalesce(p_pausar, true)
     and (
       (v_pdv.modo_rede and c.loja_id = any (public._lojas_rede(v_pdv)))
       or (not v_pdv.modo_rede and c.loja_id = v_cot.loja_id)
     );
end;
$$;

create or replace function public.meus_precos(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  id              uuid,
  loja_id         uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  updated_at      timestamptz,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  estado          text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv  public.pdvs%rowtype;
  v_rede boolean;
begin
  select p.* into v_pdv from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  v_rede := v_pdv.modo_rede;
  return query
    with ocultas as materialized (select o.id, o.motivo from public._cotacoes_ocultas(p_pdv_id) o)
    select distinct on (c.produto_busca)
           c.id, c.loja_id, c.produto, c.preco_centavos, c.validade, c.obs, c.updated_at, c.unidade, c.a_partir_de,
           case
             when c.validade < public.hoje() then 'vencido'
             when c.pausado then 'pausado'
             when o.motivo = 'limite' then 'pausado_limite'
             else 'ativo'
           end
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    left join ocultas o on o.id = c.id
    where (l.pdv_id = p_pdv_id or (v_rede and c.loja_id = any (public._lojas_rede(v_pdv))))
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and (v_rede or p_loja_id is null or c.loja_id = p_loja_id)
    order by c.produto_busca, (l.pdv_id = p_pdv_id) desc, c.preco_centavos desc;
end;
$$;

create or replace function public.aprovar_pdv(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pdvs
     set status = 'aprovado', motivo_rejeicao = null, verificado_em = now(), verificado_por = auth.uid()
   where id = p_pdv_id and status = 'pendente';
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  -- Novo CNPJ de uma conta com rede: entra com a tabela da rede.
  perform public._sincronizar_rede(p_pdv_id);
end;
$$;

create or replace function public.admin_reativar_pdv(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_nome text;
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pdvs
     set status = 'aprovado', motivo_suspensao = null, suspenso_em = null
   where id = p_pdv_id and status = 'suspenso'
  returning nome_fantasia into v_nome;
  if v_nome is null then
    raise exception 'pdv_nao_encontrado';
  end if;
  insert into public.moderacoes (acao, pdv_id, descricao) values ('reativar_pdv', p_pdv_id, v_nome);
  perform public._sincronizar_rede(p_pdv_id);
end;
$$;

-- >>>>>>>>>> 20261109003400_leitor_encartes.sql
-- =============================================================================
-- 09/11/2026: o leitor de encartes da aba Admin foi ADIADO (ver docs/PENDENCIAS.md).
--
-- Este arquivo ficou vazio de propósito: a versão anterior chegou a ser aplicada em
-- produção, e o número da migração precisa continuar existindo para o Supabase CLI
-- (sem ele, "supabase db push" recusa por achar uma migração remota sem arquivo).
-- O que ela criou é removido pela migração seguinte (20261109003500).
-- =============================================================================
select 1;

-- >>>>>>>>>> 20261109003500_remove_leitor_encartes.sql
-- =============================================================================
-- Remove o leitor de encartes da aba Admin (adiado em 09/11/2026).
-- Desfaz o que a versão anterior da migração 20261109003400 criou em produção:
-- a tabela leituras_encarte (nunca usada: a função de leitura não foi publicada)
-- e as funções admin_lancar_encarte, admin_desfazer_lote e admin_lojas_encarte
-- (nenhum app publicado as chama). Não mexe em nenhum preço lançado. Idempotente.
-- =============================================================================
drop function if exists public.admin_lancar_encarte(text, text, jsonb);
drop function if exists public.admin_desfazer_lote(uuid);
drop function if exists public.admin_lojas_encarte();
drop table if exists public.leituras_encarte;

-- >>>>>>>>>> 20261209003600_vitrine_pdv.sql
-- =============================================================================
-- Vitrine pública do PDV (Fase 1) — 09/12/2026
--
-- Página web pública, sem login, com os dados de UM PDV: nome, endereço,
-- horário, WhatsApp, destaques (banners ativos), ofertas da semana e a tabela de
-- preços com busca. Link: tabelapp.github.io/App/loja/?<slug>.
--
--  * pdvs.slug: identificador do link (único, gerado do nome fantasia ao aprovar;
--    só o Admin muda, por admin_definir_slug).
--  * lojas.horario: texto livre opcional (ex.: "Seg a sáb, 8h às 20h"), editado
--    pelo dono em definir_horario_loja.
--  * pdvs.logo_path: logo enviada pelo PDV (pasta pública "logos/<pdv>/"); sem logo,
--    a vitrine mostra as iniciais.
--  * cotacoes.destaque_vitrine: a "estrelinha" do PDV; os itens marcados formam as
--    Ofertas da vitrine (pdv_destacar_item; em modo rede vale para todas as lojas).
--  * Banners na vitrine: aparecem os ativos E os esgotados (sem créditos o banner
--    continua na vitrine). Cada exibição na vitrine desconta 1 visualização enquanto
--    houver crédito, no máximo 60 por hora por banner (o visitante não tem login e
--    nada pessoal é gravado, então o limite impede "queimar" os créditos de alguém).
--  * Acesso público SÓ por 3 funções (vitrine_loja, vitrine_destaques,
--    vitrine_precos), que devolvem apenas campos públicos de PDV aprovado, do tipo
--    loja, com loja ativa. Nenhuma tabela é aberta para a chave anônima e nenhuma
--    política (RLS) de tabela muda. Nunca saem: CNPJ, razão social, dono,
--    alvará, plano, dados da Receita, nem preços enviados por usuários (NF).
--  * Também fecha a leitura "sobrando" da chave anônima em historico_precos,
--    nomes_pdv e sugestoes_nome_pdv (hoje o RLS já devolve zero linhas; agora nem
--    a permissão existe).
--
-- Idempotente. Mexe em dados só para preencher o slug dos PDVs já aprovados.
-- =============================================================================

-- 1. Colunas novas -------------------------------------------------------------
alter table public.pdvs add column if not exists slug text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'pdvs_slug_formato') then
    alter table public.pdvs add constraint pdvs_slug_formato
      check (slug is null or (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and length(slug) between 3 and 60));
  end if;
end $$;
create unique index if not exists pdvs_slug_uidx on public.pdvs (slug);

alter table public.lojas add column if not exists horario text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'lojas_horario_tamanho') then
    alter table public.lojas add constraint lojas_horario_tamanho
      check (horario is null or length(btrim(horario)) between 1 and 200);
  end if;
end $$;
-- O dono já lê as próprias lojas pelas políticas atuais; o horário entra no que ele pode ler.
grant select (horario) on public.lojas to authenticated;

alter table public.pdvs add column if not exists logo_path text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'pdvs_logo_path_formato') then
    alter table public.pdvs add constraint pdvs_logo_path_formato
      check (logo_path is null or (logo_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$' and split_part(logo_path, '/', 1) = id::text));
  end if;
end $$;

alter table public.cotacoes add column if not exists destaque_vitrine boolean not null default false;

-- Banners vistos na vitrine, por hora (só contagem; nada de quem viu).
create table if not exists public.vitrine_visualizacoes (
  promocao_id  uuid not null references public.promocoes (id) on delete cascade,
  hora         timestamptz not null,
  vistas       integer not null default 0 check (vistas >= 0),
  primary key (promocao_id, hora)
);
alter table public.vitrine_visualizacoes enable row level security;
revoke all on public.vitrine_visualizacoes from public, anon, authenticated;

-- Pasta pública "logos": cada PDV escreve só na própria pasta (logos/<pdv_id>/...).
do $$
begin
  if to_regclass('storage.buckets') is null then
    raise notice 'schema storage ausente — pulando o bucket de logos (ambiente de teste local)';
    return;
  end if;
  insert into storage.buckets (id, name, public) values ('logos', 'logos', true) on conflict (id) do nothing;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'logos_escrita') then
    execute $p$
      create policy logos_escrita on storage.objects for all to authenticated
        using (bucket_id = 'logos'
               and public.eh_dono_pdv(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                           then ((storage.foldername(name))[1])::uuid end))
        with check (bucket_id = 'logos'
               and public.eh_dono_pdv(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                           then ((storage.foldername(name))[1])::uuid end))
    $p$;
  end if;
end $$;

-- 2. Slug ------------------------------------------------------------------------
-- "Mercado São João & Filhos" -> "mercado-sao-joao-filhos"
create or replace function public._slug_base(p_nome text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when length(b) >= 3 then b when length(b) > 0 then b || '-loja' else 'loja' end
  from (select btrim(left(btrim(regexp_replace(public.normalizar(p_nome), '[^a-z0-9]+', '-', 'g'), '-'), 50), '-') as b) x
$$;

-- Slug livre para o PDV: base, base-2, base-3...
create or replace function public._gerar_slug(p_pdv_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_base  text;
  v_slug  text;
  v_n     integer := 1;
begin
  select public._slug_base(nome_fantasia) into v_base from public.pdvs where id = p_pdv_id;
  if v_base is null then
    return null;
  end if;
  v_slug := v_base;
  while exists (select 1 from public.pdvs where slug = v_slug and id <> p_pdv_id) loop
    v_n := v_n + 1;
    v_slug := v_base || '-' || v_n;
  end loop;
  return v_slug;
end;
$$;
revoke execute on function public._slug_base(text) from public, anon, authenticated;
revoke execute on function public._gerar_slug(uuid) from public, anon, authenticated;

-- Ao aprovar (cadastro novo), o PDV ganha o slug. Mesma função de antes + 1 linha.
create or replace function public.aprovar_pdv(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  update public.pdvs
     set status = 'aprovado', motivo_rejeicao = null, verificado_em = now(), verificado_por = auth.uid()
   where id = p_pdv_id and status = 'pendente';
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  -- Link da vitrine (só na primeira aprovação; depois, só o Admin muda).
  update public.pdvs set slug = public._gerar_slug(id) where id = p_pdv_id and slug is null and tipo = 'loja';
  -- Novo CNPJ de uma conta com rede: entra com a tabela da rede.
  perform public._sincronizar_rede(p_pdv_id);
end;
$$;

-- Preenche o slug dos PDVs (loja) já aprovados. Um por vez, para não repetir.
do $$
declare r record;
begin
  for r in select id from public.pdvs where slug is null and status = 'aprovado' and tipo = 'loja' order by created_at loop
    update public.pdvs set slug = public._gerar_slug(r.id) where id = r.id;
  end loop;
end $$;

-- Admin muda o slug (ex.: nome errado ou pedido da loja). O link antigo deixa de valer.
create or replace function public.admin_definir_slug(p_pdv_id uuid, p_slug text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slug text := btrim(lower(coalesce(p_slug, '')));
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  if v_slug !~ '^[a-z0-9]+(-[a-z0-9]+)*$' or length(v_slug) not between 3 and 60 then
    raise exception 'slug_invalido';
  end if;
  if exists (select 1 from public.pdvs where slug = v_slug and id <> p_pdv_id) then
    raise exception 'slug_em_uso';
  end if;
  update public.pdvs set slug = v_slug where id = p_pdv_id;
  if not found then
    raise exception 'pdv_nao_encontrado';
  end if;
  return v_slug;
end;
$$;
revoke execute on function public.admin_definir_slug(uuid, text) from public, anon;
grant execute on function public.admin_definir_slug(uuid, text) to authenticated;

-- O dono descobre o link da própria vitrine (botão "Compartilhar minha vitrine").
create or replace function public.minha_vitrine(p_pdv_id uuid)
returns table (slug text, nome text)
language sql
stable
security definer
set search_path = ''
as $$
  select p.slug, p.nome_fantasia
  from public.pdvs p
  where p.id = p_pdv_id and p.dono_id = auth.uid() and p.status = 'aprovado' and p.tipo = 'loja' and p.slug is not null
$$;
revoke execute on function public.minha_vitrine(uuid) from public, anon;
grant execute on function public.minha_vitrine(uuid) to authenticated;

-- 3. Horário (o dono edita) ------------------------------------------------------
create or replace function public.definir_horario_loja(p_loja_id uuid, p_horario text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.lojas l join public.pdvs p on p.id = l.pdv_id
                 where l.id = p_loja_id and p.dono_id = auth.uid()) then
    raise exception 'sem_permissao';
  end if;
  update public.lojas set horario = nullif(btrim(left(coalesce(p_horario, ''), 200)), '') where id = p_loja_id;
end;
$$;
revoke execute on function public.definir_horario_loja(uuid, text) from public, anon;
grant execute on function public.definir_horario_loja(uuid, text) to authenticated;

-- "Minhas lojas" (painel do PDV) passa a trazer o horário (coluna nova no fim; apps antigos ignoram).
drop function if exists public.minhas_lojas(uuid);
create function public.minhas_lojas(p_pdv_id uuid)
returns table (
  id                  uuid,
  nome                text,
  endereco            text,   -- completo, para exibir
  logradouro          text,
  bairro              text,
  cidade              text,
  uf                  text,
  telefone            text,
  whatsapp            text,
  latitude            double precision,
  longitude           double precision,
  coordenadas_origem  text,
  horario             text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.eh_dono_pdv(p_pdv_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, l.nome, concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
           l.endereco, l.bairro, l.cidade, l.uf::text, l.telefone, l.whatsapp,
           l.latitude, l.longitude, l.coordenadas_origem, l.horario
    from public.lojas l
    where l.pdv_id = p_pdv_id and l.ativa
    order by l.created_at;
end;
$$;
revoke execute on function public.minhas_lojas(uuid) from public, anon;
grant execute on function public.minhas_lojas(uuid) to authenticated;

-- Logo (o dono envia a imagem para logos/<pdv_id>/ e grava o caminho; null tira a logo).
create or replace function public.definir_logo(p_pdv_id uuid, p_caminho text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.pdvs where id = p_pdv_id and dono_id = auth.uid()) then
    raise exception 'sem_permissao';
  end if;
  if p_caminho is not null and split_part(p_caminho, '/', 1) <> p_pdv_id::text then
    raise exception 'caminho_invalido';
  end if;
  update public.pdvs set logo_path = nullif(btrim(p_caminho), '') where id = p_pdv_id;
end;
$$;
revoke execute on function public.definir_logo(uuid, text) from public, anon;
grant execute on function public.definir_logo(uuid, text) to authenticated;

-- Estrelinha: marca/desmarca o item como oferta da vitrine (em modo rede, em todas as lojas da rede).
create or replace function public.pdv_destacar_item(p_cotacao_id uuid, p_destacar boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot public.cotacoes%rowtype;
  v_pdv public.pdvs%rowtype;
begin
  select c.* into v_cot from public.cotacoes c where c.id = p_cotacao_id;
  if not found or v_cot.fonte not in ('pdv_manual', 'pdv_excel') then
    raise exception 'item_nao_encontrado';
  end if;
  select p.* into v_pdv from public.pdvs p join public.lojas l on l.pdv_id = p.id where l.id = v_cot.loja_id;
  if v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;
  update public.cotacoes c
     set destaque_vitrine = coalesce(p_destacar, false)
   where c.fonte in ('pdv_manual', 'pdv_excel')
     and c.produto_busca = v_cot.produto_busca
     and ((v_pdv.modo_rede and c.loja_id = any (public._lojas_rede(v_pdv))) or c.loja_id = v_cot.loja_id);
end;
$$;
revoke execute on function public.pdv_destacar_item(uuid, boolean) from public, anon;
grant execute on function public.pdv_destacar_item(uuid, boolean) to authenticated;

-- A lista "Minha tabela de preços" passa a dizer se o item tem estrelinha (coluna nova no fim;
-- apps antigos ignoram).
drop function if exists public.meus_precos(uuid, uuid);
create function public.meus_precos(p_pdv_id uuid, p_loja_id uuid default null)
returns table (
  id              uuid,
  loja_id         uuid,
  produto         text,
  preco_centavos  integer,
  validade        date,
  obs             text,
  updated_at      timestamptz,
  unidade         public.unidade_medida,
  a_partir_de     boolean,
  estado          text,
  destaque        boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv  public.pdvs%rowtype;
  v_rede boolean;
begin
  select p.* into v_pdv from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  v_rede := v_pdv.modo_rede;
  return query
    with ocultas as materialized (select o.id, o.motivo from public._cotacoes_ocultas(p_pdv_id) o)
    select distinct on (c.produto_busca)
           c.id, c.loja_id, c.produto, c.preco_centavos, c.validade, c.obs, c.updated_at, c.unidade, c.a_partir_de,
           case
             when c.validade < public.hoje() then 'vencido'
             when c.pausado then 'pausado'
             when o.motivo = 'limite' then 'pausado_limite'
             else 'ativo'
           end,
           c.destaque_vitrine
    from public.cotacoes c
    join public.lojas l on l.id = c.loja_id
    left join ocultas o on o.id = c.id
    where (l.pdv_id = p_pdv_id or (v_rede and c.loja_id = any (public._lojas_rede(v_pdv))))
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and (v_rede or p_loja_id is null or c.loja_id = p_loja_id)
    order by c.produto_busca, (l.pdv_id = p_pdv_id) desc, c.preco_centavos desc;
end;
$$;
revoke execute on function public.meus_precos(uuid, uuid) from public, anon;
grant execute on function public.meus_precos(uuid, uuid) to authenticated;

-- 4. Vitrine pública (chave anônima pode executar; só campos públicos) -------------
-- Loja da vitrine: PDV aprovado, tipo loja, com loja ativa.
drop function if exists public.vitrine_loja(text);
create function public.vitrine_loja(p_slug text)
returns table (
  nome       text,
  logo_path  text,
  endereco   text,
  horario    text,
  whatsapp   text,
  site       text,
  latitude   double precision,
  longitude  double precision
)
language sql
stable
security definer
set search_path = ''
as $$
  select p.nome_fantasia, p.logo_path,
         concat_ws(', ', l.endereco, l.bairro, l.cidade || ' - ' || l.uf),
         l.horario,
         -- só números: o site monta o link do WhatsApp
         nullif(regexp_replace(coalesce(nullif(btrim(l.whatsapp), ''), l.telefone, ''), '\D', '', 'g'), ''),
         p.site, l.latitude, l.longitude
  from public.pdvs p
  join public.lojas l on l.pdv_id = p.id
  where p.slug = lower(btrim(p_slug))
    and p.status = 'aprovado' and p.tipo = 'loja' and l.ativa
  limit 1
$$;

-- Destaques: os banners do próprio PDV, ativos ou esgotados (sem crédito o banner continua
-- na vitrine). A arte já é pública no bucket "promocoes".
drop function if exists public.vitrine_destaques(text);
create function public.vitrine_destaques(p_slug text)
returns table (id uuid, titulo text, descricao text, arte_path text, link text)
language sql
stable
security definer
set search_path = ''
as $$
  select pr.id, pr.titulo, pr.descricao, pr.arte_path, pr.link
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  where p.slug = lower(btrim(p_slug))
    and p.status = 'aprovado' and p.tipo = 'loja'
    and pr.status in ('ativa', 'esgotada') and pr.excluida_em is null
  order by pr.created_at desc
  limit 6
$$;

-- Tabela de preços da loja (só preços informados pela loja; nunca os enviados por usuários).
-- Mesmas regras da busca: na validade, não pausado e dentro do limite do plano.
drop function if exists public.vitrine_precos(text, text, integer);
create function public.vitrine_precos(p_slug text, p_busca text default null, p_limite integer default 300)
returns table (
  produto                text,
  preco_centavos         integer,
  preco_normal_centavos  integer,
  preco_app              boolean,
  unidade                public.unidade_medida,
  a_partir_de            boolean,
  validade               date,
  obs                    text,
  atualizado_em          timestamptz,
  destaque               boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  with loja as (
    select l.id, l.pdv_id
    from public.pdvs p
    join public.lojas l on l.pdv_id = p.id
    where p.slug = lower(btrim(p_slug))
      and p.status = 'aprovado' and p.tipo = 'loja' and l.ativa
    limit 1
  ),
  palavras as (
    select array_remove(string_to_array(coalesce(public.normalizar(left(p_busca, 60)), ''), ' '), '') as ps
  )
  select c.produto, c.preco_centavos,
         case when c.preco_app and c.preco_normal_centavos > c.preco_centavos then c.preco_normal_centavos end,
         c.preco_app, c.unidade, c.a_partir_de, c.validade, c.obs, c.updated_at, c.destaque_vitrine
  from public.cotacoes c
  join loja on loja.id = c.loja_id
  cross join palavras
  where c.fonte in ('pdv_manual', 'pdv_excel')
    and c.validade >= public.hoje()
    and not c.pausado
    and c.id not in (select o.id from public._cotacoes_ocultas(loja.pdv_id) o)
    and not exists (select 1 from unnest(palavras.ps) w where strpos(c.produto_busca, w) = 0)
  order by c.produto_busca
  limit least(greatest(coalesce(p_limite, 300), 1), 500)
$$;

-- Exibição dos banners na vitrine: desconta 1 visualização de cada banner com crédito,
-- no máximo 60 por hora por banner. Sem crédito, não desconta (e o banner segue na vitrine).
create or replace function public.vitrine_registrar_visualizacao(p_slug text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hora timestamptz := date_trunc('hour', now());
  r record;
begin
  for r in
    select pr.id from public.promocoes pr join public.pdvs p on p.id = pr.pdv_id
    where p.slug = lower(btrim(p_slug)) and p.status = 'aprovado' and p.tipo = 'loja'
      and pr.status = 'ativa' and pr.excluida_em is null and pr.visualizacoes_exibidas < pr.visualizacoes_contratadas
  loop
    insert into public.vitrine_visualizacoes as v (promocao_id, hora, vistas) values (r.id, v_hora, 1)
    on conflict (promocao_id, hora) do update set vistas = v.vistas + 1 where v.vistas < 60;
    if found then
      update public.promocoes
         set visualizacoes_exibidas = visualizacoes_exibidas + 1,
             status = case when visualizacoes_exibidas + 1 >= visualizacoes_contratadas
                           then 'esgotada'::public.status_promocao else status end
       where id = r.id and status = 'ativa' and visualizacoes_exibidas < visualizacoes_contratadas;
    end if;
  end loop;
  -- Limpeza: contagens com mais de 2 dias não servem mais.
  delete from public.vitrine_visualizacoes where hora < now() - interval '2 days';
end;
$$;

revoke execute on function public.vitrine_loja(text) from public;
revoke execute on function public.vitrine_destaques(text) from public;
revoke execute on function public.vitrine_precos(text, text, integer) from public;
revoke execute on function public.vitrine_registrar_visualizacao(text) from public;
grant execute on function public.vitrine_registrar_visualizacao(text) to anon, authenticated;
grant execute on function public.vitrine_loja(text) to anon, authenticated;
grant execute on function public.vitrine_destaques(text) to anon, authenticated;
grant execute on function public.vitrine_precos(text, text, integer) to anon, authenticated;

-- Rede: ao entrar na rede, a loja também recebe as estrelinhas (mesma função de antes + a coluna nova).
create or replace function public._sincronizar_rede(p_pdv_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv     public.pdvs%rowtype;
  v_minhas  uuid[];
  v_outras  uuid[];
begin
  select * into v_pdv from public.pdvs where id = p_pdv_id;
  if not found or not v_pdv.modo_rede or v_pdv.status <> 'aprovado' or v_pdv.tipo <> 'loja' then
    return;
  end if;
  select coalesce(array_agg(id), '{}'::uuid[]) into v_minhas from public.lojas where pdv_id = p_pdv_id and ativa;
  v_outras := array(select unnest(public._lojas_rede(v_pdv)) except select unnest(v_minhas));
  if cardinality(v_minhas) = 0 or cardinality(v_outras) = 0 then
    return;
  end if;

  -- O que só esta loja tinha vai para as outras lojas da rede.
  insert into public.cotacoes as c (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id, pausado, preco_normal_centavos, preco_app, destaque_vitrine)
  select o.loja_id, r.produto, r.preco_centavos, r.validade, r.obs, r.unidade, r.a_partir_de, r.fonte, r.enviado_por, r.lote_id, r.pausado, r.preco_normal_centavos, r.preco_app, r.destaque_vitrine
  from (
    select distinct on (x.produto_busca) x.*
    from public.cotacoes x
    where x.loja_id = any (v_minhas) and x.fonte in ('pdv_manual', 'pdv_excel') and x.validade >= public.hoje()
      and not exists (select 1 from public.cotacoes y
                      where y.loja_id = any (v_outras) and y.produto_busca = x.produto_busca
                        and y.fonte in ('pdv_manual', 'pdv_excel'))
    order by x.produto_busca, x.updated_at desc
  ) r
  cross join unnest(v_outras) as o(loja_id)
  on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel') do nothing;

  -- A tabela da rede vem para esta loja (no mesmo produto, vale o preço da rede).
  insert into public.cotacoes as c (loja_id, produto, preco_centavos, validade, obs, unidade, a_partir_de, fonte, enviado_por, lote_id, pausado, preco_normal_centavos, preco_app, destaque_vitrine)
  select m.loja_id, r.produto, r.preco_centavos, r.validade, r.obs, r.unidade, r.a_partir_de, r.fonte, r.enviado_por, r.lote_id, r.pausado, r.preco_normal_centavos, r.preco_app, r.destaque_vitrine
  from (
    select distinct on (x.produto_busca) x.*
    from public.cotacoes x
    where x.loja_id = any (v_outras) and x.fonte in ('pdv_manual', 'pdv_excel') and x.validade >= public.hoje()
    order by x.produto_busca, x.updated_at desc
  ) r
  cross join unnest(v_minhas) as m(loja_id)
  on conflict (loja_id, produto_busca) where fonte in ('pdv_manual', 'pdv_excel')
  do update set
    produto = excluded.produto, preco_centavos = excluded.preco_centavos, validade = excluded.validade,
    obs = excluded.obs, unidade = excluded.unidade, a_partir_de = excluded.a_partir_de, fonte = excluded.fonte,
    enviado_por = excluded.enviado_por, lote_id = excluded.lote_id, pausado = excluded.pausado,
    preco_normal_centavos = excluded.preco_normal_centavos, preco_app = excluded.preco_app,
    destaque_vitrine = excluded.destaque_vitrine;
end;
$$;

-- 5. Fecha leituras "sobrando" da chave anônima (o RLS já devolvia zero linhas) ------
revoke select on public.historico_precos from anon;
revoke select on public.nomes_pdv from anon;
revoke select on public.sugestoes_nome_pdv from anon;

-- >>>>>>>>>> 20261210003700_pedido_whatsapp.sql
-- Fase 2 da vitrine (versão 1.0.6): lista e pré-venda pelo WhatsApp.
--
-- O cliente monta a lista na vitrine (site ou app) e o próprio WhatsApp dele abre com a
-- mensagem pronta para a loja. NADA do pedido é gravado: a lista fica só no aparelho do
-- cliente. Este arquivo só cria o INTERRUPTOR de plano e a função que responde "liberado?".
--
-- Interruptor (configuracao_app, chave 'pedido_whatsapp'):
--   "todos" -> liberado para todos os PDVs (valor inicial)
--   "pagos" -> só para PDV com plano efetivo diferente de "gratis"
--              (o período de parceiro fundador conta como plano pago)
--   "nenhum" -> desligado para todos
-- Para mudar (uma linha, sem nova versão do app):
--   update public.configuracao_app set valor = '"pagos"' where chave = 'pedido_whatsapp';
--
-- Não muda nenhuma função existente (o app 1.0.5 continua igual), não cria tabela e não
-- abre nenhuma tabela para a chave anônima.

insert into public.configuracao_app (chave, valor, descricao) values
  ('pedido_whatsapp', '"todos"',
   'Lista e pré-venda pelo WhatsApp na vitrine: "todos", "pagos" (plano efetivo diferente de grátis) ou "nenhum".')
on conflict (chave) do nothing;

-- Regra única: o pedido está liberado para este PDV?
create or replace function public._pedido_liberado(p_pdv public.pdvs)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case coalesce((select valor #>> '{}' from public.configuracao_app where chave = 'pedido_whatsapp'), 'todos')
           when 'todos' then true
           when 'pagos' then coalesce(public._plano_efetivo(p_pdv) <> 'gratis', false)
           else false
         end
$$;
revoke execute on function public._pedido_liberado(public.pdvs) from public, anon, authenticated;

-- Para o site: pelo link da vitrine (mesmas condições de vitrine_loja).
create or replace function public.vitrine_pedido_liberado(p_slug text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select public._pedido_liberado(p)
    from public.pdvs p
    where p.slug = lower(btrim(p_slug))
      and p.status = 'aprovado' and p.tipo = 'loja'
      and exists (select 1 from public.lojas l where l.pdv_id = p.id and l.ativa)
    limit 1
  ), false)
$$;

-- Para o app: pela loja aberta na tela da loja (mesmas condições de pagina_loja).
create or replace function public.pedido_liberado(p_loja_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select public._pedido_liberado(p)
    from public.lojas l
    join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and l.ativa
      and p.status = 'aprovado' and p.tipo = 'loja'
    limit 1
  ), false)
$$;

revoke execute on function public.vitrine_pedido_liberado(text), public.pedido_liberado(uuid) from public;
grant execute on function public.vitrine_pedido_liberado(text), public.pedido_liberado(uuid) to anon, authenticated;

-- >>>>>>>>>> 20261210003800_logomarca.sql
-- Logomarca do PDV (versão 1.0.6): o dono vê a logomarca atual no app.
--
-- 1. minha_logomarca(pdv): caminho da logomarca atual (pasta pública "logos"), só para o dono
--    do PDV. O app baixa a imagem pelo endereço público e mostra no painel.
-- 2. Limites da pasta "logos" registrados aqui (já estavam assim no painel do Supabase):
--    até 1 MB, só PNG, JPEG ou WEBP.
--
-- A troca apaga a logomarca anterior: quem apaga é o app, pela API de arquivos do Supabase
-- (a regra "logos_escrita" já deixa o dono mexer só na própria pasta). Nenhuma função existente
-- muda (o app 1.0.5 continua igual) e nada é aberto para a chave anônima.

create or replace function public.minha_logomarca(p_pdv_id uuid)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select p.logo_path
  from public.pdvs p
  where p.id = p_pdv_id and p.dono_id = auth.uid()
$$;
revoke execute on function public.minha_logomarca(uuid) from public, anon;
grant execute on function public.minha_logomarca(uuid) to authenticated;

do $$
begin
  if to_regclass('storage.buckets') is null then
    raise notice 'schema storage ausente — pulando os limites da pasta logos (ambiente de teste local)';
    return;
  end if;
  update storage.buckets
     set file_size_limit = 1048576,
         allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp']
   where id = 'logos';
end $$;

-- >>>>>>>>>> 20261210003900_pedido_opcional.sql
-- Pré-venda pelo WhatsApp OPCIONAL por PDV (versão 1.0.6).
--
-- A lista de compras só aparece na vitrine (site e app) quando, ao mesmo tempo:
--   1. o PDV ligou "Receber pedidos pelo WhatsApp" (pdvs.aceita_pedido_whatsapp, padrão FALSO);
--   2. o interruptor geral configuracao_app 'pedido_whatsapp' permite ("todos", ou "pagos" com
--      plano pago; "nenhum" desliga para todos);
--   3. a loja do link tem WhatsApp válido.
-- WhatsApp válido = a MESMA regra do app para o link wa.me (core/PedidoWhatsApp.numero): só os
-- dígitos do campo WhatsApp da loja, de 10 a 13 dígitos (10-11 ganham o 55 do Brasil). Telefone
-- fixo (campo telefone) não conta.
--
-- vitrine_pedido_liberado e pedido_liberado mantêm assinatura e retorno (o app 1.0.5 não as usa).
-- Nada novo é aberto para a chave anônima. Ao rodar, a lista some das vitrines até cada PDV ligar.

alter table public.pdvs add column if not exists aceita_pedido_whatsapp boolean not null default false;

-- Mesma regra do app (PedidoWhatsApp.numero): 10 a 13 dígitos.
create or replace function public._whatsapp_valido(p_numero text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select length(regexp_replace(coalesce(p_numero, ''), '\D', '', 'g')) between 10 and 13
$$;
revoke execute on function public._whatsapp_valido(text) from public, anon, authenticated;

-- O PDV tem alguma loja ativa com WhatsApp válido?
create or replace function public._pdv_tem_whatsapp(p_pdv_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.lojas l
                 where l.pdv_id = p_pdv_id and l.ativa and public._whatsapp_valido(l.whatsapp))
$$;
revoke execute on function public._pdv_tem_whatsapp(uuid) from public, anon, authenticated;

-- Dono liga ou desliga. Ligar exige WhatsApp válido; desligar funciona sempre.
create or replace function public.definir_pedido_whatsapp(p_pdv_id uuid, p_ligar boolean)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.pdvs where id = p_pdv_id and dono_id = auth.uid()) then
    raise exception 'sem_permissao';
  end if;
  if coalesce(p_ligar, false) and not public._pdv_tem_whatsapp(p_pdv_id) then
    raise exception 'sem_whatsapp';
  end if;
  update public.pdvs set aceita_pedido_whatsapp = coalesce(p_ligar, false) where id = p_pdv_id;
  return coalesce(p_ligar, false);
end;
$$;
revoke execute on function public.definir_pedido_whatsapp(uuid, boolean) from public, anon;
grant execute on function public.definir_pedido_whatsapp(uuid, boolean) to authenticated;

-- Situação para o painel do dono: opção ligada? tem WhatsApp válido? o plano permite (interruptor geral)?
create or replace function public.minha_opcao_pedido(p_pdv_id uuid)
returns table (ligada boolean, tem_whatsapp boolean, plano_permite boolean)
language sql
stable
security definer
set search_path = ''
as $$
  select p.aceita_pedido_whatsapp, public._pdv_tem_whatsapp(p.id), public._pedido_liberado(p)
  from public.pdvs p
  where p.id = p_pdv_id and p.dono_id = auth.uid()
$$;
revoke execute on function public.minha_opcao_pedido(uuid) from public, anon;
grant execute on function public.minha_opcao_pedido(uuid) to authenticated;

-- Site: pelo link da vitrine (mesmas condições de vitrine_loja) + opção do PDV + WhatsApp da loja.
create or replace function public.vitrine_pedido_liberado(p_slug text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select public._pedido_liberado(p) and public._whatsapp_valido(l.whatsapp)
    from public.pdvs p
    join public.lojas l on l.pdv_id = p.id
    where p.slug = lower(btrim(p_slug))
      and p.status = 'aprovado' and p.tipo = 'loja' and l.ativa
    -- a mesma loja que vitrine_loja mostra (mesmo filtro e limit 1): o número avaliado é o do link
    limit 1
  ) and (select aceita_pedido_whatsapp from public.pdvs where slug = lower(btrim(p_slug))), false)
$$;

-- App: pela loja aberta (mesmas condições de pagina_loja) + opção do PDV + WhatsApp da loja.
create or replace function public.pedido_liberado(p_loja_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select public._pedido_liberado(p) and public._whatsapp_valido(l.whatsapp)
    from public.lojas l
    join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and l.ativa
      and p.status = 'aprovado' and p.tipo = 'loja'
      and p.aceita_pedido_whatsapp
    limit 1
  ), false)
$$;

-- Admin: quais PDVs ligaram a opção.
create or replace function public.admin_pdvs_pedido_whatsapp()
returns table (id uuid, nome_fantasia text, tem_whatsapp boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'sem_permissao';
  end if;
  return query
    select p.id, p.nome_fantasia, public._pdv_tem_whatsapp(p.id)
    from public.pdvs p
    where p.aceita_pedido_whatsapp
    order by p.nome_fantasia;
end;
$$;
revoke execute on function public.admin_pdvs_pedido_whatsapp() from public, anon;
grant execute on function public.admin_pdvs_pedido_whatsapp() to authenticated;
