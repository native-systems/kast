import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The release signing key, if one was set up: android/key.properties, which is
// never committed, names the keystore and its passwords.
val keyProperties = Properties()
val keyPropertiesFile = rootProject.file("key.properties")
// KAST_DEBUG_SIGNED in the environment keeps the debug key anyway, for a
// build that goes over a debug-signed one on a test phone.
val hasReleaseKey = keyPropertiesFile.exists() && System.getenv("KAST_DEBUG_SIGNED") == null
if (hasReleaseKey) {
    keyPropertiesFile.inputStream().use { keyProperties.load(it) }
}

android {
    namespace = "io.nativesystems.kast"
    // Newer than Flutter's own: the Tor library is built against it. This
    // is what the app is compiled with, not what it needs on the phone.
    compileSdk {
        version = release(37) { minorApiLevel = 2 }
    }
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "io.nativesystems.kast"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

    }

    // A build for one kind of processor carries only that one's Tor.
    // Flutter sees to its own libraries; Tor's come for every kind.
    val wanted = (project.findProperty("target-platform") as String?)
        ?.split(',')
        ?.mapNotNull {
            mapOf(
                "android-arm" to "armeabi-v7a",
                "android-arm64" to "arm64-v8a",
                "android-x64" to "x86_64",
            )[it]
        }
    if (!wanted.isNullOrEmpty()) {
        packaging {
            jniLibs {
                listOf("armeabi-v7a", "arm64-v8a", "x86_64")
                    .filter { it !in wanted }
                    .forEach { excludes += "lib/$it/libtor.so" }
            }
        }
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
                storeFile = file(keyProperties.getProperty("storeFile"))
                storePassword = keyProperties.getProperty("storePassword")
            }
        }
    }

    buildTypes {
        release {
            // With android/key.properties present, the release is signed with
            // your own key (see docs/RELEASING.md). Without it, with the debug
            // key, which is fine for trying the app and wrong for distributing it.
            signingConfig = signingConfigs.getByName(if (hasReleaseKey) "release" else "debug")
            // Veilid loads its Android key-storage classes from native code,
            // which the code shrinker cannot see and would otherwise remove
            isMinifyEnabled = false
            isShrinkResources = false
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

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.work:work-runtime-ktx:2.10.0")
    // Tor, built for Android by the Guardian Project: the library and the
    // service that runs it inside the app
    implementation("info.guardianproject:tor-android:0.4.9.18.1")
}
