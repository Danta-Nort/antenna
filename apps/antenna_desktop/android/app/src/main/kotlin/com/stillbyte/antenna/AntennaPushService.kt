// SPDX-License-Identifier: AGPL-3.0-only
// The UnifiedPush connector's service (D-168): the distributor's endpoints and messages for this app arrive here
// (the connector checks they come from the distributor the app registered with) and go to AntennaPush.
package com.stillbyte.antenna

import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage

class AntennaPushService : PushService() {
  override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) {
    if (instance != AntennaPush.INSTANCE) return
    val keys = endpoint.pubKeySet
    AntennaPush.endpoint(applicationContext, endpoint.url, keys?.pubKey, keys?.auth)
  }

  override fun onMessage(message: PushMessage, instance: String) {
    // A message the connector could not decrypt is not ours to trust: it still only wakes the app, which reads its
    // mailboxes over TLS and trusts nothing the push said.
    if (instance != AntennaPush.INSTANCE) return
    AntennaPush.message(applicationContext, if (message.decrypted) message.content else ByteArray(0))
  }

  override fun onRegistrationFailed(reason: FailedReason, instance: String) {
    if (instance == AntennaPush.INSTANCE) AntennaPush.lost(applicationContext)
  }

  override fun onUnregistered(instance: String) {
    if (instance == AntennaPush.INSTANCE) AntennaPush.lost(applicationContext)
  }
}
