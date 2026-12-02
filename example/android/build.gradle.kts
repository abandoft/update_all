allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val output = rootProject.layout.projectDirectory.dir("../build")
rootProject.layout.buildDirectory.set(output)
subprojects {
    layout.buildDirectory.set(output.dir(name))
    evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(output)
}
