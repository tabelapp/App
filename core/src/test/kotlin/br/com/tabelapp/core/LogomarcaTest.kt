package br.com.tabelapp.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull

class LogomarcaTest {
    private val pdv = "10000000-0000-4000-a000-000000000002"

    @Test fun `apaga as anteriores e fica a atual`() {
        val atual = "$pdv/logo-c.jpg"
        assertEquals(
            listOf("$pdv/logo-a.jpg", "$pdv/logo-b.jpg"),
            Logomarca.paraApagar(pdv, listOf("logo-a.jpg", "logo-b.jpg", "logo-c.jpg", ".emptyFolderPlaceholder"), atual),
        )
        assertEquals(emptyList(), Logomarca.paraApagar(pdv, listOf("logo-c.jpg"), atual))
    }

    @Test fun `recusa da pasta por tamanho ou formato`() {
        assertEquals(Logomarca.ERRO_GRANDE, Logomarca.recusa("The object exceeded the maximum allowed size"))
        assertEquals(Logomarca.ERRO_GRANDE, Logomarca.recusa("Payload too large"))
        assertEquals(Logomarca.ERRO_GRANDE, Logomarca.recusa(null, 413))
        assertEquals(Logomarca.ERRO_FORMATO, Logomarca.recusa("mime type image/gif is not supported"))
        assertNull(Logomarca.recusa("new row violates row-level security policy"))
    }

    @Test fun `textos falam logomarca`() {
        assertEquals("Logomarca da Mercado Quitandinha", Logomarca.descricao(" Mercado Quitandinha "))
        listOf(Logomarca.SEM_LOGOMARCA, Logomarca.BOTAO_ENVIAR, Logomarca.BOTAO_TROCAR, Logomarca.ENVIANDO, Logomarca.RECEBIDA,
            Logomarca.ERRO_ENVIO).forEach { assertFalse(Regex("\\blogo\\b", RegexOption.IGNORE_CASE).containsMatchIn(it), it) }
    }
}
