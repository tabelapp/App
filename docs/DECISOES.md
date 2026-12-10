# Decisões técnicas e premissas

Registro do que foi decidido ao montar a base do MVP, principalmente onde o briefing deixou margem
para interpretação. Os itens marcados com **⚠️ confirmar** são premissas que o fundador deve validar.

## Stack

| Escolha | Por quê |
|---|---|
| **Kotlin + Jetpack Compose** (Android nativo, minSdk 26 / Android 8.0) | Plataforma decidida no briefing. Compose é o padrão atual do Android. Android 8+ cobre praticamente todos os aparelhos em uso. |
| **Supabase** (Postgres + Auth + Storage) | Sem servidor próprio para manter. Login Google/e-mail pronto (e SMS/WhatsApp OTP via provedores no futuro). Postgres permite colocar as regras de cota e permissões no próprio banco. Plano gratuito cobre o piloto. |
| Regras de negócio **no banco** (funções SQL + RLS) | O app não consegue burlar o limite do catálogo nem gravar preço direto: toda escrita em `cotacoes` passa por funções que validam. |
| Módulo **`core`** em Kotlin puro | Regras de apresentação e cálculo (OBS, ordenação, lista de compras, chave de NF, planilha) testáveis sem emulador. |
| Sem Hilt / sem navigation-compose por enquanto | Menos dependências e menos coisa para aprender; dá para adicionar quando o app crescer. |
| Dinheiro em **centavos** (inteiro) | Evita erro de arredondamento (R$ 0,10 + R$ 0,20 ≠ R$ 0,30 em ponto flutuante). |

## Busca de preços

- A busca ignora acento e maiúscula e exige **todas** as palavras: "feijao preto" acha
  "Feijão Preto 1kg"; "feijão 5kg" não acha nada.
- Sem termo, a tela mostra os **últimos preços lançados**, dos mais recentes para os mais antigos.
- Com termo, a ordem padrão é **menor preço**. As 5 ordenações do briefing são aplicadas no app;
  tocar de novo na ordenação ativa volta à ordem padrão.
- **Destaque do mais barato:** só quando há uma busca (na tela inicial os produtos são variados, não faz
  sentido). Em caso de empate, todos os empatados são destacados.
- **"Mais perto"**: usa a última localização conhecida do celular (pede permissão na hora). Sem
  permissão/GPS, usa o centro de Petrópolis como referência. PDV sem coordenadas vai para o fim.
- Lojas da mesma rede aparecem uma vez **por loja** (cada loja é um CNPJ, com endereço e telefone próprios).

## Validade (confirmado pelo fundador)

Todo preço tem validade, e a busca só mostra preços dentro dela.

| Fonte | Validade |
|---|---|
| PDV (manual ou planilha) | de hoje até no máximo 30 dias; se não informar, 30 dias |
| Nota Fiscal | O preço é o **praticado na data da nota** (vale até a meia-noite daquele dia). Na busca, o campo validade mostra **"Preço praticado dia dd/mm/aaaa"** (a data da NF) e o preço **fica visível por 7 dias** a partir dela. Só são aceitas notas dos últimos 7 dias; a data precisa bater com o mês/ano de emissão da chave. |
| Encarte de usuário | **a data impressa no encarte** (até 30 dias). O app tenta ler a data nas fotos ("válido até 30/09", "ofertas de 20 a 26/09"); se não achar, o usuário escolhe no calendário. Sem validade, não publica. |

## Cadastro do PDV (decisão do fundador: comprovação pelo alvará)

Para ninguém cadastrar uma empresa que não é sua:

1. A conta precisa ser do tipo **CNPJ**. O dono digita o CNPJ (dígitos verificadores conferidos) e o
   app consulta a **Receita Federal** pela BrasilAPI (gratuita, sem chave). Nome, endereço e telefone
   vêm preenchidos; o que a Receita respondeu (inclusive a situação) fica guardado para o Admin.
   **Qualquer situação do CNPJ é aceita** (decisão do fundador): o que se confirma é que quem cadastra
   responde pela empresa.
2. O dono envia a **foto do alvará** (bucket privado `alvaras/<id-do-usuário>/…`, só ele e o Admin
   veem). O app lê a foto no celular (OCR do Google, baixado pelo Google Play) e diz se achou o CNPJ.
3. O pedido fica **pendente**; só o **Admin aprova** (aba "Admin": dados informados × Receita, foto
   do alvará, se o app achou o CNPJ) ou **rejeita com motivo** — o dono vê o motivo e pode reenviar.
4. Enquanto não for aprovado, o PDV **não publica preço nem promoção** e suas lojas não aparecem para
   ligar notas fiscais (trava no banco, não só no app). O Admin pode suspender um PDV aprovado depois
   (fraude descoberta): os preços oficiais dele saem da busca.
5. Ninguém cria PDV direto na tabela, nem muda CNPJ/situação pelo app; alvará, dados da Receita e
   motivo de rejeição não são visíveis para outros usuários.
6. CNPJ já aprovado não pode ser cadastrado de novo; CNPJ com pedido pendente de outra pessoa também
   não (fica para o suporte resolver). Pedido rejeitado pode ser refeito por qualquer um.

- **Por que o app não aprova sozinho:** a leitura roda no celular, que pode ser adulterado — o
  resultado é só um indício para o Admin. E o alvará costuma ficar **exposto na parede da loja**:
  qualquer pessoa consegue fotografá-lo. Por isso a aprovação é humana. ⚠️ Se o volume crescer,
  dá para automatizar no servidor (OCR na nuvem, ex.: Google Cloud Vision) e/ou exigir uma prova
  mais forte (Pix de R$ 1 feito da conta bancária da empresa, que traz o CNPJ de quem pagou).

## Limite do catálogo do PDV (decisão do fundador, 12/10/2026 — substituiu a cota de 50 operações)

- **Limite = itens ATIVOS** (não excluídos e dentro da validade). Fora da rede: por loja (CNPJ). **Rede: o
  catálogo único da rede**, mas **cada loja tem o próprio plano** e aparece na busca só até o limite dele (1.0.3).
- **Só criar ou reativar item** é conferido. Subir/baixar preço, renovar validade, mudar OBS/unidade e excluir
  **nunca contam e nunca são bloqueados**; excluir libera espaço. Item vencido não conta, e renovar a
  validade dele é atualização (nunca bloqueada).
- **Planos (15/10/2026, substituiu o "parceiro fundador"):** tabela **`planos`** — grátis 5 · essencial 30
  (R$ 9,99) · loja 300 (R$ 19,99) · mercado 3000 (R$ 29,99) por mês, preço em centavos na coluna
  `preco_referencia_centavos` (nome antigo mantido). Aplicados uma vez (marcador `planos_2026_10_aplicados`);
  depois, ajuste por SQL sem publicar app.
