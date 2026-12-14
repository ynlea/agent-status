fn main() {
    println!("cargo:rerun-if-env-changed=QINGYA_BUILD_VERSION");
    let build_ver = std::env::var("QINGYA_BUILD_VERSION")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_owned());
    println!("cargo:rustc-env=QINGYA_BUILD_VERSION={build_ver}");
}
