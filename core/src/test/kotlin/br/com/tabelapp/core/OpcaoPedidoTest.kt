package br.com.tabelapp.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class OpcaoPedidoTest {
    @Test fun `desligada por padrao`() {
        val o = OpcaoPedido()
        assertFalse(o.ligada)
        assertFalse(o.clientesVeem)
    }

    @Test fun `sem whatsapp nao liga mas desliga`() {
        assertFalse(OpcaoPedido(ligada = false, temWhatsapp = false).podeMexer)
        assertTrue(OpcaoPedido(ligada = true, temWhatsapp = false).podeMexer)
        assertEquals(OpcaoPedido.SEM_WHATSAPP, OpcaoPedido(temWhatsapp = false).aviso)
    }

    @Test fun `plano gratis com interruptor em pagos liga com observacao`() {
        val o = OpcaoPedido(ligada = true, temWhatsapp = true, planoPermite = false)
        assertTrue(o.podeMexer)
        assertEquals(OpcaoPedido.SO_PLANOS_PAGOS, o.aviso)
        assertFalse(o.clientesVeem)
    }

    @Test fun `tudo certo`() {
        val o = OpcaoPedido(ligada = true, temWhatsapp = true, planoPermite = true)
        assertNull(o.aviso)
        assertTrue(o.clientesVeem)
    }

    @Test fun `erro do banco vira o aviso do whatsapp`() {
        assertEquals(OpcaoPedido.SEM_WHATSAPP, ErrosServidor.traduzir("P0001: sem_whatsapp"))
        assertEquals("sem_whatsapp", ErrosServidor.codigo("sem_whatsapp"))
    }

    @Test fun `contagem do admin`() {
        assertEquals("Nenhum PDV recebe pedidos pelo WhatsApp", OpcaoPedido.contagemAdmin(0))
        assertEquals("1 PDV recebe pedidos pelo WhatsApp", OpcaoPedido.contagemAdmin(1))
        assertEquals("3 PDVs recebem pedidos pelo WhatsApp", OpcaoPedido.contagemAdmin(3))
    }
}
