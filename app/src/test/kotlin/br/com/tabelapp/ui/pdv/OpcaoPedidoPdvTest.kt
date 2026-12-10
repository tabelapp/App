package br.com.tabelapp.ui.pdv

import android.graphics.Bitmap
import android.graphics.Canvas
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import br.com.tabelapp.core.OpcaoPedido
import br.com.tabelapp.ui.admin.SeloPedidoWhatsApp
import br.com.tabelapp.ui.tema.TabelappTema
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * "Receber pedidos pelo WhatsApp" no cartão "Minha vitrine" (1.0.6): desligada, sem WhatsApp
 * (bloqueada, com aviso e atalho), ligada (com confirmação) e "Disponível nos planos pagos"; e o
 * selo do Admin. Prints em 360 dp e com fonte em 130% (build/previa-pedido-opcional).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = android.app.Application::class, qualifiers = "w1500dp-h2000dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class OpcaoPedidoPdvTest {
    @get:Rule val regra = createAndroidComposeRule<ComponentActivity>()
    private val pasta = File("build/previa-pedido-opcional").apply { mkdirs() }

    private val estados = listOf(
        Triple("desligada", OpcaoPedido(ligada = false, temWhatsapp = true), null),
        Triple("sem-whatsapp", OpcaoPedido(ligada = false, temWhatsapp = false), null),
        Triple("ligada", OpcaoPedido(ligada = true, temWhatsapp = true), OpcaoPedido.LIGADA),
        Triple("so-pagos", OpcaoPedido(ligada = true, temWhatsapp = true, planoPermite = false), null),
    )

    private fun desenhar(escala: Float, mudancas: MutableList<Pair<String, Boolean>> = mutableListOf(), editar: IntArray = IntArray(1)) {
        regra.setContent {
            val d = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(d.density, escala)) {
                TabelappTema {
                    Row {
                        estados.forEach { (nome, opcao, retorno) ->
                            Surface(Modifier.width(360.dp).testTag(nome), color = MaterialTheme.colorScheme.background) {
                                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                                    CartaoVitrine(
                                        nomeLoja = "Mercado Quitandinha", logomarca = null, envio = EnvioLogomarca.Parado,
                                        aoCompartilhar = {}, aoEnviarLogomarca = {}, aoTentarDeNovo = {},
                                        opcaoPedido = opcao, retornoOpcaoPedido = retorno,
                                        aoMudarOpcaoPedido = { mudancas += nome to it },
                                        aoEditarDados = { editar[0]++ },
                                    )
                                    if (nome == "ligada") SeloPedidoWhatsApp(temWhatsapp = true)
                                }
                            }
                        }
                    }
                }
            }
        }
        regra.waitForIdle()
    }

    @Test fun `opcao desligada por padrao, bloqueada sem whatsapp e com os textos certos`() {
        val mudancas = mutableListOf<Pair<String, Boolean>>()
        val editar = IntArray(1)
        desenhar(1f, mudancas, editar)
        assertEquals(4, regra.onAllNodesWithText(OpcaoPedido.TITULO).fetchSemanticsNodes().size)
        assertEquals(4, regra.onAllNodesWithText(OpcaoPedido.EXPLICACAO).fetchSemanticsNodes().size)
        val chaves = regra.onAllNodesWithTag("opcao-pedido")
        chaves[0].assertIsOff().assertIsEnabled()
        chaves[1].assertIsOff().assertIsNotEnabled()
        chaves[2].assertIsOn().assertIsEnabled()
        chaves[3].assertIsOn().assertIsEnabled()
        // Sem WhatsApp: aviso claro e atalho para "Editar dados"; tocar na chave não faz nada.
        regra.onNodeWithText(OpcaoPedido.SEM_WHATSAPP).assertExists()
        chaves[1].performClick()
        regra.onNodeWithText("Editar dados").performClick()
        assertEquals(1, editar[0])
        // Ligar e desligar chamam o painel.
        chaves[0].performClick()
        chaves[2].performClick()
        assertEquals(listOf("desligada" to true, "ligada" to false), mudancas)
        regra.onNodeWithText(OpcaoPedido.LIGADA).assertExists()
        regra.onNodeWithText(OpcaoPedido.SO_PLANOS_PAGOS).assertExists()
        regra.onNodeWithText(OpcaoPedido.SELO_ADMIN).assertExists()
    }

    @Test fun `prints 360 dp`() = print(1f, "360dp")

    @Test fun `prints fonte 130 por cento`() = print(1.3f, "360dp-fonte130")

    private fun print(escala: Float, sufixo: String) {
        desenhar(escala)
        val raiz = regra.activity.window.decorView.rootView
        val tela = Bitmap.createBitmap(raiz.width, raiz.height, Bitmap.Config.ARGB_8888)
        regra.runOnUiThread { raiz.draw(Canvas(tela)) }
        estados.forEach { (nome, _, _) ->
            val b = regra.onNodeWithTag(nome).fetchSemanticsNode().boundsInRoot
            val x = b.left.toInt().coerceAtLeast(0)
            val y = b.top.toInt().coerceAtLeast(0)
            val recorte = Bitmap.createBitmap(tela, x, y, minOf(b.width.toInt(), tela.width - x), minOf(b.height.toInt(), tela.height - y))
            File(pasta, "pedido-$nome-$sufixo.png").outputStream().use { recorte.compress(Bitmap.CompressFormat.PNG, 100, it) }
        }
    }
}
