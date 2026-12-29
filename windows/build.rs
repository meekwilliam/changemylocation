fn main() {
    // windows gives the main thread 1 mb where a mac gives 8, tauri's commands can need more than that
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        println!("cargo:rustc-link-arg-bins=/STACK:8388608");
    }
    tauri_build::build()
}
