package br.com.tabelapp.ui.pdv

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import br.com.tabelapp.R
import br.com.tabelapp.core.LeitorPlanilha
import br.com.tabelapp.core.LojaPdv
import br.com.tabelapp.core.MapaPrecos
import br.com.tabelapp.core.MeuPdv
import br.com.tabelapp.core.Planilha
import br.com.tabelapp.core.PrecoPdv
import br.com.tabelapp.core.PromocaoPdv
import br.com.tabelapp.core.RascunhoPreco
import br.com.tabelapp.core.ResultadoImportacao
import br.com.tabelapp.core.Logomarca
import br.com.tabelapp.core.OpcaoPedido
import br.com.tabelapp.core.StatusCatalogo
import br.com.tabelapp.core.Texto
import br.com.tabelapp.core.TipoEmpresa
import br.com.tabelapp.core.TipoErro
import br.com.tabelapp.dados.ErroAmigavel
import br.com.tabelapp.dados.Geocodificador
import br.com.tabelapp.dados.Localizacao
import br.com.tabelapp.dados.PdvRepositorio
import br.com.tabelapp.erros.Erros
import java.time.LocalDate
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

data class EstadoPainel(
    val carregando: Boolean = true,
    val erro: String? = null,
    val lojas: List<LojaPdv> = emptyList(),
    val lojaId: String? = null,
    val precos: List<PrecoPdv> = emptyList(),
    /** Tamanho do catálogo, limite do plano e período de fundador. */
    val catalogo: StatusCatalogo? = null,
    val filtro: String = "",
    /** Item aberto no editor; [editandoId] null = produto novo. */
    val rascunho: RascunhoPreco? = null,
    val editandoId: String? = null,
    val errosEditor: List<String> = emptyList(),
    val salvando: Boolean = false,
    val mensagem: String? = null,
    /** Nome e site exibidos (podem ter sido editados nesta tela). */
    val nomeFantasia: String = "",
    val site: String? = null,
    val promocoes: List<PromocaoPdv> = emptyList(),
    /** Importação de planilha em andamento (prévia aberta). */
    val planilha: EstadoPlanilha? = null,
    /** Chegou ao limite do plano ao tentar criar item: mensagem neutra. */
    val mostrarLimite: Boolean = false,
    /** Resumo da última importação de planilha (mostrado até o PDV fechar). */
    val resultadoImportacao: ResultadoImportacao? = null,
    /** Lojas sendo localizadas no mapa agora. */
    val localizando: Set<String> = emptySet(),
    /** Lojas cujo endereço o mapa não achou (o dono pode usar "Estou na loja"). */
    val naoAchadas: Set<String> = emptySet(),
    /** Logomarca atual (bytes da imagem) para a prévia; null = sem logomarca. */
    val logomarca: ByteArray? = null,
    val envioLogomarca: EnvioLogomarca = EnvioLogomarca.Parado,
    /** "Receber pedidos pelo WhatsApp"; null = ainda não carregou (o cartão não mostra a opção). */
    val opcaoPedido: OpcaoPedido? = null,
    val salvandoOpcaoPedido: Boolean = false,
    /** Confirmação curta ou erro ao mexer na opção (fica no cartão até a próxima mudança). */
    val retornoOpcaoPedido: String? = null,
) {
    val loja: LojaPdv? get() = lojas.firstOrNull { it.id == lojaId }

    val precosFiltrados: List<PrecoPdv>
        get() = if (filtro.isBlank()) precos else precos.filter { Texto.casaBusca(it.produto, filtro) }

    /** O que está no editor é item novo (ocupa lugar no catálogo)? null = ainda sem nome. */
    val rascunhoEhNovo: Boolean?
        get() {
            val r = rascunho ?: return null
            if (r.produto.isBlank()) return null
            return precos.none { Texto.normalizar(it.produto) == Texto.normalizar(r.produto) }
        }
}

