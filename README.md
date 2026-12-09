# Tabelapp

**Quem pesquisa economiza.** App Android de pesquisa colaborativa de preços, conectando quem pesquisa
(CPF) com estabelecimentos (CNPJ/PDV). Piloto em Petrópolis/RJ.

Este repositório tem a **base do MVP**: banco de dados completo com as regras de negócio do briefing,
regras do app em Kotlin testadas, e o app Android com login/cadastro e a tela de busca de preços.

## O que já funciona

| Parte | Situação |
|---|---|
| Banco de dados (todas as tabelas da seção 7) | ✅ pronto e testado |
| Regras no banco: limite por tamanho do catálogo (planos grátis/essencial/loja/mercado), teste grátis de 30 dias, modo rede/varejo, validades (PDV 30 dias, NF 7 dias a partir da data da nota, encarte), NF com vários itens, promoções, Pix confirmado pelo Admin | ✅ pronto e testado |
| Login por e-mail e Google, cadastro CPF/CNPJ | ✅ no app |
| Cores e ícone da logomarca (amarelo, vermelho, lupa com cifrão) | ✅ no app |
| Tela de busca: últimos preços, busca, 5 ordenações, destaque do mais barato, regra do OBS, PDV clicável, pop-up de aviso | ✅ no app |
| Modo demonstração (roda sem servidor, com dados fictícios de Petrópolis) | ✅ |
| Login por WhatsApp | ⏳ botão "em breve" — fluxo técnico ainda não decidido |
| Lista de compras: várias listas salvas, busca inteligente para adicionar itens, pesquisa com 2 relatórios (num lugar só / item a item), envio pelo WhatsApp | ✅ no app (aba "Lista") |
| Enviar preços (NF): QR Code ou os 44 números da chave; lê produtos, preços e data na Sefaz no celular; nome fantasia pela Receita (ou sugerido e confirmado); NF-e em PDF para compartilhar | ✅ no app |
| Histórico permanente de preços (nada se apaga; a busca mostra só os válidos) | ✅ no banco |
| Banner patrocinado na busca, card de preço novo e envio do card pelo WhatsApp | ✅ no app |
| Login: ver senha e "Esqueci a senha" (código por e-mail) | ✅ no app |
| Envio de encarte pelo app | ❌ fora do app (decisão do fundador: a leitura automática deixava o envio vulnerável). Os encartes são lançados por fora, pelo Admin; os preços de encarte já lançados continuam na busca. Função de envio bloqueada no banco; código de leitura guardado no `core` |
| Cadastro do PDV (conta CNPJ): consulta do CNPJ na Receita, foto do alvará conferida pelo app, análise do Admin | ✅ no app (aba "Meu negócio") |
| Admin: fila de cadastros de PDV (ver alvará, aprovar, rejeitar com motivo) | ✅ no app (aba "Admin") |
| Área do PDV aprovado: tabela de preços (incluir, editar, excluir, validade, OBS) e limite do catálogo / planos | ✅ no app |
| Área do PDV: planilha (.xlsx/.csv com prévia), várias lojas (um CNPJ por loja) e modo rede | ✅ no app |
| Área do PDV: banners ("Seus banners") | ✅ edição no app; a contratação é combinada pelo WhatsApp e o Admin confirma |
| Pix automático para os banners | ⏳ falta escolher o provedor (Mercado Pago ou Efí) |

## Como o projeto está organizado

```
app/        App Android (Kotlin + Jetpack Compose)
core/       Regras de negócio em Kotlin puro (sem Android) + testes
supabase/   Banco de dados: migrações, dados de teste (seed) e testes SQL
scripts/    testar-banco.sh — roda as migrações e os testes num Postgres
docs/       Decisões técnicas e premissas assumidas
```

