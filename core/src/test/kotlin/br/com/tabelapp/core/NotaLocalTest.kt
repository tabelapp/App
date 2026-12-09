package br.com.tabelapp.core

import java.time.LocalDateTime
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

class NotaLocalTest {
    private val base43 = "3326091111111100019165001000001234100001234"
    private val chave = base43 + ChaveAcessoNfe.calcularDv(base43)
    private val quando = LocalDateTime.parse("2026-09-22T10:11:12")

    @Test fun `monta a nota completa a partir da pagina da Sefaz`() {
        val lida = assertNotNull(LeitorNfce.ler(javaClass.getResource("/nfce/consulta_rj.html")!!.readText()))
        val nota = NotasLocais.montar(
            chaveAcesso = chave, lojaNome = " Mercadinho Alto da Serra ", lojaEndereco = lida.emitenteEndereco,
            dataHora = assertNotNull(lida.dataHoraEmissao), itens = lida.itens,
            valorPagoCentavos = lida.valorPagoCentavos, descontoCentavos = lida.descontoCentavos,
        )
        assertEquals(chave, nota.chaveAcesso)
        assertEquals("Mercadinho Alto da Serra", nota.lojaNome)
        assertEquals("11111111000191", nota.lojaCnpj)
        assertEquals(quando, nota.dataHora)
        assertEquals(10000L, nota.totalCentavos)
        assertEquals(349L, nota.descontoCentavos)
        assertEquals(3, nota.qtdItens)
        val banana = nota.itens[1]
        assertEquals("banana prata kg", banana.produtoBusca)
        assertEquals(1.235, banana.quantidade)
        assertEquals("KG", banana.unidade)
        assertEquals(699L, banana.precoUnitCentavos)
        assertEquals(863L, banana.totalCentavos)
        assertNull(banana.categoria)
    }

    @Test fun `sem totais na pagina usa a soma dos itens`() {
        val nota = NotasLocais.montar(
            chaveAcesso = chave, lojaNome = "Loja", lojaEndereco = "  ", dataHora = quando,
            itens = listOf(ItemNota("Café", 1890, 2.0), ItemNota("Pão", 50, 3.0, totalCentavos = 150)),
            valorPagoCentavos = null, descontoCentavos = 40,
        )
        assertEquals(3780L, nota.itens[0].totalCentavos)
        assertEquals(3780L + 150 - 40, nota.totalCentavos)
        assertNull(nota.lojaEndereco)
    }

    @Test fun `data e hora da emissao, ou meia-noite sem a hora`() {
        val d = java.time.LocalDate.parse("2026-09-22")
        assertEquals(d.atStartOfDay(), NotaLida(null, null, null, emptyList(), dataEmissao = d).dataHoraEmissao)
        assertNull(NotaLida(null, null, null, emptyList()).dataHoraEmissao)
    }
}
