// Runs the phone's sync code on a desktop JVM against real daemons. See run.sh.
plugins {
    kotlin("jvm") version "2.2.21"
    application
}
dependencies { implementation("com.google.zxing:core:3.5.3") }
kotlin.sourceSets["main"].kotlin.srcDirs(
    "src", "../android/app/src/main/java/dev/clipsync/sync", "../android/app/src/main/java/dev/clipsync/core",
)
application { mainClass = "MainKt" }
