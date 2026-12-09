package br.com.tabelapp.core

/**
 * Página da loja (etapa 1): o que o dono personaliza no painel ("Minha página").
 * Mesmas regras do banco (migração 20261209003600_minha_pagina.sql).
 */

/** Cor de fundo da capa sem imagem. Mesmos códigos da constraint `lojas_capa_cor_valida`. */
enum class CorCapa(val codigo: String, val rotulo: String) {
    AMARELO("amarelo", "Amarelo"),
    GRAFITE("grafite", "Grafite"),
    VERMELHO("vermelho", "Vermelho"),
    AZUL("azul", "Azul");

    companion object {
        fun doCodigo(codigo: String?): CorCapa = entries.firstOrNull { it.codigo == codigo } ?: AMARELO
    }
}

/** Personalização da página de uma loja (cada CNPJ é uma loja). Caminhos no bucket público "lojas". */
data class PaginaPersonalizada(
    val lojaId: String,
    /** Endereço da página (ex.: mercado-boa-vista-centro). Gerado pelo banco; não muda. */
    val slug: String?,
    val logoPath: String? = null,
    val capaPath: String? = null,
    val capaTexto: String? = null,
    val capaCor: CorCapa = CorCapa.AMARELO,
)

object MinhaPagina {
    /** Ofertas em destaque por loja (mesmo valor de `limite_destaques()` no banco). */
    const val LIMITE_DESTAQUES = 6

    /** Frase da capa. */
    const val MAX_TEXTO_CAPA = 60

    /** Tamanho máximo das imagens enviadas (logo e capa), depois de comprimidas. */
    const val MAX_BYTES_IMAGEM = 200 * 1024

    /** Lado do logo (quadrado) e largura da capa (proporção 3:1), em px. */
    const val LADO_LOGO = 512
    const val LARGURA_CAPA = 1200
    const val PROPORCAO_CAPA = 3f

    /**
     * Iniciais do nome da loja para o círculo amarelo quando não há logo:
     * "Mercado Boa Vista" -> "MB"; "Sacolão" -> "SA"; sem nome -> "?".
     * Ignora palavras curtas de ligação (de, da, do, e...).
     */
    fun iniciais(nome: String): String {
        val ligacao = setOf("de", "da", "do", "das", "dos", "e", "&")
        val palavras = nome.trim().split(Regex("""\s+"""))
            .map { p -> p.filter { it.isLetterOrDigit() } }
            .filter { it.isNotEmpty() }
        val fortes = palavras.filter { it.lowercase() !in ligacao }.ifEmpty { palavras }
        return when {
            fortes.isEmpty() -> "?"
            fortes.size == 1 -> fortes[0].take(2)
            else -> "${fortes[0].first()}${fortes[1].first()}"
        }.uppercase()
    }

    /** Frase da capa como vai para o banco: sem espaços nas pontas, até 60 caracteres; vazia = null. */
    fun textoCapa(texto: String): String? = texto.trim().take(MAX_TEXTO_CAPA).ifEmpty { null }

    /** Só item no ar pode ser destacado (pausado, pausado pelo limite ou vencido, não). */
    fun podeDestacar(estado: EstadoItem): Boolean = estado == EstadoItem.ATIVO

    /** Destaques que aparecem na página: os marcados que estão no ar. */
    fun destaquesNoAr(precos: List<PrecoPdv>, destacados: Set<String>): List<PrecoPdv> =
        precos.filter { it.id in destacados && podeDestacar(it.estado) }

    /** Ainda há lugar para mais um destaque? */
    fun temLugar(precos: List<PrecoPdv>, destacados: Set<String>): Boolean =
        destaquesNoAr(precos, destacados).size < LIMITE_DESTAQUES
}
