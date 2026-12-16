allprojects {
    repositories {
        // 本地 Flutter 引擎 maven 镜像（可选）。仅在本机存在该目录时才启用，
        // 避免其他开发者的新检出因缺少该路径而构建失败。
        // 可用 -PqtFlutterMavenLocal=/path 或环境变量 QT_FLUTTER_MAVEN_LOCAL 指定。
        val localMavenMirror: String? =
            (project.findProperty("qtFlutterMavenLocal") as String?)
                ?: System.getenv("QT_FLUTTER_MAVEN_LOCAL")
                ?: "${System.getProperty("user.home")}/flutter-maven-local"
        if (!localMavenMirror.isNullOrBlank() && File(localMavenMirror).isDirectory) {
            maven { url = uri(localMavenMirror) }
        }
        maven("https://maven.aliyun.com/repository/google")
        maven("https://maven.aliyun.com/repository/central")
        maven("https://maven.aliyun.com/repository/public")
        maven("https://repo.huaweicloud.com/repository/maven/")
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
