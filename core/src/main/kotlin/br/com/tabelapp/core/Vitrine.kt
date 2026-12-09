package br.com.tabelapp.core

/** Vitrine pública do PDV: página web com os preços da loja, aberta pelo link compartilhado. */
object Vitrine {
    const val ENDERECO_BASE = "https://tabelapp.github.io/App/loja/"
    const val HORARIO_MAX = 200

    /** Link da vitrine: tabelapp.github.io/App/loja/?<slug>. */
    fun link(slug: String): String = ENDERECO_BASE + "?" + slug

    /** Mensagem pronta para o PDV mandar aos clientes pelo WhatsApp. */
    fun mensagem(nomeLoja: String, slug: String): String =
        "Confira os preços e as ofertas da ${nomeLoja.trim()} no Tabelapp: ${link(slug)}"
}
