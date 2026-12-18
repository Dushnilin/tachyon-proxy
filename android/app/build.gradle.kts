import java.io.File
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // Kotlin нужен для VPN-сервиса и обвязки JNI.
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val rootdSrcDir = rootProject.file("../native/root-dataplane")
val rootdWorkDir = layout.buildDirectory.dir("generated/rootd").get().asFile
val rootdJniOutDir = layout.buildDirectory.dir("generated/rootdJniLibs").get().asFile

val buildRootDataplane by tasks.registering {
    inputs.dir(rootdSrcDir)
    outputs.dir(rootdJniOutDir)

    val ndkDirProvider = androidComponents.sdkComponents.ndkDirectory

    doLast {
        val ndkDir = ndkDirProvider.get().asFile
        if (!ndkDir.exists()) {
            throw GradleException("Android NDK not found at: $ndkDir")
        }
        val osName = System.getProperty("os.name").lowercase()
        val hostTag = when {
            osName.contains("win") -> "windows-x86_64"
            osName.contains("mac") -> "darwin-x86_64"
            else -> "linux-x86_64"
        }
        val exeExt = if (osName.contains("win")) ".exe" else ""
        val clangBin = File(ndkDir, "toolchains/llvm/prebuilt/$hostTag/bin/clang$exeExt")
        if (!clangBin.exists()) {
            throw GradleException("NDK clang not found at: $clangBin")
        }

        val workDir = rootdWorkDir
        val outBase = rootdJniOutDir
        workDir.mkdirs()

        val bpfObj = File(workDir, "tachyon_bpf.o")
        val bpfSrc = File(rootdSrcDir, "bpf_prog.c")
        val bpfRes = providers.exec {
            commandLine(
                clangBin.absolutePath,
                "--target=bpfel",
                "-O2",
                "-mcpu=v2",
                "-fno-stack-protector",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-I${rootdSrcDir.absolutePath}",
                "-c",
                bpfSrc.absolutePath,
                "-o",
                bpfObj.absolutePath,
            )
        }.result.get()
        if (bpfRes.exitValue != 0) {
            throw GradleException("Failed to compile eBPF object (${bpfRes.exitValue})")
        }

        val bpfBytes = bpfObj.readBytes()
        val embedHeader = File(workDir, "tachyon_bpf_embed.h")
        val sb = StringBuilder(bpfBytes.size * 5 + 128)
        sb.append("#ifndef TACHYON_BPF_EMBED_H\n#define TACHYON_BPF_EMBED_H\n")
        sb.append("#include <stddef.h>\n")
        sb.append("static const unsigned char tachyon_bpf_o[] = {\n")
        for (i in bpfBytes.indices) {
            if (i % 16 == 0) sb.append("  ")
            sb.append(String.format("0x%02x", bpfBytes[i].toInt() and 0xFF))
            if (i + 1 < bpfBytes.size) sb.append(",")
            sb.append(if (i % 16 == 15 || i + 1 == bpfBytes.size) "\n" else " ")
        }
        sb.append("};\n")
        sb.append("static const size_t tachyon_bpf_o_len = sizeof(tachyon_bpf_o);\n")
        sb.append("#endif\n")
        embedHeader.writeText(sb.toString())

        val cSources = listOf(
            "main.c",
            "config.c",
            "bpf_loader.c",
            "iptables_ctl.c",
            "socks_bridge.c",
        ).map { File(rootdSrcDir, it).absolutePath }

        val abiTargets = listOf(
            "arm64-v8a" to "aarch64-linux-android24",
            "armeabi-v7a" to "armv7a-linux-androideabi24",
            "x86_64" to "x86_64-linux-android24",
        )
        for ((abi, triple) in abiTargets) {
            val abiDir = File(outBase, abi)
            abiDir.mkdirs()
            val outBin = File(abiDir, "libtachyon_rootd.so")
            val args = mutableListOf(
                clangBin.absolutePath,
                "--target=$triple",
                "-O2",
                "-std=c11",
                "-D_GNU_SOURCE",
                "-I${rootdSrcDir.absolutePath}",
                "-I${workDir.absolutePath}",
                "-fPIE",
                "-pie",
                "-Wl,-z,max-page-size=16384",
                "-Wl,--gc-sections",
                "-s",
                "-Wall",
                "-Wextra",
                "-Werror",
            )
            args.addAll(cSources)
            args.addAll(listOf("-o", outBin.absolutePath))
            val res = providers.exec { commandLine(args) }.result.get()
            if (res.exitValue != 0) {
                throw GradleException("Failed to build libtachyon_rootd.so for $abi")
            }
        }
    }
}

android {
    namespace = "app.tachyon.tachyon_proxy"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = "27.0.12077973"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "app.tachyon.tachyon_proxy"
        // Нативное ядро libtachyon.so собрано с поддержкой API 24 (Android 7.0+).
        minSdk = 24
        // targetSdk = 28 переводит процесс в SELinux-домен untrusted_app_27 на Android 10–16,
        // что разрешает горячую загрузку обновлённого ядра libtachyon.so из code_cache/engine через dlopen.
        targetSdk = 28
        // Единый versionCode для всех APK (--split-per-abi, universal и локальных сборок),
        // смещённый на +5000 выше старых ABI-множителей (1000/2000/4000), чтобы обновление поверх любой старой сборки проходило без конфликта версий.
        versionCode = 5000 + flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        jniLibs {
            // Сжимаем .so внутри APK и распаковываем при установке (extractNativeLibs=true):
            // уменьшает размер APK в 2–2.5 раза и исключает ошибку «Файл повреждён» (INSTALL_FAILED_INVALID_APK)
            // на устройствах с 4 КБ страницами и кастомных системных установщиках при прямом mmap из ZIP.
            useLegacyPackaging = true
        }
        resources {
            excludes += setOf(
                "META-INF/*.version",
                "META-INF/com/**",
                "META-INF/version-control-info.textproto",
                "DebugProbesKt.bin",
            )
        }
    }

    signingConfigs {
        create("tachyon") {
            val ciKeystore = file("tachyon.keystore")
            val homeKeystore = file("${System.getProperty("user.home")}/.android/debug.keystore")
            storeFile = if (ciKeystore.exists()) ciKeystore else homeKeystore
            storePassword = "android"
            keyAlias = "androiddebugkey"
            keyPassword = "android"
            enableV1Signing = true
            enableV2Signing = true
            enableV3Signing = true
        }
    }

    sourceSets {
        getByName("main").jniLibs.directories.add(rootdJniOutDir.absolutePath)
    }

    buildTypes {
        debug {
            signingConfig = signingConfigs.getByName("tachyon")
        }
        release {
            // Подпись постоянным ключом: сборка ставится и обновляется поверх без конфликтов.
            signingConfig = signingConfigs.getByName("tachyon")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    lint {
        disable += "ExpiredTargetSdkVersion"
        checkReleaseBuilds = false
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

tasks.matching { it.name.startsWith("merge") && it.name.endsWith("JniLibFolders") }.configureEach {
    dependsOn(buildRootDataplane)
}
