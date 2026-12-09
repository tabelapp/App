package br.com.tabelapp.core

import kotlin.test.Test
import kotlin.test.assertEquals

class VitrineTest {
    @Test fun `link da vitrine`() {
        assertEquals("https://tabelapp.github.io/App/loja/?mercado-quitandinha", Vitrine.link("mercado-quitandinha"))
    }

    @Test fun `mensagem pronta`() {
        assertEquals(
            "Confira os preços e as ofertas da Mercado Quitandinha no Tabelapp: https://tabelapp.github.io/App/loja/?mercado-quitandinha",
            Vitrine.mensagem(" Mercado Quitandinha ", "mercado-quitandinha"),
        )
    }
}
