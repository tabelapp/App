// Vitrine da loja: lê o slug do endereço (loja/?<slug>), busca os dados públicos pelas funções
// vitrine_loja, vitrine_destaques e vitrine_precos e monta a página. Todo texto entra como
// textContent (nada do que a loja escreve vira código na página).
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
    return (t || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();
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
      img.alt = `Logo da ${l.nome}`;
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
      const [lojas, banners, itens] = await Promise.all([
        rpc('vitrine_loja', { p_slug: slug }),
        rpc('vitrine_destaques', { p_slug: slug }),
        rpc('vitrine_precos', { p_slug: slug, p_limite: 500 }),
      ]);
      const loja = (lojas || [])[0];
      if (!loja) return mensagem('Vitrine não encontrada. Confira o link com a loja.');
      document.title = `${loja.nome} — Vitrine no Tabelapp`;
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
      contarVisualizacao(banners || []);
    } catch (e) {
      mensagem('Não deu para carregar a vitrine agora. Confira a internet e tente de novo.');
    }
  }
  iniciar();
})();
