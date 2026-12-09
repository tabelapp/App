package br.com.tabelapp.dados

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import br.com.tabelapp.core.NotaLocal
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Minhas Notas: as notas completas, guardadas SÓ no celular. Nada daqui vai para o servidor
 * (para a base comum continuam indo só os preços, pelo [NotaFiscalRepositorio]).
 */
interface NotasLocaisRepositorio {
    /** A nota (44 números da chave) já está guardada no celular? */
    suspend fun existe(chaveAcesso: String): Boolean

    /** Guarda a nota com os itens. @return false se ela já estava guardada (não duplica). */
    suspend fun gravar(nota: NotaLocal): Boolean
}

/**
 * Banco local (SQLite do Android, sem biblioteca extra). Valores em centavos (inteiros), como
 * no Supabase; datas em texto ISO ("2026-12-09T14:32:10"), que ordena certo.
 *
 * Tabelas da especificação "Minhas Notas" (etapa 1): `notas`, `nota_itens` e `regras_categoria`.
 * `orcamentos` entra na fase 2, numa versão nova do banco (onUpgrade).
 */
class BancoNotasLocais(contexto: Context) :
    SQLiteOpenHelper(contexto.applicationContext, NOME, null, VERSAO), NotasLocaisRepositorio {

    override fun onConfigure(db: SQLiteDatabase) {
        db.setForeignKeyConstraintsEnabled(true)
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE notas (
              id                INTEGER PRIMARY KEY AUTOINCREMENT,
              chave_acesso      TEXT    NOT NULL UNIQUE CHECK (length(chave_acesso) = 44),
              loja_nome         TEXT    NOT NULL,
              loja_cnpj         TEXT,
              loja_endereco     TEXT,
              data_hora         TEXT    NOT NULL,
              total_centavos    INTEGER NOT NULL,
              desconto_centavos INTEGER NOT NULL DEFAULT 0,
              qtd_itens         INTEGER NOT NULL,
              pdf_caminho       TEXT,
              criada_em         TEXT    NOT NULL
            )
            """.trimIndent(),
        )
        db.execSQL("CREATE INDEX notas_data_hora_idx ON notas (data_hora)")
        db.execSQL(
            """
            CREATE TABLE nota_itens (
              id                  INTEGER PRIMARY KEY AUTOINCREMENT,
              nota_id             INTEGER NOT NULL REFERENCES notas (id) ON DELETE CASCADE,
              produto             TEXT    NOT NULL,
              produto_busca       TEXT    NOT NULL,
              quantidade          REAL    NOT NULL,
              unidade             TEXT,
              preco_unit_centavos INTEGER NOT NULL,
              total_centavos      INTEGER NOT NULL,
              categoria           TEXT,
              categoria_manual    INTEGER NOT NULL DEFAULT 0,
              ncm                 TEXT
            )
            """.trimIndent(),
        )
        db.execSQL("CREATE INDEX nota_itens_nota_idx ON nota_itens (nota_id)")
        db.execSQL("CREATE INDEX nota_itens_busca_idx ON nota_itens (produto_busca)")
        // Correções do usuário ("cafe 3 coracoes" -> Mercearia), aplicadas nas próximas notas (etapa 3).
        db.execSQL(
            """
            CREATE TABLE regras_categoria (
              produto_busca TEXT PRIMARY KEY,
              categoria     TEXT NOT NULL
            )
            """.trimIndent(),
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, antiga: Int, nova: Int) {
        // Versão 1 é a primeira. Migrações futuras entram aqui, sem apagar as notas da pessoa.
    }

    override suspend fun existe(chaveAcesso: String): Boolean = withContext(Dispatchers.IO) {
        readableDatabase.rawQuery("SELECT 1 FROM notas WHERE chave_acesso = ? LIMIT 1", arrayOf(chaveAcesso)).use {
            it.moveToFirst()
        }
    }

    override suspend fun gravar(nota: NotaLocal): Boolean = withContext(Dispatchers.IO) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            val notaId = db.insertWithOnConflict(
                "notas", null,
                ContentValues().apply {
                    put("chave_acesso", nota.chaveAcesso)
                    put("loja_nome", nota.lojaNome)
                    put("loja_cnpj", nota.lojaCnpj)
                    put("loja_endereco", nota.lojaEndereco)
                    put("data_hora", nota.dataHora.toString())
                    put("total_centavos", nota.totalCentavos)
                    put("desconto_centavos", nota.descontoCentavos)
                    put("qtd_itens", nota.qtdItens)
                    put("pdf_caminho", nota.pdfCaminho)
                    put("criada_em", java.time.LocalDateTime.now().withNano(0).toString())
                },
                SQLiteDatabase.CONFLICT_IGNORE,
            )
            if (notaId == -1L) return@withContext false // mesma chave: já estava guardada
            nota.itens.forEach { item ->
                db.insertOrThrow(
                    "nota_itens", null,
                    ContentValues().apply {
                        put("nota_id", notaId)
                        put("produto", item.produto)
                        put("produto_busca", item.produtoBusca)
                        put("quantidade", item.quantidade)
                        put("unidade", item.unidade)
                        put("preco_unit_centavos", item.precoUnitCentavos)
                        put("total_centavos", item.totalCentavos)
                        put("categoria", item.categoria)
                        put("categoria_manual", if (item.categoriaManual) 1 else 0)
                        put("ncm", item.ncm)
                    },
                )
            }
            db.setTransactionSuccessful()
            true
        } finally {
            db.endTransaction()
        }
    }

    private companion object {
        const val NOME = "minhas_notas.db"
        const val VERSAO = 1
    }
}
