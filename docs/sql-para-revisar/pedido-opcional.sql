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
