fn main() {
    if let Err(_) = doppiko::audio::wake::worker_main(&std::env::args().skip(1).collect::<Vec<_>>())
    {
        println!(
            "{}",
            serde_json::json!({"event":"error","code":"worker_start_failed"})
        );
        std::process::exit(1);
    }
}
