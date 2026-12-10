// SPDX-License-Identifier: AGPL-3.0-only
// Reading the mailboxes while the app is not on screen (MAILBOX §6.5, D-168), through WorkManager (no Google
// services):
// - without push (no UnifiedPush distributor on the phone, or the person removed it): a periodic job, at least 15
//   minutes apart (Android's floor), only with a network; an honest delay, and neither Google nor a gateway learns
//   anything;
// - with UnifiedPush: an expedited job for each wake, so the process lives until the read is done.
// The job asks the app's Dart side for one background read (`backgroundRead` on `antenna/android`): an unlocked core
// reads at once (`mailbox_fetch`); a core that is locked (the process was started for this) gives the data folder to
// one run of the core's extension path, which spools, acknowledges, decrypts the texts under the folder's lock and
// says who wrote what (D-164), and takes it back. The engine runs in this process from AntennaApp.onCreate.
package com.stillbyte.antenna

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit

class MailboxWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
  override suspend fun doWork(): Result {
    val app = applicationContext as? AntennaApp ?: return Result.success()
    val done = CompletableDeferred<Boolean>()
    Handler(Looper.getMainLooper()).post { app.platform.backgroundRead { ok -> done.complete(ok) } }
    // The extension's own deadline is 20 s; a fetch over a slow network gets the rest.
    withTimeoutOrNull(TimeUnit.SECONDS.toMillis(50)) { done.await() }
    return Result.success()
  }

  /** Expedited work on Android 11 and older runs as a foreground service: it needs this notification. */
  override suspend fun getForegroundInfo(): ForegroundInfo {
    val app = applicationContext as AntennaApp
    return ForegroundInfo(CoreService.READ_ID, CoreService.readingNotification(app))
  }

  companion object {
    private const val PERIODIC = "antenna-mailbox-periodic"
    private const val NOW = "antenna-mailbox-now"

    private fun network() = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

    /** Reading every 15 minutes (or later, as Android allows), while no push wakes the app. */
    fun schedule(c: Context) {
      val req = PeriodicWorkRequestBuilder<MailboxWorker>(15, TimeUnit.MINUTES).setConstraints(network()).build()
      WorkManager.getInstance(c).enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, req)
    }

    fun cancelPeriodic(c: Context) {
      WorkManager.getInstance(c).cancelUniqueWork(PERIODIC)
    }

    /** One read now (a push woke the app). */
    fun now(c: Context) {
      val req = OneTimeWorkRequestBuilder<MailboxWorker>()
        .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
        .setConstraints(network())
        .build()
      WorkManager.getInstance(c).enqueueUniqueWork(NOW, ExistingWorkPolicy.KEEP, req)
    }
  }
}