- **Teste grátis:** `pdvs.teste_ate` (era `fundador_ate`) = cadastro + `dias_teste_gratis` (30), com o limite
  do `plano_teste` (mercado). PDVs existentes: data da migração + 30. **Um teste por CNPJ**: a tabela
  `testes_gratis` guarda o prazo por CNPJ (recadastro não reinicia).
- **Limite efetivo** (`_limite_efetivo`): o maior entre plano pago (até `plano_ate`), teste (até `teste_ate`) e
  grátis; até `dias_tolerancia` (7; pode ser 0) depois do fim, o limite anterior continua valendo.
- **Pausa calculada, sem job:** passada a tolerância, ficam no ar os itens não pausados atualizados mais
  recentemente, até o limite; os outros são **pausados na leitura** (`_cotacoes_ocultas`), nunca apagados.
  Renovar/assinar devolve tudo na hora. O PDV pode **pausar/reativar** itens (`cotacoes.pausado`,
  `pdv_pausar_item`); reativar só até o limite. A busca e as sugestões filtram os pausados.
- **Assinatura manual:** "Assinar pelo WhatsApp" (número em `configuracao_app.whatsapp_contato`); o Admin
  ativa/renova/troca/cancela em "Planos dos PDVs" (`admin_definir_plano`, `admin_cancelar_plano`), com
  registro em `assinaturas_log` (só o Admin). Sem Pix automático nem Google Play Billing por enquanto.
- **Planilha:** importa as atualizações e os itens novos até o espaço disponível, na ordem da planilha,
  numa transação só; devolve quantos e quais ficaram de fora (o app oferece baixar a lista).
- **Assinatura por PDV (CNPJ), não por loja** (decisão do fundador, 15/10/2026): mantido como está. No
  varejo, cada loja tem o próprio limite; no modo rede, a lista é única. Desde a 1.0.3, cada CNPJ é uma
  loja (ver "Rede de lojas").
- `interesse_planos` ficou intacta, sem uso ("Quero ser avisado" saiu do app). A tabela `pagamentos`
  continua só para os banners. O pacote de +50 operações foi removido (`comprar_pacote_operacoes`).
- A verificação é **no banco** (`pdv_salvar_precos`, erro `limite_catalogo`): versões antigas do app não
  burlam. `cota_status()` ficou só para apps antigos (mostra o limite do catálogo).
- **Medição:** `operacoes_log` continua registrando criar/subir/baixar/editar/excluir, sem bloquear nada;
  a visão `uso_pdv_mensal` resume por PDV e mês (+ itens ativos hoje).
- **Serviços (MEIs):** `cotacoes.unidade` (unidade, kg, litro, metro, m2, hora, visita, diaria, servico;
  padrão unidade) e `a_partir_de`. No card: "a partir de R$ 80,00 / hora" na linha do preço; a ordenação
  usa o valor numérico. NF e encarte usam sempre "unidade".
- Um produto é identificado pelo **nome normalizado** dentro da loja ("Arroz 5kg" = "ARROZ  5KG").

## Preço confiável (decisão do fundador, 13/10/2026)

Caso real: NF do Burger King com "Pão, carne e queijo" a R$ 4,00 (rateio de um combo de R$ 31) apareceu
como "mais barato". Preço de NF pode refletir combo, promoção casada, rateio, fidelidade ou balcão.

- **ⓘ em todo card** → "Sobre este preço" (texto diferente para usuário/NF e para estabelecimento), com
  "Esse preço não confere".
- **Linha fixa sob o contador** da busca: "Preços informados por terceiros e sujeitos a alteração.
  Confirme na loja." (uma vez, sem pop-up). O disclaimer da primeira abertura continua.
- **Selo "MENOR PREÇO LANÇADO"** (era "MAIS BARATO"), na linha do PDV (o card não cresce). Regra no app
  (`core/SeloPreco.kt`) com parâmetros em `configuracao_app`:
  - preço **atípico** (< `preco_atipico_fracao` × mediana dos demais resultados, com pelo menos
    `preco_atipico_min_resultados`) não recebe o selo e mostra "Confira na loja";
  - prefere **PDV cadastrado** quando o preço dele é igual ou até `selo_tolerancia_pdv` acima;
  - **item de combo** (marcado no envio da NF, `cotacoes.parte_de_combo`) nunca recebe o selo e mostra
    "Parte de combo";
  - com `denuncias_limite` denúncias, mostra "Confira na loja" e perde o selo (nada é apagado).
- **Denúncia leve** (`denuncias_preco`, uma por pessoa por cotação, motivo opcional). Ninguém lê as dos
  outros; o Admin vê `denuncias_mais_frequentes`. A busca recebe só o total.
- **Compartilhar** termina com "Preço informado por usuário/estabelecimento e sujeito a alteração.
  Confirme na loja. Visto no Tabelapp."

## Nota Fiscal pelo QR Code (sem digitação — decisão do fundador)

1. O usuário lê o QR Code do cupom com o **leitor do Google Play Services** (tela pronta do Google,
   não precisa pedir permissão de câmera). Se o leitor não abrir, dá para colar o **link** do QR Code.
   Só a chave de 44 dígitos não basta: a consulta na Sefaz precisa do link completo.
2. A chave dentro do QR é validada (44 dígitos + dígito verificador) e precisa ser do RJ.
3. O app abre o link da Sefaz-RJ **dentro do próprio celular** (WebView, na conexão do usuário — o portal
   bloqueia servidores, briefing seção 8) e lê produtos, preços unitários, estabelecimento e data da
   página (`LeitorNfce` no `core`). O portal redireciona para uma página em `http://`; o app libera
   texto claro **só** para `*.fazenda.rj.gov.br` (`network_security_config.xml`).
4. O CNPJ do emitente vem na própria chave. Se for de um PDV cadastrado, a nota é ligada à loja (desde a
   1.0.3, cada CNPJ é uma loja; a tela de escolha só aparece se houver mais de uma, o que o banco já não
   permite). O banco recusa ligar a chave a uma loja de outro CNPJ (`loja_nao_confere`).
5. **Uma única tela de resumo** com tudo o que foi lido; o usuário só confirma o envio.
   **Não há como digitar produto, preço, estabelecimento ou data**: o que vai para a busca é
   exatamente o que está na nota. Se a leitura falhar, a nota não é enviada (tentar de novo / ler outra),
   e o usuário pode mandar a página para análise (sem scripts, CPF mascarado).
   Linhas repetidas (mesmo produto e preço) viram uma.