- **Backend: [Supabase](https://supabase.com)** (Postgres + login + armazenamento de fotos). Não há
  servidor próprio para manter: as regras (limite do catálogo, validade, permissões) ficam no banco, em funções SQL e
  políticas de segurança (RLS). Detalhes em [`docs/DECISOES.md`](docs/DECISOES.md).
- **App:** Kotlin + Jetpack Compose, Android 8.0 ou mais novo.

## Rodando o app

### 1. Só para ver funcionando (modo demonstração)

Abra a pasta no **Android Studio** e dê *Run*. Sem configurar nada, o app sobe em **modo demonstração**:
qualquer e-mail/senha entra e os preços são fictícios de Petrópolis.

Cada push no GitHub gera dois APKs de debug (aba *Actions* → último run → *Artifacts*):
`tabelapp-demo-apk` (modo demonstração) e `tabelapp-apk` (ligado ao Supabase do projeto, usando os
secrets `SUPABASE_URL` e `SUPABASE_ANON_KEY` do repositório; `GOOGLE_WEB_CLIENT_ID` é opcional).

### 2. Com o banco de verdade (Supabase)

1. Crie um projeto em [supabase.com](https://supabase.com) (plano gratuito serve para o piloto).
2. Aplique as migrações. Pelo [Supabase CLI](https://supabase.com/docs/guides/cli):
   ```bash
   supabase login
   supabase link --project-ref <id-do-projeto>
   supabase db push
   ```
   Ou, mais simples: abra `supabase/instalar_tudo.sql` (todas as migrações num arquivo só), copie
   tudo, cole no *SQL Editor* do painel e clique em *Run* — só em projeto novo/vazio.
3. (Opcional) Para ter dados de teste, rode `supabase/seed.sql` no *SQL Editor*. **Não use em produção.**
4. Crie o arquivo `local.properties` na raiz do projeto (ele não vai para o Git):
   ```properties
   SUPABASE_URL=https://<id-do-projeto>.supabase.co
   SUPABASE_ANON_KEY=<chave anon, em Project Settings → API>
   # Opcional, para o botão "Entrar com Google":
   GOOGLE_WEB_CLIENT_ID=<client id do tipo "Web application" no Google Cloud>
   ```
5. Para o **login com Google**: no Google Cloud crie um OAuth Client *Web* (o ID vai acima) e um
   *Android* (com o SHA-1 da sua chave de assinatura); no Supabase, em *Authentication → Providers →
   Google*, ative e informe o client ID Web.
6. Para o piloto, pode valer desligar *Confirm email* em *Authentication → Providers → Email* —
   senão o usuário precisa clicar no link do e-mail antes de entrar.
7. **"Esqueci a senha"** usa um código de 6 números. Em *Authentication → Email Templates → Reset
   Password*, troque o texto do e-mail para mostrar o código `{{ .Token }}` (veja `docs/EMAIL_SENHA.md`).
   Deixe *Authentication → Providers → Email → Email OTP Length* em **6** (o app pede 6 números).
   O e-mail gratuito do Supabase só entrega para os membros do projeto: para os usuários receberem,
   configure um SMTP próprio (*Project Settings → Authentication → SMTP*). Sem domínio próprio, use o
   Gmail `tabelapp.economia@gmail.com` com Senha de app (`smtp.gmail.com`, porta 465) — passo a passo em
   `docs/EMAIL_SENHA.md`. Nenhuma senha vai para arquivo.
8. **Conferir a conexão:** `scripts/testar-conexao-supabase.sh` (lê as chaves do `local.properties`) —
   diz se o projeto responde, se a chave está certa e se todas as migrações foram aplicadas.
9. **Virar Admin** (para aprovar cadastros de PDV na aba "Admin"): no *SQL Editor*,
   `update public.usuarios set tipo = 'admin' where email = 'seu@email';`
10. **Play Store:** a automação *Actions → "Versão para a Play Store"* gera o AAB assinado e um APK de
    produção. Chave de envio e secrets: [`docs/PLAY_STORE.md`](docs/PLAY_STORE.md).

## Testes

```bash
./gradlew :core:test          # regras de negócio (OBS, catálogo/unidades, ordenação, lista de compras, NF, planilha...)
scripts/testar-banco.sh       # migrações + seed + testes de regras e permissões no Postgres
```

`testar-banco.sh` precisa de um Postgres 14+ acessível (use `PGHOST`, `PGUSER`, `PGPASSWORD`). Numa
máquina sem Android SDK, rode só o core com `./gradlew -PsemAndroid=true :core:test`.

A CI do GitHub roda os dois e compila o APK a cada push.

## Próximos passos sugeridos

1. Testar o login e a busca com um projeto Supabase real.
2. ✅ QR Code testado com notas reais.
3. Área do PDV: cadastro de mais lojas; cobrança dos planos (quando decidida).
4. Admin: moderação (remover preços errados, suspender PDV).
5. Relatório "no mapa" da lista de compras (precisa de chave da API de mapas).
6. Pix via Mercado Pago (Edge Function + webhook chamando `confirmar_pagamento`).
