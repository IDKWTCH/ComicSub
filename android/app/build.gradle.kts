import java.io.File

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Strict release signing loaded ONLY from environment variables / GitHub Secrets.
// Never hardcode credentials and never silently fall back to debug signing keys.
val releaseKeystorePath: String? = System.getenv("ANDROID_KEYSTORE_PATH")
val releaseKeystorePassword: String? = System.getenv("ANDROID_KEYSTORE_PASSWORD")
val releaseKeyAlias: String? = System.getenv("ANDROID_KEY_ALIAS")
val releaseKeyPassword: String? = System.getenv("ANDROID_KEY_PASSWORD")

val hasReleaseSigning =
    !releaseKeystorePath.isNullOrBlank() &&
        !releaseKeystorePassword.isNullOrBlank() &&
        !releaseKeyAlias.isNullOrBlank() &&
        !releaseKeyPassword.isNullOrBlank() &&
        File(releaseKeystorePath).isFile

// Fail fast if a release build task is explicitly requested without signing secrets.
gradle.taskGraph.whenReady {
    val requestsRelease = allTasks.any { task ->
        val n = task.name.lowercase()
        n.contains("release") && (n.contains("assemble") || n.contains("bundle") || n.contains("package"))
    }
    if (requestsRelease && !hasReleaseSigning) {
        throw GradleException(
            "ComicSub security error: Release signing environment variables are missing. " +
                "Set ANDROID_KEYSTORE_PATH, ANDROID_KEYSTORE_PASSWORD, ANDROID_KEY_ALIAS, " +
                "and ANDROID_KEY_PASSWORD (e.g., via GitHub Secrets). " +
                "Debug key fallback for release builds is intentionally disabled."
        )
    }
}

android {
    namespace = "dev.comicsub.comicsub"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.comicsub.comicsub"
        // API 24+ required for Android Keystore AES-256-GCM, ML Kit, and ONNX Runtime.
        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = File(releaseKeystorePath!!)
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
                enableV1Signing = false
                enableV2Signing = true
                enableV3Signing = true
                enableV4Signing = true
            }
        }
    }

    buildTypes {
        debug {
            isMinifyEnabled = false
            isShrinkResources = false
            isDebuggable = true
        }
        release {
            if (hasReleaseSigning) {
                signingConfig = signingConfigs.getByName("release")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            isDebuggable = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    androidResources {
        // Strip unused library translations (keep only Persian and English).
        localeFilters += listOf("fa", "en")
    }

    packaging {
        jniLibs {
            // Compress native .so libs (ONNX Runtime, Flutter, ML Kit) inside the APK
            // to cut download size significantly without removing offline features.
            useLegacyPackaging = true
            // Safety net matching --split-per-abi (avoids conflict with splits.abi).
            excludes += setOf(
                "lib/armeabi-v7a/**",
                "lib/x86/**",
                "lib/x86_64/**",
            )
        }
        resources {
            excludes += setOf(
                "/META-INF/{AL2.0,LGPL2.1}",
                "META-INF/DEPENDENCIES",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // On-device YOLOv8n/YOLOv11n speech-bubble detection (NNAPI + CPU EP).
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.22.0")

    // On-device offline Latin OCR for English comic text.
    implementation("com.google.mlkit:text-recognition:16.0.1")

    // Non-blocking background threading for OCR, ONNX inference, and archive I/O.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
}

flutter {
    source = "../.."
}
