//! Memory snapshot: RSS of this process plus RSS of the WebKit helper processes that appeared after it started.
//! On macOS, launchd spawns the content processes of WKWebView (we are not their parent), so they can only be
//! claimed as "absent before launch, present after". WebKit processes opened by other apps in the meantime are
//! counted too, so the result errs on the high side, never the low side.

use std::collections::HashSet;
use std::sync::OnceLock;

static BASELINE: OnceLock<HashSet<u32>> = OnceLock::new();

fn ps() -> Vec<(u32, u64, String)> {
    let Ok(out) = std::process::Command::new("ps").args(["-axo", "pid=,rss=,comm="]).output() else {
        return Vec::new();
    };
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| {
            let mut it = l.split_whitespace();
            let pid = it.next()?.parse().ok()?;
            let rss = it.next()?.parse().ok()?;
            Some((pid, rss, it.collect::<Vec<_>>().join(" ")))
        })
        .collect()
}

pub fn baseline() {
    let pids = if cfg!(unix) {
        ps().into_iter().filter(|(_, _, c)| c.contains("WebKit")).map(|(p, _, _)| p).collect()
    } else {
        HashSet::new()
    };
    let _ = BASELINE.set(pids);
}

pub fn snapshot(label: &str) -> serde_json::Value {
    if !cfg!(unix) {
        return serde_json::json!({ "label": label, "note": "sampled on Unix only; on Windows use Task Manager" });
    }
    let me = std::process::id();
    let base = BASELINE.get().cloned().unwrap_or_default();
    let procs = ps();
    let app_kb = procs.iter().find(|(p, _, _)| *p == me).map(|(_, r, _)| *r).unwrap_or(0);
    let webkit: Vec<_> = procs
        .iter()
        .filter(|(p, _, c)| c.contains("WebKit") && !base.contains(p))
        .map(|(p, r, c)| serde_json::json!({ "pid": p, "rss_kb": r, "comm": c.rsplit('/').next().unwrap_or(c) }))
        .collect();
    let webkit_kb: u64 = procs.iter().filter(|(p, _, c)| c.contains("WebKit") && !base.contains(p)).map(|(_, r, _)| r).sum();
    serde_json::json!({
        "label": label,
        "app_mb": app_kb as f64 / 1024.0,
        "webkit_mb": webkit_kb as f64 / 1024.0,
        "total_mb": (app_kb + webkit_kb) as f64 / 1024.0,
        "webkit": webkit,
    })
}
