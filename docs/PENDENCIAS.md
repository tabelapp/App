# Revisão — bugs, riscos e pendências (09/10/2026)

## Corrigido nesta revisão

| # | Problema | Correção |
|---|---|---|
| 1 | **Ao ler o QR Code, o app voltava para a Busca** antes de abrir a Sefaz (era preciso voltar em "Enviar NF"). Ao retornar do leitor do Google, a biblioteca do Supabase reinicia a sessão; o app mostrava "carregando" e redesenhava as abas do zero. | Quem já está logado não volta mais ao "carregando"; e a aba escolhida fica guardada fora das telas que somem. |
| 2 | Na entrada manual da chave, a pessoa podia consultar **outra nota** dentro da página da Sefaz e enviar os produtos dela com a chave digitada. | O app confere a chave que aparece na página da Sefaz com a chave informada. |
| 3 | O servidor aceitava **quaisquer 44 números** como chave e notas **sem chave**: um app adulterado poderia encher a busca de preços falsos. | Chave obrigatória, com dígito verificador conferido no servidor, modelo NFC-e/NF-e, só do RJ; **máx. 30 notas por pessoa por dia**. |
| 4 | Qualquer usuário podia chamar o registro de visualização do banner em sequência e **"queimar" as visualizações pagas** de um concorrente. | Conta no máximo **1 visualização por pessoa por banner por dia**. |
| 5 | Qualquer usuário conseguia ver **quem enviou** cada preço (o código interno da conta). | Coluna escondida dos usuários. |
| 6 | **LGPD:** ao excluir a conta, o código do usuário continuava no histórico de preços. | O preço continua na história, mas sem identificar quem enviou. |

## Ainda em aberto

### Precisa de teste com nota/celular real
- **Entrada manual da chave:** endereço e formulário da consulta da Sefaz-RJ por chave não puderam ser
  conferidos daqui. Se a chave não for preenchida sozinha, é só colar (o app copia).
- **Cópia em PDF da nota:** técnica de "imprimir em PDF" sem a tela de impressão — conferir em aparelhos
  diferentes.
- **Leitura da página da Sefaz:** foi feita a partir do padrão conhecido do portal; se a Sefaz mudar o
  layout, a leitura falha (há o botão "Enviar página para análise").

### Crescimento para outras cidades e estados
- **NF de outros estados:** hoje o app lê só notas do RJ (código 33 na chave). Cada estado tem o seu portal
  da Sefaz, com página e formato próprios: cada novo estado precisa de um leitor e de testes com notas reais.
  O restante do app (busca, mapa, cadastro de lojas e anunciantes) já funciona em qualquer cidade.
- **Arte do banner por IA:** possível (ex.: geração de imagem por API, chamada de uma função no servidor
  para não expor a chave), com custo por imagem. Alternativa sem custo: modelos prontos com o título, o
  preço e a foto do produto montados no próprio app.

### Configuração (painel do Supabase / contas externas)
- **E-mail:** o serviço gratuito do Supabase só entrega para membros do projeto e poucos por hora.
  Sem um SMTP próprio, o **"Esqueci a senha" não chega para os usuários**. Caminho gratuito sem domínio:
  SMTP do Gmail `tabelapp.economia@gmail.com` com Senha de app (`smtp.gmail.com`, porta 465). Também
  colar o modelo do e-mail e deixar o **Email OTP Length em 6** (passo a passo em `docs/EMAIL_SENHA.md`).
  Resend/Brevo só quando houver domínio próprio.
- **Supabase gratuito pausa após 7 dias sem uso.** Para produção: plano pago (US$ 25/mês) ou uma
  rotina que acesse o projeto. Plano gratuito também não tem backup automático.
- **Login com Google e mapa:** criar as credenciais no Google Cloud — passo a passo em `docs/GOOGLE_CLOUD.md`.
- **Login por WhatsApp:** ainda sem definição (custo do provedor de SMS/WhatsApp).

### Riscos aceitos (documentados)
- **Confirmação de e-mail desligada:** cadastro mais fácil, mas qualquer um cria várias contas. Pesa na
  confirmação de nome de estabelecimento por "2 pessoas" (mitigado: cada pessoa precisa de uma **nota
  diferente** daquele CNPJ — uma chave só pode ser enviada uma vez) e no limite diário de notas.
- **Preços de NF são lidos no celular:** um app adulterado ainda pode enviar preços falsos com uma chave
  verdadeira de nota recente. O servidor não consegue consultar a Sefaz (bloqueio a servidores).
- **Alvará:** pode estar exposto na parede da loja; por isso a aprovação do PDV é sempre humana.

### Funcionalidades que faltam para o lançamento
1. **Pix automático** (Mercado Pago ou Efí) para os banners. Hoje o pagamento é combinado pelo WhatsApp
   e o **Admin confirma** na aba Admin. **Planos do catálogo:** sem cobrança até decidir as regras da
   Google Play (`interesse_planos` guarda quem quer ser avisado).
2. ~~**Área do PDV:** cadastro de mais lojas e troca de modo rede/varejo~~ — feito na 1.0.3 (cada CNPJ é uma
   loja; vários CNPJs na mesma conta; modo rede liga/desliga no painel).
