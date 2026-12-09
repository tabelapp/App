package br.com.tabelapp.ui.pdv

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import br.com.tabelapp.core.CorCapa
import br.com.tabelapp.core.MinhaPagina
import br.com.tabelapp.core.PaginaPersonalizada
import br.com.tabelapp.dados.Imagens
import br.com.tabelapp.ui.comum.ImagemRemota
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Amarelo da marca e grafite do texto sobre ele (iniciais sem logo, capa amarela). */
private val AmareloPagina = Color(0xFFFFE000)
private val Grafite = Color(0xFF2B2D31)

/** Fundo e texto da capa sem imagem, nas cores da paleta. */
internal fun coresDaCapa(cor: CorCapa): Pair<Color, Color> = when (cor) {
    CorCapa.AMARELO -> AmareloPagina to Grafite
    CorCapa.GRAFITE -> Grafite to Color.White
    CorCapa.VERMELHO -> Color(0xFFB00000) to Color.White
    CorCapa.AZUL -> Color(0xFF1F5FA8) to Color.White
}

/**
 * "Minha página" no painel da loja aprovada: logomarca, capa (imagem 3:1 ou cor com o nome, mais
 * uma frase curta), resumo das ofertas em destaque e o botão para ver a página como o cliente vê.
 * O banner da capa é da loja e grátis: não é o banner pago de "Seus banners".
 */
@Composable
fun CartaoMinhaPagina(
    pagina: PaginaPersonalizada,
    nomeLoja: String,
    destaquesNoAr: Int,
    salvando: Boolean,
    imagens: Imagens,
    urlImagem: (String?) -> String?,
    aoEnviarImagem: (TipoImagemLoja, ByteArray) -> Unit,
    aoImagemInvalida: () -> Unit,
    aoRemoverImagem: (TipoImagemLoja) -> Unit,
    aoSalvarCapa: (String, CorCapa) -> Unit,
    aoVerPagina: () -> Unit,
) {
    val contexto = LocalContext.current
    val escopo = rememberCoroutineScope()
    var tipoEscolhido by rememberSaveable { mutableStateOf(TipoImagemLoja.LOGO) }
    var uriFoto by rememberSaveable { mutableStateOf<Uri?>(null) }
    var texto by rememberSaveable(pagina.capaTexto) { mutableStateOf(pagina.capaTexto.orEmpty()) }
    var cor by rememberSaveable(pagina.capaCor) { mutableStateOf(pagina.capaCor) }

    // Recorte central (quadrado no logo, 3:1 na capa) e JPEG de até 200 KB, fora da tela principal.
    fun preparar(uri: Uri, tipo: TipoImagemLoja) {
        escopo.launch {
            val jpeg = withContext(Dispatchers.Default) {
                when (tipo) {
                    TipoImagemLoja.LOGO ->
                        imagens.jpegRecortado(uri, 1f, MinhaPagina.LADO_LOGO, MinhaPagina.MAX_BYTES_IMAGEM)
                    TipoImagemLoja.CAPA ->
                        imagens.jpegRecortado(uri, MinhaPagina.PROPORCAO_CAPA, MinhaPagina.LARGURA_CAPA, MinhaPagina.MAX_BYTES_IMAGEM)
                }
            }
            if (jpeg == null) aoImagemInvalida() else aoEnviarImagem(tipo, jpeg)
        }
    }
    val galeria = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        uri?.let { preparar(it, tipoEscolhido) }
    }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
        if (ok) uriFoto?.let { preparar(it, tipoEscolhido) }
    }
    fun abrirGaleria(tipo: TipoImagemLoja) {
        tipoEscolhido = tipo
        galeria.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
    }
    fun abrirCamera(tipo: TipoImagemLoja) {
        tipoEscolhido = tipo
        val pasta = File(contexto.cacheDir, "fotos").apply { mkdirs() }
        val arquivo = File.createTempFile("${tipo.codigo}_", ".jpg", pasta)
        val uri = FileProvider.getUriForFile(contexto, contexto.packageName + ".arquivos", arquivo)
        uriFoto = uri
        camera.launch(uri)
    }

    Card(
        Modifier.fillMaxWidth(),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh),
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Minha página", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold,
                    modifier = Modifier.weight(1f))
                if (salvando) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
            }
            Text(
                "Sua página no Tabelapp, com a cara da sua loja. A capa é grátis e aparece só na sua página " +
                    "(não é um dos banners pagos da busca).",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            PreviaCapa(pagina.copy(capaTexto = MinhaPagina.textoCapa(texto), capaCor = cor), nomeLoja, urlImagem)

            // Logo
            LinhaImagem(
                titulo = "Logomarca",
                detalhe = if (pagina.logoPath == null) "Sem logo: aparecem as iniciais da loja." else "Imagem quadrada.",
                temImagem = pagina.logoPath != null,
                habilitado = !salvando,
                aoGaleria = { abrirGaleria(TipoImagemLoja.LOGO) },
                aoCamera = { abrirCamera(TipoImagemLoja.LOGO) },
                aoRemover = { aoRemoverImagem(TipoImagemLoja.LOGO) },
            )
            // Capa
            LinhaImagem(
                titulo = "Imagem da capa",
                detalhe = if (pagina.capaPath == null) "Sem imagem: a capa usa a cor escolhida com o nome da loja."
                else "Imagem horizontal (3:1).",
                temImagem = pagina.capaPath != null,
                habilitado = !salvando,
                aoGaleria = { abrirGaleria(TipoImagemLoja.CAPA) },
                aoCamera = { abrirCamera(TipoImagemLoja.CAPA) },
                aoRemover = { aoRemoverImagem(TipoImagemLoja.CAPA) },
            )

            OutlinedTextField(
                value = texto,
                onValueChange = { texto = it.take(MinhaPagina.MAX_TEXTO_CAPA) },
                label = { Text("Frase da capa (opcional)") },
                placeholder = { Text("Ex.: Hortifrúti fresquinho todo dia") },
                supportingText = { Text("${texto.length}/${MinhaPagina.MAX_TEXTO_CAPA}") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            Text("Cor da capa (quando não há imagem)", style = MaterialTheme.typography.labelLarge)
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                CorCapa.entries.forEach { c ->
                    FilterChip(
                        selected = c == cor,
                        onClick = { cor = c },
                        label = { Text(c.rotulo, maxLines = 1) },
                        leadingIcon = {
                            Box(Modifier.size(14.dp).clip(CircleShape).background(coresDaCapa(c).first)
                                .border(1.dp, MaterialTheme.colorScheme.outline, CircleShape))
                        },
                    )
                }
            }
            val mudouCapa = MinhaPagina.textoCapa(texto) != pagina.capaTexto || cor != pagina.capaCor
            Button(
                onClick = { aoSalvarCapa(texto, cor) },
                enabled = mudouCapa && !salvando,
                modifier = Modifier.fillMaxWidth(),
            ) { Text("Salvar frase e cor") }

            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Default.Star, contentDescription = null, tint = AmareloPagina, modifier = Modifier.size(20.dp))
                Spacer(Modifier.width(6.dp))
                Text(
                    "Ofertas em destaque: $destaquesNoAr de ${MinhaPagina.LIMITE_DESTAQUES}. " +
                        "Toque na estrela de um produto da tabela para destacar.",
                    style = MaterialTheme.typography.bodySmall,
                )
            }
            OutlinedButton(onClick = aoVerPagina, modifier = Modifier.fillMaxWidth()) {
                Icon(Icons.Default.Visibility, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text("Ver minha página")
            }
        }
    }
}

