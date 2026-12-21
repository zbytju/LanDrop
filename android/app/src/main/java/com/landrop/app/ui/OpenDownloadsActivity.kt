package com.landrop.app.ui

import android.app.DownloadManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import android.widget.Toast
import androidx.activity.ComponentActivity

/**
 * Transparent trampoline Activity launched when tapping a file-received completion notification.
 * Opens the system File Manager directly to the Downloads directory (or received subfolder)
 * with OEM-safe fallbacks (MagicOS / HyperOS / ColorOS / One UI / Pixel).
 */
class OpenDownloadsActivity : ComponentActivity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val subDir = intent?.getStringExtra(EXTRA_SUB_DIR).orEmpty()
        openDownloadDirectory(this, subDir)
        finish()
    }

    companion object {
        const val EXTRA_SUB_DIR = "extra_sub_dir"

        fun createIntent(context: Context, subDir: String = ""): Intent {
            return Intent(context, OpenDownloadsActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
                if (subDir.isNotBlank()) {
                    putExtra(EXTRA_SUB_DIR, subDir)
                }
            }
        }

        fun extractSubDir(savedDisplayPath: String?): String {
            if (savedDisplayPath.isNullOrBlank()) return ""
            // savedDisplayPath format: "Downloads/file.ext" or "Downloads/SubFolder/file.ext"
            val trimmed = savedDisplayPath.removePrefix("Downloads/").removePrefix("Download/")
            val lastSlash = trimmed.lastIndexOf('/')
            return if (lastSlash > 0) trimmed.substring(0, lastSlash) else ""
        }

        fun openDownloadDirectory(context: Context, subDir: String = "") {
            val cleanSub = subDir.trim('/')
            val candidates = mutableListOf<Intent>()

            // 1. If file was saved into a subfolder under Download, try opening that exact folder directly
            if (cleanSub.isNotEmpty()) {
                val subDocUri = DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents",
                    "primary:Download/$cleanSub"
                )
                candidates.add(
                    Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(subDocUri, DocumentsContract.Document.MIME_TYPE_DIR)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                )
            }

            // 2. Native system Downloads folder (widely handled by Honor/Huawei/Xiaomi/Samsung/Pixel File Manager)
            candidates.add(
                Intent(DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )

            // 3. Android DocumentsUI direct Download directory URI
            val downloadDocUri = DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents",
                "primary:Download"
            )
            candidates.add(
                Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(downloadDocUri, DocumentsContract.Document.MIME_TYPE_DIR)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            )

            // 4. Generic external storage root in system Files app
            candidates.add(
                Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(
                        Uri.parse("content://com.android.externalstorage.documents/root/primary"),
                        DocumentsContract.Document.MIME_TYPE_DIR
                    )
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            )

            for (candidate in candidates) {
                val launched = runCatching {
                    context.startActivity(candidate)
                    true
                }.getOrDefault(false)
                if (launched) return
            }

            Toast.makeText(
                context,
                if (cleanSub.isEmpty()) "文件已保存到系统 Download 目录" else "文件已保存到 Download/$cleanSub",
                Toast.LENGTH_LONG
            ).show()
            runCatching {
                context.startActivity(
                    Intent(context, MainActivity::class.java).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                    }
                )
            }
        }
    }
}
