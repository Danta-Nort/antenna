// SPDX-License-Identifier: AGPL-3.0-only
// Antenna for Android (D-152, D-142): the window's Flutter project with the core inside the app
// (android/build-core.sh puts libantenna_mobile.so into src/main/jniLibs before a build).
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The upload key (docs/proposals/MOBILE.md "Android"): a properties file with storeFile, storePassword, keyAlias and
// keyPassword, never in the repository. Without it a release build is signed with the debug key and signed again
// with the upload key afterwards (apksigner), so the key never has to leave the machine that holds it.
val signing = Properties().apply {
    val path = System.getenv("ANTENNA_ANDROID_SIGNING") ?: ""
    if (path.isNotEmpty() && file(path).isFile) file(path).inputStream().use { load(it) }
}

android {
    namespace = "com.stillbyte.antenna"
    compileSdk = 36
    // The NDK the build hosts have (flutter_pty's C code is compiled by Gradle); the core itself is built by
    // build-core.sh with the same NDK.
    ndkVersion = "29.0.14206865"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.stillbyte.antenna"
        // Android 10: per-use biometric keys and the scoped storage the app relies on.
        minSdk = 29
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Instrumented tests (src/androidTest): run on an emulator or a phone with `adb shell am instrument`.
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // Only the ABI the core is built for (build-core.sh): arm64. Otherwise flutter_pty's armeabi-v7a and x86_64
        // libraries would make Android offer the app to phones it crashes on. Flutter's own filter list is turned off
        // for this (`disable-abi-filtering` in gradle.properties); add x86_64 here with an x86_64 core.
        ndk { abiFilters += listOf("arm64-v8a") }
    }

    signingConfigs {
        if (signing.getProperty("storeFile") != null) {
            create("upload") {
                storeFile = file(signing.getProperty("storeFile"))
                storePassword = signing.getProperty("storePassword")
                keyAlias = signing.getProperty("keyAlias")
                keyPassword = signing.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("upload") ?: signingConfigs.getByName("debug")
        }
    }

    packaging {
        // The core is already stripped by build-core.sh; keeping it as is also keeps its hash comparable.
        jniLibs { keepDebugSymbols += "**/libantenna_mobile.so" }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // BiometricPrompt (AndroidX, Apache-2.0): approvals with the fingerprint and a Keystore key (D-142).
    implementation("androidx.biometric:biometric:1.1.0")
    // Notifications with a Reply action, the foreground service (AndroidX, Apache-2.0).
    implementation("androidx.core:core-ktx:1.16.0")
    // The QR scanner for invites (ZXing, Apache-2.0): works offline, no Google Play services.
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
    // The system Photo Picker with the original file (D-168): the Activity Result contract.
    implementation("androidx.activity:activity-ktx:1.13.0")
    // Camera photos' metadata kept on compatible and smaller copies (AndroidX, Apache-2.0).
    implementation("androidx.exifinterface:exifinterface:1.4.1")
    // Video with the phone's decoders (D-168): the player, its controls, and the converter for compatible and smaller
    // copies (Media3, Apache-2.0; no Google Play services).
    implementation("androidx.media3:media3-exoplayer:1.11.1")
    implementation("androidx.media3:media3-ui:1.11.1")
    implementation("androidx.media3:media3-transformer:1.11.1")
    implementation("androidx.media3:media3-effect:1.11.1")
    // Reading the mailboxes in the background without Google (MAILBOX §6.5, D-168): periodic and expedited work
    // (AndroidX WorkManager, Apache-2.0; its Google Play services scheduler, work-gcm, is not used).
    implementation("androidx.work:work-runtime-ktx:2.11.2")
    // UnifiedPush (Apache-2.0): wakes through the distributor the person chose (ntfy and others), no Google services.
    implementation("org.unifiedpush.android:connector:3.3.5")
    // JVM tests of the proof's encodings (TouchIdTest) and of a call recording's arithmetic (RecordTest).
    testImplementation("junit:junit:4.13.2")
    // Instrumented tests with the phone's codecs (RecordDeviceTest): AndroidX Test's runner (Apache-2.0) comes with
    // integration_test in debug builds and runs plain JUnit 4 classes; nothing more is added, and nothing is in the app.
}

// No Google Play services, Firebase or Play libraries in the app (the owner's rule: no Google or Meta services): the
// build fails if any resolved dependency of the app comes from those groups.
val forbiddenGroups = listOf(
    "com.google.android.gms", "com.google.firebase", "com.google.android.play", "com.android.billingclient",
    "com.google.android.datatransport", "com.facebook",
)
val checkNoGoogleServices by tasks.registering {
    description = "Fails when a Google Play services, Firebase or Play library is among the app's dependencies."
    val configs = listOf("releaseRuntimeClasspath", "debugRuntimeClasspath")
    doLast {
        val found = mutableListOf<String>()
        for (name in configs) {
            val c = project.configurations.findByName(name) ?: continue
            c.incoming.resolutionResult.allComponents.forEach { comp ->
                val id = comp.moduleVersion ?: return@forEach
                if (forbiddenGroups.any { id.group == it || id.group.startsWith("$it.") }) found.add("$name: $id")
            }
        }
        if (found.isNotEmpty()) throw GradleException("Google services in the app: " + found.joinToString())
        println("checkNoGoogleServices: none in ${configs.joinToString()}")
    }
}
tasks.named("preBuild") { dependsOn(checkNoGoogleServices) }

flutter {
    source = "../.."
}
