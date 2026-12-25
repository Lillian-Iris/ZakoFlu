import java.io.File
import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
// Release keystore is read from ZAKOFLU_KEY_DIR or the standard android/key.properties.
val keyDirCandidates = buildList {
    System.getenv("ZAKOFLU_KEY_DIR")?.takeIf { it.isNotBlank() }?.let {
        add(file(it).resolve("key.properties"))
    }
    add(rootProject.file("key.properties"))
}
val keystorePropertiesFile = keyDirCandidates.firstOrNull { it.exists() }
if (keystorePropertiesFile != null) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}
val releaseKeystoreFile = keystoreProperties.getProperty("storeFile")?.let { path ->
    val file = File(path)
    when {
        file.isAbsolute -> file
        keystorePropertiesFile != null -> keystorePropertiesFile.parentFile.resolve(path)
        else -> rootProject.file(path)
    }
}
val hasReleaseKeystore = releaseKeystoreFile?.exists() == true

android {
    // 内部命名空间保持不变；对外安装包名（applicationId）改为独立包名，
    // 避免覆盖/冲突原版 KikoFlu。
    namespace = "com.meteor.kikoeruflutter"
    // 仅面向 Android 17（API 37.0；SDK 平台目录为 android-37.0）
    compileSdk {
        version = release(37) {
            minorApiLevel = 0
        }
    }
    buildToolsVersion = "36.0.0"
    ndkVersion = flutter.ndkVersion

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_11.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.zakoflu.app"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = 37
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 仅打包 arm64-v8a（Flutter 插件默认会为全 ABI 配置过滤器，这里固定为 arm64）
        ndk {
            abiFilters.clear()
            abiFilters.add("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_STL=c++_shared")
            }
        }
    }

    signingConfigs {
        create("release") {
            if (hasReleaseKeystore && releaseKeystoreFile != null) {
                storeFile = releaseKeystoreFile
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
        debug {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }

    packaging {
        jniLibs {
            // ffmpeg-kit's native libraries must be extracted from the APK;
            // loading them directly can raise "Bad JNI version" on some devices.
            useLegacyPackaging = true
            // ffmpeg-kit-audio and pdfium both ship libc++_shared.so. Keep
            // one copy per ABI instead of failing the merge.
            pickFirsts += listOf(
                "lib/armeabi-v7a/libc++_shared.so",
                "lib/arm64-v8a/libc++_shared.so",
                "lib/x86/libc++_shared.so",
                "lib/x86_64/libc++_shared.so",
            )
        }
    }
}

flutter {
    source = "../.."
}

// just_audio 0.9.44 is compiled against Media3 1.4.1. Keep all Media3
// artifacts aligned on 1.6.1, which contains the 32-bit FLAC extractor fix,
// while retaining Android's native AudioTrack playback backend.
dependencies {
    val media3Version = "1.6.1"
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-exoplayer-dash:$media3Version")
    implementation("androidx.media3:media3-exoplayer-hls:$media3Version")
    implementation("androidx.media3:media3-exoplayer-smoothstreaming:$media3Version")
}
