package com.landrop.app.security

import android.content.Context
import android.util.Base64
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.jce.provider.BouncyCastleProvider
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.math.BigInteger
import java.security.*
import java.security.cert.CertificateException
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.*
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlin.math.abs

class IdentityManager(context: Context) {
    val deviceId: String
    val certificate: X509Certificate
    val privateKey: PrivateKey
    val certDer: ByteArray
    val fingerprint: String

    val shortFingerprint: String
        get() {
            val p = fingerprint.take(8).uppercase()
            return if (p.length == 8) "${p.substring(0, 4)}-${p.substring(4, 8)}" else p
        }

    private val keyStore: KeyStore
    private val keyPassword = "landrop-local-ks".toCharArray()

    init {
        val dir = File(context.filesDir, "landrop/identity").apply { mkdirs() }
        val idFile = File(dir, "device_id.txt")
        deviceId = if (idFile.exists() && idFile.readText().trim().isNotEmpty()) {
            idFile.readText().trim()
        } else {
            UUID.randomUUID().toString().lowercase().also { idFile.writeText(it) }
        }

        val ksFile = File(dir, "identity.p12")
        val loaded = if (ksFile.exists()) {
            runCatching { loadKeyStore(ksFile) }.getOrNull()
        } else null

        if (loaded != null) {
            keyStore = loaded.first
            privateKey = loaded.second
            certificate = loaded.third
        } else {
            val generated = generateAndSaveKeyStore(ksFile, deviceId)
            keyStore = generated.first
            privateKey = generated.second
            certificate = generated.third
        }

        certDer = certificate.encoded
        fingerprint = sha256Hex(certDer)
    }

    private fun loadKeyStore(file: File): Triple<KeyStore, PrivateKey, X509Certificate> {
        val ks = KeyStore.getInstance("PKCS12")
        FileInputStream(file).use { ks.load(it, keyPassword) }
        val key = ks.getKey("landrop", keyPassword) as PrivateKey
        val cert = ks.getCertificate("landrop") as X509Certificate
        return Triple(ks, key, cert)
    }

    private fun generateAndSaveKeyStore(
        file: File,
        deviceId: String
    ): Triple<KeyStore, PrivateKey, X509Certificate> {
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp256r1"), SecureRandom())
        val pair = kpg.generateKeyPair()

        val now = Date()
        val tenYearsLater = Date(now.time + 3650L * 24 * 60 * 60 * 1000)
        val subject = X500Name("CN=LanDrop-${deviceId.take(12)}")
        val serial = BigInteger(128, SecureRandom())

        val builder = JcaX509v3CertificateBuilder(
            subject,
            serial,
            now,
            tenYearsLater,
            subject,
            pair.public
        )
        val bcProvider = BouncyCastleProvider()
        val signer = JcaContentSignerBuilder("SHA256withECDSA")
            .setProvider(bcProvider)
            .build(pair.private)
        val cert = JcaX509CertificateConverter()
            .setProvider(bcProvider)
            .getCertificate(builder.build(signer))

        val ks = KeyStore.getInstance("PKCS12")
        ks.load(null, keyPassword)
        ks.setKeyEntry("landrop", pair.private, keyPassword, arrayOf(cert))
        FileOutputStream(file).use { ks.store(it, keyPassword) }

        return Triple(ks, pair.private, cert)
    }

    fun signHello(serverFingerprint: String, timestampSec: Long): String {
        val payload = "LANDROP-V1|${serverFingerprint.lowercase()}|$deviceId|$timestampSec"
        val sig = Signature.getInstance("SHA256withECDSA")
        sig.initSign(privateKey)
        sig.update(payload.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(sig.sign(), Base64.NO_WRAP)
    }

    fun verifyPeerHello(
        certDerBase64: String,
        peerDeviceId: String,
        timestampSec: Long,
        signatureBase64: String
    ): String? {
        val nowSec = System.currentTimeMillis() / 1000L
        if (abs(nowSec - timestampSec) > 300L) return null
        return runCatching {
            val peerDer = Base64.decode(certDerBase64, Base64.DEFAULT)
            val sigBytes = Base64.decode(signatureBase64, Base64.DEFAULT)
            val cf = CertificateFactory.getInstance("X.509")
            val peerCert = cf.generateCertificate(ByteArrayInputStream(peerDer)) as X509Certificate
            val payload = "LANDROP-V1|${fingerprint.lowercase()}|$peerDeviceId|$timestampSec"
            val verifier = Signature.getInstance("SHA256withECDSA")
            verifier.initVerify(peerCert.publicKey)
            verifier.update(payload.toByteArray(Charsets.UTF_8))
            if (!verifier.verify(sigBytes)) return null
            sha256Hex(peerDer)
        }.getOrNull()
    }

    fun makeServerSSLContext(): SSLContext {
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(keyStore, keyPassword)
        return SSLContext.getInstance("TLS").apply {
            init(kmf.keyManagers, null, SecureRandom())
        }
    }

    fun makeClientSSLContext(
        expectedFingerprint: String?,
        onServerFingerprint: (String) -> Unit
    ): SSLContext {
        val trustManager = object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull()
                    ?: throw CertificateException("Server presented no certificate")
                val fp = sha256Hex(leaf.encoded)
                onServerFingerprint(fp)
                if (!expectedFingerprint.isNullOrBlank() && !fp.equals(expectedFingerprint, ignoreCase = true)) {
                    throw CertificateException("Fingerprint mismatch: expected $expectedFingerprint, got $fp")
                }
            }
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        return SSLContext.getInstance("TLS").apply {
            init(null, arrayOf<TrustManager>(trustManager), SecureRandom())
        }
    }

    companion object {
        fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