3. Promoção encerrada que já foi paga fica "Pausada" no histórico (não é apagada, por ser registro financeiro);
   ainda não há "reativar".
4. **Moderação do Admin no app:** remover preço errado, suspender um PDV já aprovado (hoje só pelo banco).
5. **Conta do usuário:** editar nome e **excluir a conta pelo app** — exigência da Play Store.
6. **Play Store:** política de privacidade e termos de uso, chave de assinatura de produção (hoje só a de
   debug), ícone/telas da loja, classificação etária.
7. **Link de download** usado no compartilhamento (hoje aponta para a futura página da Play Store).
8. **Mapa:** "Ver no mapa" na busca está pronto, mas precisa da chave do Google Maps (`docs/GOOGLE_CLOUD.md`).
   Falta o relatório "no mapa" da lista de compras (usa a mesma tela).
9. Envio de **encarte** por usuário: suspenso por decisão do fundador.

### Limitações conhecidas (menores)
- A busca mostra até 100 resultados (sem "carregar mais").
- Na lista de compras, termos genéricos ("arroz") pegam o mais barato de qualquer tamanho/marca — por
  isso a busca inteligente sugere nomes completos.
- Sair da aba "Enviar preços" no meio da leitura recarrega a página da Sefaz ao voltar.
- Arquivos (alvarás) de contas excluídas continuam no armazenamento.

## Para a produção (depois do teste fechado) — 30/10/2026

- **R8 / minificação** (`isMinifyEnabled = true`) com as regras de Supabase, Ktor e serialização, e um teste
  completo do app depois. Não entra na 1.0.2.
- **Filtro de itens proibidos** (drogas, armas, medicamentos controlados…) nos preços de nota e da tabela
  do PDV, exigido pela política de conteúdo da Play para marketplace/listas de produtos. Não entra na 1.0.2.
- **Login com Google:** cadastrar `GOOGLE_WEB_CLIENT_ID` e as SHA-1 (inclusive a do Play App Signing) no
  Google Cloud. Hoje o botão fica escondido (o secret não existe).
- **Chave do Maps (`MAPS_API_KEY`)**: depende de cartão no Google Cloud. Sem ela, "Ver no mapa" mostra o
  aviso de mapa não configurado.
- **E-mail de "Esqueci a senha"**: SMTP do Gmail com Senha de app + Email OTP Length = 6 (`docs/EMAIL_SENHA.md`).
- **NFC-e de SP (35) e MG (31)**: estrutura pronta (`core/.../EstadosNfce.kt`), estados desligados. Para ligar
  cada um, preciso de: (1) o endereço da consulta pública pela chave (o que vem impresso no cupom);
  (2) uma chave real de exemplo (44 números); (3) o HTML salvo da página de consulta já com os produtos
  (no navegador do computador: abrir o link do QR → Ctrl+S → "Página da Web, completa"); (4) a página de
  QR Code, se for diferente. Com isso: leitor + testes no app, domínio no `network_security_config.xml`
  se a Sefaz usar http, e o código no `nfce_ufs_aceitas` do banco.

## Depois da 1.0.3 — 03/11/2026

- **Favoritos** na página do produto: ficaram fora da 1.0.3.
- **Gráfico por loja** (opção de ver só a loja do preço aberto; hoje o gráfico é a média de todas as lojas).
- **NFC-e de SP e MG**: continua pendente (ver acima o que preciso para ligar cada estado).
- Segundo mockup (`layout-lista-e-pagina-do-produto.png`) não chegou; o layout foi feito pelo mockup da
  página com o gráfico e pelo texto do pedido.
- **Modo demonstração**: o modo rede só guarda a escolha (não junta as tabelas das lojas de demonstração).

## Depois da 1.0.4 — 09/11/2026

- **Dashboard do Admin**: usuários inscritos, PDVs cadastrados, notas lançadas e produtos cadastrados.
- Leitor de encartes na aba Admin: adiado (custo ~US$ 0,07 por encarte pela API; ideia para a 1.0.5 se for delegar o lançamento)
- **Versão mínima obrigatória** (ideia para o futuro): bloquear versões muito antigas com a atualização
  IMEDIATA da Play (ou um número mínimo guardado em `configuracao_app`). Usar só se um dia houver uma correção
  crítica; hoje o aviso é só o flexível, que nunca obriga.
- **Tabelinha**: usada só na arte de compartilhar (canto inferior direito). Outras telas, se quiser, depois.

## Vitrine do PDV — próximas fases (09/12/2026)

- **Fase 2 (lista e pré-venda pelo WhatsApp):** feita na 1.0.6. **Fase 3:** afiliados.
- **Decidir o interruptor do pedido pelo WhatsApp** (`pedido_whatsapp`): hoje liberado para todos.
- **Pré-venda agora é opcional por PDV (1.0.6):** depois que a migração rodar, a lista some de todas as vitrines
  até cada PDV ligar "Receber pedidos pelo WhatsApp" no app 1.0.6. Avisar os PDVs que já usam.
- **Tela do Admin para trocar o slug** (hoje a função `admin_definir_slug` existe, mas só pelo SQL Editor).
- **Prévia do link no WhatsApp** com o nome e a logo da loja: o site é estático, então hoje a prévia é a mesma
  para todas as vitrines.

