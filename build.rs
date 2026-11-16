//! Build only the pinned third-party whisper.cpp CPU library. Every piece of
//! Doppiko-owned audio/wake logic is Rust; no Swift or Objective-C++ helper runs.
use std::{
    env, fs,
    path::{Path, PathBuf},
    process::Command,
};
const COMMIT: &str = "2eeeba56e9edd762b4b38467bab96c2517163158";
const SOURCE_SHA: &str = "089b898aa83b24a8321e0fd554eeb0967fb03dd687e27f6374c72d3363b5b429";
const HEADER_SHA: &str = "0525b758571ab71c00ddd8ea2845f74af7c62dfa5100c5586655f75bdc5ef4be";
const CMAKE_URL: &str = "https://files.pythonhosted.org/packages/6e/0c/8a4ba1841436e5fb505bdb98f5194e0147c80d49dd69c4e24774ba613ba0/cmake-3.25.2-py2.py3-none-macosx_10_10_universal2.macosx_10_10_x86_64.macosx_11_0_arm64.macosx_11_0_universal2.whl";
const CMAKE_SHA: &str = "962224cfb988ce9c9f3223de9cea68cd3a9d7c0f251866aee5db4620bed2ef73";
const LIBS: [&str; 5] = ["whisper", "ggml", "ggml-cpu", "ggml-blas", "ggml-base"];
fn run(command: &mut Command) -> String {
    let result = command
        .output()
        .expect("Cannot start pinned whisper build tool");
    assert!(
        result.status.success(),
        "Third-party CPU build failed: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    String::from_utf8_lossy(&result.stdout).trim().to_owned()
}
fn hash(path: &Path) -> String {
    run(Command::new("/usr/bin/shasum")
        .args(["-a", "256"])
        .arg(path))
    .split_whitespace()
    .next()
    .unwrap()
    .to_owned()
}
fn manifest_value(text: &str, key: &str) -> Option<String> {
    let marker = format!("\"{key}\"");
    let rest = text.split_once(&marker)?.1;
    let value = rest.split_once(':')?.1.trim_start();
    value.strip_prefix('"')?.split('"').next().map(String::from)
}
fn verified(cpu: &Path, arch: &str) -> bool {
    let Ok(text) = fs::read_to_string(cpu.join("verified-cpu.json")) else {
        return false;
    };
    if manifest_value(&text, "sourceCommit").as_deref() != Some(COMMIT)
        || manifest_value(&text, "architecture").as_deref() != Some(arch)
    {
        return false;
    }
    let header = cpu.join("include/whisper/whisper.h");
    if !header.is_file() || hash(&header) != HEADER_SHA {
        return false;
    }
    LIBS.iter().all(|n| {
        let rel = format!("lib/lib{n}.a");
        let file = cpu.join(&rel);
        file.is_file() && manifest_value(&text, &rel).as_deref() == Some(hash(&file).as_str())
    })
}
fn download(url: &str, destination: &Path, bytes: u64, digest: &str) {
    if destination.is_file()
        && fs::metadata(destination).unwrap().len() == bytes
        && hash(destination) == digest
    {
        return;
    }
    let pending = destination.with_extension("download");
    run(Command::new("/usr/bin/curl")
        .args([
            "--fail",
            "--location",
            "--silent",
            "--show-error",
            "--proto",
            "=https",
            "--tlsv1.2",
            "--retry",
            "2",
            "--continue-at",
            "-",
            "--connect-timeout",
            "15",
            "--max-time",
            "600",
            "--max-filesize",
            &bytes.to_string(),
        ])
        .arg(url)
        .arg("--output")
        .arg(&pending));
    assert_eq!(
        fs::metadata(&pending).unwrap().len(),
        bytes,
        "Pinned archive length mismatch"
    );
    assert_eq!(hash(&pending), digest, "Pinned archive checksum mismatch");
    fs::rename(pending, destination).unwrap();
}
fn compiler() -> (PathBuf, PathBuf, PathBuf) {
    let mut dirs = vec![];
    if let Some(p) = env::var_os("DEVELOPER_DIR") {
        dirs.push(PathBuf::from(p))
    }
    dirs.extend([
        PathBuf::from("/Applications/Xcode.app/Contents/Developer"),
        PathBuf::from("/Applications/Xcode-15.4.0.app/Contents/Developer"),
    ]);
    for d in dirs {
        let c = d.join("Toolchains/XcodeDefault.xctoolchain/usr/bin/clang");
        let sdk = d.join("Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk");
        if c.is_file() && sdk.is_dir() {
            return (c.clone(), c.with_file_name("clang++"), sdk);
        }
    }
    let c = PathBuf::from(run(Command::new("/usr/bin/xcrun").args(["--find", "clang"])));
    let sdk = PathBuf::from(run(Command::new("/usr/bin/xcrun").args([
        "--sdk",
        "macosx",
        "--show-sdk-path",
    ])));
    (c.clone(), c.with_file_name("clang++"), sdk)
}
fn find(root: &Path, name: &str) -> Option<PathBuf> {
    for e in fs::read_dir(root).ok()?.flatten() {
        let p = e.path();
        if p.file_name().and_then(|x| x.to_str()) == Some(name) {
            return Some(p);
        }
        if p.is_dir() {
            if let Some(found) = find(&p, name) {
                return Some(found);
            }
        }
    }
    None
}
fn prepare(root: &Path, arch: &str) -> PathBuf {
    let base = root.join(".build/rust-whisper/1.8.3").join(arch);
    let cpu = base.join("cpu-runtime");
    if verified(&cpu, arch) {
        return cpu;
    }
    fs::create_dir_all(&base).unwrap();
    let archive = base.join("source.tar.gz");
    download(
        &format!("https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/{COMMIT}"),
        &archive,
        7_901_615,
        SOURCE_SHA,
    );
    let source = base.join("source");
    fs::create_dir_all(&source).unwrap();
    run(Command::new("/usr/bin/tar")
        .arg("-xzf")
        .arg(&archive)
        .arg("--strip-components=1")
        .arg("-C")
        .arg(&source));
    assert_eq!(
        hash(&source.join("include/whisper.h")),
        HEADER_SHA,
        "Pinned header ABI changed"
    );
    let cmake = if Command::new("cmake").arg("--version").output().is_ok() {
        PathBuf::from("cmake")
    } else {
        let wheel = base.join("cmake.whl");
        download(CMAKE_URL, &wheel, 45_064_103, CMAKE_SHA);
        let tools = base.join("tools");
        fs::create_dir_all(&tools).unwrap();
        run(Command::new("/usr/bin/unzip")
            .arg("-qo")
            .arg(&wheel)
            // The universal cpack/ctest binaries and Python wrapper are not
            // needed to build a CPU library. Keep fresh builds small on disk.
            .args(["cmake/data/bin/cmake", "cmake/data/share/cmake-3.25/*"])
            .arg("-d")
            .arg(&tools));
        let path = tools.join("cmake/data/bin/cmake");
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    };
    let (cc, cxx, sdk) = compiler();
    let build = base.join("build");
    let mut configure = Command::new(&cmake);
    configure
        .arg("-S")
        .arg(&source)
        .arg("-B")
        .arg(&build)
        .args([
            "-G",
            "Unix Makefiles",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DBUILD_SHARED_LIBS=OFF",
            "-DWHISPER_BUILD_EXAMPLES=OFF",
            "-DWHISPER_BUILD_TESTS=OFF",
            "-DWHISPER_COREML=OFF",
            "-DWHISPER_FFMPEG=OFF",
            "-DWHISPER_CURL=OFF",
            "-DGGML_METAL=OFF",
            "-DGGML_OPENMP=OFF",
            "-DGGML_BACKEND_DL=OFF",
            "-DGGML_BLAS=ON",
            "-DGGML_NATIVE=ON",
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0",
        ])
        .arg(format!("-DCMAKE_C_COMPILER={}", cc.display()))
        .arg(format!("-DCMAKE_CXX_COMPILER={}", cxx.display()))
        .arg(format!("-DCMAKE_OSX_SYSROOT={}", sdk.display()))
        .arg(format!("-DCMAKE_OSX_ARCHITECTURES={arch}"));
    run(&mut configure);
    run(Command::new(&cmake).arg("--build").arg(&build).args([
        "--config",
        "Release",
        "--parallel",
        "2",
    ]));
    fs::create_dir_all(cpu.join("lib")).unwrap();
    fs::create_dir_all(cpu.join("include/whisper")).unwrap();
    fs::copy(
        source.join("include/whisper.h"),
        cpu.join("include/whisper/whisper.h"),
    )
    .unwrap();
    let mut files = vec![(
        "include/whisper/whisper.h".to_owned(),
        HEADER_SHA.to_owned(),
    )];
    for lib in LIBS {
        let name = format!("lib{lib}.a");
        let source = find(&build, &name).expect("Pinned CPU library not produced");
        let relative = format!("lib/{name}");
        let dest = cpu.join(&relative);
        fs::copy(source, &dest).unwrap();
        files.push((relative, hash(&dest)));
    }
    let text = format!(
        "{{\n\"version\":\"1.8.3\",\n\"sourceCommit\":\"{COMMIT}\",\n\"sourceSHA256\":\"{SOURCE_SHA}\",\n\"architecture\":\"{arch}\",\n\"metal\":false,\n\"coreML\":false,\n\"files\":{{\n{}\n}}\n}}\n",
        files
            .iter()
            .map(|(p, h)| format!("\"{p}\":\"{h}\""))
            .collect::<Vec<_>>()
            .join(",\n")
    );
    fs::write(cpu.join("verified-cpu.json"), text).unwrap();
    assert!(verified(&cpu, arch));
    cpu
}
fn main() {
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let root = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let target_arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap();
    let arch = if target_arch == "aarch64" {
        "arm64"
    } else {
        &target_arch
    };
    println!("cargo:rerun-if-env-changed=DOPPIKO_WHISPER_CPU");
    let cpu = if let Some(path) = env::var_os("DOPPIKO_WHISPER_CPU") {
        let p = PathBuf::from(path);
        assert!(
            verified(&p, arch),
            "Custom whisper CPU path failed pinned manifest verification"
        );
        p
    } else {
        let cached = root.join(".build/wake-runtime/1.8.3/cpu-runtime");
        if verified(&cached, arch) {
            cached
        } else {
            prepare(&root, arch)
        }
    };
    println!(
        "cargo:rerun-if-changed={}",
        cpu.join("verified-cpu.json").display()
    );
    println!(
        "cargo:rerun-if-changed={}",
        cpu.join("include/whisper/whisper.h").display()
    );
    println!(
        "cargo:rustc-link-search=native={}",
        cpu.join("lib").display()
    );
    for name in LIBS {
        println!(
            "cargo:rerun-if-changed={}",
            cpu.join(format!("lib/lib{name}.a")).display()
        );
        println!("cargo:rustc-link-lib=static={name}");
    }
    println!("cargo:rustc-link-lib=dylib=c++");
    println!("cargo:rustc-link-lib=framework=Accelerate");
}
