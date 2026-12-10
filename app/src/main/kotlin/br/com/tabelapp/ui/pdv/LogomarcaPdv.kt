package br.com.tabelapp.ui.pdv

import android.graphics.BitmapFactory
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.outlined.Storefront
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import br.com.tabelapp.core.Logomarca
import br.com.tabelapp.core.OpcaoPedido
import br.com.tabelapp.ui.tema.CoresTabelapp

/** Bytes da imagem -> imagem para a tela (null se não der para ler). */
@Composable
internal fun rememberLogomarca(bytes: ByteArray?): ImageBitmap? = remember(bytes) {
    bytes?.let { runCatching { BitmapFactory.decodeByteArray(it, 0, it.size)?.asImageBitmap() }.getOrNull() }
}

/** A logomarca em círculo, igual à vitrine web. */
@Composable
internal fun LogomarcaCirculo(imagem: ImageBitmap, nomeLoja: String, tamanho: Dp) {
    Image(
        bitmap = imagem,
        contentDescription = Logomarca.descricao(nomeLoja),
        contentScale = ContentScale.Crop,
        modifier = Modifier.size(tamanho).clip(CircleShape).background(CoresTabelapp.Superficie)
            .border(1.dp, CoresTabelapp.ContornoSuave, CircleShape),
    )
}

/**
 * Topo do painel ("Meu negócio"): logomarca pequena (48 dp) à esquerda do nome. Sem logomarca,
 * só o nome, como antes. Nome longo quebra em linhas (sem cortar) e não empurra a logomarca.
 */
@Composable
internal fun NomeComLogomarca(nome: String, logomarca: ByteArray?, modifier: Modifier = Modifier) {
    val imagem = rememberLogomarca(logomarca)
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        if (imagem != null) {
            LogomarcaCirculo(imagem, nome, 48.dp)
            Spacer(Modifier.width(12.dp))
        }
        Text(
            nome,
            style = MaterialTheme.typography.titleLarge,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.weight(1f),
        )
    }
}

/** Vitrine pública: compartilhar o link, a logomarca atual (prévia) e o envio com confirmação. */
@Composable
internal fun CartaoVitrine(
    nomeLoja: String,
    logomarca: ByteArray?,
    envio: EnvioLogomarca,
    aoCompartilhar: () -> Unit,
    aoEnviarLogomarca: () -> Unit,
    aoTentarDeNovo: () -> Unit,
    opcaoPedido: OpcaoPedido? = null,
    salvandoOpcaoPedido: Boolean = false,
    retornoOpcaoPedido: String? = null,
    aoMudarOpcaoPedido: (Boolean) -> Unit = {},
    aoEditarDados: () -> Unit = {},
) {
    val imagem = rememberLogomarca(logomarca)
    val enviando = envio == EnvioLogomarca.Enviando
    Card(Modifier.fillMaxWidth(), colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant)) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("Minha vitrine", fontWeight = FontWeight.Bold)
            Text(
                "Uma página com os seus preços e ofertas para mandar aos clientes pelo WhatsApp. " +
                    "Marque com a estrelinha os itens que entram nas ofertas.",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Button(onClick = aoCompartilhar, modifier = Modifier.fillMaxWidth()) {
                Icon(Icons.Default.Share, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("Compartilhar minha vitrine")
            }
            // Prévia: a logomarca como aparece na vitrine, ou o espaço vazio.
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (imagem != null) {
                    LogomarcaCirculo(imagem, nomeLoja, 72.dp)
                } else {
                    Box(
                        Modifier.size(72.dp).clip(CircleShape).background(CoresTabelapp.Superficie)
                            .border(1.dp, CoresTabelapp.Contorno, CircleShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(Icons.Outlined.Storefront, contentDescription = null, tint = CoresTabelapp.IconeNeutro)
                    }
                }
                Spacer(Modifier.width(12.dp))
                Text(
                    if (imagem != null) "Sua logomarca na vitrine" else Logomarca.SEM_LOGOMARCA,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.weight(1f),
                )
            }
            SituacaoEnvio(envio, aoTentarDeNovo)
            OutlinedButton(
                onClick = aoEnviarLogomarca,
                enabled = !enviando,
                border = BorderStroke(1.dp, if (enviando) CoresTabelapp.ContornoSuave else MaterialTheme.colorScheme.primary),
                colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.primary),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    if (imagem != null) Logomarca.BOTAO_TROCAR else Logomarca.BOTAO_ENVIAR,
                    fontWeight = FontWeight.Bold,
                    textAlign = TextAlign.Center,
                )
            }
            if (opcaoPedido != null) {
                HorizontalDivider(Modifier.padding(vertical = 4.dp), color = CoresTabelapp.ContornoSuave)
                OpcaoPedidoWhatsApp(opcaoPedido, salvandoOpcaoPedido, retornoOpcaoPedido, aoMudarOpcaoPedido, aoEditarDados)
            }
        }
    }
}

