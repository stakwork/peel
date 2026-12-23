//! `peel-tunnel`: reads its settings as one line of JSON on stdin, prints
//! `{"event":"ready","port":…}` and carries connections until stdin closes,
//! which it does when Peel goes away, however that happens. The key comes in
//! that line and is never an argument, a file or a log line.

use anyhow::Context;
use peel_tunnel::{Settings, Tunnel};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};

#[tokio::main(flavor = "current_thread")]
async fn main() -> anyhow::Result<()> {
    let mut stdin = BufReader::new(tokio::io::stdin());
    let mut line = String::new();
    (&mut stdin).take(4096).read_line(&mut line).await?;
    // Never the parser's own words, which may quote the key.
    let settings: Settings = serde_json::from_str(&line).ok().context("bad settings")?;
    drop(line);
    let tunnel = Tunnel::open(settings).await?;
    println!("{{\"event\":\"ready\",\"port\":{}}}", tunnel.port);
    let mut rest = [0; 64];
    tokio::select! {
        // It runs for good, so this is an error, and Peel starts it anew.
        // Returning would wait for stdin, which is still open.
        done = tunnel.run() => {
            eprintln!("peel-tunnel: {done:?}");
            std::process::exit(1)
        }
        () = async { while stdin.read(&mut rest).await.is_ok_and(|n| n > 0) {} } => Ok(()),
    }
}
