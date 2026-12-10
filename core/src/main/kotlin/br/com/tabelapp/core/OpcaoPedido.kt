package br.com.tabelapp.core

/**
 * "Receber pedidos pelo WhatsApp" do PDV (Meu negócio > Minha vitrine). Desligada por padrão.
 * A lista de compras só aparece na vitrine com a opção ligada, o interruptor geral permitindo
 * e WhatsApp válido na loja (o banco confere tudo; aqui só o que o painel mostra).
 *
 * [temWhatsapp]: alguma loja ativa com WhatsApp válido (mesma regra de [PedidoWhatsApp.numero]).
 * [planoPermite]: o interruptor geral permite para este PDV ("todos", ou "pagos" com plano pago).
 */
data class OpcaoPedido(
    val ligada: Boolean = false,
    val temWhatsapp: Boolean = false,
    val planoPermite: Boolean = true,
) {
    /** Sem WhatsApp não dá para ligar; desligar funciona sempre. */
    val podeMexer: Boolean get() = ligada || temWhatsapp

    /** Aviso embaixo do botão (null = nenhum). */
    val aviso: String?
        get() = when {
            !temWhatsapp -> SEM_WHATSAPP
            !planoPermite -> SO_PLANOS_PAGOS
            else -> null
        }

    /** Os clientes veem a lista agora? */
    val clientesVeem: Boolean get() = ligada && temWhatsapp && planoPermite

    companion object {
        const val TITULO = "Receber pedidos pelo WhatsApp"
        const val EXPLICACAO =
            "Seus clientes poderão montar uma lista e enviar para o seu WhatsApp. Você fecha os detalhes direto com eles."
        const val SEM_WHATSAPP = "Cadastre o WhatsApp da loja em \"Editar dados\" para ligar esta opção."
        const val SO_PLANOS_PAGOS = "Disponível nos planos pagos."
        const val LIGADA = "Pronto: seus clientes já podem montar a lista e enviar para o seu WhatsApp."
        const val DESLIGADA = "Opção desligada: a vitrine mostra só a tabela de preços."
        const val ERRO = "Não deu para salvar a opção. Confira a internet e tente de novo."
        const val SELO_ADMIN = "Pedidos pelo WhatsApp"

        fun contagemAdmin(n: Int): String = when (n) {
            0 -> "Nenhum PDV recebe pedidos pelo WhatsApp"
            1 -> "1 PDV recebe pedidos pelo WhatsApp"
            else -> "$n PDVs recebem pedidos pelo WhatsApp"
        }
    }
}

/** Admin: PDV que ligou a opção. [temWhatsapp] = false: ligou, mas a loja ficou sem WhatsApp válido. */
data class PdvPedidoWhatsApp(val id: String, val nomeFantasia: String, val temWhatsapp: Boolean)
