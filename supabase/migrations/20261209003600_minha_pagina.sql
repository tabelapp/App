-- =============================================================================
-- Página da loja, etapa 1: "Minha página" no painel do PDV (09/12/2026)
--
--  * lojas: logomarca, capa (imagem 3:1, frase de até 60 caracteres e cor de
--    fundo) e slug (endereço da página: nome + bairro, ex. mercado-boa-vista-centro).
--    O slug é gerado pelo banco e não muda depois (link compartilhado não quebra).
--  * cotacoes.destaque: "Ofertas em destaque", até limite_destaques() (6) por loja.
--    Pausar tira o item dos destaques; vencido ou acima do limite do plano não
--    conta nem aparece (volta sozinho se o item voltar ao ar, até o limite).
--    No modo rede o destaque vale para a tabela da rede, como pausar.
--  * Bucket público "lojas": imagens na pasta da própria loja ({loja_id}/...).
--
-- Nenhuma função existente muda de assinatura nem de retorno (o app publicado
-- continua igual). Tudo novo: pdv_salvar_pagina, minha_pagina, pdv_destacar_item,
-- meus_destaques. Nada é apagado. Idempotente.
-- =============================================================================

-- 1. Colunas da página ------------------------------------------------------------
alter table public.lojas add column if not exists logo_path  text;
alter table public.lojas add column if not exists capa_path  text;
alter table public.lojas add column if not exists capa_texto text;
alter table public.lojas add column if not exists capa_cor   text not null default 'amarelo';
alter table public.lojas add column if not exists slug       text;

alter table public.lojas drop constraint if exists lojas_capa_texto_tam;
alter table public.lojas add constraint lojas_capa_texto_tam
  check (capa_texto is null or char_length(capa_texto) <= 60);
-- Mesmas opções do app (paleta da marca).
alter table public.lojas drop constraint if exists lojas_capa_cor_valida;
alter table public.lojas add constraint lojas_capa_cor_valida
  check (capa_cor in ('amarelo', 'grafite', 'vermelho', 'azul'));
