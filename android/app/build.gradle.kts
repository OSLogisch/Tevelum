plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "app.tevelum.tevelum"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "app.tevelum.tevelum"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // The native recipe strips these before verifying their ELF hashes.
    packaging.jniLibs.keepDebugSymbols.addAll(
        listOf("**/libtdjson.so", "**/libsodium.so", "**/libzstd.so", "**/libsqlite3.so")
    )

    sourceSets.getByName("main").jniLibs.srcDir(
        rootProject.file("../build/native/android/jniLibs")
    )
}

flutter {
    source = "../.."
}
