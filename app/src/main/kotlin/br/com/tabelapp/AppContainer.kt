package br.com.tabelapp

import android.content.Context
import br.com.tabelapp.dados.AtualizacaoApp
import br.com.tabelapp.dados.AuthRepositorio
import br.com.tabelapp.dados.ConsultaCnpj
import br.com.tabelapp.dados.CotacoesRepositorio
import br.com.tabelapp.dados.Geocodificador
import br.com.tabelapp.dados.Imagens
import br.com.tabelapp.dados.LeitorTexto
import br.com.tabelapp.dados.BancoNotasLocais
import br.com.tabelapp.dados.ListasRepositorio
import br.com.tabelapp.dados.Localizacao
import br.com.tabelapp.dados.NotaFiscalRepositorio
import br.com.tabelapp.dados.NotasLocaisRepositorio
import br.com.tabelapp.dados.PdvRepositorio
import br.com.tabelapp.dados.Preferencias
import br.com.tabelapp.dados.SomConfirmacao
import br.com.tabelapp.dados.demo.DemoAuthRepositorio
import br.com.tabelapp.dados.demo.DemoBanco
import br.com.tabelapp.dados.demo.DemoCotacoesRepositorio
import br.com.tabelapp.dados.demo.DemoListasRepositorio
import br.com.tabelapp.dados.demo.DemoNotaFiscalRepositorio
import br.com.tabelapp.dados.demo.DemoPdvRepositorio
import br.com.tabelapp.dados.supabase.SupabaseAuthRepositorio
import br.com.tabelapp.dados.supabase.SupabaseCotacoesRepositorio
import br.com.tabelapp.dados.supabase.SupabaseListasRepositorio
import br.com.tabelapp.dados.supabase.SupabaseNotaFiscalRepositorio
import br.com.tabelapp.dados.supabase.SupabasePdvRepositorio
import io.github.jan.supabase.auth.Auth
import io.github.jan.supabase.compose.auth.ComposeAuth
import io.github.jan.supabase.compose.auth.googleNativeLogin
import io.github.jan.supabase.createSupabaseClient
import io.github.jan.supabase.postgrest.Postgrest
import io.github.jan.supabase.storage.Storage
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Dispatchers

/**
 * Injeção de dependências manual (sem Hilt, para manter o projeto simples).
 *
 * Sem SUPABASE_URL configurado, o app sobe em MODO DEMONSTRAÇÃO com dados
 * fictícios — dá para instalar e navegar sem backend nenhum.
 */
class AppContainer(contexto: Context) {

    val modoDemo: Boolean = BuildConfig.SUPABASE_URL.isBlank() || BuildConfig.SUPABASE_ANON_KEY.isBlank()

    private val escopo = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    val preferencias = Preferencias(contexto)
    val localizacao = Localizacao(contexto)
    val geocodificador = Geocodificador(contexto)
    val imagens = Imagens(contexto)
    /** Aviso de versão nova pela Play Store (desligado no modo demonstração). */
    val atualizacao = AtualizacaoApp(contexto, preferencias, ativo = !modoDemo)
    val leitorTexto = LeitorTexto(imagens)
    /** Minhas Notas: notas completas guardadas só no celular (também no modo demonstração). */
    val notasLocais: NotasLocaisRepositorio = BancoNotasLocais(contexto)
    /** Caixa registradora + vibração quando a nota é lançada. */
    val somConfirmacao = SomConfirmacao(contexto, preferencias)

    val auth: AuthRepositorio
    val cotacoes: CotacoesRepositorio
    val notasFiscais: NotaFiscalRepositorio
    val pdvs: PdvRepositorio
    val listas: ListasRepositorio

    init {
        if (modoDemo) {
            val banco = DemoBanco()
            auth = DemoAuthRepositorio()
            cotacoes = DemoCotacoesRepositorio(banco)
            notasFiscais = DemoNotaFiscalRepositorio(banco)
            pdvs = DemoPdvRepositorio(banco)
            listas = DemoListasRepositorio(banco)
        } else {
            val googleConfigurado = BuildConfig.GOOGLE_WEB_CLIENT_ID.isNotBlank()
            val supabase = createSupabaseClient(BuildConfig.SUPABASE_URL, BuildConfig.SUPABASE_ANON_KEY) {
                install(Auth)
                install(Postgrest)
                install(Storage)
                install(ComposeAuth) {
                    if (googleConfigurado) googleNativeLogin(serverClientId = BuildConfig.GOOGLE_WEB_CLIENT_ID)
                }
            }
            auth = SupabaseAuthRepositorio(supabase, escopo, googleConfigurado)
            cotacoes = SupabaseCotacoesRepositorio(supabase)
            notasFiscais = SupabaseNotaFiscalRepositorio(supabase)
            pdvs = SupabasePdvRepositorio(supabase, ConsultaCnpj())
            listas = SupabaseListasRepositorio(supabase)
        }
    }
}
