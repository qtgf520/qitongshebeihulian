import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    // NOTE: AGP 9+ ships built-in Kotlin support, so the separate `kotlin-android`
    // plugin is no longer applied (matches the official Flutter 3.50 template).
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing is read from a file OUTSIDE the repository so that no key
// material or password is ever committed. Path can be overridden with
// -PqitongKeyProperties=/path/to/key.properties or the QT_KEY_PROPERTIES env var.
val keyPropertiesFile: File? = run {
    val explicit = (project.findProperty("qitongKeyProperties") as String?)
        ?: System.getenv("QT_KEY_PROPERTIES")
    val candidates = listOfNotNull(
        explicit?.let { file(it) },
        File(System.getProperty("user.home"), "key.properties"),
        rootProject.file("key.properties")
    )
    candidates.firstOrNull { it.exists() }
}

val keyProps = Properties().apply {
    keyPropertiesFile?.inputStream()?.use { load(it) }
}

android {
    namespace = "com.qitongshebeihulian.abc"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.qitongshebeihulian.abc"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (keyPropertiesFile != null) {
            create("release") {
                keyAlias = keyProps.getProperty("keyAlias")
                keyPassword = keyProps.getProperty("keyPassword")
                storeFile = keyProps.getProperty("storeFile")?.let { file(it) }
                storePassword = keyProps.getProperty("storePassword")

                // Sign with all schemes (AGP 9 exposes these on SigningConfig,
                // not on BuildType). v1 = API<24 legacy installs, v2 = API>=24,
                // v3 = key rotation support (API>=28).
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            // Use the real release key when available, fall back to debug keys so
            // `flutter run --release` still works on a fresh checkout.
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
