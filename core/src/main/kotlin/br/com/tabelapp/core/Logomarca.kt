package br.com.tabelapp.core

/**
 * Logomarca do PDV (pasta pública "logos/<pdv_id>/" no Supabase; no banco a coluna continua
 * `pdvs.logo_path`). Textos que o usuário vê e a regra de limpeza dos arquivos antigos.
 */
object Logomarca {
    const val TAMANHO_MAXIMO_BYTES = 1_048_576
    val FORMATOS = listOf("image/png", "image/jpeg", "image/webp")

    const val SEM_LOGOMARCA = "Sem logomarca ainda"
    const val BOTAO_ENVIAR = "Enviar a logomarca da loja"
    const val BOTAO_TROCAR = "Trocar a logomarca"
    const val ENVIANDO = "Enviando a logomarca..."
    const val RECEBIDA = "Logomarca recebida! Ela já aparece na sua vitrine."
    const val ERRO_ENVIO = "Não deu para enviar a logomarca. Confira a internet e tente de novo."
    const val ERRO_GRANDE = "A imagem é grande demais (máximo 1 MB). Escolha outra imagem."
    const val ERRO_FORMATO = "Formato não aceito. Use uma imagem PNG, JPEG ou WEBP."
    const val ERRO_LEITURA = "Não deu para ler essa imagem. Escolha outra."
    const val TENTAR_DE_NOVO = "Tentar de novo"

    /** Texto alternativo da imagem (leitor de tela): "Logomarca da Mercado Quitandinha". */
    fun descricao(nomeLoja: String): String = "Logomarca da ${nomeLoja.trim()}"

    /**
     * Depois de gravar a logomarca nova: os outros arquivos da pasta do PDV sobram e são apagados.
     * [arquivos] são os nomes na pasta "<pdv_id>/"; [atual] é o caminho completo gravado no cadastro.
     */
    fun paraApagar(pdvId: String, arquivos: List<String>, atual: String): List<String> =
        arquivos.map { "$pdvId/$it" }.filter { it != atual && !it.endsWith("/.emptyFolderPlaceholder") }

    /** Classifica a recusa da pasta "logos" pelo texto do erro (tamanho ou formato); null = outro erro. */
    fun recusa(textoDoErro: String?, status: Int? = null): String? {
        val t = textoDoErro.orEmpty().lowercase()
        return when {
            status == 413 || "too large" in t || "maximum allowed size" in t || "size" in t && "exceed" in t -> ERRO_GRANDE
            "mime" in t || "content type" in t || "not supported" in t -> ERRO_FORMATO
            else -> null
        }
    }
}