## Nota Fiscal — ajustes do lançamento (pedidos do fundador)

- A aba chama **"Enviar preços"** (ícone de QR Code). Texto da tela: "O Tabelapp guarda somente as
  informações do vendedor, produtos e preços. As informações do comprador nunca serão armazenadas."
- **Entrada manual:** em vez de colar o link, a pessoa digita os **44 números** da chave. O app abre a
  consulta pública da Sefaz-RJ pela chave (`www.fazenda.rj.gov.br/nfce/consulta`, endereço impresso
  no cupom), preenche a chave sozinho (e também a copia) e a pessoa resolve a verificação da Sefaz.
  ⚠️ Confirmar com uma nota real: o formulário da Sefaz pode mudar.
- **Nome do ponto de venda:** a nota traz a razão social. O app consulta o CNPJ na Receita (BrasilAPI)
  e usa o **nome fantasia** quando houver (e o endereço da Receita, se a página da nota não mostrar).
  Sem nome fantasia, a pessoa pode **sugerir** como o lugar é conhecido. Para não ser mal usado
  (concorrente, fraude), a sugestão só vale **confirmada**: só sugere quem enviou uma NF daquele CNPJ,
  e o nome entra na busca quando **2 pessoas diferentes** sugerem o mesmo nome ou o **Admin aprova**.
  Até lá, a busca mostra a razão social. Nome confirmado não muda por novas sugestões.
- **NF-e em PDF:** depois de enviar, o app "imprime" em PDF a mesma página da Sefaz e oferece
  "Compartilhe essa NF-e em PDF": a pessoa escolhe para onde (WhatsApp, e-mail, Drive, salvar no celular).

## Lista de compras

- O usuário tem várias listas (até 50, com até 300 itens cada). **Cada alteração é salva na hora**:
  ele monta a lista no tempo dele.
- **Busca inteligente** ao adicionar: enquanto digita, o app sugere os produtos que **têm preço válido
  agora** (todas as palavras, sem acento), com o menor preço e em quantos lugares aparecem. Também dá
  para adicionar o texto como foi digitado. O mesmo produto adicionado de novo soma a quantidade.
- **Pesquisar melhores preços:** o app busca cada item (mesma busca da tela principal) e monta:
  1. **Num lugar só** — os pontos de venda ordenados por quem tem mais itens da lista e, em empate,
     pelo menor total (com o que falta em cada um);
  2. **Item a item** — o preço mais barato de cada item, onde estiver, com o total e em quantos lugares.
- Os dois relatórios vão **direto para o WhatsApp** como mensagem de texto (negrito do WhatsApp,
  rodapé "Quem pesquisa economiza" + link do app). Sem WhatsApp instalado, abre a escolha de app.
- O **card de preço** também é enviado direto pelo WhatsApp (imagem + texto), não mais pelo menu geral.
- Relatório "no mapa": cálculo pronto no `core`, falta a chave da API de mapas.

## Histórico de preços (decisão do fundador: vital para o projeto)

- **Nenhum preço é apagado da história.** A busca mostra só o que está dentro da validade (NF: 7 dias;
  PDV: até 30), mas toda criação, alteração ou exclusão em `cotacoes` vira uma linha em
  `historico_precos` (produto, preço, data, loja/CNPJ, nome e endereço do ponto de venda), mesmo que a
  cotação, a loja ou o usuário sejam excluídos depois. Ninguém altera nem apaga o histórico pelo app;
  por enquanto só o Admin lê. É a base para o histórico de preços completo no futuro.

## Nota Fiscal — regras gerais

- Uma chamada `enviar_nota_fiscal` grava todos os itens da nota de uma vez (depois da tela de
  confirmação única), com a data da compra (lida da Sefaz ou informada pelo usuário; padrão hoje). Limite técnico de 500 itens por nota, só para evitar abuso.
- Chave de acesso é opcional; se vier, precisa ter 44 dígitos e **não pode repetir** (mesma nota enviada
  duas vezes é recusada). O app também valida o dígito verificador (`ChaveAcessoNfe` no `core`).
- CPF do comprador não é pedido nem guardado em lugar nenhum.

## Encartes, Admin e promoções

- **⏸️ Envio de encarte pelo usuário: SUSPENSO** (decisão do fundador — vulnerável a preço errado
  ou inventado). A aba saiu do app, a função `publicar_encarte` não pode mais ser chamada pelo app/API
  (migração `20260924000900`) e o leitor (`LeitorEncarte`, no `core`, com testes) ficou guardado. O
  app anterior com a aba está no histórico do Git (commit `e9fc8a4`). Como funcionava:
- Encarte de usuário comum (**decisão do fundador: sem fila do Admin, sem digitação**):
  1. O usuário tira ou escolhe **até 5 fotos** (câmera ou galeria).
  2. O app **lê o texto das fotos no próprio celular** com o OCR do Google (ML Kit, modelo embutido no
     app: gratuito, sem internet, nada vai para terceiros). O `LeitorEncarte` do `core` usa a
     **posição** de cada linha para ligar cada preço ao nome do produto (nome acima ou à esquerda,
     nome em duas linhas, centavos em fonte menor "4," + "99", "De R$ 6,99 Por R$ 4,99" vale o
     "por", preço "kg"), e procura a validade impressa.
  3. **Uma tela de resumo** com os produtos e preços lidos: o usuário **só pode desmarcar** o que foi
     lido errado — não digita produto nem preço. Informa o estabelecimento (busca os cadastrados, ou
     nome livre + endereço) e confere a validade (lida do encarte ou escolhida no calendário).
  4. Ao confirmar, as fotos (reduzidas para 1600 px / JPEG 80%) vão para o bucket privado
     `encartes/<id-do-usuário>/…` (guardadas para conferência) e a função `publicar_encarte` grava os
     preços **direto na busca** (fonte `usuario_encarte`), validade = data do encarte (hoje até 30
     dias). Máx. 200 produtos por encarte e 10 encartes por usuário por dia; produto repetido entra uma vez.
  5. "Meus encartes" mostra o que o usuário publicou e quantos preços cada um gerou.
  - ⚠️ OCR de encarte erra (layout livre, letras decorativas). A confirmação do usuário é a trava; se
    a qualidade não bastar, o próximo passo é ler as fotos com IA de visão (mais precisa, mas tem custo
    por foto e precisa de uma chave de API guardada numa Edge Function do Supabase).
  - As funções de fila do Admin (`aprovar_encarte` / `rejeitar_encarte`) continuam no banco, mas o
    app não manda mais encartes para a fila.
