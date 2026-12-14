package dev.auracam.aura

import java.net.Inet4Address
import java.net.NetworkInterface

/** 同じ LAN 上で iPhone から届きそうな IPv4 アドレスを列挙する（Wi-Fi 優先） */
fun localIPv4Addresses(): List<String> = runCatching {
    NetworkInterface.getNetworkInterfaces().toList()
        .filter { it.isUp && !it.isLoopback && !it.isVirtual }
        .filterNot { ni -> listOf("rmnet", "ccmni", "dummy", "tun", "p2p").any { ni.name.startsWith(it) } }
        .sortedBy { ni ->
            when {
                ni.name.startsWith("wlan") -> 0
                ni.name.startsWith("eth") -> 1
                else -> 2
            }
        }
        .flatMap { ni ->
            ni.inetAddresses.toList()
                .filterIsInstance<Inet4Address>()
                .filter { !it.isLoopbackAddress && !it.isLinkLocalAddress }
                .mapNotNull { it.hostAddress }
        }
        .distinct()
}.getOrDefault(emptyList())
