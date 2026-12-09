import com.android.build.api.variant.FilterConfiguration
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // Built-in Kotlin is disabled (android.builtInKotlin=false), so the Kotlin
    // Gradle plugin must be applied here explicitly for the app's Kotlin
    // sources (MainActivity.kt) to compile.
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

// Opt-in per build: ERMCHAT_DEV=1 gives debug the dev id, so it can sit
// beside a release install. A plain debug run installs the normal app.
val devAppId = System.getenv("ERMCHAT_DEV") == "1"

// Short commit of the checked-out tree, so an installed dev build says
// exactly which code it runs. A clean release keeps its version name.
val buildCommit: String = run {
    fun git(vararg args: String): String = try {
        val p = ProcessBuilder("git", *args)
            .directory(rootProject.projectDir.parentFile)
            .redirectErrorStream(true)
            .start()
        p.inputStream.bufferedReader().use { it.readText().trim() }
    } catch (_: Exception) {
        ""
    }
    val sha = git("rev-parse", "--short", "HEAD")
    when {
        sha.isEmpty() -> "unknown"
        git("status", "--porcelain").isNotEmpty() -> "$sha-dirty"
        else -> sha
    }
}

android {
    namespace = "io.github.bananguh.ErmChat"
    // Pinned above the Flutter default: flutter_local_notifications 23.x
    // requires compileSdk 37.
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "io.github.bananguh.ErmChat"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        manifestPlaceholders["appLabel"] = "ErmChat"
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties["keyAlias"] as String
            keyPassword = keystoreProperties["keyPassword"] as String
            storeFile = file(keystoreProperties["storeFile"] as String)
            storePassword = keystoreProperties["storePassword"] as String
        }
    }

    buildTypes {
        // With devAppId, the debug and release installs sit beside the real
        // app so a run never uninstalls it over a key or version clash.
        // Profile keeps the normal id, so a profile run touches real data.
        if (devAppId) {
            getByName("debug") {
                applicationIdSuffix = ".debug"
                manifestPlaceholders["appLabel"] = "ErmChat Dev"
            }
            // Flutter copies debug into profile before this block runs, so
            // reset the suffix it inherited.
            getByName("profile") {
                applicationIdSuffix = null
                manifestPlaceholders["appLabel"] = "ErmChat"
            }
        }
        // The commit rides the version name so `dumpsys package` and About
        // identify the exact build, even when the version itself did not bump.
        getByName("debug") { versionNameSuffix = "+$buildCommit" }
        getByName("profile") { versionNameSuffix = "+$buildCommit" }
        release {
            signingConfig = signingConfigs.getByName("release")
            // R8 strips unused JVM-side code (embedding + plugins); smaller
            // DEX means less class loading/verification during cold start.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
            // Debug signing, so this updates in place over a debug install
            // that already uses the .debug id.
            if (devAppId || System.getenv("ERMCHAT_DEV_RELEASE") == "1") {
                versionNameSuffix = "+$buildCommit"
                applicationIdSuffix = ".debug"
                manifestPlaceholders["appLabel"] = "ErmChat Dev"
                signingConfig = signingConfigs.getByName("debug")
            }
        }
    }

    dependenciesInfo {
        includeInApk = false
        includeInBundle = false
    }
}

// F-Droid version code scheme for split APKs: build number * 10 + ABI, so
// every release outranks every ABI of the one before. Flutter 3.50 sets
// abiOffset * 1000 + build in its own onVariants callback, so set ours in
// onVariants too, from the un-offset flutter.versionCode.
val abiCodes = mapOf("armeabi-v7a" to 1, "arm64-v8a" to 2, "x86_64" to 3)
androidComponents {
    onVariants { variant ->
        val baseVersionCode = flutter.versionCode
        variant.outputs.forEach { output ->
            val abi = output.filters.find {
                it.filterType == FilterConfiguration.FilterType.ABI
            }?.identifier
            val abiVersionCode = abiCodes[abi] ?: return@forEach
            output.versionCode.set(baseVersionCode * 10 + abiVersionCode)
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
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
