plugins {
    id("com.android.application")
    kotlin("android")
}

android {
    namespace = "dev.clipsync"
    compileSdk = 36
    ndkVersion = "28.2.13676358"
    defaultConfig {
        applicationId = "dev.clipsync"
        minSdk = 29 // The oldest that Odin's Android target supports.
        targetSdk = 36
        versionCode = 1
        versionName = "0.1.0"
        ndk { abiFilters += "arm64-v8a" }
    }
    buildTypes {
        release {
            // Signed with the debug key, which is fine for installing it on your own phone.
            signingConfig = signingConfigs["debug"]
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }

dependencies {
    implementation("androidx.core:core:1.16.0") // FileProvider
    implementation("com.journeyapps:zxing-android-embedded:4.3.0")
}

// The core is written in Odin, so it's built by the Odin compiler with the NDK's linker.
val buildCore by tasks.registering(Exec::class) {
    val repo = rootDir.parentFile
    val out = file("src/main/jniLibs/arm64-v8a/libclipsync.so")
    inputs.files(fileTree(repo.resolve("core")), fileTree(repo.resolve("jni")))
    outputs.file(out)
    doFirst { out.parentFile.mkdirs() }
    environment("ODIN_ANDROID_NDK", android.ndkDirectory.path)
    commandLine(
        "odin", "build", repo.resolve("jni").path, "-out:${out.path}", "-build-mode:shared", "-o:speed",
        "-target:linux_arm64", "-subtarget:android", "-minimum-os-version:29",
        "-extra-linker-flags:-Wl,-z,max-page-size=16384",
    )
}
tasks.named("preBuild") { dependsOn(buildCore) }