- Encarte do próprio PDV usado como arte de banner: publicação imediata, não passa pela fila.
- Admin é definido **direto no banco** (ninguém consegue se promover pelo app).
- Promoção: segmentação por raio (a partir de uma loja) e/ou palavras-chave do termo buscado.
  Visualizações são contadas por `registrar_visualizacao_promocao`; ao esgotar, o banner sai.
- **Pix:** a criação da cobrança e o webhook do Mercado Pago ficarão numa Edge Function do Supabase
  (usa a chave secreta, nunca no app). O webhook chama `confirmar_pagamento`, que é idempotente.
- **Pagamento manual (até o Pix automático)** — migração `20261010001600`: o PDV cria a promoção
  (`criar_promocao`: título, texto, link, imagem, palavras-chave, pacote de 100/250/500 visualizações por
  R$ 10/25/50). Fica um pagamento `pendente`
  (provedor `manual`, máx. 5 em aberto); o app abre o WhatsApp do Tabelapp com o código do pedido. O Admin
  confere o Pix e toca em "Pago" (`admin_confirmar_pagamento` → `confirmar_pagamento`). O banner tocado
  abre o link do anunciante.
- **Encerrar promoção** (`encerrar_promocao`): sem pagamento confirmado, é apagada; com pagamento, sai
  do ar ("pausada") e fica no histórico financeiro.
- **Planilha do PDV:** Excel (.xlsx) ou .csv (Produto, Preço, Validade, OBS), lida no celular
  (`LeitorPlanilha`), validada linha a linha (`Planilha.validar`); antes de gravar, a prévia mostra
  novos/aumentos/baixas e o que ficaria fora do limite do plano (`pdv_salvar_precos` com `p_simular`). Linhas com
  erro ficam de fora. O app oferece um modelo .csv.
- **Dados do PDV editáveis** (`atualizar_pdv`, `atualizar_loja`): nome de exibição, site, endereço,
  telefone e WhatsApp. O WhatsApp da loja passa a ser o contato do card de preço.

## Lançamentos repetidos (migração `20261010001700`)

- **No banco:** o mesmo produto, no mesmo local, no mesmo dia e pelo mesmo preço é um lançamento só.
  Os repetidos que já existiam foram apagados (do banco e do histórico, por serem cópias idênticas) e
  um gatilho ignora os novos repetidos — a nota é aceita normalmente, só o item igual não entra.
  Dias ou preços diferentes continuam todos guardados.
- "Local" = loja cadastrada; sem loja, o CNPJ da nota; sem nota, nome + endereço digitados.
  "Dia" = data da compra na NF (nos outros, o dia do lançamento). O preço oficial do PDV já é um item
  só por loja e fica de fora.
- **Na busca:** para cada produto em cada local aparece só o lançamento mais recente (no empate, o
  preço oficial do PDV).

## Moderação do Admin (migração `20261013002100`)

- **Preços denunciados** (aba Admin): lista da visão `denuncias_mais_frequentes`, com os motivos.
  *Remover* apaga o preço da busca — o histórico guarda a linha como "excluido". *Manter* apaga as
  denúncias daquele preço (ele volta a poder ganhar o selo).
- **Remover qualquer preço:** para o Admin, o ⓘ do card mostra "Remover este preço", com confirmação.
- **Suspender um estabelecimento aprovado:** exige motivo. Nada é apagado: os preços oficiais e os
  banners só deixam de aparecer na busca, e o PDV não consegue publicar enquanto estiver suspenso. O dono
  vê "Cadastro suspenso" + motivo em "Meu negócio", com botão para falar no WhatsApp. *Reativar* devolve
  tudo como estava.
- Toda ação fica registrada na tabela `moderacoes` (só o Admin lê).

## Coordenadas das lojas (migração `20261013002200`)

- O app localiza o endereço da loja no próprio aparelho (Geocoder do Android, sem chave e sem custo) e
  grava a coordenada em `lojas` pela função `definir_coordenadas_loja` (dono do PDV ou Admin; só aceita
  ponto dentro do Brasil).
- Quando: ao abrir o painel do PDV (cobre loja recém-aprovada, endereço editado e lojas antigas). Mudou o
  endereço sem coordenada nova? O banco apaga a antiga (pino errado é pior que nenhum) e o painel localiza
  de novo.
- Endereço não encontrado: o dono toca em **"Estou na loja"** e a localização do celular vira o pino
  (`coordenadas_origem = 'aparelho'`). Pode usar também para ajustar um pino impreciso.
- Admin: botão **"Localizar lojas sem pino"** (função `admin_lojas_sem_coordenadas`).
- Com coordenada gravada, o mapa usa o ponto exato e a busca calcula a distância no card.

## Ajustes antes do lançamento (14/10/2026)

- **Sem "Faz parte de combo?"** no envio da NF (confundia). A coluna `parte_de_combo` continua no banco
  (sempre falsa para novos envios); os avisos de preço e o "Esse preço não confere" cobrem os combos.
- **Busca:** banner do tamanho de um card (124 dp), segundo banner no lugar do 5º card (os banners são
  intercalados entre os dois espaços), bloco de busca do mesmo tamanho (campo + botão único "Filtros" com
  ordenação e "Ver no mapa" + contador e aviso ao lado) e autocompletar igual ao da lista de compras.
- **Arte do banner:** 1200 × 400 px (3 × 1), JPG ou PNG até 10 MB; textos no centro (laterais podem ser
  cortadas em celulares estreitos).
- **Sem barreira de cidade:** textos sem "Petrópolis", cidade e UF obrigatórias no cadastro (sem padrão),
  localização de endereços em todo o Brasil. Continua só RJ: a leitura da NF (cada estado tem o seu portal
  da Sefaz) — ver pendências.
- **Empresa anunciante** (migrações `20261014002300` e `20261014002400`): conta CNPJ sem ponto de venda
  (produtor, marca, prestador). Mesmo tratamento do estabelecimento: CNPJ consultado na Receita, endereço da
  empresa e **comprovante do CNPJ obrigatório** (alvará, cartão CNPJ ou contrato social), aprovação do
  Admin. O endereço fica em `pdvs` (não vira loja: não aparece na busca nem no mapa). Telefone/WhatsApp
  obrigatório. No painel, só promoções. `pdvs.tipo` = `loja` | `anunciante`.
- **Correção:** CNPJ suspenso não pode ser recadastrado (o recadastro apagava o cadastro suspenso).

## Paleta escura (14/10/2026)

- Tema escuro único (não segue o sistema, sem cores dinâmicas do Android 12+). Todas as cores ficam em
  `ui/tema/Tema.kt` (`CoresTabelapp`); `res/values/colors.xml` espelha as poucas usadas fora do Compose.