/**
 * "Receber pedidos pelo WhatsApp" (desligada por padrão). Sem WhatsApp válido na loja: botão
 * bloqueado, com o aviso e o atalho para "Editar dados". Interruptor geral em "só planos pagos"
 * e plano grátis: liga normalmente, com a observação "Disponível nos planos pagos".
 */
@Composable
internal fun OpcaoPedidoWhatsApp(
    opcao: OpcaoPedido,
    salvando: Boolean,
    retorno: String?,
    aoMudar: (Boolean) -> Unit,
    aoEditarDados: () -> Unit,
) {
    val habilitado = opcao.podeMexer && !salvando
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(
            Modifier.fillMaxWidth()
                .toggleable(value = opcao.ligada, enabled = habilitado, role = Role.Switch, onValueChange = aoMudar)
                .testTag("opcao-pedido"),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                OpcaoPedido.TITULO,
                fontWeight = FontWeight.Bold,
                style = MaterialTheme.typography.bodyLarge,
                modifier = Modifier.weight(1f),
            )
            Spacer(Modifier.width(12.dp))
            if (salvando) CircularProgressIndicator(Modifier.size(20.dp).padding(end = 8.dp), strokeWidth = 2.dp)
            Switch(checked = opcao.ligada, onCheckedChange = null, enabled = habilitado)
        }
        Text(
            OpcaoPedido.EXPLICACAO,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (!opcao.temWhatsapp) {
            Surface(
                color = CoresTabelapp.DestaqueFundo,
                contentColor = CoresTabelapp.TextoSobreDestaqueFundo,
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(Modifier.padding(start = 14.dp, end = 14.dp, top = 12.dp, bottom = 4.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Default.ErrorOutline, contentDescription = null)
                        Spacer(Modifier.width(10.dp))
                        Text(OpcaoPedido.SEM_WHATSAPP, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                    }
                    TextButton(
                        onClick = aoEditarDados,
                        colors = ButtonDefaults.textButtonColors(contentColor = CoresTabelapp.TextoSobreDestaqueFundo),
                        modifier = Modifier.align(Alignment.End),
                    ) { Text("Editar dados", fontWeight = FontWeight.Bold) }
                }
            }
        } else if (!opcao.planoPermite) {
            Text(
                OpcaoPedido.SO_PLANOS_PAGOS,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                color = CoresTabelapp.TextoSobreDestaqueFundo,
            )
        }
        if (retorno != null && retorno != opcao.aviso) {
            Text(
                retorno,
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )
        }
    }
}

/** Faixa fixa no cartão: enviando, recebida (fica até sair da tela) ou erro com "Tentar de novo". */
@Composable
private fun SituacaoEnvio(envio: EnvioLogomarca, aoTentarDeNovo: () -> Unit) {
    val (fundo, texto) = when (envio) {
        EnvioLogomarca.Parado -> return
        EnvioLogomarca.Enviando -> CoresTabelapp.SuperficieAlta to CoresTabelapp.TextoPrincipal
        EnvioLogomarca.Recebida -> CoresTabelapp.WhatsApp to androidx.compose.ui.graphics.Color.White
        is EnvioLogomarca.Erro -> CoresTabelapp.ErroFundo to CoresTabelapp.SobreErroFundo
    }
    Surface(
        color = fundo,
        contentColor = texto,
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite },
    ) {
        Column(Modifier.padding(horizontal = 14.dp, vertical = 12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                when (envio) {
                    EnvioLogomarca.Enviando -> CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = texto)
                    EnvioLogomarca.Recebida -> Icon(Icons.Default.CheckCircle, contentDescription = null)
                    else -> Icon(Icons.Default.ErrorOutline, contentDescription = null)
                }
                Spacer(Modifier.width(10.dp))
                Text(
                    when (envio) {
                        EnvioLogomarca.Enviando -> Logomarca.ENVIANDO
                        EnvioLogomarca.Recebida -> Logomarca.RECEBIDA
                        is EnvioLogomarca.Erro -> envio.mensagem
                        EnvioLogomarca.Parado -> ""
                    },
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.weight(1f),
                )
            }
            if (envio is EnvioLogomarca.Erro && envio.podeTentarDeNovo) {
                TextButton(
                    onClick = aoTentarDeNovo,
                    colors = ButtonDefaults.textButtonColors(contentColor = texto),
                    modifier = Modifier.align(Alignment.End),
                ) { Text(Logomarca.TENTAR_DE_NOVO, fontWeight = FontWeight.Bold) }
            }
        }
    }
}
