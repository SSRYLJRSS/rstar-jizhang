import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// release 门禁：本地属性（local.properties）优先，其次环境变量。
// 秘密只放在未被 Git 跟踪的 local.properties / CI 环境里，禁止写进仓库。
val localProps = Properties().apply {
    val f = rootProject.file("local.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}

fun prop(name: String): String? =
    localProps.getProperty(name)?.takeIf { it.isNotBlank() }
        ?: System.getenv(name)?.takeIf { it.isNotBlank() }

// 只有真正在构建 release 时才执行 release 门禁，避免 debug 构建被签名参数卡住。
val buildingRelease = gradle.startParameter.taskNames.any {
    it.contains("Release", ignoreCase = true)
}

// 受控版本参数：CI 用 -Prstar.versionCode=N / -Prstar.versionName=X，
// 或 local.properties 的 rstar.versionCode / rstar.versionName。
val controlledVersionCode: Int? =
    (prop("rstar.versionCode") ?: findProperty("rstar.versionCode")?.toString())
        ?.trim()?.toIntOrNull()
val controlledVersionName: String? =
    prop("rstar.versionName") ?: findProperty("rstar.versionName")?.toString()

// 阿里云盘 OAuth 回调 scheme（开放平台按 client_id 生成 ypauth<client_id>）。
// manifest 过滤器与运行时校验共用同一个值，避免两边漂移。
val alipanAuthScheme: String =
    localProps.getProperty("alipan.auth.scheme") ?: "ypauthrstar"

// 阿里云盘开放平台凭据：随 APK 内置，终端用户无需填写。
// 只从 local.properties / CI 环境读取，不写入仓库；为空时云盘页提示未配置。
val alipanClientId: String = prop("alipan.client.id") ?: ""
val alipanClientSecret: String = prop("alipan.client.secret") ?: ""

// 本地 release 包必须内置 OAuth 凭据：签名参数存在即视为本机正式发布构建。
// CI 没有 local.properties/签名，不构建 release，因此不会触发本守卫。
if (
    buildingRelease &&
    !localProps.getProperty("rstar.release.storeFile").isNullOrBlank() &&
    alipanClientId.isBlank()
) {
    throw GradleException(
        "缺少阿里云盘内置凭据：local.properties 需要 alipan.client.id、" +
            "alipan.client.secret 与 alipan.auth.scheme；空凭据会导致真机无法登录。"
    )
}

android {
    namespace = "com.cxincx.rstar_flutter"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        // RP-42：运行时需要读取 alipan_auth_scheme（与 manifest 过滤器同源）。
        resValues = true
    }

    defaultConfig {
        // 阿里云盘 OAuth 回调 scheme：开放平台按 client_id 生成 `ypauth<client_id>`。
        // 在 android/local.properties 配置 alipan.auth.scheme（换账号只改这里，不动代码）。
        manifestPlaceholders["alipanAuthScheme"] = alipanAuthScheme
        // RP-42：运行时校验 deep link scheme 必须与本过滤器一致。
        resValue("string", "alipan_auth_scheme", alipanAuthScheme)
        // 内置 OAuth 凭据（见 ADR-0019）；值来自 local.properties / CI，不进仓库。
        resValue("string", "alipan_client_id", alipanClientId)
        resValue("string", "alipan_client_secret", alipanClientSecret)
        applicationId = "com.cxincx.rstar_flutter"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // versionCode 可用受控参数覆盖；否则沿用 Flutter 从 pubspec 注入的值。
        versionCode = controlledVersionCode ?: flutter.versionCode
        versionName = controlledVersionName ?: flutter.versionName

        // RP-41（A4）：只打包 Rust 实际构建过的 ABI。
        // jniLibs 只有 arm64-v8a / x86_64；不带 v7a，否则 APK 会带 v7a 的
        // libflutter.so 却没有 librstar_bridge.so，启动即崩。
        ndk {
            abiFilters.clear()
            abiFilters.addAll(listOf("arm64-v8a", "x86_64"))
        }
    }

    packaging {
        // 依赖（jni/dartjni）会带入 v7a 的单个 .so；整目录排除，避免设备
        // 误判支持 v7a 后缺少 libflutter/librstar_bridge 启动即崩。
        // ADR-0079 方案 A：OCR 只保留 arm64 .so，x86_64 OCR 库不进包。
        jniLibs {
            useLegacyPackaging = true
            excludes += setOf(
                "lib/armeabi-v7a/**",
                "lib/x86_64/libppocrv5ncnn.so",
            )
        }
    }

    signingConfigs {
        // 正式签名完全来自 local.properties / CI 环境；缺参数时不回落 debug。
        if (buildingRelease) {
            val storeFilePath =
                prop("rstar.release.storeFile") ?: prop("RELEASE_STORE_FILE")
            val storePassword =
                prop("rstar.release.storePassword") ?: prop("RELEASE_STORE_PASSWORD")
            val keyAlias = prop("rstar.release.keyAlias") ?: prop("RELEASE_KEY_ALIAS")
            val keyPassword =
                prop("rstar.release.keyPassword") ?: prop("RELEASE_KEY_PASSWORD")
            val missing = listOf(
                "rstar.release.storeFile" to storeFilePath,
                "rstar.release.storePassword" to storePassword,
                "rstar.release.keyAlias" to keyAlias,
                "rstar.release.keyPassword" to keyPassword,
            ).filter { it.second == null }.map { it.first }
            if (missing.isNotEmpty()) {
                throw GradleException(
                    "release 构建缺少签名参数：${missing.joinToString(", ")}。" +
                        "请在 local.properties 或 CI 环境中提供，禁止回落 debug 签名。"
                )
            }
            val storeFileResolved = file(storeFilePath!!)
            if (!storeFileResolved.exists()) {
                throw GradleException("release keystore 不存在：${storeFileResolved.absolutePath}")
            }
            create("release") {
                storeFile = storeFileResolved
                this.storePassword = storePassword
                this.keyAlias = keyAlias
                this.keyPassword = keyPassword
            }
        }
    }

    buildTypes {
        release {
            // R8 会改名/裁掉 Java 方法；Rust 通过 JNI 按名字回调 showPanel/notifyAdded，
            // 必须显式 keep，否则 release 下 NoSuchMethodError 直接杀进程（2026-12-07 真机）。
            proguardFile("proguard-rules.pro")
            if (buildingRelease) {
                // RP-41（A5）：正式签名 + 递增版本门禁。
                if (controlledVersionCode == null || controlledVersionCode <= 1) {
                    throw GradleException(
                        "release 必须显式提供递增的 versionCode：" +
                            "使用 -Prstar.versionCode=N 或 local.properties 的 rstar.versionCode（N > 1）。"
                    )
                }
                signingConfig = signingConfigs.getByName("release")
            }
            // 未在构建 release 时留空 signingConfig：debug 构建不受影响。
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // ADR-0079：截图 OCR 封装库；版本精确锁定，仓库在根 build.gradle.kts 用 content filter 限定。
    implementation("com.github.equationl.paddleocr4android:ncnnandroidppocr:v1.3.0")
}

flutter {
    source = "../.."
}
