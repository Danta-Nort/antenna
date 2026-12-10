allprojects {
    repositories {
        google()
        mavenCentral()
        // The call plugin's audioswitch (a fork at a fixed commit) and nothing else; its bytes are pinned in
        // gradle/verification-metadata.xml like libwebrtc's
        maven("https://jitpack.io") { content { includeGroup("com.github.davidliu") } }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