/** Envio da logomarca: o cartão mostra cada etapa (o botão só desabilita enquanto envia). */
sealed interface EnvioLogomarca {
    data object Parado : EnvioLogomarca
    data object Enviando : EnvioLogomarca
    /** Fica visível até o PDV sair da tela. */
    data object Recebida : EnvioLogomarca
    data class Erro(val mensagem: String, val podeTentarDeNovo: Boolean) : EnvioLogomarca
}

/** Prévia da planilha: linhas válidas, erros e o que ficaria fora do limite do plano. */
data class EstadoPlanilha(
    val nomeArquivo: String,
    val processando: Boolean = true,
    val linhas: List<Planilha.Linha> = emptyList(),
    val erros: List<Planilha.ErroLinha> = emptyList(),
    val simulacao: ResultadoImportacao? = null,
    val erro: String? = null,
)

/** Painel do PDV aprovado: tabela de preços oficial, limite do catálogo, cadastro e promoções. */
class PainelPdvViewModel(
    private val repositorio: PdvRepositorio,
    private val pdv: MeuPdv,
    private val geocodificador: Geocodificador? = null,
    private val localizacao: Localizacao? = null,
) : ViewModel() {

    private val _estado = MutableStateFlow(EstadoPainel(nomeFantasia = pdv.nomeFantasia, site = pdv.site))
    val estado: StateFlow<EstadoPainel> = _estado.asStateFlow()

    /** Última imagem escolhida: "Tentar de novo" reenvia sem pedir para escolher outra vez. */
    private var ultimaLogomarca: ByteArray? = null

    init {
        carregar()
        if (pdv.tipo != TipoEmpresa.ANUNCIANTE) {
            carregarLogomarca()
            carregarOpcaoPedido()
        }
    }

    private fun carregarOpcaoPedido() {
        viewModelScope.launch {
            // Falha aqui não vira erro na tela: o cartão só não mostra a opção.
            val opcao = try { repositorio.opcaoPedido(pdv.id) } catch (e: ErroAmigavel) { null }
            _estado.update { if (it.salvandoOpcaoPedido) it else it.copy(opcaoPedido = opcao ?: it.opcaoPedido) }
        }
    }

    /** Liga/desliga "Receber pedidos pelo WhatsApp". Mostra na hora; se o banco recusar, volta como estava. */
    fun definirPedidoWhatsApp(ligar: Boolean) {
        val antes = _estado.value.opcaoPedido ?: return
        if (_estado.value.salvandoOpcaoPedido || antes.ligada == ligar) return
        if (ligar && !antes.temWhatsapp) {
            _estado.update { it.copy(retornoOpcaoPedido = OpcaoPedido.SEM_WHATSAPP) }
            return
        }
        _estado.update { it.copy(opcaoPedido = antes.copy(ligada = ligar), salvandoOpcaoPedido = true, retornoOpcaoPedido = null) }
        viewModelScope.launch {
            try {
                repositorio.definirPedidoWhatsApp(pdv.id, ligar)
                _estado.update {
                    it.copy(salvandoOpcaoPedido = false,
                        retornoOpcaoPedido = if (ligar) OpcaoPedido.LIGADA else OpcaoPedido.DESLIGADA)
                }
            } catch (e: ErroAmigavel) {
                val semWhatsapp = e.codigo == "sem_whatsapp" || e.message == OpcaoPedido.SEM_WHATSAPP
                _estado.update {
                    it.copy(
                        opcaoPedido = if (semWhatsapp) antes.copy(temWhatsapp = false) else antes,
                        salvandoOpcaoPedido = false,
                        retornoOpcaoPedido = if (semWhatsapp) OpcaoPedido.SEM_WHATSAPP else OpcaoPedido.ERRO,
                    )
                }
            }
        }
    }

    private fun carregarLogomarca() {
        viewModelScope.launch {
            // Sem a prévia o painel funciona igual: falha aqui não vira erro na tela.
            val bytes = try { repositorio.minhaLogomarca(pdv.id) } catch (e: ErroAmigavel) { null }
            _estado.update { if (it.envioLogomarca == EnvioLogomarca.Parado) it.copy(logomarca = bytes) else it }
        }
    }

    fun carregar() {
        _estado.update { it.copy(carregando = true, erro = null) }
        viewModelScope.launch {
            try {
                // Anunciante não tem loja nem tabela de preços: só as promoções.
                if (pdv.tipo == TipoEmpresa.ANUNCIANTE) {
                    val promocoes = repositorio.promocoes(pdv.id)
                    _estado.update { it.copy(carregando = false, promocoes = promocoes) }
                    return@launch
                }
                val lojas = repositorio.lojas(pdv.id)
                val lojaId = _estado.value.lojaId?.takeIf { id -> lojas.any { it.id == id } } ?: lojas.firstOrNull()?.id
                if (lojaId == null) {
                    _estado.update { it.copy(carregando = false, lojas = lojas, erro = "Nenhuma loja ativa neste cadastro.") }
                    return@launch
                }
                val precos = repositorio.precos(pdv.id, lojaId)
                val catalogo = repositorio.statusCatalogo(pdv.id, lojaId)
                val promocoes = repositorio.promocoes(pdv.id)
                _estado.update {
                    it.copy(carregando = false, lojas = lojas, lojaId = lojaId, precos = precos, catalogo = catalogo,
                        promocoes = promocoes)
                }
                localizarLojasSemPino(lojas)
            } catch (e: ErroAmigavel) {
                _estado.update { it.copy(carregando = false, erro = e.message) }
            }
        }
    }

    fun escolherLoja(id: String) {
        _estado.update { it.copy(lojaId = id) }
        carregar()
    }

    fun alterarFiltro(t: String) = _estado.update { it.copy(filtro = t) }

    /** Catálogo cheio: em vez do editor, a mensagem calma do limite (o banco também confere). */
    fun novoItem() = _estado.update {
        if (it.catalogo?.noLimite == true) it.copy(mostrarLimite = true, mensagem = null)
        else it.copy(rascunho = RascunhoPreco(), editandoId = null, errosEditor = emptyList(), mensagem = null)
    }

    fun fecharLimite() = _estado.update { it.copy(mostrarLimite = false) }

    fun editar(item: PrecoPdv) =
        _estado.update { it.copy(rascunho = RascunhoPreco.de(item), editandoId = item.id, errosEditor = emptyList(), mensagem = null) }

    fun alterarRascunho(novo: RascunhoPreco) = _estado.update { it.copy(rascunho = novo, errosEditor = emptyList()) }

    fun fecharEditor() = _estado.update { it.copy(rascunho = null, editandoId = null, errosEditor = emptyList()) }

    fun salvar() {
        val e = _estado.value
        val r = e.rascunho ?: return
        val lojaId = e.lojaId ?: return
        val erros = r.erros()
        val preco = r.precoCentavos
        if (erros.isNotEmpty() || preco == null) {
            _estado.update { it.copy(errosEditor = erros) }
            return
        }
        _estado.update { it.copy(salvando = true, errosEditor = emptyList()) }
        viewModelScope.launch {
            try {
                repositorio.salvarPreco(pdv.id, lojaId, r.produto, preco, r.validade, r.obs, r.unidade, r.aPartirDe)
                _estado.update { it.copy(salvando = false, rascunho = null, editandoId = null, mensagem = "Salvo.") }
                carregar()
            } catch (ex: ErroAmigavel) {
                _estado.update {
                    // Limite do plano: fecha o editor e mostra a mensagem neutra do limite.
                    if (ex.codigo == "limite_catalogo") it.copy(salvando = false, rascunho = null, mostrarLimite = true)
                    else it.copy(salvando = false, errosEditor = listOfNotNull(ex.message))
                }
                if (ex.codigo == "limite_catalogo") carregar()
            }
        }
    }

    /**
     * Loja sem pino no mapa (cadastro novo, endereço editado ou loja antiga): localiza
     * o endereço no aparelho e grava a coordenada, sem incomodar o dono. Não achou?
     * O painel mostra o aviso com "Estou na loja".
     */
    private fun localizarLojasSemPino(lojas: List<LojaPdv>) {
        val g = geocodificador ?: return
        val pendentes = lojas.filter { it.local == null && it.id !in _estado.value.localizando }
        if (pendentes.isEmpty()) return
        _estado.update { it.copy(localizando = it.localizando + pendentes.map { l -> l.id }) }
        viewModelScope.launch {
            for (loja in pendentes) {
                val ponto = loja.enderecoParaMapa?.let { g.localizar(it) }?.takeIf { MapaPrecos.coordenadaValida(it) }
                try {
                    if (ponto != null) repositorio.definirCoordenadas(loja.id, ponto)
                    _estado.update { e ->
                        e.copy(
                            localizando = e.localizando - loja.id,
                            naoAchadas = if (ponto == null) e.naoAchadas + loja.id else e.naoAchadas - loja.id,
                            lojas = e.lojas.map { if (it.id == loja.id && ponto != null) it.copy(local = ponto) else it },
                        )
                    }
                } catch (e: ErroAmigavel) {
                    Erros.registrar("localizar loja", e.message, e)
                    _estado.update { it.copy(localizando = it.localizando - loja.id) }
                }
            }
        }
    }

    /** "Estou na loja": usa a localização atual do celular como pino da loja. */
    fun usarLocalizacaoDoCelular() {
        val lojaId = _estado.value.lojaId ?: return
        val ponto = localizacao?.ultimaConhecida()
        if (ponto == null || !MapaPrecos.coordenadaValida(ponto)) {
            _estado.update { it.copy(mensagem = "Não consegui sua localização. Ligue a localização do celular e tente de novo.") }
            return
        }
        viewModelScope.launch {
            try {
                repositorio.definirCoordenadas(lojaId, ponto, peloAparelho = true)
                _estado.update { e ->
                    e.copy(
                        naoAchadas = e.naoAchadas - lojaId,
                        lojas = e.lojas.map { if (it.id == lojaId) it.copy(local = ponto, localPeloAparelho = true) else it },
                        mensagem = "Pronto: a loja está no mapa no ponto onde você está.",
                    )
                }
            } catch (e: ErroAmigavel) {
                _estado.update { it.copy(mensagem = e.message) }
            }
        }
    }

    /** Edição do cadastro: nome de exibição, site e dados da loja (endereço, telefone, WhatsApp). */
    fun salvarCadastro(nome: String, site: String, loja: LojaPdv, aoTerminar: () -> Unit) {
        viewModelScope.launch {
            try {
                repositorio.atualizarPdv(pdv.id, nome, site.ifBlank { null })
                val horarioAntes = _estado.value.lojas.firstOrNull { it.id == loja.id }?.horario
                repositorio.atualizarLoja(loja)
                if (loja.horario?.trim().orEmpty() != horarioAntes.orEmpty()) repositorio.definirHorario(loja.id, loja.horario)
                _estado.update { it.copy(nomeFantasia = nome.trim(), site = site.trim().ifEmpty { null }, mensagem = "Dados atualizados.") }
                aoTerminar()
                carregar()
                // O WhatsApp da loja pode ter mudado: libera (ou bloqueia) a opção de pedidos.
                _estado.update { it.copy(retornoOpcaoPedido = null) }
                carregarOpcaoPedido()
            } catch (ex: ErroAmigavel) {
                _estado.update { it.copy(mensagem = ex.message) }
            }
        }
    }

    /** Edita a promoção. Nova imagem: sobe antes; [removerArte] tira a imagem atual. */
    fun editarPromocao(
        p: PromocaoPdv, titulo: String, descricao: String, link: String, arteJpeg: ByteArray?, removerArte: Boolean,
        palavras: List<String>, aoErro: (String) -> Unit, aoTerminar: () -> Unit,
    ) {
        viewModelScope.launch {
            val novaArte = try {
                arteJpeg?.let { repositorio.enviarArte(pdv.id, it) }
            } catch (ex: ErroAmigavel) {
                aoErro(if (ex.tipo == null) ex.message.orEmpty() else Erros.texto(TipoErro.FALHA_UPLOAD_FOTO))
                return@launch
            }
            try {
                repositorio.editarPromocao(
                    p.id, titulo, descricao.ifBlank { null }, link.ifBlank { null }, palavras,
                    trocarArte = novaArte != null || removerArte, artePath = novaArte,
                )
                _estado.update { it.copy(mensagem = "Promoção atualizada.") }
                aoTerminar()
                carregar()
            } catch (ex: ErroAmigavel) {
                aoErro(ex.message.orEmpty())
            }
        }
    }

    fun excluirPromocao(p: PromocaoPdv) {
        viewModelScope.launch {
            try {
                repositorio.excluirPromocao(p.id)
                _estado.update {
                    it.copy(mensagem = "Promoção excluída.")
                }
                carregar()
            } catch (ex: ErroAmigavel) {
                _estado.update { it.copy(mensagem = ex.message) }
            }
        }
    }

    /** Estrelinha: marca/desmarca o item como oferta da vitrine. */
    fun destacarItem(p: PrecoPdv, destacar: Boolean) {
        viewModelScope.launch {
            try {
                repositorio.destacarItem(p.id, destacar)
                _estado.update { it.copy(mensagem = if (destacar) "Item nas ofertas da vitrine." else "Item fora das ofertas da vitrine.") }
                carregar()
            } catch (ex: ErroAmigavel) {
                _estado.update { it.copy(mensagem = ex.message) }
            }
        }
    }

    /** Link da vitrine para compartilhar (null = ainda sem vitrine). */
    fun linkDaVitrine(aoReceber: (slug: String?) -> Unit) {
        viewModelScope.launch {
            try {
                aoReceber(repositorio.minhaVitrine(pdv.id))
            } catch (ex: ErroAmigavel) {
                _estado.update { it.copy(mensagem = ex.message) }
            }
        }
    }

    /** Logomarca da loja (JPEG já reduzido). Um envio por vez; a prévia troca assim que termina. */
    fun enviarLogo(jpeg: ByteArray) {
        if (_estado.value.envioLogomarca == EnvioLogomarca.Enviando) return
        ultimaLogomarca = jpeg
        _estado.update { it.copy(envioLogomarca = EnvioLogomarca.Enviando) }
        viewModelScope.launch {
            try {
                repositorio.enviarLogo(pdv.id, jpeg)
                _estado.update { it.copy(logomarca = jpeg, envioLogomarca = EnvioLogomarca.Recebida) }
            } catch (ex: ErroAmigavel) {
                val recusada = ex.codigo == "logomarca_recusada"
                _estado.update {
                    it.copy(envioLogomarca = EnvioLogomarca.Erro(
                        if (recusada) ex.message ?: Logomarca.ERRO_ENVIO else Logomarca.ERRO_ENVIO,
                        podeTentarDeNovo = !recusada,
                    ))
                }
            }
        }
    }

    fun tentarLogomarcaDeNovo() {
        ultimaLogomarca?.let(::enviarLogo)
    }

    /** A imagem escolhida não pôde ser lida (formato estranho ou arquivo corrompido). */
    fun logomarcaIlegivel() {
        _estado.update { it.copy(envioLogomarca = EnvioLogomarca.Erro(Logomarca.ERRO_LEITURA, podeTentarDeNovo = false)) }
    }

    /**
     * Pausar (grátis) ou reativar um item. Reativar só até o limite do plano: acima dele,
     * a mesma mensagem neutra do limite.
     */
    fun pausarItem(p: PrecoPdv, pausar: Boolean) {
        viewModelScope.launch {
            try {
                repositorio.pausarItem(p.id, pausar)
                _estado.update {
                    it.copy(mensagem = Erros.texto(if (pausar) R.string.item_pausado_ok else R.string.item_reativado_ok))
                }
                carregar()
            } catch (ex: ErroAmigavel) {
                _estado.update {
                    if (ex.codigo == "limite_catalogo") it.copy(mostrarLimite = true) else it.copy(mensagem = ex.message)
                }
            }
        }
    }

    /** Lê e confere a planilha escolhida e mostra o que entra e o que ficaria fora do limite (nada é gravado ainda). */
    fun abrirPlanilha(bytes: ByteArray, nomeArquivo: String) {
        val lojaId = _estado.value.lojaId ?: return
        _estado.update { it.copy(planilha = EstadoPlanilha(nomeArquivo)) }
        viewModelScope.launch {
            val resultado = withContext(Dispatchers.Default) {
                runCatching {
                    val lida = LeitorPlanilha.ler(bytes, nomeArquivo)
                    Planilha.validar(lida.celulas, LocalDate.now(), lida.primeiraLinha)
                }.getOrNull()
            }
            if (resultado == null) {
                atualizarPlanilha { it.copy(processando = false, erro = "Não consegui ler o arquivo. Use Excel (.xlsx) ou .csv no modelo do Tabelapp.") }
                return@launch
            }
            if (resultado.linhas.isEmpty()) {
                atualizarPlanilha {
                    it.copy(processando = false, erros = resultado.erros,
                        erro = "Nenhuma linha válida. Confira as colunas: Produto, Preço, Validade e OBS.")
                }
                return@launch
            }
            simular(lojaId, resultado.linhas, resultado.erros)
        }
    }

    private suspend fun simular(lojaId: String, linhas: List<Planilha.Linha>, erros: List<Planilha.ErroLinha>) {
        try {
            val simulacao = repositorio.simularPlanilha(pdv.id, lojaId, linhas)
            atualizarPlanilha { it.copy(processando = false, linhas = linhas, erros = erros, simulacao = simulacao, erro = null) }
        } catch (ex: ErroAmigavel) {
            atualizarPlanilha { it.copy(processando = false, linhas = linhas, erros = erros, erro = ex.message) }
        }
    }

    fun importarPlanilha() {
        val p = _estado.value.planilha ?: return
        val lojaId = _estado.value.lojaId ?: return
        atualizarPlanilha { it.copy(processando = true, erro = null) }
        viewModelScope.launch {
            try {
                val resultado = repositorio.importarPlanilha(pdv.id, lojaId, p.linhas)
                _estado.update { it.copy(planilha = null, resultadoImportacao = resultado) }
                carregar()
            } catch (ex: ErroAmigavel) {
                atualizarPlanilha { it.copy(processando = false, erro = ex.message) }
            }
        }
    }

    fun fecharPlanilha() = _estado.update { it.copy(planilha = null) }

    private fun atualizarPlanilha(f: (EstadoPlanilha) -> EstadoPlanilha) =
        _estado.update { e -> e.copy(planilha = e.planilha?.let(f)) }

    fun fecharResultadoImportacao() = _estado.update { it.copy(resultadoImportacao = null) }

    fun excluir(item: PrecoPdv) {
        viewModelScope.launch {
            try {
                repositorio.excluirPreco(item.id)
                _estado.update { it.copy(mensagem = "\"${item.produto}\" excluído.") }
                carregar()
            } catch (ex: ErroAmigavel) {
                _estado.update { it.copy(mensagem = ex.message) }
            }
        }
    }
}
