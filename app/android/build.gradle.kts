allprojects {
    repositories {
        google()
        mavenCentral()
        // ADR-0079：OCR 封装库仅从 JitPack 解析，并用 group 过滤限制可见范围。
        maven {
            url = uri("https://jitpack.io")
            content {
                includeGroup("com.github.equationl.paddleocr4android")
            }
        }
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
