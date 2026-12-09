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
