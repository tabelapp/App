package br.com.tabelapp.ui.loja

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Remove
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedIconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import br.com.tabelapp.core.Dinheiro
import br.com.tabelapp.core.ItemPedido
import br.com.tabelapp.core.PedidoWhatsApp
import br.com.tabelapp.core.PrecoExibido
import br.com.tabelapp.ui.tema.CoresTabelapp

private val VerdeWhatsApp = Color(0xFF1FA855)

/** "Adicionar" e, depois do primeiro toque, "− 2 +". */
@Composable
internal fun ControleQuantidade(produto: String, quantidade: Int, aoAlterar: (Int) -> Unit) {
    if (quantidade == 0) {
        OutlinedButton(
            onClick = { aoAlterar(+1) },
            modifier = Modifier.semantics { contentDescription = "Adicionar $produto ao pedido" },
        ) { Text("Adicionar", fontWeight = FontWeight.Bold) }
        return
    }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        OutlinedIconButton(onClick = { aoAlterar(-1) }, shape = CircleShape) {
            Icon(Icons.Default.Remove, contentDescription = "Tirar um $produto")
        }
        Text(
            "$quantidade",
            fontWeight = FontWeight.Bold,
            textAlign = TextAlign.Center,
            modifier = Modifier.widthIn(min = 28.dp).semantics { contentDescription = "$quantidade no pedido" },
        )
        OutlinedIconButton(onClick = { aoAlterar(+1) }, shape = CircleShape, enabled = quantidade < PedidoWhatsApp.QUANTIDADE_MAX) {
            Icon(Icons.Default.Add, contentDescription = "Mais um $produto")
        }
    }
}

/** Barra fixa embaixo: "3 itens · Total estimado R$ 34,88" e "Ver pedido". */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun BarraPedido(pedido: List<ItemPedido>, aoVer: () -> Unit) {
    val q = PedidoWhatsApp.quantidadeTotal(pedido)
    Surface(color = MaterialTheme.colorScheme.surfaceContainerHigh, tonalElevation = 3.dp) {
        FlowRow(
            Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 16.dp, vertical = 10.dp),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalArrangement = Arrangement.spacedBy(6.dp),
            itemVerticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                "$q ${if (q == 1) "item" else "itens"} · Total estimado ${Dinheiro.formatar(PedidoWhatsApp.totalCentavos(pedido))}",
                fontWeight = FontWeight.SemiBold,
                modifier = Modifier.padding(end = 12.dp),
            )
            Button(onClick = aoVer) { Text("Ver pedido", fontWeight = FontWeight.Bold) }
        }
    }
}

/** "Meu pedido": a lista, o total estimado e "Enviar pedido para a loja" (abre o WhatsApp do cliente). */
@Composable
internal fun DialogoPedido(
    pedido: List<ItemPedido>,
    aoAlterar: (ItemPedido, Int) -> Unit,
    aoEnviar: () -> Unit,
    aoLimpar: () -> Unit,
    aoFechar: () -> Unit,
) {
    Dialog(onDismissRequest = aoFechar, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            ConteudoPedido(pedido, aoAlterar, aoEnviar, aoLimpar, aoFechar, Modifier.safeDrawingPadding().fillMaxSize())
        }
    }
}

@Composable
internal fun ConteudoPedido(
    pedido: List<ItemPedido>,
    aoAlterar: (ItemPedido, Int) -> Unit,
    aoEnviar: () -> Unit,
    aoLimpar: () -> Unit,
    aoFechar: () -> Unit,
    modifier: Modifier = Modifier,
) {
    LazyColumn(
        modifier,
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        item {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Meu pedido", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f))
                IconButton(onClick = aoFechar) { Icon(Icons.Default.Close, contentDescription = "Fechar") }
            }
        }
        if (pedido.isEmpty()) {
            item {
                Text("Sua lista está vazia. Toque em \"Adicionar\" nos produtos.",
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        items(pedido, key = { it.chave }) { item ->
            Card(
                Modifier.fillMaxWidth(),
                colors = CardDefaults.cardColors(containerColor = CoresTabelapp.Cartao, contentColor = CoresTabelapp.TextoPrincipal),
            ) {
                Column(Modifier.padding(horizontal = 14.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(item.produto, fontWeight = FontWeight.SemiBold)
                    Text(
                        PrecoExibido.texto(item.precoCentavos, item.unidade, false) +
                            " · subtotal " + Dinheiro.formatar(item.subtotalCentavos),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    ControleQuantidade(item.produto, item.quantidade) { delta -> aoAlterar(item, delta) }
                }
            }
        }
        if (pedido.isNotEmpty()) {
            item {
                Text(PedidoWhatsApp.total(pedido), style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold, color = CoresTabelapp.Preco, modifier = Modifier.padding(top = 8.dp))
                Text(PedidoWhatsApp.AVISO_TELA, modifier = Modifier.padding(top = 2.dp))
            }
            item {
                Button(
                    onClick = aoEnviar,
                    colors = ButtonDefaults.buttonColors(containerColor = VerdeWhatsApp, contentColor = Color.White),
                    modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                ) { Text(PedidoWhatsApp.BOTAO, fontWeight = FontWeight.Bold) }
                Text(
                    "Abre o seu WhatsApp com a mensagem pronta. Você confere e envia. O Tabelapp não envia nada sozinho.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(top = 6.dp),
                )
            }
            item {
                HorizontalDivider(Modifier.padding(vertical = 4.dp))
                TextButton(onClick = aoLimpar, modifier = Modifier.fillMaxWidth()) { Text("Limpar a lista") }
            }
        }
        item {
            OutlinedButton(onClick = aoFechar, modifier = Modifier.fillMaxWidth()) { Text("Continuar escolhendo") }
        }
    }
}
