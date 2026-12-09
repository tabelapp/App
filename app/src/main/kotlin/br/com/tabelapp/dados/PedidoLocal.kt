package br.com.tabelapp.dados

import android.content.Context
import androidx.core.content.edit
import br.com.tabelapp.core.ItemPedido
import br.com.tabelapp.core.PedidoWhatsApp
import br.com.tabelapp.core.Unidade
import org.json.JSONArray
import org.json.JSONObject

/** Onde fica a lista do pedido de cada loja. */
interface GuardaPedido {
    fun ler(lojaId: String): List<ItemPedido>
    fun gravar(lojaId: String, lista: List<ItemPedido>)
}

/**
 * Lista do pedido pelo WhatsApp guardada SÓ neste aparelho (uma por loja), para o cliente
 * voltar nela. Não vai para o servidor e não depende de login.
 */
class PedidoLocal(contexto: Context) : GuardaPedido {
    private val prefs = contexto.getSharedPreferences("pedidos_whatsapp", Context.MODE_PRIVATE)

    override fun ler(lojaId: String): List<ItemPedido> = runCatching {
        val json = JSONArray(prefs.getString(lojaId, null) ?: return emptyList())
        (0 until json.length()).map { i ->
            val o = json.getJSONObject(i)
            ItemPedido(
                produto = o.getString("produto"),
                precoCentavos = o.getLong("preco"),
                quantidade = o.getInt("quantidade").coerceIn(1, PedidoWhatsApp.QUANTIDADE_MAX),
                unidade = Unidade.deCodigo(o.optString("unidade")),
            )
        }.take(PedidoWhatsApp.ITENS_MAX)
    }.getOrDefault(emptyList())

    override fun gravar(lojaId: String, lista: List<ItemPedido>) {
        prefs.edit {
            if (lista.isEmpty()) remove(lojaId)
            else putString(lojaId, JSONArray(lista.map {
                JSONObject().put("produto", it.produto).put("preco", it.precoCentavos)
                    .put("quantidade", it.quantidade).put("unidade", it.unidade.codigo)
            }).toString())
        }
    }
}

/** Para testes e prévias: guarda só na memória. */
class PedidoEmMemoria : GuardaPedido {
    private val listas = mutableMapOf<String, List<ItemPedido>>()
    override fun ler(lojaId: String): List<ItemPedido> = listas[lojaId].orEmpty()
    override fun gravar(lojaId: String, lista: List<ItemPedido>) { listas[lojaId] = lista }
}
