// Vitrine da loja: lê o slug do endereço (loja/?<slug>), busca os dados públicos pelas funções
// vitrine_loja, vitrine_destaques e vitrine_precos e monta a página. Todo texto entra como
// textContent (nada do que a loja escreve vira código na página).
//
// Pedido pelo WhatsApp (Fase 2): o cliente monta a lista e o WhatsApp DELE abre com a mensagem
// pronta para a loja. A lista fica só neste navegador (localStorage); nada vai para o servidor.
// A mensagem segue a mesma regra do app (core/PedidoWhatsApp.kt).
(function () {
  'use strict';
  const cfg = window.TABELAPP_SUPABASE || {};
  const raiz = document.getElementById('vitrine');
  const slug = decodeURIComponent((location.search.slice(1).split('&')[0] || '').split('=').pop()).trim().toLowerCase();
  const reais = new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' });
  const SUFIXO = { kg: 'kg', litro: 'litro', metro: 'metro', m2: 'm²', hora: 'hora', visita: 'visita', diaria: 'diária', servico: 'serviço' };

  function el(tag, classe, texto) {
    const e = document.createElement(tag);
    if (classe) e.className = classe;
    if (texto != null) e.textContent = texto;
    return e;
  }
  function mensagem(texto) {
    raiz.replaceChildren(el('p', 'estado', texto));
  }
  function normalizar(t) {
    return (t || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/\s+/g, ' ').trim();
  }
  function data(iso) {
    const [a, m, d] = (iso || '').split('-');
    return d && m ? `${d}/${m}` : '';
  }
  async function rpc(nome, corpo) {
    const r = await fetch(`${cfg.url}/rest/v1/rpc/${nome}`, {
      method: 'POST',
      headers: { apikey: cfg.chave, Authorization: `Bearer ${cfg.chave}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(corpo),
    });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    return r.status === 204 ? null : r.json();
  }
  function publico(bucket, caminho) {
    return `${cfg.url}/storage/v1/object/public/${bucket}/${caminho.split('/').map(encodeURIComponent).join('/')}`;
  }
  function linkWhatsApp(numero, nome) {
    let n = (numero || '').replace(/\D/g, '');
    if (!n) return null;
    if (n.length <= 11) n = '55' + n;
    return `https://wa.me/${n}?text=${encodeURIComponent(`Olá! Vi a vitrine da ${nome} no Tabelapp.`)}`;
  }
  function seguro(url) {
    return /^https?:\/\//i.test(url || '') ? url : null;
  }

  function cabecalho(l) {
    const box = el('section');
    const linha = el('div', 'loja');
    if (l.logo_path) {
      const img = el('img', 'logo');
      img.src = publico('logos', l.logo_path);
      img.alt = `Logomarca da ${l.nome}`;
      img.width = 64; img.height = 64;
      linha.append(img);
    } else {
      const iniciais = l.nome.split(/\s+/).filter(Boolean).slice(0, 2).map((p) => p[0]).join('').toUpperCase();
      const ini = el('div', 'iniciais', iniciais || 'T');
      ini.setAttribute('aria-hidden', 'true');
      linha.append(ini);
    }
    linha.append(el('h1', null, l.nome));
    box.append(linha);
    const dados = el('div', 'dados');
    if (l.endereco) {
      const p = el('p');
      if (l.latitude != null && l.longitude != null) {
        const a = el('a', null, l.endereco);
        a.href = `https://www.google.com/maps/search/?api=1&query=${l.latitude},${l.longitude}`;
        a.rel = 'noopener';
        p.append(a);
      } else {
        p.textContent = l.endereco;
      }
      dados.append(p);
    }
    if (l.horario) dados.append(el('p', null, `Horário: ${l.horario}`));
    box.append(dados);
    const zap = linkWhatsApp(l.whatsapp, l.nome);
    if (zap) {
      const b = el('a', 'botao whatsapp', 'Chamar no WhatsApp');
      b.href = zap; b.rel = 'noopener';
      box.append(b);
    }
    return box;
  }

  // ---------- Pedido pelo WhatsApp ----------
  const PEDIDO = {
    abertura: 'Olá! Montei este pedido pelo Tabelapp:',
    fechamento: 'Preços do Tabelapp, sujeitos a confirmação. Podemos combinar entrega/pagamento?',
    aviso: 'O total é só uma estimativa. A loja confirma os preços.',
    qtdMax: 99,
    itensMax: 100,
  };
  const pedido = { ativo: false, numero: null, lista: [], ouvintes: [] };

  // "R$ 1.234,56" (igual ao Dinheiro.formatar do app, com espaço comum).
  function dinheiro(centavos) {
    const reaisTxt = String(Math.floor(Math.abs(centavos) / 100)).replace(/\B(?=(\d{3})+(?!\d))/g, '.');
    return `${centavos < 0 ? '-' : ''}R$ ${reaisTxt},${String(Math.abs(centavos) % 100).padStart(2, '0')}`;
  }
  function numeroLoja(telefone) {
    let d = (telefone || '').replace(/\D/g, '');
    if (d.length === 10 || d.length === 11) d = '55' + d;
    return d.length >= 12 && d.length <= 13 ? d : null;
  }
  function chavePedido() { return `pedido-${slug}`; }
  function guardar() {
    try { localStorage.setItem(chavePedido(), JSON.stringify(pedido.lista)); } catch (e) { /* sem armazenamento: só nesta visita */ }
  }
  function lerGuardado() {
    try { return JSON.parse(localStorage.getItem(chavePedido()) || '[]') || []; } catch (e) { return []; }
  }
  function quantidade(produto) {
    const k = normalizar(produto);
    const achado = pedido.lista.find((x) => normalizar(x.produto) === k);
    return achado ? achado.quantidade : 0;
  }
  function alterar(item, delta) {
    const k = normalizar(item.produto);
    const i = pedido.lista.findIndex((x) => normalizar(x.produto) === k);
    const atual = i >= 0 ? pedido.lista[i].quantidade : 0;
    const nova = Math.max(0, Math.min(PEDIDO.qtdMax, atual + delta));
    if (i < 0 && (nova === 0 || pedido.lista.length >= PEDIDO.itensMax)) return;
    if (nova === 0) pedido.lista.splice(i, 1);
    else if (i >= 0) pedido.lista[i].quantidade = nova;
    else pedido.lista.push({ produto: item.produto, preco_centavos: precoPedido(item), unidade: item.unidade, quantidade: nova });
    guardar();
    pedido.ouvintes.forEach((f) => f());
  }
  function linhaPedido(x) {
    const un = SUFIXO[x.unidade] && x.unidade !== 'unidade' ? ` (${SUFIXO[x.unidade]})` : '';
    return `${x.quantidade}x ${x.produto.trim()}${un} - ${dinheiro(x.preco_centavos * x.quantidade)}`;
  }
  // Preço "no app" da loja: no pedido vale o preço normal (quando existe), igual ao app.
  function precoPedido(i) {
    return i.preco_app && i.preco_normal_centavos > i.preco_centavos ? i.preco_normal_centavos : i.preco_centavos;
  }
  function totalCentavos() { return pedido.lista.reduce((t, x) => t + x.preco_centavos * x.quantidade, 0); }
  function contagem() { return pedido.lista.reduce((t, x) => t + x.quantidade, 0); }
  function mensagemPedido() {
    return [PEDIDO.abertura, ...pedido.lista.map(linhaPedido), `Total estimado: ${dinheiro(totalCentavos())}`, PEDIDO.fechamento].join('\n');
  }

  // Botão "Adicionar" que vira "− 2 +" depois do primeiro toque.
  function controleQuantidade(item) {
    const box = el('div', 'qtd');
    function desenhar() {
      const q = quantidade(item.produto);
      if (!q) {
        const add = el('button', 'adicionar', 'Adicionar');
        add.type = 'button';
        add.setAttribute('aria-label', `Adicionar ${item.produto} ao pedido`);
        add.addEventListener('click', () => alterar(item, +1));
        box.replaceChildren(add);
        return;
      }
      const menos = el('button', 'passo', '−');
      menos.type = 'button';
      menos.setAttribute('aria-label', `Tirar um ${item.produto}`);
      menos.addEventListener('click', () => alterar(item, -1));
      const n = el('span', 'numero', String(q));
      n.setAttribute('aria-label', `${q} no pedido`);
      const mais = el('button', 'passo', '+');
      mais.type = 'button';
      mais.setAttribute('aria-label', `Mais um ${item.produto}`);
      mais.disabled = q >= PEDIDO.qtdMax;
      mais.addEventListener('click', () => alterar(item, +1));
      box.replaceChildren(menos, n, mais);
    }
    pedido.ouvintes.push(desenhar);
    desenhar();
    return box;
  }

  function barraPedido() {
    const barra = el('div', 'pedido-barra');
    barra.hidden = true;
    const resumo = el('p', 'resumo');
    const ver = el('button', 'botao', 'Ver pedido');
    ver.type = 'button';
    ver.addEventListener('click', abrirPedido);
    barra.append(resumo, ver);
    pedido.ouvintes.push(() => {
      const q = contagem();
      barra.hidden = q === 0;
      resumo.replaceChildren(
        el('strong', null, `${q} ${q === 1 ? 'item' : 'itens'}`),
        document.createTextNode(' · Total estimado '),
        el('span', 'valor-total', dinheiro(totalCentavos())),
      );
      ajustarEspaco();
    });
    return barra;
  }

  let dialogo = null;
  function abrirPedido() {
    if (!dialogo) {
      dialogo = el('dialog', 'pedido');
      dialogo.setAttribute('aria-labelledby', 'pedido-titulo');
      document.body.append(dialogo);
      pedido.ouvintes.push(() => { if (dialogo.open) desenharPedido(); });
    }
    desenharPedido();
    if (typeof dialogo.showModal === 'function') dialogo.showModal(); else dialogo.setAttribute('open', '');
  }
  function fecharPedido() {
    if (typeof dialogo.close === 'function') dialogo.close(); else dialogo.removeAttribute('open');
  }
  function desenharPedido() {
    const topo = el('div', 'pedido-topo');
    const titulo = el('h2', null, 'Meu pedido');
    titulo.id = 'pedido-titulo';
    const fechar = el('button', 'fechar', '×');
    fechar.type = 'button';
    fechar.setAttribute('aria-label', 'Fechar');
    fechar.addEventListener('click', fecharPedido);
    topo.append(titulo, fechar);
    const partes = [topo];
    if (!pedido.lista.length) {
      partes.push(el('p', 'vazio', 'Sua lista está vazia. Toque em "Adicionar" nos produtos.'));
    } else {
      const ul = el('ul', 'pedido-itens');
      pedido.lista.forEach((x) => {
        const li = el('li');
        const nome = el('span', 'nome', x.produto);
        const un = SUFIXO[x.unidade] ? ` / ${SUFIXO[x.unidade]}` : '';
        nome.append(el('span', 'det', `${dinheiro(x.preco_centavos)}${un} · subtotal ${dinheiro(x.preco_centavos * x.quantidade)}`));
        li.append(nome, controleSoltos(x));
        ul.append(li);
      });
      partes.push(ul);
      partes.push(el('p', 'pedido-total', `Total estimado: ${dinheiro(totalCentavos())}`));
      partes.push(el('p', 'pedido-aviso', PEDIDO.aviso));
      const enviar = el('a', 'botao whatsapp', 'Enviar pedido para a loja');
      enviar.href = `https://wa.me/${pedido.numero}?text=${encodeURIComponent(mensagemPedido())}`;
      enviar.rel = 'noopener';
      enviar.target = '_blank';
      partes.push(enviar);
      partes.push(el('p', 'pedido-nota', 'Abre o seu WhatsApp com a mensagem pronta. Você confere e envia. O Tabelapp não envia nada sozinho.'));
      const limpar = el('button', 'limpar', 'Limpar a lista');
      limpar.type = 'button';
      limpar.addEventListener('click', () => {
        pedido.lista = [];
        guardar();
        pedido.ouvintes.forEach((f) => f());
      });
      partes.push(limpar);
    }
    const voltar = el('button', 'botao continuar', 'Continuar escolhendo');
    voltar.type = 'button';
    voltar.addEventListener('click', fecharPedido);
    partes.push(voltar);
    dialogo.replaceChildren(...partes);
  }
  // − n + dentro da lista (o item salvo já tem preço e unidade).
  function controleSoltos(x) {
    const box = el('div', 'qtd');
    const menos = el('button', 'passo', '−');
    menos.type = 'button';
    menos.setAttribute('aria-label', `Tirar um ${x.produto}`);
    menos.addEventListener('click', () => alterar(x, -1));
    const mais = el('button', 'passo', '+');
    mais.type = 'button';
    mais.setAttribute('aria-label', `Mais um ${x.produto}`);
    mais.disabled = x.quantidade >= PEDIDO.qtdMax;
    mais.addEventListener('click', () => alterar(x, +1));
    box.append(menos, el('span', 'numero', String(x.quantidade)), mais);
    return box;
  }
  // O rodapé fixo cresce com a barra do pedido: a página ganha espaço embaixo para nada ficar escondido.
  function ajustarEspaco() {
    const rodape = document.querySelector('.rodape-fixo');
    if (rodape) raiz.style.paddingBottom = `${rodape.offsetHeight + 24}px`;
  }

  function linhaItem(i) {
    const li = el('li', i.destaque ? 'item oferta' : 'item');
    const nome = el('span', 'nome', i.produto);
    const det = [];
    if (i.destaque && i.validade) det.push(`Oferta válida até ${data(i.validade)}`);
    if (i.obs) det.push(i.obs);
    if (det.length) nome.append(el('span', 'det', det.join(' · ')));
    const preco = el('span', 'preco');
    const valor = el('span', 'valor');
    if (i.a_partir_de) valor.append(el('small', null, 'a partir de '));
    valor.append(document.createTextNode(reais.format(i.preco_centavos / 100)));
    if (SUFIXO[i.unidade]) valor.append(el('small', null, ` / ${SUFIXO[i.unidade]}`));
    preco.append(valor);
    if (i.preco_app) {
      preco.append(document.createElement('br'), el('span', 'selo', 'no app'));
      if (i.preco_normal_centavos) preco.append(el('span', 'normal', reais.format(i.preco_normal_centavos / 100)));
    }
    li.append(nome, preco);
    if (pedido.ativo) li.append(controleQuantidade(i));
    return li;
  }

  function destaques(banners) {
    const s = el('section');
    s.append(el('h2', null, 'Destaques'));
    const grade = el('div', 'banners');
    banners.forEach((b) => {
      const link = seguro(b.link);
      const c = el(link ? 'a' : 'div', 'banner');
      if (link) { c.href = link; c.rel = 'noopener'; }
      if (b.arte_path) {
        const img = el('img');
        img.src = publico('promocoes', b.arte_path);
        img.alt = b.titulo;
        img.loading = 'lazy'; img.decoding = 'async';
        c.append(img);
      }
      const t = el('div', 'texto');
      t.append(el('strong', null, b.titulo));
      if (b.descricao) t.append(el('span', null, b.descricao));
      c.append(t);
      grade.append(c);
    });
    s.append(grade);
    return s;
  }

  function tabela(itens) {
    const s = el('section');
    s.append(el('h2', null, `Tabela de preços (${itens.length})`));
    const busca = el('input', 'busca');
    busca.type = 'search';
    busca.placeholder = 'Buscar produto';
    busca.setAttribute('aria-label', 'Buscar produto na tabela de preços');
    const lista = el('ul', 'itens');
    const vazio = el('p', 'vazio', 'Nenhum produto com esse nome.');
    const indice = itens.map((i) => [normalizar(i.produto), linhaItem(i)]);
    function filtrar() {
      const palavras = normalizar(busca.value).split(/\s+/).filter(Boolean);
      const visiveis = indice.filter(([n]) => palavras.every((p) => n.includes(p)));
      lista.replaceChildren(...visiveis.map(([, li]) => li));
      vazio.hidden = visiveis.length > 0;
    }
    busca.addEventListener('input', filtrar);
    filtrar();
    s.append(busca, lista, vazio);
    return s;
  }

  function contarVisualizacao(banners) {
    // Uma vez por dia neste navegador (só uma marca local; nada pessoal vai para o servidor).
    if (!banners.length) return;
    const chave = `vitrine-vista-${slug}-${new Date().toISOString().slice(0, 10)}`;
    try {
      if (localStorage.getItem(chave)) return;
      localStorage.setItem(chave, '1');
    } catch (e) { /* sem armazenamento local: conta mesmo assim */ }
    rpc('vitrine_registrar_visualizacao', { p_slug: slug }).catch(() => {});
  }

  async function iniciar() {
    if (!slug) return mensagem('Endereço da vitrine incompleto. Peça o link de novo à loja.');
    if (!cfg.url || !cfg.chave) return mensagem('Vitrine indisponível no momento. Tente mais tarde.');
    try {
      const [lojas, banners, itens, liberado] = await Promise.all([
        rpc('vitrine_loja', { p_slug: slug }),
        rpc('vitrine_destaques', { p_slug: slug }),
        rpc('vitrine_precos', { p_slug: slug, p_limite: 500 }),
        // Interruptor de plano no banco; se falhar, a vitrine abre sem o pedido.
        rpc('vitrine_pedido_liberado', { p_slug: slug }).catch(() => false),
      ]);
      const loja = (lojas || [])[0];
      if (!loja) return mensagem('Vitrine não encontrada. Confira o link com a loja.');
      document.title = `${loja.nome} — Vitrine no Tabelapp`;
      pedido.numero = numeroLoja(loja.whatsapp);
      pedido.ativo = liberado === true && !!pedido.numero && !!(itens && itens.length);
      if (pedido.ativo) {
        // Volta a lista guardada com o preço de hoje; o que saiu da tabela sai da lista.
        const hoje = new Map(itens.map((i) => [normalizar(i.produto), i]));
        pedido.lista = lerGuardado()
          .filter((x) => x && hoje.has(normalizar(x.produto)))
          .map((x) => {
            const i = hoje.get(normalizar(x.produto));
            return { produto: i.produto, preco_centavos: precoPedido(i), unidade: i.unidade,
              quantidade: Math.max(1, Math.min(PEDIDO.qtdMax, parseInt(x.quantidade, 10) || 1)) };
          })
          .slice(0, PEDIDO.itensMax);
        guardar();
        document.querySelector('.rodape-fixo').prepend(barraPedido());
      }
      const partes = [cabecalho(loja)];
      if (banners && banners.length) partes.push(destaques(banners));
      const ofertas = (itens || []).filter((i) => i.destaque);
      if (ofertas.length) {
        const s = el('section');
        s.append(el('h2', null, 'Ofertas'));
        const ul = el('ul', 'itens');
        ofertas.forEach((i) => ul.append(linhaItem(i)));
        s.append(ul);
        partes.push(s);
      }
      partes.push(itens && itens.length ? tabela(itens) : el('p', 'vazio', 'Esta loja ainda não publicou preços.'));
      raiz.replaceChildren(...partes);
      pedido.ouvintes.forEach((f) => f());
      contarVisualizacao(banners || []);
    } catch (e) {
      mensagem('Não deu para carregar a vitrine agora. Confira a internet e tente de novo.');
    }
  }
  iniciar();
})();
