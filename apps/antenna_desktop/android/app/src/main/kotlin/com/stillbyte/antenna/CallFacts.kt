// SPDX-License-Identifier: AGPL-3.0-only
// The phone's facts for a failed call's report (CALLS.md §2.9), the `facts` call on `antenna/calls`, as the iPhone
// gives them (AntennaCalls.swift): the app's build, the Android version, the phone's make and model, and the kind of
// network (`wifi`, `cellular`, `wired`, `other`, `none`, with ` low-data` while Data Saver is on, Android's Low Data
// Mode). No address, no network or device name: the model is the maker's (`Build.MODEL`), not the name the person gives
// the phone, and the Dart side keeps each value only in its shape (call_report.dart, safeDeviceFacts).
package com.stillbyte.antenna

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build

internal object CallFacts {
  fun of(context: Context): Map<String, String> {
    val out = mutableMapOf("os" to "Android ${Build.VERSION.RELEASE}", "network" to network(context))
    runCatching { context.packageManager.getPackageInfo(context.packageName, 0).longVersionCode }
      .getOrNull()?.let { out["build"] = it.toString() }
    device(Build.MANUFACTURER, Build.MODEL)?.let { out["device"] = it }
    return out
  }

  /** The network the phone uses now, as the iPhone names it. */
  fun network(context: Context): String {
    val cm = context.getSystemService(ConnectivityManager::class.java) ?: return "other"
    val caps = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
    return kind(
      connected = caps != null,
      wifi = caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true,
      cellular = caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true,
      wired = caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true,
      dataSaver = cm.restrictBackgroundStatus != ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED,
    )
  }

  /** A VPN reports the transport under it, so it names the network it runs over (Wi-Fi, cellular). */
  fun kind(connected: Boolean, wifi: Boolean, cellular: Boolean, wired: Boolean, dataSaver: Boolean): String {
    val k = when {
      !connected -> return "none"
      wifi -> "wifi"
      cellular -> "cellular"
      wired -> "wired"
      else -> "other"
    }
    return if (dataSaver) "$k low-data" else k
  }

  /**
   * The make and model as one line ("Google Pixel 8", "samsung SM-S918B"), the make once when the model repeats it;
   * `null` when either is missing or longer than a model name is.
   */
  fun device(manufacturer: String?, model: String?): String? {
    val make = manufacturer?.trim().orEmpty()
    var name = model?.trim()?.replace(Regex("\\s+"), " ").orEmpty()
    if (make.isEmpty() || name.isEmpty()) return null
    if (name.startsWith("$make ", ignoreCase = true)) name = name.substring(make.length + 1)
    val out = "$make $name"
    return if (out.length <= 40) out else null
  }
}
