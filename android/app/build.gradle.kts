import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release key, kept outside the repository (with its password) in ~/.vora-signing.
// Without it, release builds are signed with the debug key: fine to try, not to publish.
val signingFile = File(System.getProperty("user.home"), ".vora-signing/key.properties")

android {
    namespace = "com.thewiche.vora"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.thewiche.vora"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (signingFile.isFile) {
            create("release") {
                val props = Properties().apply { signingFile.inputStream().use { load(it) } }
                storeFile = File(signingFile.parentFile, props.getProperty("storeFile"))
                storePassword = props.getProperty("storePassword")
                keyAlias = props.getProperty("keyAlias")
                keyPassword = props.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.findByName("release")
                ?: signingConfigs.getByName("debug")
        }
    }

    packaging {
        jniLibs {
            // Only libonnxruntime.so is used (loaded from Rust); the Java binding's JNI shim is not.
            excludes += "**/libonnxruntime4j_jni.so"
        }
    }
}

dependencies {
    // ONNX Runtime native library for background removal. The Rust engine dlopens
    // libonnxruntime.so at runtime (ort "load-dynamic", C API >= 1.24, XNNPACK EP included).
    implementation("com.microsoft.onnxruntime:onnxruntime-android:1.24.3")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
