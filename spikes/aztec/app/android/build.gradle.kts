allprojects {
    repositories {
        google()
        mavenCentral()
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

// Android lint's vital check crashes inside the webview_flutter_android plugin on this JDK (NoSuchMethodError List.removeLast);
// it is a lint-tool bug, not a build error of the code.
subprojects {
    tasks.configureEach {
        if (name.startsWith("lintVital") || name == "lintAnalyzeRelease") enabled = false
    }
}