alter table public.lojas drop constraint if exists lojas_slug_formato;
alter table public.lojas add constraint lojas_slug_formato
  check (slug is null or slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$');
create unique index if not exists lojas_slug_uidx on public.lojas (slug);

alter table public.cotacoes add column if not exists destaque boolean not null default false;
-- Informação pública da tabela oficial (a página da loja mostra os destaques).
grant select (destaque) on public.cotacoes to authenticated;

create or replace function public.limite_destaques() returns integer
language sql immutable as $$ select 6 $$;

-- 2. Slug: nome fantasia + bairro, sem acento, único (-2, -3... se repetir) ----------
create or replace function public._slug_loja(p_loja public.lojas)
returns text
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_nome text;
  v_base text;
  v_slug text;
  v_n    integer := 1;
begin
  select p.nome_fantasia into v_nome from public.pdvs p where p.id = p_loja.pdv_id;
  v_base := regexp_replace(public.normalizar(concat_ws(' ', v_nome, p_loja.bairro)), '[^a-z0-9]+', '-', 'g');
  v_base := btrim(left(btrim(v_base, '-'), 60), '-');
  if v_base = '' then
    v_base := 'loja';
  end if;
  v_slug := v_base;
  while exists (select 1 from public.lojas l where l.slug = v_slug and l.id <> p_loja.id) loop
    v_n := v_n + 1;
    v_slug := v_base || '-' || v_n;
  end loop;
  return v_slug;
end;
$$;
revoke execute on function public._slug_loja(public.lojas) from public, anon, authenticated;

-- 3. Regras da página (vale também para update direto na tabela pelo dono) ----------
-- security invoker de propósito: current_user diz se quem mexe é o app.
create or replace function public._lojas_pagina_regras()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    -- A loja nasce no cadastro do CNPJ (função do servidor). Insert direto pelo app é recusado
    -- pela regra de segurança (RLS), que roda depois deste gatilho: aqui não gera nada.
    if new.slug is null and current_user not in ('authenticated', 'anon') then
      new.slug := public._slug_loja(new);
    end if;
  elsif new.slug is distinct from old.slug and current_user in ('authenticated', 'anon') then
    raise exception 'slug_imutavel';
  end if;
  -- Imagem só da pasta da própria loja no bucket "lojas".
  if new.logo_path is not null and split_part(new.logo_path, '/', 1) <> new.id::text then
    raise exception 'imagem_de_outra_loja';
  end if;
  if new.capa_path is not null and split_part(new.capa_path, '/', 1) <> new.id::text then
    raise exception 'imagem_de_outra_loja';
  end if;
  return new;
end;
$$;

drop trigger if exists lojas_pagina_regras on public.lojas;
create trigger lojas_pagina_regras before insert or update on public.lojas
  for each row execute function public._lojas_pagina_regras();

-- Lojas que já existem: slug na ordem de cadastro (a mais antiga fica com o nome limpo).
do $$
declare
  r public.lojas;
begin
  for r in select * from public.lojas where slug is null order by created_at, id loop
    update public.lojas set slug = public._slug_loja(r) where id = r.id;
  end loop;
end;
$$;

-- 4. Destaques: pausar tira do destaque ------------------------------------------------
create or replace function public._cotacao_pausada_sai_do_destaque()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.pausado and not old.pausado then
    new.destaque := false;
  end if;
  return new;
end;
$$;

drop trigger if exists cotacao_pausada_sai_do_destaque on public.cotacoes;
create trigger cotacao_pausada_sai_do_destaque before update of pausado on public.cotacoes
  for each row execute function public._cotacao_pausada_sai_do_destaque();

-- 5. Dono da loja (pasta do bucket) -------------------------------------------------------
create or replace function public._eh_dono_loja(p_loja_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.lojas l join public.pdvs p on p.id = l.pdv_id
    where l.id = p_loja_id and p.dono_id = auth.uid()
  )
$$;
revoke execute on function public._eh_dono_loja(uuid) from public, anon;
grant execute on function public._eh_dono_loja(uuid) to authenticated;

-- 6. Salvar a página --------------------------------------------------------------------
-- O app manda o estado inteiro da página (vazio = sem logo / sem capa / sem frase).
create or replace function public.pdv_salvar_pagina(
  p_loja_id    uuid,
  p_logo_path  text,
  p_capa_path  text,
  p_capa_texto text,
  p_capa_cor   text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pdv   public.pdvs%rowtype;
  v_texto text := nullif(btrim(coalesce(p_capa_texto, '')), '');
  v_logo  text := nullif(btrim(coalesce(p_logo_path, '')), '');
  v_capa  text := nullif(btrim(coalesce(p_capa_path, '')), '');
begin
  select p.* into v_pdv
  from public.lojas l join public.pdvs p on p.id = l.pdv_id
  where l.id = p_loja_id;
  if not found or v_pdv.dono_id is distinct from auth.uid() then
    raise exception 'sem_permissao';
  end if;
  if v_pdv.status <> 'aprovado' or v_pdv.tipo <> 'loja' then
    raise exception 'pdv_nao_aprovado';
  end if;
  if v_texto is not null and char_length(v_texto) > 60 then
    raise exception 'capa_texto_longo';
  end if;
  if coalesce(p_capa_cor, '') not in ('amarelo', 'grafite', 'vermelho', 'azul') then
    raise exception 'capa_cor_invalida';
  end if;
  if (v_logo is not null and split_part(v_logo, '/', 1) <> p_loja_id::text)
     or (v_capa is not null and split_part(v_capa, '/', 1) <> p_loja_id::text) then
    raise exception 'imagem_de_outra_loja';
  end if;
  update public.lojas
     set logo_path = v_logo, capa_path = v_capa, capa_texto = v_texto, capa_cor = p_capa_cor
   where id = p_loja_id;
end;
$$;

-- Dados da página para o editor do painel (só o dono).
create or replace function public.minha_pagina(p_loja_id uuid)
returns table (
  loja_id     uuid,
  slug        text,
  logo_path   text,
  capa_path   text,
  capa_texto  text,
  capa_cor    text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public._eh_dono_loja(p_loja_id) then
    raise exception 'sem_permissao';
  end if;
  return query
    select l.id, l.slug, l.logo_path, l.capa_path, l.capa_texto, l.capa_cor
    from public.lojas l where l.id = p_loja_id;
end;
$$;

-- 7. Destacar / tirar do destaque ------------------------------------------------------
create or replace function public.pdv_destacar_item(p_cotacao_id uuid, p_destacar boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cot    public.cotacoes%rowtype;
  v_pdv    public.pdvs%rowtype;
  v_lojas  uuid[];
  v_total  integer;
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
  -- Modo rede: vale para a tabela da rede (igual a pausar); fora dele, só esta loja.
  v_lojas := case when v_pdv.modo_rede then public._lojas_rede(v_pdv) else array[v_cot.loja_id] end;

  if coalesce(p_destacar, false) then
    if v_cot.validade < public.hoje() or v_cot.pausado
       or v_cot.id in (select o.id from public._cotacoes_ocultas(v_pdv.id) o) then
      raise exception 'item_fora_do_ar';
    end if;
    -- Só contam os destaques no ar (vencido, pausado ou acima do limite não ocupa lugar).
    select count(distinct c.produto_busca)::integer into v_total
    from public.cotacoes c
    where c.loja_id = any (v_lojas)
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and c.destaque and not c.pausado and c.validade >= public.hoje()
      and c.produto_busca <> v_cot.produto_busca
      and c.id not in (select o.id from public._cotacoes_ocultas(v_pdv.id) o);
    if v_total >= public.limite_destaques() then
      raise exception 'limite_destaques'
        using detail = jsonb_build_object('limite', public.limite_destaques())::text;
    end if;
  end if;

  update public.cotacoes c
     set destaque = coalesce(p_destacar, false)
   where c.fonte in ('pdv_manual', 'pdv_excel')
     and c.produto_busca = v_cot.produto_busca
     and c.loja_id = any (v_lojas)
     and c.destaque is distinct from coalesce(p_destacar, false);
end;
$$;

-- Itens destacados da tabela que o painel mostra (ids de meus_precos), no ar ou não.
create or replace function public.meus_destaques(p_pdv_id uuid, p_loja_id uuid)
returns table (cotacao_id uuid)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pdv public.pdvs%rowtype;
begin
  select p.* into v_pdv from public.pdvs p where p.id = p_pdv_id and p.dono_id = auth.uid();
  if not found then
    raise exception 'sem_permissao';
  end if;
  return query
    select c.id
    from public.cotacoes c
    where c.destaque
      and c.fonte in ('pdv_manual', 'pdv_excel')
      and c.loja_id = any (case when v_pdv.modo_rede then public._lojas_rede(v_pdv) else array[p_loja_id] end);
end;
$$;

revoke execute on function public.pdv_salvar_pagina(uuid, text, text, text, text), public.minha_pagina(uuid),
  public.pdv_destacar_item(uuid, boolean), public.meus_destaques(uuid, uuid), public.limite_destaques()
  from public, anon;
grant execute on function public.pdv_salvar_pagina(uuid, text, text, text, text), public.minha_pagina(uuid),
  public.pdv_destacar_item(uuid, boolean), public.meus_destaques(uuid, uuid), public.limite_destaques()
  to authenticated;

-- 8. Bucket público "lojas" (logo e capa) ------------------------------------------------
do $$
begin
  if not exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    raise notice 'schema storage ausente — pulando bucket de lojas (ambiente de teste local)';
    return;
  end if;

  -- O app envia imagens de até ~200 KB; o limite do bucket deixa folga.
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('lojas', 'lojas', true, 512000, array['image/jpeg', 'image/png', 'image/webp'])
  on conflict (id) do update
    set public = true, file_size_limit = 512000, allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];

  execute 'drop policy if exists lojas_imagens_escrita on storage.objects';
  execute $p$
    create policy lojas_imagens_escrita on storage.objects for all to authenticated
      using (bucket_id = 'lojas'
             and public._eh_dono_loja(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                           then ((storage.foldername(name))[1])::uuid end))
      with check (bucket_id = 'lojas'
             and public._eh_dono_loja(case when (storage.foldername(name))[1] ~ '^[0-9a-f-]{36}$'
                                           then ((storage.foldername(name))[1])::uuid end))
  $p$;
end;
$$;
