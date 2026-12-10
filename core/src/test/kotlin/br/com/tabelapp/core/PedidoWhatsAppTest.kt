package br.com.tabelapp.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PedidoWhatsAppTest {
    private val arroz = ItemPedido("Arroz 5kg", 999, 1)
    private val cafe = ItemPedido("Café 500g", 1490, 1)
    private val picanha = ItemPedido("Picanha", 5990, 1, Unidade.KG)

    @Test fun `mensagem no modelo do pedido`() {
        val lista = listOf(arroz.copy(quantidade = 2), cafe)
        assertEquals(
            """
            Olá! Montei este pedido pelo Tabelapp:
            2x Arroz 5kg - R$ 19,98
            1x Café 500g - R$ 14,90
            Total estimado: R$ 34,88
            Preços do Tabelapp, sujeitos a confirmação. Podemos combinar entrega/pagamento?
            """.trimIndent(),
            PedidoWhatsApp.mensagem(lista),
        )
    }

    @Test fun `item por kg mostra a unidade`() {
        assertEquals("2x Picanha (kg) - R$ 119,80", PedidoWhatsApp.linha(picanha.copy(quantidade = 2)))
    }

    @Test fun `mais e menos`() {
        var lista = PedidoWhatsApp.alterar(emptyList(), arroz, +1)
        lista = PedidoWhatsApp.alterar(lista, arroz.copy(produto = "ARROZ  5KG"), +1)
        assertEquals(1, lista.size, "mesmo produto soma")
        assertEquals(2, PedidoWhatsApp.quantidade(lista, "arroz 5kg"))
        lista = PedidoWhatsApp.alterar(lista, arroz, -1)
        assertEquals(1, PedidoWhatsApp.quantidade(lista, "Arroz 5kg"))
        lista = PedidoWhatsApp.alterar(lista, arroz, -1)
        assertTrue(lista.isEmpty(), "zero tira da lista")
        assertTrue(PedidoWhatsApp.alterar(emptyList(), arroz, -1).isEmpty())
        assertEquals(99, PedidoWhatsApp.quantidade(PedidoWhatsApp.alterar(emptyList(), arroz, 500), "Arroz 5kg"))
    }

    @Test fun `limite de itens`() {
        val cheia = (1..PedidoWhatsApp.ITENS_MAX).map { ItemPedido("Produto $it", 100, 1) }
        assertEquals(cheia, PedidoWhatsApp.alterar(cheia, ItemPedido("Outro", 100, 1), +1))
        assertEquals(2, PedidoWhatsApp.quantidade(PedidoWhatsApp.alterar(cheia, cheia[0], +1), "Produto 1"))
    }

    @Test fun `ao voltar usa o preço de hoje e tira o que saiu da tabela`() {
        val salva = listOf(arroz.copy(quantidade = 3), cafe.copy(quantidade = 2))
        val hoje = listOf(arroz.copy(precoCentavos = 1099))
        assertEquals(listOf(arroz.copy(precoCentavos = 1099, quantidade = 3)), PedidoWhatsApp.atualizar(salva, hoje))
    }

    @Test fun `total estimado`() {
        assertEquals("Total estimado: R$ 0,00", PedidoWhatsApp.total(emptyList()))
        assertEquals(3, PedidoWhatsApp.quantidadeTotal(listOf(arroz.copy(quantidade = 2), cafe)))
    }

    @Test fun `numero da loja para o wa me`() {
        assertEquals("5524988029067", PedidoWhatsApp.numero("(24) 98802-9067"))
        assertEquals("552422220001", PedidoWhatsApp.numero("(24) 2222-0001"))
        assertEquals("5524988029067", PedidoWhatsApp.numero("+55 24 98802-9067"))
        assertNull(PedidoWhatsApp.numero("123"))
        assertNull(PedidoWhatsApp.numero(null))
    }

    /** Os mesmos casos que o teste do banco usa (_whatsapp_valido): app e banco concordam sobre qual número vale. */
    @Test fun `mesma regra de numero valido que o banco`() {
        val arquivo = java.io.File("../supabase/tests/casos_whatsapp.csv")
        assertTrue(arquivo.exists(), "casos_whatsapp.csv não encontrado em ${arquivo.absolutePath}")
        val casos = arquivo.readLines().drop(1).filter { it.isNotBlank() }.map { linha ->
            val partes = linha.split(';')
            partes[0] to partes[1].trim().toBooleanStrict()
        }
        assertTrue(casos.size >= 10)
        for ((numero, valido) in casos) {
            assertEquals(valido, PedidoWhatsApp.numero(numero) != null, "número \"$numero\"")
        }
    }
}
