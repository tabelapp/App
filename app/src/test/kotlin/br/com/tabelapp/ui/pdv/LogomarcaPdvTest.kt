package br.com.tabelapp.ui.pdv

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import androidx.activity.ComponentActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import br.com.tabelapp.core.Logomarca
import br.com.tabelapp.ui.tema.TabelappTema
import java.io.ByteArrayOutputStream
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Logomarca no painel do PDV (1.0.6): prévia no cartão da vitrine, faixa de envio (enviando,
 * recebida, erro com "Tentar de novo") e a logomarca de 48 dp ao lado do nome. Prints em 360 dp e
 * com fonte em 130% (build/previa-logomarca).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = android.app.Application::class, qualifiers = "w1500dp-h1400dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class LogomarcaPdvTest {
    @get:Rule val regra = createAndroidComposeRule<ComponentActivity>()
    private val pasta = File("build/previa-logomarca").apply { mkdirs() }
    private val nomeLongo = "Supermercado Serra Imperial Petrópolis Centro"

    /** Uma logomarca de exemplo: círculo amarelo com "SI". */
    private val jpeg: ByteArray by lazy {
        val b = Bitmap.createBitmap(256, 256, Bitmap.Config.ARGB_8888)
        val c = Canvas(b)
        c.drawColor(android.graphics.Color.rgb(0x28, 0x38, 0x47))
        val p = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.rgb(0xFD, 0xDE, 0x03) }
        c.drawCircle(128f, 128f, 100f, p)
        p.color = android.graphics.Color.rgb(0x1A, 0x16, 0x00)
        p.textSize = 96f
        p.isFakeBoldText = true
        p.textAlign = Paint.Align.CENTER
        c.drawText("SI", 128f, 162f, p)
        ByteArrayOutputStream().also { b.compress(Bitmap.CompressFormat.JPEG, 90, it) }.toByteArray()
    }

    private val estados = listOf<Pair<String, Pair<ByteArray?, EnvioLogomarca>>>(
        "sem" to (null to EnvioLogomarca.Parado),
        "enviando" to (null to EnvioLogomarca.Enviando),
        "recebida" to (null to EnvioLogomarca.Recebida),
        "erro" to (null to EnvioLogomarca.Erro(Logomarca.ERRO_ENVIO, podeTentarDeNovo = true)),
    )

    private fun desenhar(escala: Float, tentativas: IntArray = IntArray(1)) {
        regra.setContent {
            val d = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(d.density, escala)) {
                TabelappTema {
                    Row {
                        estados.forEach { (nome, e) ->
                            val logomarca = if (nome == "recebida") jpeg else e.first
                            // Como no app: o painel fica sobre o fundo da tela (cores do tema).
                            Surface(Modifier.width(360.dp).testTag(nome), color = MaterialTheme.colorScheme.background) {
                            Column(
                                Modifier.padding(16.dp),
                                verticalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                NomeComLogomarca(if (nome == "sem") "Mercado Quitandinha" else nomeLongo, logomarca)
                                CartaoVitrine(
                                    nomeLoja = nomeLongo, logomarca = logomarca, envio = e.second,
                                    aoCompartilhar = {}, aoEnviarLogomarca = {}, aoTentarDeNovo = { tentativas[0]++ },
                                )
                            }
                            }
                        }
                    }
                }
            }
        }
        regra.waitForIdle()
    }

    @Test fun `estados do envio e botao so desabilita enquanto envia`() {
        val tentativas = IntArray(1)
        desenhar(1f, tentativas)
        assertEquals(3, regra.onAllNodesWithText(Logomarca.SEM_LOGOMARCA, useUnmergedTree = true).fetchSemanticsNodes().size)
        regra.onNodeWithText(Logomarca.ENVIANDO, useUnmergedTree = true).assertExists()
        regra.onNodeWithText(Logomarca.RECEBIDA, useUnmergedTree = true).assertExists()
        regra.onNodeWithText(Logomarca.ERRO_ENVIO, useUnmergedTree = true).assertExists()
        // "sem", "enviando" e "erro" ainda sem logomarca: botão "Enviar"; "recebida": "Trocar".
        val enviar = regra.onAllNodesWithText(Logomarca.BOTAO_ENVIAR)
        assertEquals(3, enviar.fetchSemanticsNodes().size)
        enviar[0].assertIsEnabled()
        enviar[1].assertIsNotEnabled()
        enviar[2].assertIsEnabled()
        regra.onNodeWithText(Logomarca.BOTAO_TROCAR).assertIsEnabled()
        regra.onNodeWithText(Logomarca.TENTAR_DE_NOVO).performClick()
        assertEquals(1, tentativas[0])
        // Logomarca ao lado do nome (48 dp) e na prévia (72 dp), com o texto alternativo certo.
        val imagens = regra.onAllNodesWithContentDescription(Logomarca.descricao(nomeLongo)).fetchSemanticsNodes()
        assertEquals(2, imagens.size)
        val tamanhos = imagens.map { (it.size.width / regra.density.density).toInt() }.sorted()
        assertEquals(listOf(48, 72), tamanhos)
    }

    @Test fun `prints 360 dp`() = print(1f, "360dp")

    @Test fun `prints fonte 130 por cento`() = print(1.3f, "360dp-fonte130")

    private fun print(escala: Float, sufixo: String) {
        desenhar(escala)
        val raiz = regra.activity.window.decorView.rootView
        val tela = Bitmap.createBitmap(raiz.width, raiz.height, Bitmap.Config.ARGB_8888)
        regra.runOnUiThread { raiz.draw(Canvas(tela)) }
        estados.forEach { (nome, _) ->
            val b = regra.onNodeWithTag(nome).fetchSemanticsNode().boundsInRoot
            val x = b.left.toInt().coerceAtLeast(0)
            val y = b.top.toInt().coerceAtLeast(0)
            val recorte = Bitmap.createBitmap(tela, x, y, minOf(b.width.toInt(), tela.width - x), minOf(b.height.toInt(), tela.height - y))
            File(pasta, "logomarca-$nome-$sufixo.png").outputStream().use { recorte.compress(Bitmap.CompressFormat.PNG, 100, it) }
        }
    }
}