- Preços sempre brancos e em negrito. Amarelo da marca só no título "Tabelapp" da busca e no contorno de
  2 dp dos dois banners (inclusive "Anuncie aqui") e do card mais barato (regra do selo inalterada).
- ~~Laranja~~ amarelo da marca (`Destaque`) para seleção, links e botões principais (trocado em
  16/10/2026, ver abaixo). Ícone do app na tela inicial mantém as cores da logomarca.

## Segurança (resumo)

- Nada é acessível sem login.
- Preços são visíveis para qualquer usuário logado, mas só são gravados pelas funções do banco.
- Listas, pagamentos e encartes enviados: cada um vê só os seus.
- `operacoes_log`, `status_catalogo` e `uso_pdv_mensal`: só o dono do PDV (e o Admin). `planos` e
  `configuracao_app`: só leitura no app. `interesse_planos`: o PDV insere e vê só o próprio.
- Colunas sensíveis (tipo de usuário → admin, contadores de visualização, status de pagamento) não
  podem ser alteradas pelo app.

## Pendências herdadas do briefing (seção 10)

- Fluxo do login por WhatsApp (o Supabase suporta OTP por WhatsApp via Twilio — avaliar custo).
- Notificação ao Admin sobre novas pendências.
- Chave da API de mapas (para o relatório "no mapa" da lista de compras).
- Política de privacidade e termos de uso (obrigatórios para publicar na Play Store).

## App da Google Play sem superfície de venda (16/10/2026)

Decisão do fundador, por causa da política de pagamentos da Google Play:

- **O app não vende nada.** Planos e anúncios são vendidos **fora do app** (site, WhatsApp, visita).
  A ativação continua **manual pelo Admin**.
- O PDV vê só o **estado**: "Plano: X", "Teste grátis até dd/mm", "Itens ativos X de Y",
  "Itens pausados: N" e, no limite, a mensagem neutra "Limite do plano atingido. Itens excedentes
  pausados." Sem preço, sem botão de compra, sem link de pagamento.
- Saíram do app: tela de planos com valores, "Assinar pelo WhatsApp", Pix, criação e pagamento de
  banner pelo PDV e o espaço "Anuncie aqui" (virou uma mensagem do Tabelapp, sem toque).
- **Banners:** o Admin cria o banner já no ar (Admin → Planos dos PDVs → Criar banner, função
  `admin_criar_banner`), com as visualizações combinadas fora do app. O dono edita texto, link,
  imagem e palavras-chave em "Meu negócio".
- WhatsApp no app só para suporte, falar com a loja e compartilhar preço.
- A tela do Admin mantém tudo (inclusive preços dos planos); só contas de Admin a veem.
- Termos e política: "as condições comerciais são informadas fora do aplicativo".
- Preços e contratação ficam no site (`site/planos.html`). O teste `app sem superficie de venda`
  (core) falha se algum texto do app voltar a falar de compra.

## Identidade visual: amarelo da marca e abertura (16/10/2026)

- **Um amarelo só:** `#FDDE03` (`CoresTabelapp.AmareloMarca` = `Destaque`) substitui o laranja e o antigo
  `#FFE000`. Aba ativa, links, ícones selecionados, botões cheios, pino selecionado do mapa e os
  contornos de 2 dp (banners e card mais barato) usam o mesmo amarelo.
- Fundo da aba ativa / containers de destaque: amarelo-escuro `#4A4100` (texto `#FFF3A6`); texto sobre
  botão amarelo: `#1A1600`. Contrastes: amarelo sobre o fundo 13,3:1; texto sobre o botão 13,5:1;
  ícone da aba ativa 7,6:1; vermelho `#B00000` sobre o amarelo 5,5:1. Preços continuam brancos.
- **Abertura:** tela toda amarela, a lupa da marca (vetor `drawable/lupa_marca.xml`: disco amarelo, aro
  e cabo pretos, cifrão `#B00000`), "Tabelapp" em vermelho escuro e "Quem pesquisa economiza".
  Android 12+: splash do sistema amarelo com a lupa; a abertura do app continua com a lupa no mesmo
  lugar e o texto entra (fade, 500 ms). Android 8 a 11: janela amarela e a lupa entra com zoom e fade.
- O ícone do app não mudou (amarelo `#FFE000` e cifrão `#C00000`: quase iguais aos novos).

## Página da loja e leitura só do que é público (28/10/2026)

- Tocar no nome de um comércio cadastrado abre a **Página da loja** (tela cheia): nome, loja, endereço
  (abre o mapa), WhatsApp, site, banners ativos do estabelecimento, busca dentro da loja e a **tabela
  oficial** (só itens ativos e válidos: não pausados, nem pelo limite do plano, nem vencidos). Preços de
  clientes (nota fiscal) continuam só na busca. "Compartilhar loja" usa o menu do Android (texto com nome,
  endereço, WhatsApp e o link do app).
- Banco: `pagina_loja`, `precos_da_loja`, `banners_da_loja` (security invoker, respeitam a RLS); só loja
  ativa de estabelecimento aprovado do tipo "loja". Banner exibido na página conta visualização.
- Privacidade: cada usuário só lê cadastros aprovados (mais o próprio; Admin lê todos); lojas de
  anunciante não são legíveis por terceiros; `razao_social` e `dono_id` deixaram de ser legíveis direto
  pela API (o dono e o Admin veem pelas funções `meus_pdvs`/`admin_*`).
- Busca: desempate entre notas da mesma loja no mesmo dia pela de número maior (a mais recente).

## Preço "no app" (clube de vantagens) em encarte e preço oficial (29/10/2026)

