package br.com.tabelapp.ui.loja

import android.graphics.Bitmap
import android.graphics.Canvas
import androidx.activity.ComponentActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import br.com.tabelapp.core.ItemLoja
import br.com.tabelapp.core.ItemPedido
import br.com.tabelapp.core.PedidoWhatsApp
import br.com.tabelapp.core.Unidade
import br.com.tabelapp.dados.PedidoEmMemoria
import br.com.tabelapp.ui.tema.TabelappTema
import java.io.File
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * Pedido pelo WhatsApp na tela da loja (1.0.6): "Adicionar" vira − n +, a barra mostra o total
 * estimado e "Meu pedido" lista os itens. Prints em 360 dp e com fonte em 130% (build/previa-pedido).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = android.app.Application::class, qualifiers = "w800dp-h1400dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PedidoLojaTest {
    @get:Rule val regra = createAndroidComposeRule<ComponentActivity>()
    private val pasta = File("build/previa-pedido").apply { mkdirs() }
    private val validade = LocalDate.now().plusDays(10)

    private val itens = listOf(
        ItemLoja("1", "Arroz Tio João 5kg", 999, validade),
        ItemLoja("2", "Café Pilão Tradicional 500g", 1490, validade),
        ItemLoja("3", "Picanha bovina resfriada", 5990, validade, obs = "Peça inteira", unidade = Unidade.KG,
            precoNormalCentavos = 6990, precoApp = true),
    )

    private fun desenhar(escalaFonte: Float, inicial: List<ItemPedido>) {
        regra.setContent {
            val d = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(d.density, escalaFonte)) {
                TabelappTema {
                    var pedido by remember { mutableStateOf(inicial) }
                    Row {
                        Column(
                            Modifier.width(360.dp).background(Color(0xFF16171C)).testTag("loja"),
                        ) {
                            Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                itens.forEach { item ->
                                    LinhaItem(item, PedidoWhatsApp.quantidade(pedido, item.produto)) { delta ->
                                        pedido = PedidoWhatsApp.alterar(pedido, item.paraPedido(), delta)
                                    }
                                }
                            }
                            if (pedido.isNotEmpty()) BarraPedido(pedido, aoVer = {})
                        }
                        // Como no app: a folha fica sobre o fundo da tela (cores do tema).
                        Surface(Modifier.width(360.dp).height(760.dp).testTag("pedido"), color = MaterialTheme.colorScheme.background) {
                            ConteudoPedido(
                                pedido, aoAlterar = { i, delta -> pedido = PedidoWhatsApp.alterar(pedido, i, delta) },
                                aoEnviar = {}, aoLimpar = { pedido = emptyList() }, aoFechar = {},
                            )
                        }
                    }
                }
            }
        }
        regra.waitForIdle()
    }

    @Test fun `adicionar mais e menos e total estimado`() {
        desenhar(1f, emptyList())
        regra.onNodeWithContentDescription("Adicionar Arroz Tio João 5kg ao pedido").performClick()
        regra.onAllNodesWithContentDescription("Mais um Arroz Tio João 5kg", useUnmergedTree = true)[0].performClick()
        regra.onNodeWithContentDescription("Adicionar Picanha bovina resfriada ao pedido").performClick()
        regra.waitForIdle()
        regra.onNodeWithText("3 itens · Total estimado R$ 89,88").assertExists()
        regra.onNodeWithText("Total estimado: R$ 89,88").assertExists()
        regra.onNodeWithText(PedidoWhatsApp.AVISO_TELA).assertExists()
        regra.onNodeWithText(PedidoWhatsApp.BOTAO).assertExists()
        regra.onAllNodesWithContentDescription("Tirar um Picanha bovina resfriada", useUnmergedTree = true)[0].performClick()
        regra.waitForIdle()
        regra.onNodeWithText("2 itens · Total estimado R$ 19,98").assertExists()
        regra.onNodeWithText("Limpar a lista").performClick()
        regra.waitForIdle()
        assertEquals(0, regra.onAllNodesWithText("Total estimado", substring = true).fetchSemanticsNodes().size)
    }

    @Test fun `lista guardada no aparelho volta com o preco de hoje`() {
        val guarda = PedidoEmMemoria()
        guarda.gravar("loja-1", listOf(ItemPedido("Arroz Tio João 5kg", 899, 2), ItemPedido("Saiu da tabela", 100, 1)))
        val voltou = PedidoWhatsApp.atualizar(guarda.ler("loja-1"), itens.map { it.paraPedido() })
        assertEquals(listOf(ItemPedido("Arroz Tio João 5kg", 999, 2)), voltou)
    }

    @Test fun `prints 360 dp`() = print(1f, "loja-pedido-360dp")

    @Test fun `prints fonte 130 por cento`() = print(1.3f, "loja-pedido-360dp-fonte130")

    private fun print(escala: Float, nome: String) {
        desenhar(escala, listOf(itens[0].paraPedido().copy(quantidade = 2), itens[2].paraPedido()))
        val raiz = regra.activity.window.decorView.rootView
        val tela = Bitmap.createBitmap(raiz.width, raiz.height, Bitmap.Config.ARGB_8888)
        regra.runOnUiThread { raiz.draw(Canvas(tela)) }
        for (tag in listOf("loja", "pedido")) {
            val b = regra.onNodeWithTag(tag).fetchSemanticsNode().boundsInRoot
            val x = b.left.toInt().coerceAtLeast(0)
            val y = b.top.toInt().coerceAtLeast(0)
            val recorte = Bitmap.createBitmap(tela, x, y, minOf(b.width.toInt(), tela.width - x), minOf(b.height.toInt(), tela.height - y))
            File(pasta, "$nome-$tag.png").outputStream().use { recorte.compress(Bitmap.CompressFormat.PNG, 100, it) }
        }
    }
}
