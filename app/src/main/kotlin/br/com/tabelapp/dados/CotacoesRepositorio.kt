package br.com.tabelapp.dados

import br.com.tabelapp.core.Banner
import br.com.tabelapp.core.ConfigConfianca
import br.com.tabelapp.core.Cotacao
import br.com.tabelapp.core.ItemLoja
import br.com.tabelapp.core.PaginaLoja
import br.com.tabelapp.core.PontoGeo
import br.com.tabelapp.core.PontoPreco

interface CotacoesRepositorio {
    /**
     * @param termo null/vazio = últimos preços lançados (tela inicial nunca fica vazia).
     * @param posicao usada pelo servidor para calcular distância.
     */
    suspend fun buscar(termo: String?, posicao: PontoGeo?): List<Cotacao>

    /** Banners patrocinados para o termo/posição (segmentação por palavra-chave e raio). */
    suspend fun banners(termo: String?, posicao: PontoGeo?): List<Banner>

    /** Conta uma visualização do banner (ao esgotar o pacote, ele sai do ar). */
    suspend fun registrarVisualizacao(bannerId: String)

    /** Parâmetros do selo "Menor preço lançado" (tabela configuracao_app); padrão se não der para ler. */
    suspend fun configConfianca(): ConfigConfianca

    /**
     * "Esse preço não confere". @param motivo combo_ou_promocao | preco_mudou | produto_errado | outro (opcional).
     * @return false se a pessoa já tinha avisado sobre este preço.
     */
    suspend fun denunciar(cotacaoId: String, motivo: String?): Boolean

    /**
     * "Denunciar este banner". @param motivo enganoso | ofensivo | golpe | outro (opcional).
     * @return false se a pessoa já tinha denunciado este banner.
     */
    suspend fun denunciarBanner(promocaoId: String, motivo: String?): Boolean

    // --- Página da loja (só loja ativa de estabelecimento aprovado) ---

    /** Cabeçalho público da loja; null = loja inexistente, desativada, pendente ou suspensa. */
    suspend fun paginaLoja(lojaId: String): PaginaLoja?

    /** Tabela oficial da loja: só itens ativos e válidos. [termo] filtra dentro da loja. */
    suspend fun precosDaLoja(lojaId: String, termo: String?): List<ItemLoja>

    /** Banners ativos do estabelecimento. */
    suspend fun bannersDaLoja(pdvId: String): List<Banner>

    /**
     * Pedido pelo WhatsApp liberado para esta loja? (interruptor de plano no banco,
     * `configuracao_app.pedido_whatsapp`). Nada do pedido vai para o servidor.
     */
    suspend fun pedidoLiberado(lojaId: String): Boolean

    /**
     * Histórico geral do produto do preço [cotacaoId], em todas as lojas (gráfico da página do produto):
     * últimos 90 dias, um ponto por dia (a média entre as lojas daquele dia), em ordem de data.
     */
    suspend fun historicoPreco(cotacaoId: String): List<PontoPreco>
}