- Em preço de **encarte** (`usuario_encarte`) e **oficial** (`pdv_*`), o produto pode ter 2 preços: o do
  app/clube da loja (o menor) e o normal. `preco_centavos` é sempre o preço de pesquisa (ordem, "menor
  preço", filtros, histórico) e guarda o do app quando existir; o normal vai em `preco_normal_centavos`
  (com `preco_app = true`), não mais na OBS. **Nota Fiscal nunca tem preço no app** (regra no banco).
- Cartão: preço principal como sempre; abaixo, pequeno, "no app"; abaixo, menor e sem legenda, o normal.
  Leitor de tela: "R$ 5,98 no app. Preço normal R$ 6,99.". Folha do ⓘ: "Preço no app ou clube de
  vantagens da loja. Pode exigir cadastro." Compartilhar: "R$ 5,98 no app / R$ 6,99 normal".
- Repetição (`_ignorar_lancamento_repetido`) continua pela chave do preço de pesquisa; o histórico guarda
  também os dois campos.
- Automação do banco: migração só vai para produção a partir da **main** (ou rodando o workflow à mão).

## Versão 1.0.2 (30/10/2026)

- Entra: Página da loja, preço no app (encarte), "Como usar" no menu (saiu de "Quem somos"), "Minhas
  notas" e a estrutura de estados da NFC-e.
- **Minhas notas:** só consulta das notas que a própria pessoa enviou (`minhas_notas()`, security definer
  filtrando `enviado_por = auth.uid()`; a coluna `enviado_por` continua fechada para leitura direta).
  Devolve só o que é público no preço; nunca chave de acesso nem dado do comprador. Preço removido pela
  moderação some da lista (sai da tabela de preços).
- **Estados da NFC-e:** `EstadosNfce` no app (código da UF, consulta, domínio, leitor) e
  `configuracao_app.nfce_ufs_aceitas` no banco (começa com `["33"]`). SP e MG desligados até chegar o HTML
  real; nota de outro estado mostra "Por enquanto o Tabelapp lê notas do RJ. Outros estados chegam em breve."
- Política de privacidade: nova frase sobre "Minhas notas" (versão 2026-10-30). Segurança dos dados da
  Play: sem mudança (nenhum dado novo coletado).

## Versão 1.0.3 (03/11/2026)

- **Selo "no app"** (regra única no core, `PrecoExibido.temPrecoApp` / `normalRiscado`, e no banco):
  - dois preços → o menor é o principal, com o selo "no app"; o maior aparece riscado como "Preço normal";
  - só o preço do app → só o selo, sem nada riscado (o preço normal virou opcional);
  - Nota Fiscal (`usuario_nf`) nunca tem o selo: `temPrecoApp = precoApp && fonte != USUARIO_NF`
    (no banco, `buscar_cotacoes` devolve `preco_app and fonte <> 'usuario_nf'`);
  - o normal riscado só aparece se existir e for **maior** que o principal.
  Vale no card da busca, na página do produto e na Página da loja. Apps 1.0.1/1.0.2 continuam
  funcionando (preço só no app aparece neles como preço comum).
- **Card da busca menor:** nome em negrito, loja em azul claro (`CoresTabelapp.NomeLoja`, ~7:1 de
  contraste) e menor, preço em amarelo e negrito com a unidade, o selo e o normal riscado (pequeno).
  Sem o "+": o card inteiro abre a página do produto. O amarelo da marca virou a cor de preço do app
  inteiro (`CoresTabelapp.Preco = AmareloMarca`). `ALTURA_CARTAO` ficou só para banner e bloco de busca.
- **Página do produto** (tela cheia): banner pago do PDV (se houver, sem espaço vazio), nome, loja com
  "Ver loja ›" (Página da loja), bloco de preço, Local (abre o mapa) / Válido até (NF: "Preço praticado
  em") / Origem (Encarte, Nota Fiscal ou Preço oficial) / OBS, WhatsApp da loja, "Sobre este preço"
  (denunciar e, para o Admin, remover), gráfico e Compartilhar (mesmo texto de antes). Favoritos ficam
  para depois.
- **Gráfico de variação do preço:** histórico **geral do produto, em todas as lojas** em que ele
  apareceu (mesmo `produto_busca` e mesma unidade), a partir de `historico_precos`. Um ponto por dia: em
  cada local (loja cadastrada, CNPJ ou nome+endereço, `_local_historico`) vale o último lançamento do
  dia, e o ponto é a **média** entre os locais (arredondada para o centavo) — quem corrige o preço várias
  vezes no dia conta uma vez só. Ficam de fora: item de combo, exclusões e loja cadastrada inativa ou não
  aprovada. "Menor" e "Maior" no rodapé são do ponto do dia (média). Função
  `historico_preco_produto(p_cotacao_id)`: security definer, `search_path = ''`, só `authenticated`,
  devolve só `(data, preco_centavos, preco_app)` — nunca quem enviou nem a loja. Janela de **90 dias**,
  no máximo **30 pontos**, em ordem de data (NF usa a data da nota). Recebe o id do preço aberto (o
  produto e a unidade saem dele). Usa o preço principal (de pesquisa). Desenhado com Canvas do Compose
  (sem biblioteca nova); com menos de 2 pontos, mostra "Um único preço registrado até agora". Carrega à
  parte e nunca trava a página. (Primeira versão do PR era só da mesma loja; trocado a pedido.)

## Rede de lojas (1.0.3, 03/11/2026 — regra comercial do fundador)

- **Cada CNPJ é uma loja, com um único endereço**, e publica a sua tabela de preços. Cadastro, alvará,
  aprovação, suspensão, plano e teste grátis continuam por CNPJ. O banco não deixa um CNPJ ter mais de uma
  loja (`lojas_uma_por_pdv_uidx`), e o dono não cria nem apaga loja pelo app (a loja nasce no cadastro).
- **Empresa com várias lojas cadastra cada CNPJ separadamente, na mesma conta.** No app: "Meu negócio" →
  "Outra loja (CNPJ)"; com mais de um CNPJ, uma fileira no alto escolhe qual loja aparece.
- **Modo rede = os CNPJs da mesma conta (mesmo dono) em modo rede dividem uma tabela de preços.** Lançar,
  alterar, pausar ou excluir (no app ou por planilha) vale para todas as lojas da rede. Fora do modo rede,
  cada CNPJ tem a sua tabela. **Não há regra de raiz do CNPJ**: quem responde pelas empresas é o dono da
  conta (decisão do fundador). Uma rede é uma conta; quem quiser duas redes separadas usa duas contas.
- Cadastro novo já vem em modo rede (padrão de antes). Liga/desliga no cartão "Modo rede" do painel (só
  aparece com mais de um CNPJ aprovado), sempre com confirmação, pela função `pdv_definir_modo_rede`.
- **Entrar na rede** (aprovação de um CNPJ novo, reativação depois de suspensão ou ligar o modo rede): a
  loja recebe a tabela da rede — no mesmo produto, **vale o preço da rede** — e os produtos que só ela
  tinha vão para as outras lojas da rede. Nada é apagado. **Sair da rede:** a loja fica com uma cópia e
  passa a ter tabela própria.
- **Plano por loja, também na rede** (decisão do fundador): uma rede com 5 lojas paga 5 planos. A tabela
  da rede é uma só, mas cada loja aparece na busca só até o limite do **próprio** plano: ficam no ar os itens
  atualizados mais recentemente, e o resto fica "pausado pelo limite" naquela loja (nunca apagado). Criar ou
  reativar item confere o limite do CNPJ que está no painel; pelo CNPJ com plano maior, a tabela da rede
  pode crescer, e as lojas com plano menor mostram só a parte que o plano delas cobre.
- Busca, página da loja, Nota Fiscal e gráfico não mudam: cada loja continua aparecendo com o seu endereço.

## Versão 1.0.4 (09/11/2026)

- **Aba "Ler nota" em destaque:** a antiga "Enviar preços" virou "Ler nota", com o ícone de QR Code escuro dentro
  de uma pílula amarela da marca (sempre amarela, um pouco maior que os outros ícones), nas contas CPF, CNPJ e
  Admin. Leitor de tela: "Ler nota fiscal".
- **Câmera direta:** cada toque na aba amarela, com a tela de início sem nota em andamento, abre o leitor de QR
  Code do Google (mesma permissão e erros de antes). Uma vez por toque, nunca em loop; não abre ao girar a tela
  nem recriar a tela, com nota em andamento ou no modo demonstração. Ao cancelar, a tela de início (compacta)
  já mostra "Ler QR Code" e a "Entrada manual" sem rolar.
- **Nota incompatível:** QR que não é NFC-e reconhecida, chave com dígito verificador inválido, página da Sefaz
  de outra nota e página sem os produtos mostram "Esta nota não está compatível com o sistema da SeFaz." e, menor,
  "Isso acontece com algumas notas, mesmo direto no site da SeFaz. Você pode tentar outra nota." — sem acusar a
  loja nem a pessoa. Os botões continuam (tentar de novo, preencher manualmente, enviar página para análise);
  chave inválida só tem "Enviar outra nota". Sem internet, Sefaz fora, câmera negada, outro estado, nota já
  enviada e limite diário continuam como antes. Nada novo é gravado no banco sobre a nota com problema
  (`ProblemaNota` no core decide a mensagem).
- **Leitor de encartes na aba Admin:** adiado (ver `docs/PENDENCIAS.md`); nada dele ficou no app nem no banco.
- **Arte de compartilhar:** a lupa da marca aparece sempre, na faixa amarela ao lado de "Tabelapp"; a Tabelinha
  (mascote, desenho original, sem alteração) sai do rodapé vermelho no canto direito, com a chamada à esquerda.
  Regra do "no app" também na arte (selo; preço normal riscado ao lado quando houver; NF sem selo). Textos
  longos cortam com reticências e nada sai da imagem. Prévias geradas por teste (Robolectric) na CI.
- **Aviso de versão nova (Play Store, modo flexível):** ao abrir o app, a API de atualização dentro do app
  (`app-update-ktx`) pergunta à Play se há versão nova. Se houver, aparece uma faixa discreta embaixo,
  "Nova versão do Tabelapp disponível", com "Atualizar" e "Agora não". Atualizar baixa em segundo plano; ao
  terminar, a faixa mostra "Reiniciar para concluir". "Agora não" (ou recusar na tela da Play) não repete no
  mesmo dia. Nunca aparece na aba "Ler nota", para não interromper a leitura da nota nem o envio dos preços.
  Toda falha (sem Play Store, sem internet, app instalado fora da Play, como o APK do CI) é silenciosa e o app
  segue normal. No modo demonstração a API não é chamada. Regra em `AvisoAtualizacao` (core), com teste.

## Vitrine pública do PDV — Fase 1 (09/12/2026)

- **Link por PDV:** `tabelapp.github.io/App/loja/?<slug>`. O formato `/loja/<slug>` também funciona: a página
  404 do site leva para o link certo, porque o GitHub Pages não tem endereços dinâmicos. O slug sai do nome
  fantasia na aprovação (nome repetido ganha `-2`, `-3`), é único e só o Admin muda (`admin_definir_slug`).
- **Página pública, sem login, só daquele PDV:** logo (ou as iniciais, enquanto não houver logo), nome,
  endereço (abre o mapa), horário, "Chamar no WhatsApp", Destaques (banners), Ofertas (itens com a estrelinha)
  e a tabela de preços com busca. Rodapé fixo: "Preços informados pela loja, sujeitos a alteração. Confirme na
  loja." e "Instalar o Tabelapp". Só preços informados pela loja; preços de nota fiscal enviados por usuários
  nunca aparecem. Valem as regras da busca (validade, pausado, limite do plano). Loja suspensa: a vitrine some.
- **Acesso aos dados:** só pelas funções `vitrine_loja`, `vitrine_destaques`, `vitrine_precos` e
  `vitrine_registrar_visualizacao` (executáveis pela chave anônima). Nenhuma tabela foi aberta para a chave
  anônima e nenhuma política (RLS) de tabela mudou. Nunca saem CNPJ, razão social, dono, alvará, plano nem
  dados da Receita. A chave pública do Supabase vai para o site pela ação "Site", a partir dos secrets.
- **Estrelinha (ofertas):** o PDV marca no painel (`pdv_destacar_item`); em modo rede vale para todas as lojas
  da rede. **Logo:** o PDV envia no painel (pasta pública `logos/<pdv>/`, reduzida para 512 px). **Horário:**
  campo em "Editar dados".
- **Banners na vitrine:** aparecem os ativos e os esgotados (sem crédito o banner continua na vitrine). Cada
  exibição desconta 1 visualização enquanto houver crédito, no máximo 60 por hora por banner. O visitante não
  tem login e nada pessoal é gravado, então o limite por hora impede gastar os créditos de alguém
  recarregando a página. O navegador também só conta uma vez por dia (marca local).
- **Segurança extra:** saiu a permissão de leitura que sobrava para a chave anônima em `historico_precos`,
  `nomes_pdv` e `sugestoes_nome_pdv` (o RLS já devolvia zero linhas).

## Versão 1.0.5 (09/12/2026)

- **Ícone de origem do preço no card** (Buscar e "Últimos preços lançados"): círculo de 40 dp, cinza neutro
  (branco translúcido sobre o card), ícone de 22 dp em cinza claro, no canto inferior direito e centralizado na
  linha do preço. Nota fiscal = cupom com esboço de QR Code (vetor próprio, `IconeCupomQr`); encarte =
  documento com linhas (`Description`); tabela da loja = etiqueta (`LocalOffer`). Tocar mostra o texto
  ("Preço de nota fiscal", "Preço de encarte", "Preço da tabela da loja") num aviso curto (Toast, ~2 s) e não
  abre o produto. A origem é a mesma `Fonte` da linha "Origem" da página do produto (`OrigemPreco` no core);
  valor desconhecido ou vazio = sem ícone. O ícone fica por cima do card: o card tem exatamente a mesma altura
  (teste com nome em duas linhas, fonte em 130% e tela de 300 dp).
- Manifest: `android.hardware.screen.portrait` como não obrigatório (o app não some da Play em aparelhos sem
  modo retrato).


## Vitrine — Fase 2: lista e pré-venda pelo WhatsApp (versão 1.0.6, 10/12/2026)

- **Onde:** na vitrine do site (`loja/?<slug>`) e na tela da loja do app. O cliente toca em "Adicionar", ajusta
  com − e +, vê a barra "N itens · Total estimado" e abre "Meu pedido".
- **Envio:** "Enviar pedido para a loja" abre o WhatsApp **do próprio cliente** (`https://wa.me/55DDDNUMERO?text=...`)
  com a mensagem pronta para o número da loja. O cliente confere e envia. **O Tabelapp não envia nada sozinho e
  nada do pedido vai para o banco.**
- **Mensagem** (igual no site e no app; regra em `core/PedidoWhatsApp.kt` e repetida em `site/loja/vitrine.js`):
  "Olá! Montei este pedido pelo Tabelapp:", uma linha por item ("2x Arroz 5kg - R$ 19,98"; por kg:
  "2x Picanha (kg) - R$ 119,80"), "Total estimado: R$ X" e "Preços do Tabelapp, sujeitos a confirmação. Podemos
  combinar entrega/pagamento?". Item "a partir de" entra com o preço mostrado; preço "no app" da loja entra com o preço normal (quando existe),
  porque quem pede pelo WhatsApp não usa o app da loja.
- **Lista só no aparelho:** no site, `localStorage` do navegador; no app, preferências locais (`PedidoLocal`).
  Uma lista por loja, sem login. Ao voltar, cada item pega o preço de hoje e o que saiu da tabela sai da lista.
  Limites: 99 por item e 100 itens. A "Lista de compras" do app continua separada e igual.
- **Total é estimativa:** "O total é só uma estimativa. A loja confirma os preços." na tela e "sujeitos a
  confirmação" na mensagem.
- **Interruptor de plano** (`configuracao_app`, chave `pedido_whatsapp`): `"todos"` (valor inicial, liberado para
  todos), `"pagos"` (plano efetivo diferente de grátis; o período de parceiro fundador conta como pago) ou
  `"nenhum"`. Para mudar, uma linha no SQL Editor, sem nova versão do app:
  `update public.configuracao_app set valor = '"pagos"' where chave = 'pedido_whatsapp';`
- **Banco:** só o interruptor e as funções `vitrine_pedido_liberado(slug)` (site) e `pedido_liberado(loja)` (app),
  que respondem sim ou não. Nenhuma função existente mudou (o app 1.0.5 segue igual), nenhuma tabela nova.
  Sem pedido liberado, ou loja sem WhatsApp, a vitrine fica como na Fase 1.

## Logomarca do PDV no app (versão 1.0.6, 10/12/2026)

- **"Meu negócio":** a logomarca (círculo de 48 dp) fica no alto, à esquerda do nome da loja aberta. Sem logomarca,
  só o nome, como antes. Nome longo quebra em linhas sem cortar e sem empurrar a logomarca.
- **Cartão "Minha vitrine":** prévia em círculo (72 dp), igual à vitrine web; sem logomarca, "Sem logomarca ainda".
- **Envio com confirmação:** "Enviando a logomarca..." com o botão desabilitado (um envio por vez); ao terminar, a
  prévia troca na hora e a faixa verde "Logomarca recebida! Ela já aparece na sua vitrine." fica no cartão até sair
  da tela. Falha de rede: faixa vermelha com "Tentar de novo" (reenvia a mesma imagem). Recusa da pasta: mensagem
  própria (grande demais ou formato não aceito). Imagem ilegível: "Escolha outra".
- **Palavra "logomarca"** em tudo que o usuário vê (app e texto alternativo da imagem na vitrine). Nomes internos
  (`logo_path`, pasta `logos`, `enviarLogo`) continuam iguais.
- **Troca apaga a anterior:** depois de gravar a nova no cadastro, o app apaga os outros arquivos da pasta
  `logos/<pdv>/` (a regra `logos_escrita` só deixa o dono mexer na própria pasta). Falha na limpeza não atrapalha.
- **Banco** (migração `20261210003800_logomarca.sql`): função `minha_logomarca(pdv)` (só o dono) e os limites da
  pasta `logos` registrados (1 MB; PNG, JPEG ou WEBP — já eram assim no painel do Supabase).

## Pré-venda pelo WhatsApp opcional por PDV (versão 1.0.6, 10/12/2026)

- **Opção do PDV:** "Receber pedidos pelo WhatsApp", no cartão "Minha vitrine" de "Meu negócio", com o texto
  "Seus clientes poderão montar uma lista e enviar para o seu WhatsApp. Você fecha os detalhes direto com eles."
  **Desligada por padrão**, inclusive para as lojas que já existiam. Só o dono do PDV liga ou desliga.
- **A lista aparece na vitrine (site e app) só quando tudo vale ao mesmo tempo:** o PDV ligou a opção; o interruptor
  geral `pedido_whatsapp` permite (`"todos"`, ou `"pagos"` com plano pago; `"nenhum"` desliga para todos); e a loja
  tem WhatsApp válido. Opção desligada: sem botões + e −, sem lista e sem total; só a tabela e "Chamar no WhatsApp".
- **WhatsApp válido = mesma regra do link wa.me** (`PedidoWhatsApp.numero` no app, `numeroLoja` no site,
  `_whatsapp_valido` no banco): só os dígitos do campo WhatsApp da loja, de 10 a 13. Telefone fixo não conta.
  Os casos ficam em `supabase/tests/casos_whatsapp.csv`, lido pelo teste do banco e pelo teste do app.
- **Ligar sem WhatsApp:** a chave fica bloqueada com o aviso "Cadastre o WhatsApp da loja em "Editar dados" para
  ligar esta opção." e o atalho "Editar dados". O banco também recusa (`sem_whatsapp`). Desligar funciona sempre.
- **Interruptor em `"pagos"` e plano grátis:** o PDV consegue ligar; o cartão mostra "Disponível nos planos pagos."
  e a lista só aparece quando o plano for pago.
- **Admin:** em "Planos dos PDVs", a contagem "N PDVs recebem pedidos pelo WhatsApp" e o selo verde "Pedidos pelo
  WhatsApp" no cartão de cada PDV que ligou (com "(loja sem WhatsApp válido)" quando o número sumiu).
- **Banco** (migração `20261210003900_pedido_opcional.sql`): coluna `pdvs.aceita_pedido_whatsapp` (padrão falso);
  funções `definir_pedido_whatsapp` e `minha_opcao_pedido` (só o dono), `admin_pdvs_pedido_whatsapp` (só Admin);
  `vitrine_pedido_liberado` e `pedido_liberado` passam a exigir a opção e o WhatsApp válido (mesma assinatura).
  Nada novo aberto para a chave anônima; o app 1.0.5 não usa nenhuma dessas funções.
