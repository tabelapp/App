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
