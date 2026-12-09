package br.com.tabelapp.dados

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import java.io.ByteArrayOutputStream
import kotlin.math.max

/**
 * Prepara uma foto (ex.: alvará) para envio: reduz para no máximo 1600 px no lado maior
 * e grava em JPEG 80% (legível para conferência e leve para o 4G, ~200–500 KB).
 */
class Imagens(private val contexto: Context) {

    fun jpegReduzido(uri: Uri, ladoMaximo: Int = 1600, qualidade: Int = 80): ByteArray? = runCatching {
        val final = bitmap(uri, ladoMaximo) ?: return null
        ByteArrayOutputStream().use { saida ->
            final.compress(Bitmap.CompressFormat.JPEG, qualidade, saida)
            saida.toByteArray()
        }
    }.getOrNull()

    /**
     * Recorte central na [proporcao] (largura / altura: 1 = quadrado do logo, 3 = capa), com até
     * [largura] px, em JPEG de no máximo [maxBytes] (baixa a qualidade aos poucos até caber).
     */
    fun jpegRecortado(uri: Uri, proporcao: Float, largura: Int, maxBytes: Int): ByteArray? = runCatching {
        val foto = bitmap(uri, (largura * maxOf(proporcao, 1f / proporcao)).toInt().coerceAtLeast(largura)) ?: return null
        val (w, h) = foto.width to foto.height
        val (rw, rh) = if (w.toFloat() / h > proporcao) (h * proporcao).toInt() to h else w to (w / proporcao).toInt()
        val recorte = Bitmap.createBitmap(foto, (w - rw) / 2, (h - rh) / 2, rw.coerceAtLeast(1), rh.coerceAtLeast(1))
        val larguraFinal = minOf(largura, recorte.width)
        val final = Bitmap.createScaledBitmap(recorte, larguraFinal, (larguraFinal / proporcao).toInt().coerceAtLeast(1), true)
        var qualidade = 85
        var bytes: ByteArray
        do {
            bytes = ByteArrayOutputStream().use { saida ->
                final.compress(Bitmap.CompressFormat.JPEG, qualidade, saida)
                saida.toByteArray()
            }
            qualidade -= 10
        } while (bytes.size > maxBytes && qualidade >= 35)
        bytes.takeIf { it.size <= maxBytes }
    }.getOrNull()

    /** A foto com no máximo [ladoMaximo] px no lado maior (para a leitura do texto, em resolução maior). */
    fun bitmap(uri: Uri, ladoMaximo: Int): Bitmap? = runCatching {
        val bitmap = decodificar(uri, ladoMaximo) ?: return null
        val escala = ladoMaximo.toFloat() / max(bitmap.width, bitmap.height)
        if (escala < 1f) {
            Bitmap.createScaledBitmap(bitmap, (bitmap.width * escala).toInt(), (bitmap.height * escala).toInt(), true)
        } else {
            bitmap
        }
    }.getOrNull()

    private fun decodificar(uri: Uri, ladoMaximo: Int): Bitmap? =
        if (Build.VERSION.SDK_INT >= 28) {
            // ImageDecoder já respeita a rotação da foto (EXIF).
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(contexto.contentResolver, uri)) { decoder, info, _ ->
                val maior = max(info.size.width, info.size.height)
                if (maior > ladoMaximo) {
                    val f = ladoMaximo.toFloat() / maior
                    decoder.setTargetSize((info.size.width * f).toInt(), (info.size.height * f).toInt())
                }
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
        } else {
            val limites = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            contexto.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, limites) }
            var amostra = 1
            while (max(limites.outWidth, limites.outHeight) / (amostra * 2) >= ladoMaximo) amostra *= 2
            val opcoes = BitmapFactory.Options().apply { inSampleSize = amostra }
            contexto.contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opcoes) }
        }
}
