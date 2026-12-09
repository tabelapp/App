package br.com.tabelapp.core

import java.time.LocalDate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class MinhaPaginaTest {
    @Test fun `iniciais do nome da loja`() {
        assertEquals("MB", MinhaPagina.iniciais("Mercado Boa Vista"))
        assertEquals("MB", MinhaPagina.iniciais("Mercado do Bruno"))
        assertEquals("SA", MinhaPagina.iniciais("Sacolão"))
        assertEquals("PS", MinhaPagina.iniciais("  padaria   são josé "))
        assertEquals("CC", MinhaPagina.iniciais("Casa & Cia"))
        assertEquals("?", MinhaPagina.iniciais("   "))
    }

    @Test fun `frase da capa limpa e cortada em 60`() {
        assertEquals("Ofertas toda semana", MinhaPagina.textoCapa("  Ofertas toda semana "))
        assertNull(MinhaPagina.textoCapa("   "))
        assertEquals(60, MinhaPagina.textoCapa("x".repeat(80))!!.length)
    }

    @Test fun `cor da capa pelo codigo do banco`() {
        assertEquals(CorCapa.GRAFITE, CorCapa.doCodigo("grafite"))
        assertEquals(CorCapa.AMARELO, CorCapa.doCodigo(null))
        assertEquals(CorCapa.AMARELO, CorCapa.doCodigo("rosa"))
    }

    @Test fun `so item no ar conta e pode ser destacado`() {
        val hoje = LocalDate.parse("2026-12-09")
        fun item(n: Int, estado: EstadoItem = EstadoItem.ATIVO) =
            PrecoPdv("id$n", "loja", "Produto $n", 100L + n, hoje.plusDays(5), null, estado = estado)
        val precos = (1..6).map { item(it) } + item(7, EstadoItem.PAUSADO) + item(8, EstadoItem.VENCIDO)
        val destacados = setOf("id1", "id2", "id3", "id4", "id5", "id7", "id8")
        assertEquals(listOf("id1", "id2", "id3", "id4", "id5"), MinhaPagina.destaquesNoAr(precos, destacados).map { it.id })
        assertTrue(MinhaPagina.temLugar(precos, destacados), "pausado e vencido não ocupam lugar")
        assertFalse(MinhaPagina.temLugar(precos, destacados + "id6"))
        assertFalse(MinhaPagina.podeDestacar(EstadoItem.PAUSADO_LIMITE))
        assertTrue(MinhaPagina.podeDestacar(EstadoItem.ATIVO))
    }
}
