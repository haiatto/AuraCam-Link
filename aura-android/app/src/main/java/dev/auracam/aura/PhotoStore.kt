package dev.auracam.aura

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore

data class GalleryItem(val uri: Uri, val name: String, val dateAdded: Long)

/** 受け取った写真を Aura の「Pictures/AuraCam」フォルダ（MediaStore）に保存・一覧する */
class PhotoStore(private val context: Context) {
    private val relativeDir = Environment.DIRECTORY_PICTURES + "/AuraCam"
    private val collection: Uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI

    fun save(bytes: ByteArray, fileName: String, mime: String): Uri {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, ensureExtension(fileName, mime))
            put(MediaStore.Images.Media.MIME_TYPE, mime)
            put(MediaStore.Images.Media.RELATIVE_PATH, relativeDir)
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values) ?: error("MediaStore insert failed")
        try {
            resolver.openOutputStream(uri)?.use { it.write(bytes) } ?: error("open failed")
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return uri
    }

    /** このアプリが保存した写真を新しい順に返す */
    fun list(): List<GalleryItem> {
        val out = mutableListOf<GalleryItem>()
        val projection = arrayOf(
            MediaStore.Images.Media._ID,
            MediaStore.Images.Media.DISPLAY_NAME,
            MediaStore.Images.Media.DATE_ADDED,
        )
        context.contentResolver.query(
            collection, projection,
            "${MediaStore.Images.Media.RELATIVE_PATH} LIKE ?", arrayOf("$relativeDir%"),
            "${MediaStore.Images.Media.DATE_ADDED} DESC",
        )?.use { c ->
            while (c.moveToNext()) {
                val id = c.getLong(0)
                out += GalleryItem(
                    uri = ContentUris.withAppendedId(collection, id),
                    name = c.getString(1) ?: "",
                    dateAdded = c.getLong(2),
                )
            }
        }
        return out
    }

    /**
     * 写真を消す。消せなかったもの（再インストール前に保存したなど、今のアプリの持ち物でないもの）を返す。
     * それらは MediaStore.createDeleteRequest で利用者に確認してから消す
     */
    fun delete(uris: List<Uri>): List<Uri> = uris.filter { uri ->
        try {
            context.contentResolver.delete(uri, null, null)
            false
        } catch (e: SecurityException) {
            true
        }
    }

    private fun ensureExtension(name: String, mime: String): String {
        if (name.contains('.')) return name
        val ext = when (mime) {
            "image/heic", "image/heif" -> "heic"
            "image/png" -> "png"
            else -> "jpg"
        }
        return "$name.$ext"
    }
}
