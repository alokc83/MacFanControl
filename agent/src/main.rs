//! macfan-agent: headless bridge between the MacFan GUI and the macfan library.
//!
//! usage: macfan-agent --cmd <fifo> --out <fifo>
//!
//! Reads line commands from `--cmd`, writes one JSON state line per second to `--out`.
//! When the command pipe reaches EOF (GUI quit or crashed) or `quit` is received,
//! every fan is restored to automatic control before exiting.
//!
//! Commands:
//!   manual <index|all> <rpm>
//!   auto <index|all>
//!   curve <spec>        e.g. `curve 40:30,60:60,90:100` — all fans follow the curve
//!   curve off           stop following the curve, all fans back to auto
//!   source <cpu|gpu|top5|average|hottest>   temperature input for the curve
//!   keep                exit, leaving fan settings in place
//!   quit                exit, restoring automatic control

use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

use macfan::control::{Cmd, Controller, Note};
use macfan::curve::{Curve, Smoother};
use macfan::fan::{self, Fan, FanMode};
use macfan::{smc, temps};

#[derive(Clone, Copy, PartialEq)]
enum Want {
    Auto,
    Manual(f32),
    Curve,
}

fn sysctl(key: &str) -> String {
    std::process::Command::new("/usr/sbin/sysctl")
        .args(["-n", key])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_default()
}

fn esc(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

fn num(v: f32) -> String {
    if v.is_finite() { format!("{v:.1}") } else { "null".into() }
}

fn mode_str(m: FanMode) -> &'static str {
    match m {
        FanMode::Auto => "auto",
        FanMode::Manual => "manual",
        FanMode::System => "system",
    }
}

fn want_str(w: Want) -> &'static str {
    match w {
        Want::Auto => "auto",
        Want::Manual(_) => "manual",
        Want::Curve => "curve",
    }
}

/// Temperature inputs a fan curve can follow.
const SOURCES: [&str; 5] = ["cpu", "gpu", "top5", "average", "hottest"];

fn mean(v: &[f32]) -> Option<f32> {
    if v.is_empty() { None } else { Some(v.iter().sum::<f32>() / v.len() as f32) }
}

fn source_value(temps: &temps::Temps, src: &str) -> Option<f32> {
    let by_prefix = |prefixes: &[&str]| -> Vec<f32> {
        temps.temps.iter()
            .filter(|(k, _)| prefixes.iter().any(|p| k.starts_with(p)))
            .map(|(_, &t)| t)
            .collect()
    };
    match src {
        // Apple Silicon CPU cores are Tp**/Te**; Intel CPU sensors are TC**.
        "cpu" => mean(&by_prefix(&["Tp", "Te", "TC"])),
        "gpu" => mean(&by_prefix(&["Tg", "TG"])),
        "average" => mean(&temps.temps.values().copied().collect::<Vec<_>>()),
        "hottest" => temps.hottest().map(|(_, &t)| t),
        _ => {
            let mut v: Vec<f32> = temps.temps.values().copied().collect();
            v.sort_by(|a, b| b.total_cmp(a));
            v.truncate(5);
            mean(&v)
        }
    }
}

