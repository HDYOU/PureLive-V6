package com.mystyle.purelive.astra

import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509TrustManager
import okhttp3.OkHttpClient

/**
 * Accepts any TLS certificate and any host name.
 *
 * Debug only. Even after the network security config trusts user-installed CAs,
 * an OkHttp stack pinned to its own trust store still fails the handshake on a
 * private or self-signed certificate, and a proxy MITM certificate makes every
 * https request fail. Plain HTTP is a separate matter and is allowed by the
 * base-config in astra_network_policy.xml.
 */
internal object InsecureTls {
    private val manager = object : X509TrustManager {
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    val socketFactory: SSLSocketFactory by lazy {
        SSLContext.getInstance("TLS").apply {
            init(null, arrayOf(manager), SecureRandom())
        }.socketFactory
    }

    fun apply(builder: OkHttpClient.Builder): OkHttpClient.Builder =
        builder
            .sslSocketFactory(socketFactory, manager)
            .hostnameVerifier { _, _ -> true }
}
