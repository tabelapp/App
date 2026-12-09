package br.com.tabelapp.core

/**
 * Fase 2 da vitrine: o cliente monta uma lista com os produtos de UMA loja e envia como pedido
 * pelo WhatsApp dele. Nada é gravado no banco: a lista fica só no aparelho e o Tabelapp não
 * envia nada sozinho (o cliente confirma o envio no WhatsApp). A mesma regra existe no site
 * (site/loja/vitrine.js); as duas devem gerar a mesma mensagem.
 */
data class ItemPedido(
    val produto: String,
    val precoCentavos: Long,
    val quantidade: Int,
    val unidade: Unidade = Unidade.UNIDADE,
) {
    /** Identifica o produto na lista da loja (sem acento, minúsculo): o mesmo nome soma a quantidade. */
    val chave: String get() = PedidoWhatsApp.chave(produto)
    val subtotalCentavos: Long get() = precoCentavos * quantidade
}

object PedidoWhatsApp {
    const val ABERTURA = "Olá! Montei este pedido pelo Tabelapp:"
    const val FECHAMENTO = "Preços do Tabelapp, sujeitos a confirmação. Podemos combinar entrega/pagamento?"
    const val AVISO_TELA = "O total é só uma estimativa. A loja confirma os preços."
    const val BOTAO = "Enviar pedido para a loja"
    const val QUANTIDADE_MAX = 99
    const val ITENS_MAX = 100

    fun chave(produto: String): String = Texto.normalizar(produto)

    /** "2x Arroz 5kg - R$ 19,98"; por kg (ou outra unidade): "2x Picanha (kg) - R$ 119,80". */
    fun linha(item: ItemPedido): String {
        val unidade = item.unidade.sufixo?.let { " ($it)" }.orEmpty()
        return "${item.quantidade}x ${item.produto.trim()}$unidade - ${Dinheiro.formatar(item.subtotalCentavos)}"
    }

    fun totalCentavos(itens: List<ItemPedido>): Long = itens.sumOf { it.subtotalCentavos }

    fun quantidadeTotal(itens: List<ItemPedido>): Int = itens.sumOf { it.quantidade }

    /** "Total estimado: R$ 34,88". */
    fun total(itens: List<ItemPedido>): String = "Total estimado: " + Dinheiro.formatar(totalCentavos(itens))

    /** A mensagem pronta (o cliente ainda confirma o envio no WhatsApp dele). */
    fun mensagem(itens: List<ItemPedido>): String = buildString {
        appendLine(ABERTURA)
        itens.filter { it.quantidade > 0 }.forEach { appendLine(linha(it)) }
        appendLine(total(itens.filter { it.quantidade > 0 }))
        append(FECHAMENTO)
    }

    /** Soma (ou subtrai) [delta] no produto; quantidade 0 tira da lista. Limites: 99 por item, 100 itens. */
    fun alterar(lista: List<ItemPedido>, item: ItemPedido, delta: Int): List<ItemPedido> {
        val i = lista.indexOfFirst { it.chave == item.chave }
        val atual = if (i >= 0) lista[i].quantidade else 0
        val nova = (atual + delta).coerceIn(0, QUANTIDADE_MAX)
        if (i < 0 && (nova == 0 || lista.size >= ITENS_MAX)) return lista
        return when {
            nova == 0 -> lista.filterIndexed { j, _ -> j != i }
            i >= 0 -> lista.toMutableList().also { it[i] = item.copy(quantidade = nova) }
            else -> lista + item.copy(quantidade = nova)
        }
    }

    fun quantidade(lista: List<ItemPedido>, produto: String): Int =
        lista.firstOrNull { it.chave == chave(produto) }?.quantidade ?: 0

    /**
     * Ao voltar à loja: usa o preço de hoje de cada produto e tira o que saiu da tabela
     * (vencido, pausado ou removido). [precosAtuais] = produto -> item atual da loja.
     */
    fun atualizar(lista: List<ItemPedido>, precosAtuais: List<ItemPedido>): List<ItemPedido> {
        val porChave = precosAtuais.associateBy { it.chave }
        return lista.mapNotNull { salvo ->
            porChave[salvo.chave]?.copy(quantidade = salvo.quantidade)
        }
    }

    /** Número da loja para o link wa.me: só dígitos, com 55 se vier sem o código do país. */
    fun numero(telefone: String?): String? {
        val d = telefone.orEmpty().filter { it.isDigit() }
        val comPais = if (d.length in 10..11) "55$d" else d
        return comPais.takeIf { it.length in 12..13 }
    }
}
