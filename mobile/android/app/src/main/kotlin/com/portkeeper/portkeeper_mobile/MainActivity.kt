package com.portkeeper.portkeeper_mobile

import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.UUID

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val exports = File(cacheDir, "curl-exports")
        val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
        exports.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "portkeeper/native")
            .setMethodCallHandler { call, result ->
                try {
                    val settings = getSharedPreferences("profiles", MODE_PRIVATE)
                    when (call.method) {
                        "deviceName" -> result.success(listOf(android.os.Build.MANUFACTURER, android.os.Build.MODEL).filter { it.isNotBlank() }.distinct().joinToString(" "))
                        "appVersion" -> result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                        "loadDarkTheme" -> result.success(settings.getBoolean("darkTheme", false))
                        "saveDarkTheme" -> result.success(settings.edit().putBoolean("darkTheme", call.argument<Boolean>("enabled")!!).commit())
                        "loadSelectedServer" -> result.success(settings.getString("selectedServer", null))
                        "saveSelectedServer" -> result.success(settings.edit()
                            .putString("selectedServer", call.argument<String>("alias")!!).commit())
                        "loadKnownSSHHosts" -> result.success(settings.getString("knownSSHHosts", "{}"))
                        "saveKnownSSHHosts" -> result.success(settings.edit()
                            .putString("knownSSHHosts", call.argument<String>("hosts")!!).commit())
                        "load" -> result.success(settings.getString("profiles", "[]"))
                        "save" -> result.success(settings.edit()
                            .putString("profiles", call.argument<String>("profiles")!!).commit())
                        "open" -> {
                            val uri = Uri.parse(call.argument<String>("url")!!)
                            require(uri.scheme == "https")
                            startActivity(Intent(Intent.ACTION_VIEW, uri))
                            result.success(true)
                        }
                        "share" -> {
                            val intent = Intent(Intent.ACTION_SEND)
                            intent.type = "text/plain"
                            intent.putExtra(Intent.EXTRA_TEXT, call.argument<String>("text")!!)
                            startActivity(Intent.createChooser(intent, "Share PortKeeper data"))
                            result.success(true)
                        }
                        "shareCurlFile" -> {
                            val text = requireNotNull(call.argument<String>("text"))
                            require(text.length <= 4096)
                            val export = File(exports, UUID.randomUUID().toString())
                            check(export.mkdirs())
                            val file = File(export, "portkeeper.curl")
                            file.writeText(text)
                            val uri = FileProvider.getUriForFile(this, "$packageName.exports", file)
                            val intent = Intent(Intent.ACTION_SEND).apply {
                                type = "application/octet-stream"
                                putExtra(Intent.EXTRA_STREAM, uri)
                                clipData = ClipData.newRawUri("portkeeper.curl", uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            startActivity(Intent.createChooser(intent, "Share curl configuration"))
                            result.success(true)
                        }
                        "keyCreate", "keySign", "keyDelete" -> {
                            val id = call.argument<String>("alias")!!
                            require(id.matches(Regex("[A-Za-z0-9_-]{24,64}")))
                            val alias = "portkeeper.$id"
                            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                            when (call.method) {
                                "keyCreate" -> {
                                    check(!store.containsAlias(alias))
                                    val generator = KeyPairGenerator.getInstance("EC", "AndroidKeyStore")
                                    generator.initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                                        .setDigests(KeyProperties.DIGEST_SHA256)
                                        .build())
                                    result.success(encoded(generator.generateKeyPair().public.encoded))
                                }
                                "keySign" -> {
                                    val key = store.getKey(alias, null) as java.security.PrivateKey
                                    val signer = Signature.getInstance("SHA256withECDSA")
                                    signer.initSign(key)
                                    signer.update(call.argument<ByteArray>("payload")!!)
                                    result.success(encoded(signer.sign()))
                                }
                                else -> {
                                    store.deleteEntry(alias)
                                    result.success(true)
                                }
                            }
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("native_operation_failed", "PortKeeper could not complete the platform operation.", null)
                }
            }
    }

    private fun encoded(bytes: ByteArray): String =
        Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
}