/** Capa (imagem ou cor com o nome) com o logo (ou as iniciais) por cima, como na página. */
@Composable
internal fun PreviaCapa(pagina: PaginaPersonalizada, nomeLoja: String, urlImagem: (String?) -> String?) {
    val (fundo, textoCor) = coresDaCapa(pagina.capaCor)
    Box(Modifier.fillMaxWidth()) {
        Box(
            Modifier.fillMaxWidth().aspectRatio(MinhaPagina.PROPORCAO_CAPA).clip(RoundedCornerShape(12.dp)).background(fundo),
            contentAlignment = Alignment.Center,
        ) {
            val capaSemImagem: @Composable () -> Unit = {
                Text(nomeLoja, color = textoCor, fontWeight = FontWeight.Bold, fontSize = 20.sp, textAlign = TextAlign.Center,
                    maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(horizontal = 72.dp))
            }
            val url = urlImagem(pagina.capaPath)
            if (url != null) ImagemRemota(url, "Capa da loja", Modifier.fillMaxSize(), semImagem = capaSemImagem)
            else capaSemImagem()
            pagina.capaTexto?.let { frase ->
                Text(
                    frase,
                    color = Color.White, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.align(Alignment.BottomEnd).padding(8.dp)
                        .background(Color(0x8C000000), RoundedCornerShape(6.dp)).padding(horizontal = 8.dp, vertical = 3.dp),
                )
            }
        }
        LogoDaLoja(pagina, nomeLoja, urlImagem, Modifier.align(Alignment.BottomStart).padding(start = 10.dp, bottom = 8.dp))
    }
}

/** Logo redondo; sem logo, as iniciais em grafite no círculo amarelo. */
@Composable
internal fun LogoDaLoja(pagina: PaginaPersonalizada, nomeLoja: String, urlImagem: (String?) -> String?, modifier: Modifier = Modifier) {
    val iniciais: @Composable () -> Unit = {
        Box(Modifier.fillMaxSize().background(AmareloPagina), contentAlignment = Alignment.Center) {
            Text(MinhaPagina.iniciais(nomeLoja), color = Grafite, fontWeight = FontWeight.Bold, fontSize = 20.sp)
        }
    }
    Box(modifier.size(56.dp).clip(CircleShape).border(2.dp, Color.White, CircleShape)) {
        val url = urlImagem(pagina.logoPath)
        if (url != null) ImagemRemota(url, "Logomarca da loja", Modifier.fillMaxSize(), semImagem = iniciais) else iniciais()
    }
}

@Composable
private fun LinhaImagem(
    titulo: String,
    detalhe: String,
    temImagem: Boolean,
    habilitado: Boolean,
    aoGaleria: () -> Unit,
    aoCamera: () -> Unit,
    aoRemover: () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(titulo, fontWeight = FontWeight.SemiBold)
            Text(detalhe, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        IconButton(onClick = aoGaleria, enabled = habilitado) {
            Icon(Icons.Default.PhotoLibrary, contentDescription = "$titulo: escolher da galeria")
        }
        IconButton(onClick = aoCamera, enabled = habilitado) {
            Icon(Icons.Default.PhotoCamera, contentDescription = "$titulo: tirar foto")
        }
        if (temImagem) {
            IconButton(onClick = aoRemover, enabled = habilitado) {
                Icon(Icons.Default.Delete, contentDescription = "$titulo: remover")
            }
        }
    }
}