fn targets(arg: &str, n: usize) -> Vec<usize> {
    if arg == "all" {
        (0..n).collect()
    } else {
        arg.parse::<usize>().ok().filter(|&i| i < n).into_iter().collect()
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let get = |flag: &str| {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    let (Some(cmd_path), Some(out_path)) = (get("--cmd"), get("--out")) else {
        eprintln!("usage: macfan-agent --cmd <fifo> --out <fifo>");
        std::process::exit(2);
    };
    if let Err(e) = run(&cmd_path, &out_path) {
        eprintln!("macfan-agent: {e}");
        std::process::exit(1);
    }
}

fn run(cmd_path: &str, out_path: &str) -> Result<(), Box<dyn std::error::Error>> {
    // Open order must match the GUI: command pipe first, then output pipe.
    let cmd_file = File::open(cmd_path)?;
    let mut out = OpenOptions::new().write(true).open(out_path)?;

    let root = smc::is_root();
    let smc = smc::Smc::open()?;
    let mut fans: Vec<Fan> = fan::discover(&smc)?;
    let model = format!("{} · {}", sysctl("hw.model"), sysctl("machdep.cpu.brand_string"));

    if fans.is_empty() {
        writeln!(out, "{{\"error\":\"no fans found (fanless Mac?)\",\"model\":{}}}", esc(&model))?;
        return Ok(());
    }

    let mut temps = temps::Temps::discover(&smc);
    let chip = sysctl("machdep.cpu.brand_string");
    if ["Apple M5 Ultra", "Apple M5 Max"].iter().any(|c| chip.eq_ignore_ascii_case(c)) {
        temps.drop_zone_setpoints();
    }

    let controller = if root { Some(Controller::spawn(fans.clone())?) } else { None };

    // Command reader thread → channel. EOF (GUI gone) is reported as `quit`.
    let (tx, rx) = mpsc::channel::<String>();
    std::thread::spawn(move || {
        let reader = BufReader::new(cmd_file);
        for line in reader.lines() {
            match line {
                Ok(l) => {
                    if tx.send(l).is_err() {
                        return;
                    }
                }
                Err(_) => break,
            }
        }
        let _ = tx.send("quit".into());
    });

    let mut want = vec![Want::Auto; fans.len()];
    let mut sent: Vec<Option<f32>> = vec![None; fans.len()];
    let mut curve = Curve::default();
    let mut smoother = Smoother::default();
    let mut last = Instant::now();
    let mut msg = String::new();
    let mut source = if source_value(&temps, "cpu").is_some() { "cpu" } else { "top5" }.to_string();
    smoother.update(source_value(&temps, &source).unwrap_or(f32::NAN), Duration::ZERO);

    loop {
        // Drain commands until the next 1 s tick.
        let deadline = last + Duration::from_secs(1);
        loop {
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            match rx.recv_timeout(deadline - now) {
                Ok(line) => {
                    let parts: Vec<&str> = line.split_whitespace().collect();
                    let n = fans.len();
                    match parts.as_slice() {
                        ["source", src] if SOURCES.contains(src) => {
                            source = src.to_string();
                            smoother.reset();
                            if let Some(t) = source_value(&temps, &source) {
                                smoother.update(t, Duration::ZERO);
                            }
                        }
                        ["keep"] => {
                            // Exit leaving fans exactly as they are (manual speeds stay pinned).
                            if let Some(c) = &controller {
                                c.send(Cmd::QuitKeep);
                            }
                            drop(controller);
                            return Ok(());
                        }
                        ["quit"] => {
                            if let Some(c) = &controller {
                                c.send(Cmd::QuitRestore);
                            }
                            drop(controller);
                            return Ok(());
                        }
                        _ if controller.is_none() => {
                            msg = "read-only: enable control to change fan speeds".into();
                        }
                        ["manual", which, rpm] => match rpm.parse::<f32>() {
                            Ok(rpm) if rpm.is_finite() => {
                                for i in targets(which, n) {
                                    let r = rpm.clamp(fans[i].min, fans[i].max).round();
                                    want[i] = Want::Manual(r);
                                    controller.as_ref().unwrap().send(Cmd::SetTarget { index: i, rpm: r });
                                    sent[i] = Some(r);
                                }
                            }
                            _ => msg = format!("bad rpm '{rpm}'"),
                        },
                        ["auto", which] => {
                            for i in targets(which, n) {
                                want[i] = Want::Auto;
                                sent[i] = None;
                                controller.as_ref().unwrap().send(Cmd::SetAuto { index: i });
                            }
                        }
                        ["curve", "off"] => {
                            for i in 0..n {
                                if want[i] == Want::Curve {
                                    want[i] = Want::Auto;
                                    sent[i] = None;
                                    controller.as_ref().unwrap().send(Cmd::SetAuto { index: i });
                                }
                            }
                        }
                        ["curve", ..] => {
                            let spec = line.trim_start()["curve".len()..].trim();
                            match Curve::parse(spec) {
                                Ok(c) => {
                                    curve = c;
                                    for i in 0..n {
                                        want[i] = Want::Curve;
                                        sent[i] = None;
                                    }
                                    msg.clear();
                                }
                                Err(e) => msg = format!("curve: {e}"),
                            }
                        }
                        _ => msg = format!("unknown command '{line}'"),
                    }
                }
                Err(RecvTimeoutError::Timeout) => break,
                Err(RecvTimeoutError::Disconnected) => return Ok(()),
            }
        }

        // Tick: refresh readings.
        let dt = last.elapsed();
        last = Instant::now();
        temps.refresh(&smc);
        let hottest = temps.hottest().map(|(k, &t)| (k.clone(), t));
        match source_value(&temps, &source) {
            Some(t) => {
                smoother.update(t, dt);
            }
            None => smoother.reset(),
        }
        for f in fans.iter_mut() {
            fan::refresh(&smc, f);
        }

        // Apply curve with a small deadband to avoid jitter.
        if let (Some(c), Some(hot)) = (&controller, smoother.value()) {
            for i in 0..fans.len() {
                if want[i] == Want::Curve {
                    let rpm = curve.rpm_for(&fans[i], hot).round();
                    if sent[i].is_none_or(|s| (s - rpm).abs() >= 25.0) {
                        c.send(Cmd::SetTarget { index: i, rpm });
                        sent[i] = Some(rpm);
                    }
                }
            }
        }

        if let Some(c) = &controller {
            while let Ok(note) = c.rx.try_recv() {
                match note {
                    Note::Info(t) => msg = t,
                    Note::Error { text, .. } => msg = text,
                    Note::Applied => {}
                }
            }
        }

        // Emit state.
        let mut s = String::with_capacity(512);
        s.push_str(&format!("{{\"root\":{root},\"model\":{},\"fans\":[", esc(&model)));
        for (i, f) in fans.iter().enumerate() {
            if i > 0 {
                s.push(',');
            }
            let target = match want[i] {
                Want::Manual(r) => r,
                Want::Curve => sent[i].unwrap_or(f.target),
                Want::Auto => f.target,
            };
            s.push_str(&format!(
                "{{\"name\":{},\"min\":{},\"max\":{},\"actual\":{},\"target\":{},\"mode\":\"{}\",\"want\":\"{}\"}}",
                esc(&f.name), num(f.min), num(f.max), num(f.actual), num(target),
                mode_str(f.mode), want_str(want[i]),
            ));
        }
        s.push_str(&format!(
            "],\"source\":{},\"sources\":{{{}}},\"top\":[{}],\"avg\":{},\"sensors\":{},\"hottest\":{},\"hottestKey\":{},\"smoothed\":{},\"curve\":{},\"msg\":{}}}",
            esc(&source),
            SOURCES.iter()
                .filter_map(|s| source_value(&temps, s).map(|v| format!("{}:{}", esc(s), num(v))))
                .collect::<Vec<_>>().join(","),
            {
                let mut v: Vec<(&String, &f32)> = temps.temps.iter().collect();
                v.sort_by(|a, b| b.1.total_cmp(a.1).then(a.0.cmp(b.0)));
                v.into_iter().take(12)
                    .map(|(k, t)| format!("{{\"key\":{},\"t\":{}}}", esc(k), num(*t)))
                    .collect::<Vec<_>>().join(",")
            },
            num(temps.avg()),
            temps.sensor_count(),
            hottest.as_ref().map(|h| num(h.1)).unwrap_or_else(|| "null".into()),
            hottest.as_ref().map(|h| esc(&h.0)).unwrap_or_else(|| "null".into()),
            smoother.value().map(num).unwrap_or_else(|| "null".into()),
            esc(&curve.to_input_string()),
            esc(&msg),
        ));
        if writeln!(out, "{s}").and_then(|_| out.flush()).is_err() {
            // GUI gone: Controller's Drop restores automatic control.
            return Ok(());
        }
    }
}
