package br.com.tabelapp.core

import java.time.LocalDateTime
import kotlin.math.roundToLong

/**
 * Minhas Notas (etapa 1): a nota completa, guardada SÓ no celular (banco local do app).
 * Nada daqui vai para o servidor; para a base comum continuam indo só os preços.
 * CPF do comprador nunca entra aqui.
 */
data class NotaLocal(
    /** Os 44 números da chave de acesso. Única: a mesma nota não entra duas vezes. */
    val chaveAcesso: String,
    val lojaNome: String,
    val lojaCnpj: String?,
    val lojaEndereco: String?,
    /** Data e hora da emissão (sem a hora na página: meia-noite do dia da compra). */
    val dataHora: LocalDateTime,
    val totalCentavos: Long,
    val descontoCentavos: Long,
    val itens: List<ItemNotaLocal>,
    /** PDF guardado no celular (etapa 2). */
    val pdfCaminho: String? = null,
) {
    val qtdItens: Int get() = itens.size
}

data class ItemNotaLocal(
    val produto: String,
    /** Mesma normalização de `normalizar()` do Supabase (para o Raio-X casar os nomes). */
    val produtoBusca: String,
    val quantidade: Double,
    val unidade: String?,
    val precoUnitCentavos: Long,
    val totalCentavos: Long,
    /** Preenchida na etapa 3 (categorias). Nula = ainda não classificado. */
    val categoria: String? = null,
    val categoriaManual: Boolean = false,
    val ncm: String? = null,
)

object NotasLocais {
    const val MENSAGEM_REPETIDA = "Esta nota já está em Minhas Notas."

    /**
     * Monta a nota completa a partir do que foi lido e confirmado na tela de envio.
     * Cada linha da nota vira um item (sem juntar repetidos: é o cupom como ele é).
     */
    fun montar(
        chaveAcesso: String,
        lojaNome: String,
        lojaEndereco: String?,
        dataHora: LocalDateTime,
        itens: List<ItemNota>,
        valorPagoCentavos: Long?,
        descontoCentavos: Long?,
    ): NotaLocal {
        val chave = chaveAcesso.filter { it.isDigit() }
        val locais = itens.map { item ->
            ItemNotaLocal(
                produto = item.produto.trim(),
                produtoBusca = Texto.normalizar(item.produto),
                quantidade = item.quantidade,
                unidade = item.unidade,
                precoUnitCentavos = item.precoCentavos,
                totalCentavos = item.totalCentavos ?: (item.precoCentavos * item.quantidade).roundToLong(),
            )
        }
        val desconto = descontoCentavos?.coerceAtLeast(0) ?: 0
        return NotaLocal(
            chaveAcesso = chave,
            lojaNome = lojaNome.trim(),
            lojaCnpj = ChaveAcessoNfe.deTexto(chave)?.cnpjEmitente,
            lojaEndereco = lojaEndereco?.trim()?.takeIf { it.isNotEmpty() },
            dataHora = dataHora,
            // "Valor a pagar" da nota; sem ele, a soma dos itens menos o desconto.
            totalCentavos = valorPagoCentavos ?: (locais.sumOf { it.totalCentavos } - desconto).coerceAtLeast(0),
            descontoCentavos = desconto,
            itens = locais,
        )
    }
}
