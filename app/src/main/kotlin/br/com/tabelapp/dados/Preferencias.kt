package br.com.tabelapp.dados

import android.content.Context
import androidx.core.content.edit
import java.time.LocalDate

/** Preferências locais do aparelho (não vão para o servidor). */
class Preferencias(contexto: Context) {
    private val prefs = contexto.getSharedPreferences("tabelapp", Context.MODE_PRIVATE)

    /** Pop-up de responsabilidade pelos preços: mostrado na primeira abertura da tela inicial. */
    var disclaimerAceito: Boolean
        get() = prefs.getBoolean(CHAVE_DISCLAIMER, false)
        set(valor) = prefs.edit { putBoolean(CHAVE_DISCLAIMER, valor) }

    /**
     * Versão dos Termos aceita no cadastro, ainda não gravada no servidor (a conta
     * acabou de nascer). É gravada assim que a pessoa entra.
     */
    var aceiteTermosPendente: String?
        get() = prefs.getString(CHAVE_ACEITE, null)
        set(valor) = prefs.edit { if (valor == null) remove(CHAVE_ACEITE) else putString(CHAVE_ACEITE, valor) }

    /** Dia em que a pessoa tocou em "Agora não" no aviso de versão nova (não repete no mesmo dia). */
    var atualizacaoDispensadaEm: LocalDate?
        get() = prefs.getString(CHAVE_ATUALIZACAO, null)?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        set(valor) = prefs.edit { if (valor == null) remove(CHAVE_ATUALIZACAO) else putString(CHAVE_ATUALIZACAO, valor.toString()) }

    /** "Sons do app" no menu (⋮): som da caixa registradora ao lançar a nota. Ligado por padrão. */
    var sonsDoApp: Boolean
        get() = prefs.getBoolean(CHAVE_SONS, true)
        set(valor) = prefs.edit { putBoolean(CHAVE_SONS, valor) }

    private companion object {
        const val CHAVE_DISCLAIMER = "disclaimer_aceito_v1"
        const val CHAVE_ACEITE = "aceite_termos_pendente"
        const val CHAVE_ATUALIZACAO = "atualizacao_dispensada_em"
        const val CHAVE_SONS = "sons_do_app"
    }
}
