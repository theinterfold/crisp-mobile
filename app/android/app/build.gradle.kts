import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: android/key.properties (gitignored) with storeFile, storePassword, keyAlias and
// keyPassword. Without the file, release builds are signed with the debug key so local builds still
// work. With an incomplete file, release builds fail (checkReleaseSigning) instead of falling back.
val keyPropertiesFile = rootProject.file("key.properties")
val keyProperties = Properties().apply {
    if (keyPropertiesFile.exists()) keyPropertiesFile.inputStream().use { load(it) }
}
val keyPropertyNames = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
val missingKeyProperties = keyPropertyNames.filter { keyProperties.getProperty(it).isNullOrBlank() }
val releaseKeyStore = keyProperties.getProperty("storeFile")?.takeIf { it.isNotBlank() }?.let { file(it) }

android {
    namespace = "com.theinterfold.crisp"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.theinterfold.crisp"
        // Android 11: the libc++.so that Barretenberg's prebuilt Android library links against
        // needs API 30 (aligned_alloc, _Unwind_RaiseException). See rust_bridge/build.rs.
        minSdk = 30
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Barretenberg ships arm64 Android only; x86_64 would need the matching libc++ too.
        ndk { abiFilters += listOf("arm64-v8a") }
    }

    signingConfigs {
        create("release") {
            if (missingKeyProperties.isEmpty() && releaseKeyStore?.exists() == true) {
                storeFile = releaseKeyStore
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(
                if (keyPropertiesFile.exists()) "release" else "debug"
            )
        }
    }
}

val checkReleaseSigning by tasks.registering {
    doLast {
        if (keyPropertiesFile.exists()) {
            check(missingKeyProperties.isEmpty()) {
                "android/key.properties is missing: ${missingKeyProperties.joinToString()}"
            }
            check(releaseKeyStore?.exists() == true) {
                "android/key.properties: storeFile does not exist: ${keyProperties.getProperty("storeFile")}"
            }
        }
    }
}

tasks.matching { it.name == "preReleaseBuild" }.configureEach { dependsOn(checkReleaseSigning) }

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
