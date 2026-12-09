package br.com.tabelapp.dados

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.SoundPool
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import br.com.tabelapp.R
import br.com.tabelapp.erros.Erros

/**
 * Som de caixa registradora com moedinhas (`res/raw/caixa_moedinhas.ogg`) + vibração curta,
 * tocados uma vez quando a nota é lançada e guardada em Minhas Notas.
 *
 * - Canal de notificação (nunca o de mídia): segue o volume de notificação do celular.
 * - Modo silencioso ou só vibrar: só a vibração.
 * - "Sons do app" desligado no menu (⋮): só a vibração.
 */
class SomConfirmacao(contexto: Context, private val preferencias: Preferencias) {
    private val app = contexto.applicationContext
    private val audio = app.getSystemService(AudioManager::class.java)

    private val pool = SoundPool.Builder()
        .setMaxStreams(1)
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_EVENT)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build(),
        )
        .build()

    @Volatile private var carregado = false
    // Carrega já na abertura do app (15 KB): na hora da nota o som sai sem atraso.
    private val somId = pool.load(app, R.raw.caixa_moedinhas, 1)

    init {
        pool.setOnLoadCompleteListener { _, id, status -> if (id == somId && status == 0) carregado = true }
    }

    fun tocar() {
        runCatching {
            if (preferencias.sonsDoApp && audio?.ringerMode == AudioManager.RINGER_MODE_NORMAL && carregado) {
                // Volume relativo ao de notificação do celular, um pouco abaixo dele: não pode assustar.
                pool.play(somId, VOLUME, VOLUME, 1, 0, 1f)
            }
            vibrar()
        }.onFailure { Erros.registrar("som confirmação", null, it) }
    }

    private fun vibrar() {
        val vibrador: Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            app.getSystemService(VibratorManager::class.java)?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            app.getSystemService(Vibrator::class.java)
        }
        if (vibrador?.hasVibrator() != true) return
        vibrador.vibrate(VibrationEffect.createOneShot(VIBRACAO_MS, VibrationEffect.DEFAULT_AMPLITUDE))
    }

    private companion object {
        const val VOLUME = 0.7f
        const val VIBRACAO_MS = 50L
    }
}
