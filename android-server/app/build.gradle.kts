plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}
android {
    namespace = "com.dandan.remote15.server"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.dandan.remote15.server"
        minSdk = 29
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0-skeleton"
    }
}
dependencies {
    // 骨架阶段零第三方依赖；Phase1 再按需添加
}
