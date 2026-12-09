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

-- 4. Vitrine pública (chave anônima pode executar; só campos públicos) -------------
-- Loja da vitrine: PDV aprovado, tipo loja, com loja ativa.
create or replace function public.vitrine_loja(p_slug text)
returns table (
  nome       text,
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
  select p.nome_fantasia,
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

-- Destaques: os banners ativos do próprio PDV (a arte já é pública no bucket "promocoes").
-- Na vitrine não contam visualização (o pacote pago é da busca do app).
create or replace function public.vitrine_destaques(p_slug text)
returns table (titulo text, descricao text, arte_path text, link text)
language sql
stable
security definer
set search_path = ''
as $$
  select pr.titulo, pr.descricao, pr.arte_path, pr.link
  from public.promocoes pr
  join public.pdvs p on p.id = pr.pdv_id
  where p.slug = lower(btrim(p_slug))
    and p.status = 'aprovado' and p.tipo = 'loja'
    and pr.status = 'ativa' and pr.excluida_em is null
  order by pr.created_at desc
  limit 6
$$;

-- Tabela de preços da loja (só preços informados pela loja; nunca os enviados por usuários).
-- Mesmas regras da busca: na validade, não pausado e dentro do limite do plano.
create or replace function public.vitrine_precos(p_slug text, p_busca text default null, p_limite integer default 300)
returns table (
  produto                text,
  preco_centavos         integer,
  preco_normal_centavos  integer,
  preco_app              boolean,
  unidade                public.unidade_medida,
  a_partir_de            boolean,
  validade               date,
  obs                    text,
  atualizado_em          timestamptz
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
         c.preco_app, c.unidade, c.a_partir_de, c.validade, c.obs, c.updated_at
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

revoke execute on function public.vitrine_loja(text) from public;
revoke execute on function public.vitrine_destaques(text) from public;
revoke execute on function public.vitrine_precos(text, text, integer) from public;
grant execute on function public.vitrine_loja(text) to anon, authenticated;
grant execute on function public.vitrine_destaques(text) to anon, authenticated;
grant execute on function public.vitrine_precos(text, text, integer) to anon, authenticated;

-- 5. Fecha leituras "sobrando" da chave anônima (o RLS já devolvia zero linhas) ------
revoke select on public.historico_precos from anon;
revoke select on public.nomes_pdv from anon;
revoke select on public.sugestoes_nome_pdv from anon;
