package br.com.tabelapp.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class NotaFiscalTest {
    private fun fixture(nome: String) =
        javaClass.getResource("/nfce/$nome")!!.readText()

    @Test fun `le emitente e itens da pagina de consulta`() {
        val nota = assertNotNull(LeitorNfce.ler(fixture("consulta_rj.html")))
        assertEquals("MERCADINHO ALTO DA SERRA LTDA", nota.emitenteNome)
        assertEquals("11111111000191", nota.emitenteCnpj)
        assertEquals("RUA TERESA, 1500, ALTO DA SERRA, PETROPOLIS, RJ", nota.emitenteEndereco)
        assertEquals(java.time.LocalDate.parse("2026-09-22"), nota.dataEmissao)
        assertEquals(
            listOf(
                ItemNota("ARROZ BRANCO TIPO 1 5KG", 2349, 2.0, "UN", totalCentavos = 4698),
                ItemNota("BANANA PRATA KG", 699, 1.235, "KG", totalCentavos = 863),
                // Sem valor unitário na página: total / quantidade (47,88 / 12).
                ItemNota("CERVEJA PILSEN LATA 350ML", 399, 12.0, "UN", totalCentavos = 4788),
            ),
            nota.itens,
        )
        assertEquals(java.time.LocalDateTime.parse("2026-09-22T10:11:12"), nota.dataHoraEmissao)
        assertEquals(10000L, nota.valorPagoCentavos)
        assertEquals(349L, nota.descontoCentavos)
    }

    @Test fun `pagina sem itens (carregando, captcha, erro) retorna null`() {
        assertNull(LeitorNfce.ler("<html><body><div>Aguarde...</div></body></html>"))
        assertNull(LeitorNfce.ler("<html><body><table id='tabResult'></table></body></html>"))
    }

    @Test fun `rascunho valida e junta linhas repetidas`() {
        val base43 = "3326091111111100019165001000001234100001234"
        val chave = base43 + ChaveAcessoNfe.calcularDv(base43)
        val hoje = java.time.LocalDate.parse("2026-09-23")
        val ok = RascunhoNf(
            chaveAcesso = chave, // emitida em 09/2026
            dataNf = hoje.minusDays(1),
            pdvNome = "Mercadinho",
            itens = listOf(
                ItemNota("Leite 1L", 569),
                ItemNota("LEITE 1L ", 569),
                ItemNota("Pão", 1690),
            ),
        )
        assertTrue(ok.erros(hoje).isEmpty())
        assertEquals(listOf(ItemNota("Leite 1L", 569, 2.0), ItemNota("Pão", 1690)), ok.itensParaEnvio())

        val ruim = RascunhoNf(chaveAcesso = "123", itens = listOf(ItemNota("", 0)), dataNf = hoje)
        assertEquals(4, ruim.erros(hoje).size)
        // Loja cadastrada dispensa nome digitado; chave é opcional.
        assertTrue(RascunhoNf(lojaId = "x", itens = listOf(ItemNota("Pão", 100)), dataNf = hoje).erros(hoje).isEmpty())
    }

    @Test fun `data da compra - ultimos 7 dias e mesmo mes da chave`() {
        val hoje = java.time.LocalDate.parse("2026-10-02")
        val base = RascunhoNf(pdvNome = "X", itens = listOf(ItemNota("Pão", 100)))
        assertTrue(base.copy(dataNf = hoje.minusDays(7)).erros(hoje).isEmpty())
        assertEquals(1, base.copy(dataNf = hoje.minusDays(8)).erros(hoje).size)
        assertEquals(1, base.copy(dataNf = hoje.plusDays(1)).erros(hoje).size)

        // Chave emitida em setembro, data informada em outubro: não confere.
        val base43 = "3326091111111100019165001000001234100001234"
        val chaveSetembro = base43 + ChaveAcessoNfe.calcularDv(base43)
        assertTrue(base.copy(chaveAcesso = chaveSetembro, dataNf = hoje.minusDays(3)).erros(hoje).isEmpty())
        assertEquals(1, base.copy(chaveAcesso = chaveSetembro, dataNf = hoje).erros(hoje).size)
    }
}

class DemoNfTest {
    @Test fun `CNPJ da chave encontra as lojas de demonstracao`() {
        assertEquals(2, DadosDemo.lojasDoCnpj("11.111.111/0001-91").size)
        assertEquals("Mercado Quitandinha", DadosDemo.lojasDoCnpj("22222222000191").single().pdvNome)
        assertTrue(DadosDemo.lojasDoCnpj("99999999000191").isEmpty())
    }

    @Test fun `preco enviado na demonstracao aparece na busca enquanto valido`() {
        val hoje = java.time.LocalDate.parse("2026-09-22")
        val agora = java.time.Instant.parse("2026-09-22T12:00:00Z")
        val extra = DadosDemo.cotacoes(agora, hoje).first().copy(
            id = "nf-1", produto = "Manteiga 200g", fonte = Fonte.USUARIO_NF,
            validade = Validade.daNotaFiscal(hoje), dataNf = hoje, criadoEm = agora,
        )
        assertEquals("nf-1", DadosDemo.buscar(null, agora, hoje, listOf(extra)).first().id)
        // Continua na busca no dia seguinte e até 7 dias depois da nota.
        assertEquals(1, DadosDemo.buscar("manteiga", agora, hoje.plusDays(1), listOf(extra)).size)
        assertEquals(1, DadosDemo.buscar("manteiga", agora, hoje.plusDays(7), listOf(extra)).size)
        assertTrue(DadosDemo.buscar("manteiga", agora, hoje.plusDays(8), listOf(extra)).isEmpty())
    }
}

class AnonimizarTest {
    @Test fun `mascara CPF e remove scripts, mantendo o que o leitor usa`() {
        val html = """
            <html><head><script>var x = 1;</script><style>.a{}</style></head><body>
            <div id="infos"><strong>CPF: </strong>123.456.789-09</div>
            <div>Consumidor CPF 12345678909</div>
            <table id="tabResult"><tr><td><span class="txtTit">PAO</span>
            <span class="RvlUnit"><strong>Vl. Unit.:</strong> 1,50</span></td></tr></table>
            </body></html>
        """.trimIndent()
        val limpo = LeitorNfce.anonimizar(html)
        kotlin.test.assertFalse(limpo.contains("123.456.789-09"))
        kotlin.test.assertFalse(limpo.contains("12345678909"))
        kotlin.test.assertFalse(limpo.contains("var x"))
        assertEquals(150L, LeitorNfce.ler(limpo)?.itens?.single()?.precoCentavos)
    }
}

class ChaveNaPaginaTest {
    private val chave = "33250911111111000191650010000099991000099990"

    @Test fun `acha a chave em grupos de 4 ou junta`() {
        val agrupada = chave.chunked(4).joinToString(" ")
        assertEquals(setOf(chave), LeitorNfce.chavesNaPagina("<p>Chave de acesso: <span class='chave'>$agrupada</span></p>"))
        assertEquals(setOf(chave), LeitorNfce.chavesNaPagina("<p>$chave</p>"))
        assertEquals(emptySet(), LeitorNfce.chavesNaPagina("<p>CNPJ 11.111.111/0001-91</p>"))
    }
}
