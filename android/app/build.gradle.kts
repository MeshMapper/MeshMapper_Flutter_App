import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Load signing config from environment variables (CI/CD) or key.properties (local)
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

// Environment variables take precedence over key.properties
val signingStoreFile = System.getenv("SIGNING_STORE_FILE") ?: keystoreProperties["storeFile"] as String?
val signingStorePassword = System.getenv("SIGNING_STORE_PASSWORD") ?: keystoreProperties["storePassword"] as String?
val signingKeyAlias = System.getenv("SIGNING_KEY_ALIAS") ?: keystoreProperties["keyAlias"] as String?
val signingKeyPassword = System.getenv("SIGNING_KEY_PASSWORD") ?: keystoreProperties["keyPassword"] as String?

android {
    namespace = "net.meshmapper.app"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // Enable core library desugaring for flutter_local_notifications
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "net.meshmapper.app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion  // MapLibre GL requires 23+
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            keyAlias = signingKeyAlias
            keyPassword = signingKeyPassword
            storeFile = signingStoreFile?.let { file(it) }
            storePassword = signingStorePassword
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("com.google.crypto.tink:tink-android:1.9.0")
    implementation("com.google.code.gson:gson:2.12.0")
    testImplementation("junit:junit:4.12")
    testImplementation("net.sf.kxml:kxml2:2.3.0@jar")

    // Required for flutter_local_notifications core library desugaring
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.0.4")

    // MapLibre Android SDK — already pulled transitively by maplibre_gl, but
    // declaring it explicitly gives MainActivity.kt compile-time access to
    // OfflineManager for the tile cache MethodChannel handlers. Version must
    // match maplibre_gl-0.27.1's OpenGL transitive dependency.
    implementation("org.maplibre.gl:android-sdk-opengl:13.5.0")

    // Fused location client, already pulled transitively by geolocator_android
    // 4.6.2, but declared so MeshMapperAltitudeService.kt compiles against it.
    // Version must match geolocator_android's transitive dependency.
    implementation("com.google.android.gms:play-services-location:21.2.0")

    // AndroidX core, already pulled transitively (maplibre_gl's core-ktx), but
    // declared so MeshMapperSessionService.kt compiles against ServiceCompat
    // and NotificationCompat. Version must match the one Gradle resolves.
    implementation("androidx.core:core:1.18.0")
}
