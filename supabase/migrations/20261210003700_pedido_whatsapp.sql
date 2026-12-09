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
